// SPDX-License-Identifier: AGPL-3.0-only
// Ported from Heartbeat (AGPL-3.0) Lock Screen fullscreen artwork:
// static cover encoded as a 3:4 video for iOS 26 animated artwork.
// Adapted: self-contained Vision framing (no ArtworkFraming dependency).
#if os(iOS)
import AVFoundation
import CoreGraphics
import CoreImage
import CoreMedia
import CoreText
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
/// preview slides in from the right sharpening, titles fading out
/// then in without overlap, background colour crossfading between
/// the covers' average colours. The last frame is the new cover
/// full-frame; it is held (sparse identical frames) until the
/// manager swaps in the plain static artwork, so the loop point is
/// ~13s out and normally never reached.
struct LockScreenArtworkTransitionSpec {
    let fromPreviewData: Data
    let toPreviewData: Data
    let fromTitle: String
    let fromArtist: String
    let toTitle: String
    let toArtist: String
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

    /// Track-change transition video. 1080×1440 at 30fps for 0.9s
    /// (28 frames) is plenty under motion+blur and encodes fast on
    /// the hardware encoder; the settle swap to the 1440×1920
    /// static artwork restores full sharpness. Blur is faked by
    /// crossfading to a pre-blurred copy of each cover (computed
    /// once), so per-frame work is transforms + alpha composites.
    func encodeTransition(
        _ spec: LockScreenArtworkTransitionSpec, to url: URL
    ) async throws {
        try Task.checkCancellation()
        let frameSize = CGSize(width: 1_080, height: 1_440)
        let frameRect = CGRect(origin: .zero, size: frameSize)
        guard let fromRaw = CIImage(data: spec.fromPreviewData),
              let toRaw = CIImage(data: spec.toPreviewData) else {
            throw URLError(.cannotDecodeContentData)
        }
        let from = scaledToFrame(fromRaw, frameSize: frameSize)
        let to = scaledToFrame(toRaw, frameSize: frameSize)
        let fromBlurred = blurred(from, rect: frameRect)
        let toBlurred = blurred(to, rect: frameRect)
        let fromBackground = averageColor(of: from, rect: frameRect)
        let toBackground = averageColor(of: to, rect: frameRect)
        let fromText = textImage(title: spec.fromTitle, artist: spec.fromArtist,
                                 frameSize: frameSize)
        let toText = textImage(title: spec.toTitle, artist: spec.toArtist,
                               frameSize: frameSize)
        let scrim = bottomScrim(rect: frameRect)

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
                    AVVideoAverageBitRateKey: 6_000_000,
                    AVVideoExpectedSourceFrameRateKey: 30,
                    AVVideoMaxKeyFrameIntervalKey: 30,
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

        let frameCount = 28
        let gap: CGFloat = 48
        var finalFrame: CIImage?
        for frame in 0..<frameCount {
            try Task.checkCancellation()
            let progress = CGFloat(frame) / CGFloat(frameCount - 1)
            let image = transitionFrame(
                progress: progress, frameRect: frameRect, gap: gap,
                from: from, fromBlurred: fromBlurred,
                to: to, toBlurred: toBlurred,
                fromBackground: fromBackground, toBackground: toBackground,
                fromText: fromText, toText: toText, scrim: scrim)
            if frame == frameCount - 1 { finalFrame = image }
            let buffer = try pixelBuffer(for: image, size: frameSize)
            try await receiver.append(
                buffer,
                with: CMTime(value: Int64(frame), timescale: 30)
            )
        }
        // Hold the final frame with sparse identical samples out to
        // ~12s: the system loops animated artwork, and a 0.9s loop
        // would replay the transition. The manager normally swaps
        // in the static artwork ~2.6s after publishing, long
        // before this loop point; the hold only matters if that
        // swap is delayed (e.g. the app was suspended).
        if let finalFrame {
            for hold in 0..<11 {
                try Task.checkCancellation()
                let buffer = try pixelBuffer(for: finalFrame, size: frameSize)
                try await receiver.append(
                    buffer,
                    with: CMTime(value: Int64(57 + hold * 30), timescale: 30)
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
        fromBackground: CIColor, toBackground: CIColor,
        fromText: CIImage?, toText: CIImage?, scrim: CIImage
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

        let fromOpacity = 1 - 0.85 * Self.smoothstep(0.55, 1, progress)
        let fromBlur = Self.smoothstep(0.05, 0.8, progress)
        image = withAlpha(translated(from, x: fromX), fromOpacity)
            .composited(over: image)
        image = withAlpha(translated(fromBlurred, x: fromX),
                          fromOpacity * fromBlur)
            .composited(over: image)

        let toOpacity = 0.35 + 0.65 * Self.smoothstep(0, 0.7, progress)
        let toClarity = Self.smoothstep(0.25, 1, progress)
        image = withAlpha(translated(toBlurred, x: toX), toOpacity)
            .composited(over: image)
        image = withAlpha(translated(to, x: toX), toOpacity * toClarity)
            .composited(over: image)

        // Titles never overlap: the old one is gone before the new
        // one starts. The scrim follows whichever is visible.
        let fromTitleAlpha = 1 - Self.smoothstep(0.05, 0.38, progress)
        let toTitleAlpha = Self.smoothstep(0.58, 0.92, progress)
        let scrimAlpha = max(fromTitleAlpha, toTitleAlpha)
        if scrimAlpha > 0.01 {
            image = withAlpha(scrim, scrimAlpha).composited(over: image)
        }
        if let fromText, fromTitleAlpha > 0.01 {
            image = withAlpha(fromText, fromTitleAlpha).composited(over: image)
        }
        if let toText, toTitleAlpha > 0.01 {
            image = withAlpha(toText, toTitleAlpha).composited(over: image)
        }
        return image.cropped(to: frameRect)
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

    private func blurred(_ image: CIImage, rect: CGRect) -> CIImage {
        image.clampedToExtent()
            .applyingFilter("CIGaussianBlur",
                            parameters: [kCIInputRadiusKey: 24])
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

    private func bottomScrim(rect: CGRect) -> CIImage {
        CIImage(color: .clear)
            .applyingFilter("CILinearGradient", parameters: [
                "inputPoint0": CIVector(x: 0, y: 0),
                "inputPoint1": CIVector(x: 0, y: rect.height * 0.42),
                "inputColor0": CIColor(red: 0, green: 0, blue: 0, alpha: 0.5),
                "inputColor1": CIColor(red: 0, green: 0, blue: 0, alpha: 0),
            ])
            .cropped(to: rect)
    }

    /// Title + artist rendered once into a transparent strip,
    /// positioned above the system's control area. CoreText only,
    /// so this stays off the main actor.
    private func textImage(
        title: String, artist: String, frameSize: CGSize
    ) -> CIImage? {
        let trimmedTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedArtist = artist.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedTitle.isEmpty || !trimmedArtist.isEmpty else { return nil }
        let width = Int(frameSize.width)
        let height = 360
        guard let colorSpace = CGColorSpace(name: CGColorSpace.sRGB),
              let cgContext = CGContext(
                data: nil, width: width, height: height,
                bitsPerComponent: 8, bytesPerRow: 0,
                space: colorSpace,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        else { return nil }
        cgContext.setShadow(
            offset: CGSize(width: 0, height: -2), blur: 12,
            color: CGColor(red: 0, green: 0, blue: 0, alpha: 0.55))
        if !trimmedTitle.isEmpty {
            drawCenteredLine(
                trimmedTitle, in: cgContext, width: frameSize.width,
                baselineY: 205, fontSize: 56, bold: true, alpha: 1)
        }
        if !trimmedArtist.isEmpty {
            drawCenteredLine(
                trimmedArtist, in: cgContext, width: frameSize.width,
                baselineY: 125, fontSize: 42, bold: false, alpha: 0.85)
        }
        guard let cgImage = cgContext.makeImage() else { return nil }
        return CIImage(cgImage: cgImage).transformed(by: CGAffineTransform(
            translationX: 0, y: frameSize.height * 0.14))
    }

    private func drawCenteredLine(
        _ text: String, in cgContext: CGContext, width: CGFloat,
        baselineY: CGFloat, fontSize: CGFloat, bold: Bool, alpha: CGFloat
    ) {
        guard var font = CTFontCreateUIFontForLanguage(.system, fontSize, nil)
        else { return }
        if bold, let boldFont = CTFontCreateCopyWithSymbolicTraits(
            font, fontSize, nil, .traitBold, .traitBold) {
            font = boldFont
        }
        guard let attributed = CFAttributedStringCreateMutable(nil, 0)
        else { return }
        CFAttributedStringReplaceString(
            attributed, CFRange(location: 0, length: 0), text as CFString)
        let range = CFRange(location: 0, length: (text as NSString).length)
        CFAttributedStringSetAttribute(
            attributed, range, kCTFontAttributeName, font)
        CFAttributedStringSetAttribute(
            attributed, range, kCTForegroundColorAttributeName,
            CGColor(red: 1, green: 1, blue: 1, alpha: alpha))
        var line = CTLineCreateWithAttributedString(attributed)
        let maxWidth = width - 120
        if CTLineGetTypographicBounds(line, nil, nil, nil) > Double(maxWidth),
           let ellipsisText = CFAttributedStringCreateMutable(nil, 0) {
            CFAttributedStringReplaceString(
                ellipsisText, CFRange(location: 0, length: 0), "…" as CFString)
            CFAttributedStringSetAttribute(
                ellipsisText, CFRange(location: 0, length: 1),
                kCTFontAttributeName, font)
            let ellipsis = CTLineCreateWithAttributedString(ellipsisText)
            if let truncated = CTLineCreateTruncatedLine(
                line, Double(maxWidth), .end, ellipsis) {
                line = truncated
            }
        }
        let lineWidth = CGFloat(CTLineGetTypographicBounds(line, nil, nil, nil))
        cgContext.textPosition = CGPoint(
            x: (width - lineWidth) / 2, y: baselineY)
        CTLineDraw(line, cgContext)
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

    private func pixelBuffer(
        for image: CIImage, size: CGSize? = nil
    ) throws -> CVReadOnlyPixelBuffer {
        let size = size ?? self.size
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
