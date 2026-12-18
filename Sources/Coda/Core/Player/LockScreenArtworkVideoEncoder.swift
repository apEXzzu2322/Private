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

/// Which way the track change went, for the transition's subtle
/// scale/shift cues. `neutral` is the directionless frost fade,
/// used whenever the direction cannot be told apart (a jump to an
/// unrelated song, a repeated song on both sides, …) rather than
/// guessing a direction that might read backwards.
enum LockScreenArtworkTransitionDirection {
    case next
    case previous
    case neutral

    /// Part of the transition cache key: the same cover pair in a
    /// different direction is a different video, so a pre-warmed
    /// next-direction encode can never be served for a previous
    /// skip (or vice versa).
    var cacheKeyComponent: String {
        switch self {
        case .next: return "next"
        case .previous: return "previous"
        case .neutral: return "neutral"
        }
    }
}

/// One track-change transition to encode: the previous song's 3:4
/// preview (the video's first frame, so the published preview image
/// matches it) frosts over — heavy blur, darkened, desaturated —
/// peaking mid-transition, while the new song's preview fades in
/// behind the frost blurred and gradually clears as the frost
/// lifts. Next/previous add a slight scale-and-shift settle (see
/// `transitionFrame`); neutral is the plain frost fade. No title
/// or artist is drawn into the video — the cover carries no text;
/// the song name lives only on the system's own playback card. The
/// last frame is the new cover full-frame; it is held (sparse
/// identical frames) until the manager swaps in the plain static
/// artwork, so the loop point is ~12s out and normally never
/// reached.
struct LockScreenArtworkTransitionSpec {
    let fromPreviewData: Data
    let toPreviewData: Data
    let direction: LockScreenArtworkTransitionDirection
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
    /// phones, and 30fps full-frame crossfades read as judder, so
    /// the frame rate — not the resolution, which blur hides and
    /// the settle swap restores — is where the budget goes. Both
    /// covers and their blurred copies are materialised to bitmaps
    /// once (the blurred ones at half resolution; they are blurred
    /// anyway), so per-frame work is only transforms and alpha
    /// composites of bitmap-backed images instead of re-running the
    /// decode, the downscale and a radius-32 Gaussian blur for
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
        // the resolution for the same visual blur; 16 at half
        // resolution is a heavy frost (32 full-frame), which is
        // what keeps two clashing covers from mixing into mud at
        // the midpoint. The outgoing frost is also darkened and
        // desaturated once here, so no per-frame colour work.
        let fromBlurred = materialized(
            blurred(scaledToFrame(fromRaw, frameSize: halfSize),
                    rect: halfRect, radius: 16)
                .applyingFilter("CIColorControls", parameters: [
                    "inputSaturation": 0.82,
                    "inputBrightness": -0.09,
                    "inputContrast": 1.0,
                ]),
            rect: halfRect
        ).transformed(by: CGAffineTransform(scaleX: 2, y: 2))
        let toBlurred = materialized(
            blurred(scaledToFrame(toRaw, frameSize: halfSize),
                    rect: halfRect, radius: 16),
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
                    // A full-frame frost crossfade is still hard
                    // content to encode (every pixel changes every
                    // frame); at the old 6 Mbps the encoder starved
                    // and the motion broke up. 16 Mbps for 0.9s is
                    // ~1.8 MB and decodes trivially in hardware.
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
        var finalBuffer: CVReadOnlyPixelBuffer?
        for frame in 0..<frameCount {
            try Task.checkCancellation()
            let progress = CGFloat(frame) / CGFloat(frameCount - 1)
            let image = transitionFrame(
                progress: progress, frameRect: frameRect,
                direction: spec.direction,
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

    /// One frost-transition frame. Layer order, bottom to top:
    /// average-colour background, the new cover blurred fading in,
    /// the new cover sharp clearing over its blur, the old cover's
    /// darkened frost, the old cover sharp frosting away, and a
    /// black veil whose opacity peaks at the midpoint. The frost
    /// is fully opaque around the middle (the new cover is behind
    /// it, already faded in blurred), then lifts while the new
    /// cover sharpens — so the two covers only ever mix blurred
    /// and darkened, never sharp-on-sharp.
    ///
    /// Direction cues are deliberately slight: next settles the
    /// new cover from scale 1.05 shifted right back to full-frame,
    /// previous from scale 0.96 shifted left (the frost fills the
    /// margins it leaves); the old cover drifts the opposite way
    /// as it frosts. Neutral does neither. The first frame is the
    /// old cover exactly full-frame (matching the held artwork
    /// and the published preview) and the last is the new cover
    /// exactly full-frame (matching the static settle swap).
    private func transitionFrame(
        progress: CGFloat, frameRect: CGRect,
        direction: LockScreenArtworkTransitionDirection,
        from: CIImage, fromBlurred: CIImage,
        to: CIImage, toBlurred: CIImage,
        fromBackground: CIColor, toBackground: CIColor
    ) -> CIImage {
        // +1 next (new cover settles in from the right), -1
        // previous (from the left), 0 neutral.
        let sign: CGFloat
        let newStartScale: CGFloat
        switch direction {
        case .next: sign = 1; newStartScale = 1.05
        case .previous: sign = -1; newStartScale = 0.96
        case .neutral: sign = 0; newStartScale = 1
        }

        let blurIn = Self.smootherstep(0, 0.4, progress)
        let frost = Self.smootherstep(0, 0.35, progress)
            * (1 - Self.smootherstep(0.45, 0.92, progress))
        let newFade = Self.smootherstep(0.05, 0.55, progress)
        let clarity = Self.smootherstep(0.4, 1, progress)
        let settle = Self.smootherstep(0.05, 1, progress)
        let veil = 0.14 * Self.smootherstep(0, 0.5, progress)
            * (1 - Self.smootherstep(0.5, 1, progress))

        // The old cover grows just enough as it frosts that its
        // opposite drift never reveals an edge: at full frost the
        // 1.04 scale leaves ~22px of margin for a 20px drift, and
        // the margin grows faster than the drift throughout.
        let oldScale = 1 + 0.04 * blurIn
        let oldShift = -sign * 20 * Self.smootherstep(0, 0.6, progress)
        // Likewise the next-direction start scale leaves ~27px of
        // margin for its 24px shift, shrinking in proportion.
        // Previous starts below full-frame on purpose, frost and
        // background filling the margins. The end state is clamped
        // to exactly full-frame for the settle swap.
        let newScale = settle >= 0.999
            ? 1 : newStartScale + (1 - newStartScale) * settle
        let newShift = settle >= 0.999 ? 0 : sign * 24 * (1 - settle)

        var image = CIImage(color: Self.lerp(
            fromBackground, toBackground,
            Self.smootherstep(0, 1, progress)))
            .cropped(to: frameRect)

        // Layers that are fully transparent, fully covered by an
        // opaque layer above them, or hidden behind the opaque
        // frost are skipped, so the ends of the animation
        // composite one cover, not five. The frost at full
        // opacity covers the whole frame (see the margin maths
        // above), so the new cover behind it contributes nothing
        // visible in those frames.
        if frost < 0.999 {
            if newFade > 0.001, clarity < 0.999 {
                image = withAlpha(
                    placed(toBlurred, scale: newScale, shiftX: newShift,
                           frameRect: frameRect),
                    newFade)
                    .composited(over: image)
            }
            if clarity > 0.001 {
                image = withAlpha(
                    placed(to, scale: newScale, shiftX: newShift,
                           frameRect: frameRect),
                    clarity)
                    .composited(over: image)
            }
        }
        if frost > 0.001 {
            image = withAlpha(
                placed(fromBlurred, scale: oldScale, shiftX: oldShift,
                       frameRect: frameRect),
                frost)
                .composited(over: image)
        }
        if blurIn < 0.999 {
            image = withAlpha(
                placed(from, scale: oldScale, shiftX: oldShift,
                       frameRect: frameRect),
                1 - blurIn)
                .composited(over: image)
        }
        if veil > 0.001 {
            image = CIImage(color: CIColor(
                red: 0, green: 0, blue: 0, alpha: veil))
                .cropped(to: frameRect)
                .composited(over: image)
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

    /// Scales about the frame centre and shifts horizontally.
    /// The matrix is written out directly (x' = scale·x + tx)
    /// rather than composed, so the centre maths cannot be
    /// flipped by transform-concatenation order.
    private func placed(
        _ image: CIImage, scale: CGFloat, shiftX: CGFloat,
        frameRect: CGRect
    ) -> CIImage {
        guard scale != 1 || shiftX != 0 else { return image }
        let centerX = frameRect.midX
        let centerY = frameRect.midY
        return image.transformed(by: CGAffineTransform(
            a: scale, b: 0, c: 0, d: scale,
            tx: centerX + shiftX - scale * centerX,
            ty: centerY - scale * centerY))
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
        // Slightly darkened so any margin the covers leave (the
        // previous-direction start scale) reads as part of the
        // frost, not a flash of raw average colour.
        return CIColor(
            red: CGFloat(bytes[0]) / 255 * 0.85,
            green: CGFloat(bytes[1]) / 255 * 0.85,
            blue: CGFloat(bytes[2]) / 255 * 0.85,
            alpha: 1)
    }

    /// Quintic ease-in-out (Perlin's smootherstep) for every
    /// transition channel. The cubic smoothstep it replaces also
    /// starts with zero slope, but its acceleration jumps at the
    /// window edge, so the first frames ramped up too fast and
    /// the onset read as a stutter against the still cover. The
    /// quintic has zero slope *and* zero curvature at both
    /// edges: the first frames are near-identical to the held
    /// cover, change grows gradually, peaks mid-window (the
    /// frost fully opaque around the middle, as before), and
    /// eases out into the settle. Window edges are unchanged,
    /// so every channel still starts and ends at exactly the
    /// same progress — frame 0 is the old cover untouched and
    /// the last frame the new cover full-frame.
    private static func smootherstep(
        _ edge0: CGFloat, _ edge1: CGFloat, _ value: CGFloat
    ) -> CGFloat {
        let t = min(max((value - edge0) / (edge1 - edge0), 0), 1)
        return t * t * t * (t * (t * 6 - 15) + 10)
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
