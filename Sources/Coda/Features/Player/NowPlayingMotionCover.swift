#if os(iOS)
import AVFoundation
import SwiftUI

/// A motion cover on disk and the colour the page continues in below it.
struct MotionCover: Equatable {
    let url: URL
    let base: Color

    /// The video's bottom edge, darkened until white text reads on it.
    static func load(_ url: URL) async -> MotionCover? {
        let generator = AVAssetImageGenerator(asset: AVURLAsset(url: url))
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: 240, height: 320)
        guard let frame = try? await generator.image(at: .zero).image else { return nil }
        let strip = CGRect(x: 0, y: frame.height * 9 / 10, width: frame.width, height: max(1, frame.height / 10))
        var pixel = [UInt8](repeating: 0, count: 4)
        guard let edge = frame.cropping(to: strip),
              let context = CGContext(data: &pixel, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
                                      space: CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        context.interpolationQuality = .medium
        context.draw(edge, in: CGRect(x: 0, y: 0, width: 1, height: 1))
        return MotionCover(url: url, base: readable(pixel.prefix(3).map { Double($0) / 255 }))
    }

    /// Scales the colour down to a relative luminance of 0.16, where white
    /// text keeps a contrast of 5:1. Darker colours stay as they are.
    static func readable(_ rgb: [Double]) -> Color {
        let linear = rgb.map { pow($0, 2.2) }
        let luminance = 0.2126 * linear[0] + 0.7152 * linear[1] + 0.0722 * linear[2]
        let scale = luminance > 0.16 ? pow(0.16 / luminance, 1 / 2.2) : 1
        return Color(red: rgb[0] * scale, green: rgb[1] * scale, blue: rgb[2] * scale)
    }
}

/// The motion cover of the song that is playing: nil until it is matched and
/// saved, so the page starts with the still cover.
@MainActor
final class MotionCoverModel: ObservableObject {
    @Published private(set) var cover: MotionCover?
    @Published private var isReady = false
    /// Album identity as the store keys it (artist + album), not the
    /// raw `AlbumRef`: the same album from another platform carries a
    /// different id/cover URL and must not flicker back to the still.
    private var albumKey: String?
    private var loadGeneration = 0
    private let store: MotionCoverStore

    init() { store = .shared }

    /// Runs inside the view's task; a track change cancels the wait, not the
    /// lookup itself.
    func load(_ track: Track?) async {
        loadGeneration += 1
        let generation = loadGeneration
        guard let track else { albumKey = nil; return show(nil) }
        let saved = store.cached(for: track)
        albumKey = Self.key(for: track)
        // The next song of the album keeps the video running.
        if let saved, saved == cover?.url { return objectWillChange.send() }
        show(nil)
        if saved == nil {
            // Skipping through songs should not search for each of them.
            do { try await Task.sleep(for: .milliseconds(600)) } catch { return }
        }
        guard let url = await store.video(for: track),
              !Task.isCancelled, loadGeneration == generation else { return }
        let loaded = await MotionCover.load(url)
        guard !Task.isCancelled, loadGeneration == generation else { return }
        show(loaded)
    }

    private static func key(for track: Track) -> String {
        MotionCoverStore.albumKey(track) ?? "\(track.album.id)|\(track.album.name)"
    }

    /// Whether the video can stand in for this song's cover right now; false
    /// for the moment between a track change and the lookup it starts.
    func isReady(for track: Track?) -> Bool {
        guard isReady, cover != nil, let track, let albumKey else { return false }
        return albumKey == Self.key(for: track)
    }

    func markReady(_ cover: MotionCover) {
        // Guard the repeat: `@Published` sends even for an unchanged
        // value, and the video view re-reports readiness on every
        // SwiftUI update — unguarded, each report triggered the
        // next update and the page republished in a loop.
        guard self.cover == cover, !isReady else { return }
        isReady = true
    }

    private func show(_ cover: MotionCover?) {
        guard self.cover != cover else { return }
        isReady = false
        self.cover = cover
    }
}

/// Motion artwork across the top of the page, dissolving into its own colour
/// behind the song title and the controls.
struct NowPlayingMotionCover: View {
    let cover: MotionCover
    let playing: Bool
    let onReady: () -> Void

    var body: some View {
        GeometryReader { geometry in
            let width = geometry.size.width
            // Apple's phone cut is 3:4; a square video is cropped to it.
            let height = min(width * 4 / 3, geometry.size.height)
            ZStack(alignment: .top) {
                cover.base
                LoopingVideo(url: cover.url, playing: playing, onReady: onReady)
                    .frame(width: width, height: height)
                    .mask {
                        LinearGradient(stops: [.init(color: .black, location: 0.58),
                                               .init(color: .black.opacity(0.82), location: 0.70),
                                               .init(color: .black.opacity(0.28), location: 0.85),
                                               .init(color: .clear, location: 0.97)],
                                       startPoint: .top, endPoint: .bottom)
                    }
                // Status bar and grabber stay visible on a bright video.
                LinearGradient(colors: [.black.opacity(0.28), .clear], startPoint: .top, endPoint: .bottom)
                    .frame(height: 110)
            }
        }
        .ignoresSafeArea()
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}

struct LoopingVideo: UIViewRepresentable {
    let url: URL
    let playing: Bool
    let onReady: () -> Void

    func makeUIView(context: Context) -> LoopingVideoView { LoopingVideoView(url: url) }

    func updateUIView(_ view: LoopingVideoView, context: Context) {
        view.onReady = onReady
        view.setURL(url)
        view.playing = playing
        // `playing` only fires on change; a view mounted paused
        // (behind the lyrics) still has to preroll its first frame,
        // and a frame that became ready before `onReady` was wired
        // must still be reported — otherwise readiness never lands
        // and the still cover never gives way.
        view.refreshPlayback()
        view.reportReadyIfNeeded()
    }

    static func dismantleUIView(_ view: LoopingVideoView, coordinator: ()) { view.stop() }
}

/// A silent looping video that keeps out of the app's own playback: no sound,
/// no AirPlay video, and no hold on the screen's auto-lock.
final class LoopingVideoView: UIView {
    override static var layerClass: AnyClass { AVPlayerLayer.self }

    var onReady: () -> Void = {}
    var playing = false { didSet { if playing != oldValue { apply() } } }

    private let player = AVQueuePlayer()
    private var looper: AVPlayerLooper?
    private var readiness: NSKeyValueObservation?
    private var activation: NSObjectProtocol?
    private var stopped = false
    private var currentURL: URL
    /// Readiness is reported once per video: re-reporting on every
    /// SwiftUI update fed a republish loop in the model.
    private var reportedReady = false

    init(url: URL) {
        currentURL = url
        super.init(frame: .zero)
        player.isMuted = true
        player.allowsExternalPlayback = false
        player.preventsDisplaySleepDuringVideoPlayback = false
        player.audiovisualBackgroundPlaybackPolicy = .pauses
        looper = AVPlayerLooper(player: player, templateItem: AVPlayerItem(url: url))
        let layer = layer as! AVPlayerLayer
        layer.videoGravity = .resizeAspectFill
        layer.player = player
        readiness = layer.observe(\.isReadyForDisplay, options: [.initial, .new]) { [weak self] layer, _ in
            guard layer.isReadyForDisplay else { return }
            DispatchQueue.main.async {
                guard let self, !self.stopped else { return }
                self.reportReadyOnce()
                // Preroll only: hold the first frame while paused.
                if !self.playing { self.player.pause() }
            }
        }
        // The system pauses video players in the background and leaves them so.
        activation = NotificationCenter.default.addObserver(
            forName: UIApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
            self?.apply()
        }
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

    deinit { if let activation { NotificationCenter.default.removeObserver(activation) } }

    private func apply() { refreshPlayback() }

    /// Plays when wanted; when paused but no frame is on screen yet,
    /// plays just until the first frame lands (readiness pauses it),
    /// so a paused mount still becomes ready instead of deadlocking
    /// against the caller waiting for readiness before playing.
    func refreshPlayback() {
        guard !stopped else { return }
        if playing || (layer as? AVPlayerLayer)?.isReadyForDisplay != true {
            player.play()
        } else {
            player.pause()
        }
    }

    /// SwiftUI may reuse this view for a different cover; the player
    /// must follow the URL instead of looping the previous video.
    func setURL(_ url: URL) {
        guard url != currentURL, !stopped else { return }
        currentURL = url
        reportedReady = false
        looper?.disableLooping()
        player.pause()
        player.removeAllItems()
        looper = AVPlayerLooper(player: player, templateItem: AVPlayerItem(url: url))
        refreshPlayback()
    }

    private func reportReadyOnce() {
        guard !reportedReady else { return }
        reportedReady = true
        onReady()
    }

    func reportReadyIfNeeded() {
        guard !stopped, !reportedReady,
              (layer as? AVPlayerLayer)?.isReadyForDisplay == true else { return }
        DispatchQueue.main.async { [weak self] in
            guard let self, !self.stopped else { return }
            self.reportReadyOnce()
        }
    }

    func stop() {
        stopped = true
        readiness = nil
        looper?.disableLooping()
        player.pause()
        player.removeAllItems()
        (layer as? AVPlayerLayer)?.player = nil
    }
}
#endif
