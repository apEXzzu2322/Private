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
/// One track-change transition to encode: the previous song's 3:4
/// preview (the video's first frame, so the published preview image
/// matches it) sliding out left with blur while the next song's
/// preview slides in from the right sharpening, background colour
/// crossfading between the covers' average colours. No title or
/// artist is drawn into the video — the cover carries no text; the
/// song name lives only on the system's own playback card. The last
/// frame is the new cover full-frame; it is held (sparse identical
/// frames) until the manager swaps in the plain static artwork, so
/// the loop point is ~12s out and normally never reached.
struct LockScreenArtworkTransitionSpec {
    let fromPreviewData: Data
    let toPreviewData: Data
}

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

    /// Track-change transition video. 1080×1440 at 60fps for 0.9s
    /// (55 frames): the Lock Screen is a 120Hz surface on current
    /// phones, and 30fps full-frame sliding read as judder, so the
    /// frame rate — not the resolution, which motion+blur hides and
    /// the settle swap restores — is where the budget goes. Both
    /// covers and their blurred copies are materialised to bitmaps
    /// once (the blurred ones at half resolution; they are blurred
    /// anyway), so per-frame work is only transforms and alpha
    /// composites of bitmap-backed images instead of re-running the
    /// decode, the downscale and a radius-24 Gaussian blur for
    /// every frame. That is what keeps a pre-warmed encode cheap
    /// and an on-demand one fast enough to publish promptly.
    func encodeTransition(
        _ spec: LockScreenArtworkTransitionSpec, to url: URL
    ) async throws {
        try Task.checkCancellation()
        let frameSize = CGSize(width: 1_080, height: 1_440)
        let frameRect = CGRect(origin: .zero, size: frameSize)
        let halfSize = CGSize(
            width: frameSize.width / 2, height: frameSize.height / 2)
        let halfRect = CGRect(origin: .zero, size: halfSize)
        guard let fromRaw = CIImage(data: spec.fromPreviewData),
              let toRaw = CIImage(data: spec.toPreviewData) else {
            throw URLError(.cannotDecodeContentData)
        }
        let from = materialized(
            scaledToFrame(fromRaw, frameSize: frameSize), rect: frameRect)
        let to = materialized(
            scaledToFrame(toRaw, frameSize: frameSize), rect: frameRect)
        // Half-resolution blurred copies, scaled back up once in
        // the graph (a transform node, no per-frame resampling of
        // anything but the composite itself). Radius halves with
        // the resolution for the same visual blur.
        let fromBlurred = materialized(
            blurred(scaledToFrame(fromRaw, frameSize: halfSize),
                    rect: halfRect, radius: 12),
            rect: halfRect
        ).transformed(by: CGAffineTransform(scaleX: 2, y: 2))
        let toBlurred = materialized(
            blurred(scaledToFrame(toRaw, frameSize: halfSize),
                    rect: halfRect, radius: 12),
            rect: halfRect
        ).transformed(by: CGAffineTransform(scaleX: 2, y: 2))
        let fromBackground = averageColor(of: from, rect: frameRect)
        let toBackground = averageColor(of: to, rect: frameRect)

        let writer = try AVAssetWriter(outputURL: url, fileType: .mp4)
        defer {
            if writer.status != .completed { writer.cancelWriting() }
        }
        let input = AVAssetWriterInput(
            mediaType: .video,
            outputSettings: [
                AVVideoCodecKey: AVVideoCodecType.h264,
                AVVideoWidthKey: Int(frameSize.width),
                AVVideoHeightKey: Int(frameSize.height),
                AVVideoCompressionPropertiesKey: [
                    // Full-frame sliding + blur crossfade is the
                    // hardest content there is to encode; at the
                    // old 6 Mbps the encoder starved and the
                    // motion broke up. 16 Mbps for 0.9s is ~1.8 MB
                    // and decodes trivially in hardware.
                    AVVideoAverageBitRateKey: 16_000_000,
                    AVVideoExpectedSourceFrameRateKey: 60,
                    // No mid-animation keyframe (a bitrate spike
                    // and quality dip exactly while moving) and no
                    // B-frames (decode reorder is latency and
                    // pacing risk for zero benefit at this
                    // bitrate): one keyframe up front, then plain
                    // P-frames the decoder presents in order.
                    AVVideoMaxKeyFrameIntervalKey: 600,
                    AVVideoAllowFrameReorderingKey: false,
                    AVVideoProfileLevelKey:
                        AVVideoProfileLevelH264HighAutoLevel,
                    AVVideoH264EntropyModeKey:
                        AVVideoH264EntropyModeCABAC,
                ],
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

        // Reused IOSurface buffers instead of a fresh allocation
        // per frame; the pool hands a buffer back only once the
        // writer has released it, so frames in flight never alias.
        let pool = makePixelBufferPool(size: frameSize)
        // CMTimeScale is Int32; keep the rate in that type so the
        // timescale arguments below need no narrowing conversion.
        let frameRate: CMTimeScale = 60
        let frameCount = 55
        let gap: CGFloat = 48
        var finalBuffer: CVReadOnlyPixelBuffer?
        for frame in 0..<frameCount {
            try Task.checkCancellation()
            let progress = CGFloat(frame) / CGFloat(frameCount - 1)
            let image = transitionFrame(
                progress: progress, frameRect: frameRect, gap: gap,
                from: from, fromBlurred: fromBlurred,
                to: to, toBlurred: toBlurred,
                fromBackground: fromBackground, toBackground: toBackground)
            let buffer = try pixelBuffer(
                for: image, size: frameSize, pool: pool)
            if frame == frameCount - 1 { finalBuffer = buffer }
            try await receiver.append(
                buffer,
                with: CMTime(value: Int64(frame), timescale: frameRate)
            )
        }
        // Hold the final frame with sparse identical samples out to
        // ~12s: the system loops animated artwork, and a 0.9s loop
        // would replay the transition. The manager normally swaps
        // in the static artwork ~2.6s after publishing, long
        // before this loop point; the hold only matters if that
        // swap is delayed (e.g. the app was suspended). The same
        // read-only buffer is appended repeatedly — its contents
        // never change, so there is nothing to re-render.
        if let finalBuffer {
            for hold in 0..<11 {
                try Task.checkCancellation()
                try await receiver.append(
                    finalBuffer,
                    with: CMTime(
                        value: Int64(frameCount - 1) + Int64(frameRate)
                            + Int64(hold) * Int64(frameRate),
                        timescale: frameRate)
                )
            }
        }
        receiver.finish()
        await writer.finishWriting()
        try Task.checkCancellation()
        guard writer.status == .completed else {
            throw writer.error ?? URLError(.cannotWriteToFile)
        }
    }

    private func transitionFrame(
        progress: CGFloat, frameRect: CGRect, gap: CGFloat,
        from: CIImage, fromBlurred: CIImage,
        to: CIImage, toBlurred: CIImage,
        fromBackground: CIColor, toBackground: CIColor
    ) -> CIImage {
        // Both covers share one displacement, so the gap between
        // them is constant and they can never overlap. easeOutBack
        // overshoots slightly past the final position and rebounds
        // (the encoded stand-in for release-and-snap; there is no
        // finger to follow on the Lock Screen).
        let travel = frameRect.width + gap
        let displacement = Self.easeOutBack(progress) * travel
        let fromX = -displacement
        let toX = travel - displacement

        let backgroundMix = Self.smoothstep(0, 1, progress)
        var image = CIImage(color: Self.lerp(
            fromBackground, toBackground, backgroundMix))
            .cropped(to: frameRect)

        // Layers that are off-screen, fully transparent, or fully
        // covered by an opaque layer above them are skipped, so
        // the ends of the animation composite one cover, not four.
        // The skipped layers contribute nothing visible: an opaque
        // blurred copy over the sharp one hides it exactly, and
        // likewise a fully clear sharp copy over its blur.
        if fromX > -frameRect.width {
            let fromOpacity = 1 - 0.85 * Self.smoothstep(0.55, 1, progress)
            let fromBlur = Self.smoothstep(0.05, 0.8, progress)
            if fromBlur < 0.999 {
                image = withAlpha(translated(from, x: fromX), fromOpacity)
                    .composited(over: image)
            }
            if fromBlur > 0.001 {
                image = withAlpha(translated(fromBlurred, x: fromX),
                                  fromOpacity * fromBlur)
                    .composited(over: image)
            }
        }

        if toX < frameRect.width {
            let toOpacity = 0.35 + 0.65 * Self.smoothstep(0, 0.7, progress)
            let toClarity = Self.smoothstep(0.25, 1, progress)
            if !(toOpacity > 0.999 && toClarity > 0.999) {
                image = withAlpha(translated(toBlurred, x: toX), toOpacity)
                    .composited(over: image)
            }
            if toClarity > 0.001 {
                image = withAlpha(translated(to, x: toX),
                                  toOpacity * toClarity)
                    .composited(over: image)
            }
        }
        return image.cropped(to: frameRect)
    }

    /// Renders a cover graph to a bitmap once, so the per-frame
    /// composites read pixels instead of re-running the decode,
    /// downscale and blur behind them. sRGB, matching the preview
    /// PNG the first frame has to agree with. Falls back to the
    /// graph itself if the render fails — slower, never wrong.
    private func materialized(_ image: CIImage, rect: CGRect) -> CIImage {
        guard let colorSpace = CGColorSpace(name: CGColorSpace.sRGB),
              let cgImage = context.createCGImage(
                image, from: rect, format: .RGBA8, colorSpace: colorSpace)
        else { return image }
        return CIImage(cgImage: cgImage)
    }

    private func scaledToFrame(_ image: CIImage, frameSize: CGSize) -> CIImage {
        let bounds = image.extent
        guard bounds.width > 0, bounds.height > 0 else { return image }
        let scale = max(frameSize.width / bounds.width,
                        frameSize.height / bounds.height)
        return image
            .transformed(by: CGAffineTransform(
                translationX: -bounds.minX, y: -bounds.minY))
            .transformed(by: CGAffineTransform(scaleX: scale, y: scale))
            .cropped(to: CGRect(origin: .zero, size: frameSize))
    }

    private func blurred(
        _ image: CIImage, rect: CGRect, radius: CGFloat
    ) -> CIImage {
        image.clampedToExtent()
            .applyingFilter("CIGaussianBlur",
                            parameters: [kCIInputRadiusKey: radius])
            .cropped(to: rect)
    }

    private func translated(_ image: CIImage, x: CGFloat) -> CIImage {
        image.transformed(by: CGAffineTransform(translationX: x, y: 0))
    }

    private func withAlpha(_ image: CIImage, _ alpha: CGFloat) -> CIImage {
        guard alpha < 0.999 else { return image }
        return image.applyingFilter("CIColorMatrix", parameters: [
            "inputAVector": CIVector(x: 0, y: 0, z: 0, w: alpha),
        ])
    }

    private func averageColor(of image: CIImage, rect: CGRect) -> CIColor {
        let averaged = image.applyingFilter("CIAreaAverage", parameters: [
            kCIInputExtentKey: CIVector(cgRect: rect),
        ])
        var bytes = [UInt8](repeating: 0, count: 4)
        if let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) {
            bytes.withUnsafeMutableBytes { raw in
                guard let base = raw.baseAddress else { return }
                context.render(
                    averaged, toBitmap: base, rowBytes: 4,
                    bounds: CGRect(x: 0, y: 0, width: 1, height: 1),
                    format: .RGBA8, colorSpace: colorSpace)
            }
        }
        // Slightly darkened so the gap between the covers reads as
        // a deliberate seam, not a flash of raw average colour.
        return CIColor(
            red: CGFloat(bytes[0]) / 255 * 0.85,
            green: CGFloat(bytes[1]) / 255 * 0.85,
            blue: CGFloat(bytes[2]) / 255 * 0.85,
            alpha: 1)
    }

    private static func smoothstep(
        _ edge0: CGFloat, _ edge1: CGFloat, _ value: CGFloat
    ) -> CGFloat {
        let t = min(max((value - edge0) / (edge1 - edge0), 0), 1)
        return t * t * (3 - 2 * t)
    }

    private static func easeOutBack(_ value: CGFloat) -> CGFloat {
        let s: CGFloat = 0.7
        let t = value - 1
        return 1 + (s + 1) * t * t * t + s * t * t
    }

    private static func lerp(
        _ from: CIColor, _ to: CIColor, _ mix: CGFloat
    ) -> CIColor {
        CIColor(
            red: from.red + (to.red - from.red) * mix,
            green: from.green + (to.green - from.green) * mix,
            blue: from.blue + (to.blue - from.blue) * mix,
            alpha: 1)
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

    private func makePixelBufferPool(size: CGSize) -> CVPixelBufferPool? {
        let attributes: [String: Any] = [
            kCVPixelBufferWidthKey as String: Int(size.width),
            kCVPixelBufferHeightKey as String: Int(size.height),
            kCVPixelBufferPixelFormatTypeKey as String:
                kCVPixelFormatType_32BGRA,
            kCVPixelBufferIOSurfacePropertiesKey as String:
                [String: Any](),
        ]
        var pool: CVPixelBufferPool?
        let status = CVPixelBufferPoolCreate(
            kCFAllocatorDefault, nil, attributes as CFDictionary, &pool)
        return status == kCVReturnSuccess ? pool : nil
    }

    private func pixelBuffer(
        for image: CIImage, size: CGSize? = nil,
        pool: CVPixelBufferPool? = nil
    ) throws -> CVReadOnlyPixelBuffer {
        let size = size ?? self.size
        var buffer: CVPixelBuffer?
        let status: CVReturn
        if let pool {
            status = CVPixelBufferPoolCreatePixelBuffer(
                kCFAllocatorDefault, pool, &buffer)
        } else {
            status = CVPixelBufferCreate(
                kCFAllocatorDefault,
                Int(size.width),
                Int(size.height),
                kCVPixelFormatType_32BGRA,
                [kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary,
                &buffer
            )
        }
        guard status == kCVReturnSuccess, let buffer else {
            throw URLError(.cannotCreateFile)
        }
        context.render(image, to: buffer)
        return CVReadOnlyPixelBuffer(unsafeBuffer: buffer)
    }
}
#endif
