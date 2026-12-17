// SPDX-License-Identifier: AGPL-3.0-only
// Ported from Heartbeat (AGPL-3.0) Lock Screen fullscreen artwork:
// static cover encoded as a 3:4 video for iOS 26 animated artwork.
// Adapted: self-contained Vision framing (no ArtworkFraming dependency).
#if os(iOS)
import AVFoundation
import CoreGraphics
import CoreImage
import CoreMedia
import CoreVideo
import CryptoKit
import Foundation
import ImageIO
import Vision

/// Turns cover art into the 1440×1920 video the iOS 26 Lock Screen wants.
///
/// Static covers only: cropped to 3:4 around a face/saliency
/// anchor (Vision, below) and encoded as a two-frame, one-second
/// H.264 loop (two identical frames, no invented motion).
///
/// Everything here runs on iOS 26 only (the feature's availability gate),
/// which also covers the iOS 18 AVFoundation APIs used below
/// (`inputPixelBufferReceiver`, the configuration-based video composition,
/// and the async `AVAssetExportSession.export(to:as:)`).
@available(iOS 26.0, *)
actor LockScreenArtworkVideoEncoder {
    private let context = CIContext(options: [.cacheIntermediates: false])
    private let size = CGSize(width: 1_440, height: 1_920)

    func previewData(from data: Data) throws -> Data {
        try Task.checkCancellation()
        guard let image = CIImage(
            data: data,
            options: [.applyOrientationProperty: true]
        ), let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) else {
            throw URLError(.cannotDecodeContentData)
        }
        // Same face/saliency framing as the player background: the
        // crop window is centred on the anchor instead of the middle,
        // so a face at the cover's edge survives the 3:4 crop.
        let anchor = framedAnchor(data: data)
        guard let preview = context.pngRepresentation(
            of: cropped(image, anchor: anchor),
            format: .RGBA8,
            colorSpace: colorSpace,
            options: [:]
        ) else {
            throw URLError(.cannotDecodeContentData)
        }
        return preview
    }

    func encode(previewData: Data, to url: URL) async throws {
        try Task.checkCancellation()
        guard let image = CIImage(data: previewData) else {
            throw URLError(.cannotDecodeContentData)
        }
        let writer = try AVAssetWriter(outputURL: url, fileType: .mp4)
        defer {
            if writer.status != .completed { writer.cancelWriting() }
        }
        let input = AVAssetWriterInput(
            mediaType: .video,
            outputSettings: [
                AVVideoCodecKey: AVVideoCodecType.h264,
                AVVideoWidthKey: Int(size.width),
                AVVideoHeightKey: Int(size.height),
                AVVideoCompressionPropertiesKey: [
                    AVVideoAverageBitRateKey: 4_000_000,
                    AVVideoExpectedSourceFrameRateKey: 2,
                    AVVideoMaxKeyFrameIntervalKey: 2,
                ],
                // Tag the video BT.709: untagged, the system can
                // interpret it as BT.601 limited-range and the
                // fullscreen cover visibly shifts colour (a flash)
                // when it replaces the sRGB preview image.
                AVVideoColorPropertiesKey: [
                    AVVideoColorPrimariesKey: AVVideoColorPrimaries_ITU_R_709_2,
                    AVVideoTransferFunctionKey: AVVideoTransferFunction_ITU_R_709_2,
                    AVVideoYCbCrMatrixKey: AVVideoYCbCrMatrix_ITU_R_709_2,
                ],
            ]
        )
        guard writer.canAdd(input) else { throw URLError(.cannotCreateFile) }
        let receiver = writer.inputPixelBufferReceiver(
            for: input,
            pixelBufferAttributes: nil
        )
        try writer.start()
        writer.startSession(atSourceTime: .zero)
        // Two identical frames make a one-second loop, without encoding
        // continuously or inventing motion that is not in the cover.
        for frame in 0..<2 {
            try Task.checkCancellation()
            let buffer = try pixelBuffer(for: image)
            try await receiver.append(
                buffer,
                with: CMTime(value: Int64(frame), timescale: 2)
            )
        }
        receiver.finish()
        await writer.finishWriting()
        try Task.checkCancellation()
        guard writer.status == .completed else {
            throw writer.error ?? URLError(.cannotWriteToFile)
        }
    }

    /// Anchor (normalised, top-left origin) the 3:4 crop centres on,
    /// cached per cover hash so preview + encode analyse once.
    private var anchorCache: [String: CGPoint] = [:]
    private var anchorCacheOrder: [String] = []

    private func cropped(_ image: CIImage, anchor: CGPoint) -> CIImage {
        let bounds = image.extent
        // Largest 3:4 rect inside the cover, centred on the anchor
        // and clamped to the cover (top-left origin maths).
        let targetAspect = size.width / size.height
        var cropSize = bounds.size
        if bounds.width / bounds.height > targetAspect {
            cropSize.width = bounds.height * targetAspect
        } else {
            cropSize.height = bounds.width / targetAspect
        }
        let originX = min(max(anchor.x * bounds.width - cropSize.width / 2, 0),
                          bounds.width - cropSize.width)
        let originY = min(max(anchor.y * bounds.height - cropSize.height / 2, 0),
                          bounds.height - cropSize.height)
        // CIImage extents are bottom-left origin, so y is flipped.
        let ciRect = CGRect(
            x: bounds.minX + originX,
            y: bounds.minY + (bounds.height - originY - cropSize.height),
            width: cropSize.width,
            height: cropSize.height
        )
        let scale = size.width / cropSize.width
        return image
            .cropped(to: ciRect)
            .transformed(by: CGAffineTransform(
                translationX: -ciRect.minX,
                y: -ciRect.minY
            ))
            .transformed(by: CGAffineTransform(scaleX: scale, y: scale))
            .cropped(to: CGRect(origin: .zero, size: size))
    }

    /// Face first (largest face's centre, nudged up so the crop keeps
    /// headroom), else the attention-saliency centroid, else centre.
    /// Vision gets a small orientation-corrected thumbnail — the
    /// anchor is normalised, so its resolution does not matter.
    private func framedAnchor(data: Data) -> CGPoint {
        let key = SHA256.hash(data: data)
            .map { String(format: "%02x", $0) }.joined()
        if let cached = anchorCache[key] { return cached }
        var anchor = CGPoint(x: 0.5, y: 0.5)
        if let cgImage = visionImage(from: data) {
            let handler = VNImageRequestHandler(cgImage: cgImage, options: [:])
            let faces = VNDetectFaceRectanglesRequest()
            if (try? handler.perform([faces])) != nil,
               let face = (faces.results ?? []).max(by: {
                   $0.boundingBox.width * $0.boundingBox.height
                       < $1.boundingBox.width * $1.boundingBox.height
               }) {
                // Vision boxes are bottom-left origin; flip y.
                anchor = CGPoint(x: face.boundingBox.midX,
                                 y: 1 - face.boundingBox.midY)
            } else {
                let saliency = VNGenerateAttentionBasedSaliencyImageRequest()
                if (try? handler.perform([saliency])) != nil,
                   let salient = saliency.results?.first?.salientObjects?
                       .max(by: { $0.confidence < $1.confidence }) {
                    anchor = CGPoint(x: salient.boundingBox.midX,
                                     y: 1 - salient.boundingBox.midY)
                }
            }
        }
        anchorCache[key] = anchor
        anchorCacheOrder.removeAll { $0 == key }
        anchorCacheOrder.append(key)
        while anchorCacheOrder.count > 8 {
            anchorCache.removeValue(forKey: anchorCacheOrder.removeFirst())
        }
        return anchor
    }

    private func visionImage(from data: Data) -> CGImage? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else {
            return nil
        }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceThumbnailMaxPixelSize: 1_024,
            kCGImageSourceShouldCacheImmediately: true,
        ]
        return CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
    }

    private func pixelBuffer(for image: CIImage) throws -> CVReadOnlyPixelBuffer {
        var buffer: CVPixelBuffer?
        let status = CVPixelBufferCreate(
            kCFAllocatorDefault,
            Int(size.width),
            Int(size.height),
            kCVPixelFormatType_32BGRA,
            [kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary,
            &buffer
        )
        guard status == kCVReturnSuccess, let buffer else {
            throw URLError(.cannotCreateFile)
        }
        context.render(image, to: buffer)
        return CVReadOnlyPixelBuffer(unsafeBuffer: buffer)
    }
}
#endif
