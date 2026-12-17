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
    /// Whether the still cover is held back for one album because a
    /// motion cover is known to exist (cached on disk) and its
    /// first frame is not ready yet: the page shows the blurred
    /// backdrop instead of flashing the square still cover, then
    /// the video fades in. Memoized per album so the view can ask
    /// synchronously on its first frame (before `load` even runs)
    /// without touching the disk on every render. Albums known to
    /// have no video — and unknown albums, whose lookup may find
    /// nothing — record `false`, so their still cover shows at
    /// once exactly as before; holding an unknown album blanked
    /// most songs for the lookup timeout. A video found later
    /// simply fades in over the still cover.
    private var stillSuppressionKey: String?
    private var stillSuppressionValue = false
    /// The pending still-cover release for the current cover.
    /// Stored so reopening the same album re-arms it (cancelling
    /// the old deadline) instead of leaving suppression on forever
    /// once an earlier release already fired.
    private var stillReleaseTask: Task<Void, Never>?
    /// Album the pending release belongs to, so consecutive songs
    /// of one album do not keep pushing the deadline out.
    private var stillReleaseKey: String?
    private let store: MotionCoverStore

    init() { store = .shared }

    /// Runs inside the view's task; a track change cancels the wait, not the
    /// lookup itself.
    func load(_ track: Track?) async {
        loadGeneration += 1
        let generation = loadGeneration
        guard let track else {
            // Forget the memo too: a stale `true` for the album
            // just left would blank its still cover on return
            // before `load` re-armed any release.
            albumKey = nil
            cancelStillRelease()
            stillSuppressionKey = nil
            stillSuppressionValue = false
            return show(nil)
        }
        let saved = store.cached(for: track)
        let knowledge = store.knowledge(for: track)
        let key = Self.key(for: track)
        albumKey = key
        if knowledge == .cached {
            recordStillSuppression(true, forKey: key)
            // Bound the hold from the start, not only once the
            // video is found: a cached file whose load hangs must
            // not blank the page. Same-album loads keep the
            // original deadline (non-forced arm).
            armStillRelease(forKey: key, after: 3)
        } else {
            recordStillSuppression(false, forKey: key)
        }
        // The next song of the album keeps the video running.
        // Reopening the player on the same album lands here too.
        // The arm above already covers both: it re-arms only when
        // no timer is pending (an earlier release fired, or the
        // player closed and cancelled it), and a pending timer
        // keeps its original deadline — forcing a fresh window
        // on every same-album track pushed the release out for
        // as long as the album played.
        if let saved, saved == cover?.url {
            return objectWillChange.send()
        }
        if knowledge != .cached { cancelStillRelease() }
        show(nil)
        if saved == nil {
            // Skipping through songs should not search for each of them.
            do { try await Task.sleep(for: .milliseconds(600)) } catch { return }
        }
        let url = await store.video(for: track)
        guard !Task.isCancelled, loadGeneration == generation else { return }
        guard let url else {
            // Settled without a video (none exists, or the cached
            // file turned out unusable): release the still cover.
            cancelStillRelease()
            recordStillSuppression(false, forKey: key)
            return
        }
        // Found. Only a cover already held back (cached album)
        // gets the first-frame window, extended from here; an
        // unknown album's still cover is already on screen and
        // stays until the video is ready — suppressing it now
        // would blank the page it just filled.
        let heldBack = stillSuppressionKey == key && stillSuppressionValue
        if heldBack { armStillRelease(forKey: key, after: 3, force: true) }
        let loaded = await MotionCover.load(url)
        guard !Task.isCancelled, loadGeneration == generation else { return }
        if loaded == nil {
            cancelStillRelease()
            recordStillSuppression(false, forKey: key)
        }
        show(loaded)
    }

    /// Bounds every still-cover hold: a lookup that never settles
    /// and a video whose first frame never lands (corrupt file
    /// the structural check passed) must not leave the page on
    /// the blurred placeholder forever. After the window the
    /// still cover comes back, and if the video does become
    /// ready later it still takes over via `isReady`. Re-arming
    /// for the same album keeps the original deadline unless
    /// forced (a later stage of the same arrival).
    private func armStillRelease(forKey key: String, after delay: TimeInterval,
                                 force: Bool = false) {
        if !force, stillReleaseTask != nil, stillReleaseKey == key { return }
        stillReleaseTask?.cancel()
        stillReleaseKey = key
        stillReleaseTask = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(delay)) } catch { return }
            // Same album, still no first frame: only then
            // release. The album check keeps a timer armed for a
            // previous album from overwriting the current
            // album's suppression memo. Either way this timer is
            // spent: leaving it stored blocked every later
            // same-album arm (non-forced) behind a dead task.
            guard let self else { return }
            if self.stillReleaseKey == key {
                self.stillReleaseTask = nil
                self.stillReleaseKey = nil
            }
            guard self.albumKey == key, !self.isReady else { return }
            self.recordStillSuppression(false, forKey: key)
        }
    }

    private func cancelStillRelease() {
        stillReleaseTask?.cancel()
        stillReleaseTask = nil
        stillReleaseKey = nil
    }

    /// The player closed: forget the suppression memo and its
    /// release deadline, so reopening — even on the same album —
    /// recomputes suppression from the cache on the first frame
    /// and `load` re-arms a fresh release timer. Without this a
    /// release that fired before closing left the memo at
    /// `false`, flashing the still cover on reopen before `load`
    /// re-suppressed it.
    func playerClosed() {
        cancelStillRelease()
        stillSuppressionKey = nil
        stillSuppressionValue = false
    }

    /// Synchronous, first-frame-safe: true only when a motion
    /// cover is cached for this album (the blurred placeholder
    /// stands in until its first frame or `load`'s timeout);
    /// false at once for unknown albums and albums known to have
    /// none, so those songs are never delayed or blanked.
    func suppressesStillCover(for track: Track?) -> Bool {
        guard let track else { return false }
        let key = Self.key(for: track)
        if stillSuppressionKey == key { return stillSuppressionValue }
        // Memo only, no publish: this runs during view updates.
        let value = store.knowledge(for: track) == .cached
        stillSuppressionKey = key
        stillSuppressionValue = value
        return value
    }

    private func recordStillSuppression(_ value: Bool, forKey key: String) {
        guard stillSuppressionKey != key || stillSuppressionValue != value else { return }
        stillSuppressionKey = key
        stillSuppressionValue = value
        // Not `@Published` (the view writes the memo during updates);
        // transitions from `load` publish explicitly so a released
        // still cover reappears even while playback is paused.
        objectWillChange.send()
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
        cancelStillRelease()
    }

    private func show(_ cover: MotionCover?) {
        // Readiness never outlives its cover, even when the cover
        // was already nil (`load(nil)` after a ready video).
        if cover == nil, isReady { isReady = false }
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
