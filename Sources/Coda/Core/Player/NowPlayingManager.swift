#if os(iOS)
import AVFoundation
import UIKit
#endif
import Combine
import Foundation
import MediaPlayer

/// System Now Playing integration: media keys, Control Center, lock-screen metadata.
@MainActor
final class NowPlayingManager {
    static let shared = NowPlayingManager()

    private weak var player: PlayerService?
    private var artworkTask: Task<Void, Never>?
    /// Track the latest updateMetadata was for; stale artwork completions
    /// (cancelled task whose cached-image callback still fires) must not
    /// overwrite a newer track's artwork.
    private var metadataTrackID: Int?
    private var representedTrack: Track?
    /// Bumped on every track change / preference flip / clear; artwork
    /// completions from an older generation must not publish.
    private var artworkGeneration = 0
    #if os(iOS)
    private var animatedArtworkTask: Task<Void, Never>?
    /// Backs the published static 3:4 artwork, when that is what is on
    /// screen; kept alive across a track change while the previous
    /// song's fullscreen artwork is held (see `updateMetadata`).
    private var lockScreenArtworkRequest: LockScreenArtworkRequest?
    /// Generation whose tall motion video already owns the 3:4 slot, so
    /// a slower static encode must not overwrite it.
    private var dynamicTallGeneration: Int?
    private var dynamicSquareGeneration: Int?
    /// Generation whose static 3:4 / square cover is in `info`. A slot
    /// holding artwork whose generation is not the current one is the
    /// previous song's, held across the switch until the new cover is
    /// ready to replace it in one publish — never dropped first.
    private var staticTallGeneration: Int?
    private var squareArtworkGeneration: Int?
    /// Where the still cover stands for the current generation:
    /// `unavailable` is no usable `picUrl`, `failed` a load/preview
    /// failure. Either way the held previous artwork is only dropped
    /// once the dynamic lookup has also resolved, so a song without a
    /// still cover can still get its motion artwork.
    private enum StaticOutcome { case pending, ready, failed, unavailable, notApplicable }
    private var staticOutcome: StaticOutcome = .notApplicable
    private enum DynamicOutcome { case pending, tall, square, none, notApplicable }
    private var dynamicOutcome: DynamicOutcome = .notApplicable
    /// A 1:1 motion artwork that arrived while the still cover is
    /// still loading; published together with it, not before, so the
    /// Lock Screen never mixes this song's 1:1 with the previous
    /// song's held square/3:4.
    /// Type-erased: `MPMediaItemAnimatedArtwork` is iOS 26+, and a
    /// stored property cannot be availability-gated. Only written and
    /// read inside iOS 26 contexts, where it holds that type.
    private var pendingDynamicSquareArtwork: Any?
    /// The motion lookup for this generation found a cached video, so
    /// it should resolve quickly and take priority over the still
    /// cover. An uncached lookup (network search) never holds the
    /// still cover back.
    private var dynamicExpectedFast = false
    /// A fully prepared still cover (square + decoded 3:4 preview)
    /// held back while a cached motion video is still resolving, so
    /// the held previous fullscreen artwork is replaced exactly
    /// once — by the motion video if it lands, otherwise by this —
    /// instead of still-then-motion in two visible swaps. Flushed
    /// by the dynamic outcome or a short timeout, whichever first.
    private struct StagedStaticArtwork {
        let id: UUID
        let trackID: Int
        let image: UIImage
        let preview: UIImage
        let previewData: Data
        let data: Data
        let coverIdentifier: String
    }
    private var stagedStaticArtwork: StagedStaticArtwork?
    private var stagedStaticTimeoutTask: Task<Void, Never>?
    /// The static 3:4 artwork currently backing the Lock Screen
    /// (or, mid-transition, its destination): the source frame a
    /// track-change transition frosts over. Cleared whenever a
    /// motion video or no artwork owns the slot, so a transition
    /// never starts from a cover that is not on screen.
    private struct PublishedStaticLockScreen {
        let trackID: Int
        let preview: UIImage
        let previewData: Data
        let coverIdentifier: String
    }
    private var publishedStaticLockScreen: PublishedStaticLockScreen?
    /// Direction of the latest track change, captured in
    /// `updateMetadata` while the queue state that produced it is
    /// still readable, for the transition encode that may commit
    /// much later (slow cover, motion lookup). Same-track
    /// refreshes keep it; a change whose direction cannot be told
    /// apart records `neutral`.
    private var pendingTransitionDirection:
        LockScreenArtworkTransitionDirection = .neutral
    /// Transition encode in flight for a staged cover, identified
    /// by the staged artwork's id so a superseded encode can tell
    /// it no longer owns the commit.
    private var transitionEncodeTask: Task<Void, Never>?
    private var transitionEncodeStagedID: UUID?
    /// After a transition publishes, the plain static artwork is
    /// swapped in once the animation has had time to play: the
    /// transition's preview is the *previous* cover (it must match
    /// the video's first frame), so leaving it published would
    /// strand that cover wherever the system shows the preview
    /// instead of the video, and the video would loop the
    /// transition. The staged cover is kept for the swap.
    private var transitionSettleTask: Task<Void, Never>?
    private var transitionSettleStaged: StagedStaticArtwork?
    /// Warms the next song's cover + 3:4 preview after the current
    /// song's artwork is up, so a skip replaces fullscreen artwork
    /// in one step instead of waiting on fetch + framing.
    private var lockScreenPrewarmTask: Task<Void, Never>?
    private var preferenceObservers: [NSObjectProtocol] = []
    #endif
    /// The first song after launch/stop has no previous cover to hold;
    /// publishing metadata with no artwork at all is what shows the
    /// grey placeholder. The publish is withheld until artwork lands
    /// (or a short timeout), while elapsed/lyric updates keep
    /// refreshing `info` without publishing it early.
    private var metadataPublishWithheld = false
    private var withheldPublishTask: Task<Void, Never>?
    private var playbackStateCancellables: Set<AnyCancellable> = []
    private var info: [String: Any] = [:]
    private var elapsedAnchor: (elapsed: TimeInterval, rate: Double, uptime: TimeInterval)?
    #if os(iOS)
    private var baseTitle: String = ""
    private var baseArtist: String = ""
    private var baseAlbum: String = ""
    private var appliedLyricLine: String?
    #endif

    private init() {}

    func attach(to player: PlayerService) {
        self.player = player
        playbackStateCancellables.removeAll()
        let center = MPRemoteCommandCenter.shared()

        center.playCommand.addTarget { [weak player] _ in
            PlaybackDiagnostics.note("remote play playing=\(player?.isPlaying == true)")
            guard let player, player.hasCurrentTrack else { return .noActionableNowPlayingItem }
            // A loading gap is already on its way to playing; toggling
            // there would pause it instead.
            if !player.isPlaying, !player.playbackIntent { player.togglePlayPause() }
            return .success
        }
        center.pauseCommand.addTarget { [weak player] _ in
            PlaybackDiagnostics.note("remote pause playing=\(player?.isPlaying == true)")
            guard let player, player.hasCurrentTrack else { return .noActionableNowPlayingItem }
            // Pause unconditionally: in a loading gap `isPlaying` is
            // false but the intent (and the pending load) must still stop,
            // or the song starts sounding after the user paused it.
            player.pause()
            return .success
        }
        center.togglePlayPauseCommand.addTarget { [weak player] _ in
            PlaybackDiagnostics.note("remote togglePlayPause playing=\(player?.isPlaying == true)")
            guard let player, player.hasCurrentTrack else { return .noActionableNowPlayingItem }
            player.togglePlayPause()
            return .success
        }
        center.nextTrackCommand.addTarget { [weak player] _ in
            player?.next()
            return .success
        }
        center.previousTrackCommand.addTarget { [weak player] _ in
            player?.previous()
            return .success
        }
        center.changePlaybackPositionCommand.addTarget { [weak player] event in
            guard let event = event as? MPChangePlaybackPositionCommandEvent else { return .commandFailed }
            player?.seek(to: event.positionTime)
            return .success
        }

        // Like feedback (Control Center long-press / CarPlay; isActive = hearted)
        center.likeCommand.isEnabled = true
        center.likeCommand.localizedTitle = String(localized: "喜欢")
        center.likeCommand.localizedShortTitle = String(localized: "喜欢")
        center.likeCommand.addTarget { [weak player] _ in
            guard let track = player?.currentTrack else { return .noActionableNowPlayingItem }
            Task { @MainActor in
                await AccountStore.shared.toggleLike(trackID: track.id)
                NowPlayingManager.shared.refreshLikeState()
            }
            return .success
        }

        // NB: we deliberately do NOT register skipForward/skipBackward (±15s).
        // Enabling those commands makes iOS show "back 15s / forward 15s" on the
        // lock screen and Dynamic Island *instead of* previous/next track — a
        // podcast-style layout that's wrong for a music player and hid the
        // skip-track buttons (#83, #87). Previous/next above stay the system
        // media buttons everywhere, including CarPlay.

        // Shuffle / Repeat — backs the shuffle and repeat buttons on the CarPlay Now Playing screen.
        center.changeShuffleModeCommand.addTarget { [weak player] event in
            guard let player,
                  let event = event as? MPChangeShuffleModeCommandEvent else { return .commandFailed }
            let wantOn = event.shuffleType != .off
            if player.shuffleEnabled != wantOn { player.toggleShuffle() }
            return .success
        }
        center.changeRepeatModeCommand.addTarget { [weak player] event in
            guard let player,
                  let event = event as? MPChangeRepeatModeCommandEvent else { return .commandFailed }
            // MPRepeatType: .off / .one / .all → RepeatMode: .off / .one / .all
            let target: RepeatMode? = switch event.repeatType {
                case .off:  .off
                case .one:  .one
                case .all:  .all
                default:    nil
            }
            if let target, player.repeatMode != target { player.repeatMode = target }
            return .success
        }

        #if os(macOS)
        // Shuffle is one of the queue orders on macOS (`shuffleEnabled` is
        // derived), so observe the order and map it back to on/off.
        player.$queueOrder
            .map { $0 == .shuffled }
            .removeDuplicates()
            .sink { enabled in
                center.changeShuffleModeCommand.currentShuffleType = enabled ? .items : .off
            }
            .store(in: &playbackStateCancellables)
        #else
        player.$shuffleEnabled
            .removeDuplicates()
            .sink { enabled in
                center.changeShuffleModeCommand.currentShuffleType = enabled ? .items : .off
            }
            .store(in: &playbackStateCancellables)
        #endif

        player.$repeatMode
            .removeDuplicates()
            .sink { mode in
                center.changeRepeatModeCommand.currentRepeatType = switch mode {
                case .off: .off
                case .one: .one
                case .all: .all
                }
            }
            .store(in: &playbackStateCancellables)

        #if os(iOS)
        Publishers.CombineLatest(
            player.lyricsCursor.$activeIndex.removeDuplicates(),
            player.$lyrics
        )
        .sink { [weak self] activeIndex, lyrics in
            self?.refreshLockScreenLyric(activeIndex: activeIndex, lyrics: lyrics, enabled: true)
        }
        .store(in: &playbackStateCancellables)
        for observer in preferenceObservers {
            NotificationCenter.default.removeObserver(observer)
        }
        preferenceObservers = [
            // Reduce Motion flipping re-applies the artwork
            // preference, like the fullscreen/motion toggles do.
            NotificationCenter.default.addObserver(
                forName: UIAccessibility.reduceMotionStatusDidChangeNotification,
                object: nil, queue: .main
            ) { [weak self] _ in
                Task { @MainActor [weak self] in
                    if #available(iOS 26.0, *) {
                        self?.applyLockScreenArtworkPreference()
                    }
                }
            },
            // Pre-warming the next cover is background-only work;
            // entering the background is when it becomes useful.
            NotificationCenter.default.addObserver(
                forName: UIApplication.didEnterBackgroundNotification,
                object: nil, queue: .main
            ) { [weak self] _ in
                Task { @MainActor [weak self] in
                    guard let self, #available(iOS 26.0, *) else { return }
                    self.scheduleLockScreenPrewarm(
                        generation: self.artworkGeneration)
                }
            },
        ]
        #endif
    }

    /// Reflects the current track's hearted state on the like command.
    func refreshLikeState() {
        guard let track = player?.currentTrack else {
            MPRemoteCommandCenter.shared().likeCommand.isActive = false
            return
        }
        MPRemoteCommandCenter.shared().likeCommand.isActive =
            AccountStore.shared.isLiked(track.id)
    }

    func updateMetadata(for track: Track, duration: TimeInterval) {
        // Same song, same cover, artwork already published (e.g. a
        // quality-switch refresh): keep square + animated artwork
        // instead of refetching and flashing the lock screen.
        let sameArtwork = metadataTrackID == track.id
            && representedTrack?.album.picUrl == track.album.picUrl
            && info[MPMediaItemPropertyArtwork] != nil
        let previousInfo = info
        #if os(iOS)
        if let previous = representedTrack {
            if previous.id != track.id {
                pendingTransitionDirection = transitionDirection(
                    from: previous, to: track)
            }
        } else {
            pendingTransitionDirection = .neutral
        }
        #endif
        metadataTrackID = track.id
        representedTrack = track
        #if os(iOS)
        baseTitle = track.name
        baseArtist = track.artistNames
        baseAlbum = track.album.name
        appliedLyricLine = nil
        #endif
        info = [
            MPMediaItemPropertyTitle: track.name,
            MPMediaItemPropertyArtist: track.artistNames,
            MPMediaItemPropertyAlbumTitle: track.album.name,
            MPMediaItemPropertyPlaybackDuration: duration,
            MPNowPlayingInfoPropertyElapsedPlaybackTime: 0.0,
            MPNowPlayingInfoPropertyPlaybackRate: 1.0,
            // Declare the session as audio so system surfaces treat it as a
            // complete now-playing app (best-effort hardening for #36/#40).
            MPNowPlayingInfoPropertyMediaType: MPNowPlayingInfoMediaType.audio.rawValue,
        ]
        #if os(iOS)
        if let line = lockScreenLyricLine(
            activeIndex: player?.lyricsCursor.activeIndex,
            lyrics: player?.lyrics,
            enabled: true
        ) {
            appliedLyricLine = line
            applyLockScreenLyricFields(line)
        }
        let fullScreen = lockScreenFullScreenSupported
        let motion = fullScreen && motionArtworkDesired
        #else
        let fullScreen = false
        let motion = false
        #endif
        // Hold the previous song's artwork across the switch — square
        // and fullscreen alike, and even when the new song has no
        // `picUrl`: publishing metadata with no artwork is what made
        // the Lock Screen fall back to a big grey square placeholder.
        // The held artwork is replaced in one publish once the new
        // cover (still and/or motion, whichever resolves) is ready,
        // and dropped only when both have resolved without one.
        if let previousSquare = previousInfo[MPMediaItemPropertyArtwork] {
            info[MPMediaItemPropertyArtwork] = previousSquare
        }
        #if os(iOS)
        if #available(iOS 26.0, *), fullScreen {
            info[MPNowPlayingInfoProperty3x4AnimatedArtwork] =
                previousInfo[MPNowPlayingInfoProperty3x4AnimatedArtwork]
            info[MPNowPlayingInfoProperty1x1AnimatedArtwork] =
                previousInfo[MPNowPlayingInfoProperty1x1AnimatedArtwork]
        }
        #endif
        if sameArtwork {
            publishInfoForcing()
            MPNowPlayingInfoCenter.default().playbackState = .playing
            elapsedAnchor = (0.0, 1.0, ProcessInfo.processInfo.systemUptime)
            refreshLikeState()
            return
        }
        artworkGeneration += 1
        let generation = artworkGeneration
        artworkTask?.cancel()
        artworkTask = nil
        #if os(iOS)
        animatedArtworkTask?.cancel()
        animatedArtworkTask = nil
        lockScreenPrewarmTask?.cancel()
        lockScreenPrewarmTask = nil
        dynamicTallGeneration = nil
        dynamicSquareGeneration = nil
        staticTallGeneration = nil
        squareArtworkGeneration = nil
        pendingDynamicSquareArtwork = nil
        dynamicExpectedFast = false
        stagedStaticArtwork = nil
        stagedStaticTimeoutTask?.cancel()
        stagedStaticTimeoutTask = nil
        // A pending transition/settle belongs to the previous
        // switch; the held artwork (and `publishedStaticLockScreen`
        // as its source frame) carries over to this one.
        cancelTransitionWork()
        staticOutcome = track.album.picUrl == nil ? .unavailable : .pending
        dynamicOutcome = motion ? .pending : .notApplicable
        if #available(iOS 26.0, *), !fullScreen,
           (previousInfo[MPNowPlayingInfoProperty3x4AnimatedArtwork] != nil
            || previousInfo[MPNowPlayingInfoProperty1x1AnimatedArtwork] != nil) {
            // Fullscreen was turned off (or became unsupported) since
            // the previous song: its animated artwork must not ride
            // along held. The square cover still holds.
            removeLockScreenArtwork(publish: false, generation: generation)
        }
        #endif
        var hasArtwork = info[MPMediaItemPropertyArtwork] != nil
        #if os(iOS)
        if #available(iOS 26.0, *) {
            hasArtwork = hasArtwork
                || info[MPNowPlayingInfoProperty3x4AnimatedArtwork] != nil
                || info[MPNowPlayingInfoProperty1x1AnimatedArtwork] != nil
        }
        #endif
        if hasArtwork || (track.album.picUrl == nil && !motion) {
            publishInfoForcing()
        } else {
            // No previous cover to hold and this song's is still on
            // its way: withhold the publish instead of showing the
            // grey placeholder. Artwork landing forces the publish;
            // the timeout bounds the wait if it never lands.
            metadataPublishWithheld = true
            scheduleWithheldPublish(generation: generation)
        }
        MPNowPlayingInfoCenter.default().playbackState = .playing
        elapsedAnchor = (0.0, 1.0, ProcessInfo.processInfo.systemUptime)
        refreshLikeState()
        startArtworkTasks(
            for: track, generation: generation, fullScreen: fullScreen,
            needsStatic: track.album.picUrl != nil, needsDynamic: motion)
    }

    /// Publishes `info` unless the first publish is being withheld
    /// for artwork (see `metadataPublishWithheld`).
    private func publishInfo() {
        guard !metadataPublishWithheld else { return }
        MPNowPlayingInfoCenter.default().nowPlayingInfo = info
    }

    /// Publishes `info` now, ending any withhold: artwork has landed,
    /// or there is definitively none to wait for.
    private func publishInfoForcing() {
        metadataPublishWithheld = false
        withheldPublishTask?.cancel()
        withheldPublishTask = nil
        MPNowPlayingInfoCenter.default().nowPlayingInfo = info
    }

    private func scheduleWithheldPublish(generation: Int) {
        withheldPublishTask?.cancel()
        withheldPublishTask = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(4)) } catch { return }
            guard let self, self.artworkGeneration == generation,
                  self.metadataPublishWithheld, !self.info.isEmpty else { return }
            self.publishInfoForcing()
        }
    }

    /// Square cover always; on iOS 26 with the fullscreen setting on,
    /// also the 3:4 animated artwork — a matched tall motion video
    /// when there is one, otherwise the still cover encoded as a
    /// short 3:4 video (a square still alone never triggers the
    /// fullscreen Lock Screen). Below iOS 26 / setting off: square
    /// only, exactly as before. The motion lookup runs whether or
    /// not the song has a still cover.
    private func startArtworkTasks(
        for track: Track, generation: Int, fullScreen: Bool,
        needsStatic: Bool, needsDynamic: Bool
    ) {
        #if os(iOS)
        if needsDynamic, #available(iOS 26.0, *) {
            startDynamicArtworkTask(for: track, generation: generation)
        }
        #endif
        guard needsStatic else {
            #if os(iOS)
            if #available(iOS 26.0, *), staticOutcome == .unavailable {
                resolveStaticUnavailable(generation: generation, squareImage: nil)
            } else if !fullScreen {
                // No still cover and no fullscreen: the held square
                // has nothing to wait for.
                info.removeValue(forKey: MPMediaItemPropertyArtwork)
                publishInfoForcing()
            }
            #else
            info.removeValue(forKey: MPMediaItemPropertyArtwork)
            publishInfoForcing()
            #endif
            return
        }
        // 1536px when fullscreen so the same fetch feeds the square
        // cover, the player page and the 3:4 encode; 1024px otherwise
        // (the lock screen's tap-to-fullscreen needs high-res art).
        guard let url = track.album.picUrl?.resizedImageURL(fullScreen ? 1536 : 1024) else {
            #if os(iOS)
            staticOutcome = .unavailable
            if #available(iOS 26.0, *) {
                resolveStaticUnavailable(generation: generation, squareImage: nil)
            } else {
                info.removeValue(forKey: MPMediaItemPropertyArtwork)
                publishInfoForcing()
            }
            #else
            info.removeValue(forKey: MPMediaItemPropertyArtwork)
            publishInfoForcing()
            #endif
            return
        }
        artworkTask = Task { [weak self] in
            let apply: ImageCache.CachedImageHandler = { [weak self] image in
                guard let self, !Task.isCancelled,
                      self.artworkGeneration == generation else { return }
                let artwork = MPMediaItemArtwork(boundsSize: image.size) { _ in image }
                self.info[MPMediaItemPropertyArtwork] = artwork
                #if os(iOS)
                self.squareArtworkGeneration = generation
                #endif
                self.publishInfoForcing()
            }
            // Fullscreen mode holds the previous song's artwork, so
            // there is no rush to publish the new square cover on
            // its own — doing so dropped the Lock Screen back to
            // the square layout (or the grey placeholder) until
            // the 3:4 preview was ready. Square + 3:4 are
            // published together in `publishStaticLockScreenArtwork`.
            var image = await ImageCache.shared.image(
                for: url, onCachedImage: fullScreen ? nil : apply)
            if image == nil, !Task.isCancelled {
                // One retry for a transient failure; the held
                // previous artwork (or the withheld first publish)
                // covers the wait, and a skip cancels the sleep.
                // Failures are not negative-cached anywhere, so a
                // later play of this song tries again regardless.
                do { try await Task.sleep(for: .seconds(1.2)) } catch { return }
                guard !Task.isCancelled else { return }
                image = await ImageCache.shared.image(
                    for: url, onCachedImage: fullScreen ? nil : apply)
            }
            guard !Task.isCancelled, let self,
                  self.artworkGeneration == generation else { return }
            guard let image else {
                #if os(iOS)
                self.staticOutcome = .failed
                if #available(iOS 26.0, *), fullScreen {
                    // Drop the held artwork only once the motion
                    // lookup has resolved too — it may still supply
                    // this song's cover.
                    self.resolveStaticUnavailable(
                        generation: generation, squareImage: nil)
                    return
                }
                #endif
                // A cached preview already applied stays: it is this
                // song's cover even if the full-size fetch failed.
                #if os(iOS)
                if self.squareArtworkGeneration != generation {
                    self.info.removeValue(forKey: MPMediaItemPropertyArtwork)
                }
                #else
                self.info.removeValue(forKey: MPMediaItemPropertyArtwork)
                #endif
                self.publishInfoForcing()
                return
            }
            #if os(iOS)
            if #available(iOS 26.0, *), fullScreen {
                await self.publishStaticLockScreenArtwork(
                    image: image, track: track, generation: generation)
                return
            }
            self.staticOutcome = .ready
            #endif
            apply(image)
        }
    }

    func updateElapsed(_ elapsed: TimeInterval, rate: Double) {
        let now = ProcessInfo.processInfo.systemUptime
        if let anchor = elapsedAnchor, anchor.rate == rate {
            let projected = anchor.elapsed + max(0, now - anchor.uptime) * anchor.rate
            if abs(projected - elapsed) < 0.85 {
                return
            }
        }
        elapsedAnchor = (elapsed, rate, now)
        info[MPNowPlayingInfoPropertyElapsedPlaybackTime] = elapsed
        info[MPNowPlayingInfoPropertyPlaybackRate] = rate
        publishInfo()
        MPNowPlayingInfoCenter.default().playbackState = rate > 0 ? .playing : .paused
    }

    func clear() {
        metadataTrackID = nil
        representedTrack = nil
        artworkGeneration += 1
        artworkTask?.cancel()
        artworkTask = nil
        metadataPublishWithheld = false
        withheldPublishTask?.cancel()
        withheldPublishTask = nil
        #if os(iOS)
        animatedArtworkTask?.cancel()
        animatedArtworkTask = nil
        lockScreenPrewarmTask?.cancel()
        lockScreenPrewarmTask = nil
        dynamicTallGeneration = nil
        dynamicSquareGeneration = nil
        staticTallGeneration = nil
        squareArtworkGeneration = nil
        pendingDynamicSquareArtwork = nil
        dynamicExpectedFast = false
        stagedStaticArtwork = nil
        stagedStaticTimeoutTask?.cancel()
        stagedStaticTimeoutTask = nil
        cancelTransitionWork()
        publishedStaticLockScreen = nil
        pendingTransitionDirection = .neutral
        staticOutcome = .notApplicable
        dynamicOutcome = .notApplicable
        if #available(iOS 26.0, *) {
            removeLockScreenArtwork(publish: false, generation: artworkGeneration)
        }
        baseTitle = ""
        baseArtist = ""
        baseAlbum = ""
        appliedLyricLine = nil
        #endif
        info = [:]
        elapsedAnchor = nil
        MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
        MPNowPlayingInfoCenter.default().playbackState = .stopped
        MPRemoteCommandCenter.shared().likeCommand.isActive = false
    }

    #if os(iOS)
    private func lockScreenLyricLine(activeIndex: Int?, lyrics: ParsedLyrics?, enabled: Bool) -> String? {
        guard enabled,
              let lines = lyrics?.lines,
              let index = activeIndex,
              lines.indices.contains(index) else {
            return nil
        }
        let text = lines[index].text.trimmingCharacters(in: .whitespacesAndNewlines)
        return text.isEmpty ? nil : text
    }

    private func applyLockScreenLyricFields(_ line: String?) {
        if let line {
            info[MPMediaItemPropertyTitle] = line
            info[MPMediaItemPropertyArtist] = baseArtist.isEmpty ? baseTitle : "\(baseTitle) — \(baseArtist)"
            info.removeValue(forKey: MPMediaItemPropertyAlbumTitle)
        } else {
            info[MPMediaItemPropertyTitle] = baseTitle
            info[MPMediaItemPropertyArtist] = baseArtist
            info[MPMediaItemPropertyAlbumTitle] = baseAlbum
        }
    }

    private func refreshLockScreenLyric(activeIndex: Int?, lyrics: ParsedLyrics?, enabled: Bool) {
        guard !info.isEmpty, let player else { return }
        let line = lockScreenLyricLine(activeIndex: activeIndex, lyrics: lyrics, enabled: enabled)
        guard line != appliedLyricLine else { return }
        appliedLyricLine = line
        applyLockScreenLyricFields(line)
        // Keep elapsed time fresh so reassigning nowPlayingInfo never jumps the lock-screen scrubber.
        let elapsed = player.livePlaybackTime
        let rate = player.displayIsPlaying ? 1.0 : 0.0
        info[MPNowPlayingInfoPropertyElapsedPlaybackTime] = elapsed
        info[MPNowPlayingInfoPropertyPlaybackRate] = rate
        elapsedAnchor = (elapsed, rate, ProcessInfo.processInfo.systemUptime)
        publishInfo()
    }

    /// Fullscreen artwork is possible right now: iPhone, iOS 26,
    /// setting on, and the system accepts 3:4 animated artwork.
    /// (iPad has no fullscreen Lock Screen artwork; the toggle is
    /// hidden there and the feature stays off.)
    private var lockScreenFullScreenSupported: Bool {
        guard #available(iOS 26.0, *),
              UIDevice.current.userInterfaceIdiom == .phone else { return false }
        return SettingsManager.shared.lockScreenFullScreenArtworkEnabled
            && MPNowPlayingInfoCenter.supportedAnimatedArtworkKeys
                .contains(MPNowPlayingInfoProperty3x4AnimatedArtwork)
    }

    /// Motion artwork on the Lock Screen additionally respects the
    /// motion-cover setting and Reduce Motion, like the player page.
    private var motionArtworkDesired: Bool {
        SettingsManager.shared.motionCoverEnabled
            && !UIAccessibility.isReduceMotionEnabled
    }

    /// Re-applies the fullscreen / motion / Reduce Motion settings
    /// to the current song when one flips. Surgical, so no flip
    /// flashes the grey placeholder or loses the square cover:
    /// turning fullscreen off drops only the animated artwork;
    /// turning motion off keeps the motion video up until the
    /// static 3:4 replaces it; turning either on keeps whatever is
    /// showing until the new artwork is ready.
    @available(iOS 26.0, *)
    func applyLockScreenArtworkPreference() {
        // A staged still cover belongs to the current song. While
        // fullscreen stays on, publish it before the generation
        // bump so slot ownership below carries over instead of
        // the cover being dropped and refetched; the motion task
        // is restarted under the new generation and can still
        // replace it. Turning fullscreen off must not commit it:
        // that published the 3:4 still for one turn, then the
        // branch below removed it — a fullscreen flash on the
        // way out. Only its square carries over, unpublished,
        // and the single publish below shows it.
        // A preference flip is not a track change: no transition
        // animation, and any transition encode in flight for the
        // staged cover is superseded by the commit below.
        transitionEncodeTask?.cancel()
        transitionEncodeTask = nil
        transitionEncodeStagedID = nil
        var committedStaged = false
        if let staged = stagedStaticArtwork {
            if lockScreenFullScreenSupported, representedTrack != nil, !info.isEmpty {
                commitStagedStaticArtwork(
                    generation: artworkGeneration, allowTransition: false)
                committedStaged = true
            } else {
                stagedStaticArtwork = nil
                stagedStaticTimeoutTask?.cancel()
                stagedStaticTimeoutTask = nil
                if representedTrack != nil, !info.isEmpty {
                    info[MPMediaItemPropertyArtwork] = MPMediaItemArtwork(
                        boundsSize: staged.image.size) { _ in staged.image }
                    squareArtworkGeneration = artworkGeneration
                }
            }
        }
        // A transition still awaiting its settle swap must not be
        // stranded by the generation bump (its preview is the
        // previous cover). Settle it now while fullscreen stays
        // on; if fullscreen is turning off, the removal below
        // clears it. Skipped when a staged cover was just
        // committed over it — that publish already replaced it.
        if let settleStaged = transitionSettleStaged {
            if !committedStaged, lockScreenFullScreenSupported,
               representedTrack != nil, !info.isEmpty,
               dynamicTallGeneration != artworkGeneration {
                settleTransitionArtwork(
                    staged: settleStaged, generation: artworkGeneration)
            } else {
                transitionSettleTask?.cancel()
                transitionSettleTask = nil
                transitionSettleStaged = nil
            }
        }
        let oldGeneration = artworkGeneration
        artworkGeneration += 1
        let generation = artworkGeneration
        artworkTask?.cancel()
        artworkTask = nil
        animatedArtworkTask?.cancel()
        animatedArtworkTask = nil
        lockScreenPrewarmTask?.cancel()
        lockScreenPrewarmTask = nil
        pendingDynamicSquareArtwork = nil
        dynamicExpectedFast = false
        guard let track = representedTrack, !info.isEmpty else {
            // No current song: still drop any stale animated artwork
            // instead of leaving it published.
            dynamicTallGeneration = nil
            dynamicSquareGeneration = nil
            staticTallGeneration = nil
            removeLockScreenArtwork(publish: true, generation: generation)
            return
        }
        // Ownership of slots already showing this song carries over
        // to the new generation; held previous-song slots stay held.
        if squareArtworkGeneration == oldGeneration {
            squareArtworkGeneration = generation
        }
        if staticTallGeneration == oldGeneration {
            staticTallGeneration = generation
        }
        if dynamicTallGeneration == oldGeneration {
            dynamicTallGeneration = generation
        }
        if dynamicSquareGeneration == oldGeneration {
            dynamicSquareGeneration = generation
        }
        if metadataPublishWithheld {
            scheduleWithheldPublish(generation: generation)
        }
        let fullScreen = lockScreenFullScreenSupported
        guard fullScreen else {
            dynamicTallGeneration = nil
            dynamicSquareGeneration = nil
            staticTallGeneration = nil
            dynamicOutcome = .notApplicable
            removeLockScreenArtwork(publish: false, generation: generation)
            if squareArtworkGeneration == generation {
                staticOutcome = .ready
                publishInfoForcing()
            } else if track.album.picUrl == nil {
                staticOutcome = .unavailable
                info.removeValue(forKey: MPMediaItemPropertyArtwork)
                publishInfoForcing()
            } else {
                // The held square stays until this song's arrives.
                staticOutcome = .pending
                publishInfo()
                startArtworkTasks(
                    for: track, generation: generation, fullScreen: false,
                    needsStatic: true, needsDynamic: false)
            }
            return
        }
        var needsDynamic = false
        if motionArtworkDesired {
            if dynamicTallGeneration == generation {
                dynamicOutcome = .tall
            } else if dynamicSquareGeneration == generation {
                dynamicOutcome = .square
            } else {
                dynamicOutcome = .pending
                needsDynamic = true
            }
        } else {
            // Stale motion slots stay visible until the static
            // artwork replaces them — removing them first is the
            // grey-placeholder flash — but no longer count as this
            // song's, so the static publish overwrites them.
            dynamicTallGeneration = nil
            dynamicSquareGeneration = nil
            dynamicOutcome = .notApplicable
            if staticTallGeneration == generation,
               info[MPNowPlayingInfoProperty1x1AnimatedArtwork] != nil {
                info.removeValue(forKey: MPNowPlayingInfoProperty1x1AnimatedArtwork)
                publishInfoForcing()
            }
        }
        var needsStatic = false
        if staticTallGeneration == generation
            || (dynamicTallGeneration == generation
                && squareArtworkGeneration == generation) {
            staticOutcome = .ready
        } else if track.album.picUrl == nil {
            staticOutcome = .unavailable
        } else {
            staticOutcome = .pending
            needsStatic = true
        }
        startArtworkTasks(
            for: track, generation: generation, fullScreen: true,
            needsStatic: needsStatic, needsDynamic: needsDynamic)
    }

    /// Drops the animated artwork and cancels the static encode
    /// request backing it. The square cover is untouched.
    /// `keepSquareAnimated` preserves a 1:1 motion artwork that
    /// belongs to the current song when only the held 3:4 from the
    /// previous song has to go.
    @available(iOS 26.0, *)
    private func removeLockScreenArtwork(
        publish: Bool, keepSquareAnimated: Bool = false, generation: Int
    ) {
        lockScreenArtworkRequest?.cancel()
        lockScreenArtworkRequest = nil
        staticTallGeneration = nil
        // No static tall artwork on screen any more: no transition
        // may start from it, and a pending settle must not
        // republish it after this removal.
        cancelTransitionWork()
        publishedStaticLockScreen = nil
        info.removeValue(forKey: MPNowPlayingInfoProperty3x4AnimatedArtwork)
        if !keepSquareAnimated {
            info.removeValue(forKey: MPNowPlayingInfoProperty1x1AnimatedArtwork)
        }
        Task {
            await LockScreenArtworkStore.shared.noteArtworkRemoved(
                generation: generation)
        }
        if publish, !info.isEmpty {
            publishInfoForcing()
        }
    }

    /// The still cover will not supply fullscreen artwork for this
    /// generation (no `picUrl`, load or preview failure). While the
    /// motion lookup is still pending the held previous artwork
    /// stays up — it may yet be replaced by this song's motion
    /// video, and dropping it now is the grey placeholder. Once
    /// motion has resolved, every held slot it did not replace is
    /// dropped in the same publish as the new square cover.
    @available(iOS 26.0, *)
    private func resolveStaticUnavailable(generation: Int, squareImage: UIImage?) {
        guard artworkGeneration == generation else { return }
        if let squareImage {
            info[MPMediaItemPropertyArtwork] = MPMediaItemArtwork(
                boundsSize: squareImage.size) { _ in squareImage }
            squareArtworkGeneration = generation
        }
        if dynamicOutcome == .pending {
            // A new square cover is still worth publishing (Dynamic
            // Island / Control Center) alongside the held fullscreen
            // artwork; with no square there is nothing new to show.
            if squareImage != nil { publishInfoForcing() }
            return
        }
        if squareImage == nil, squareArtworkGeneration != generation {
            info.removeValue(forKey: MPMediaItemPropertyArtwork)
        }
        if dynamicTallGeneration != generation {
            let keepSquare = pendingDynamicSquareArtwork != nil
                || dynamicSquareGeneration == generation
            removeLockScreenArtwork(
                publish: false, keepSquareAnimated: keepSquare,
                generation: generation)
        }
        if let pending = pendingDynamicSquareArtwork {
            info[MPNowPlayingInfoProperty1x1AnimatedArtwork] = pending
            dynamicSquareGeneration = generation
            pendingDynamicSquareArtwork = nil
        } else if dynamicSquareGeneration != generation {
            info.removeValue(forKey: MPNowPlayingInfoProperty1x1AnimatedArtwork)
        }
        publishInfoForcing()
        scheduleLockScreenPrewarm(generation: generation)
    }

    /// Publishes the still cover as 3:4 animated artwork, unless a
    /// tall motion video already owns the slot for this generation.
    /// The preview crop is awaited first (memory/disk cache checked
    /// before any framing runs) so the system never falls back to
    /// the square while it waits; the video itself encodes lazily
    /// when the system asks. The new square cover rides along in
    /// the same publish, so the Lock Screen moves straight from
    /// the held previous fullscreen artwork to the new one — no
    /// square-only or placeholder window in between.
    @available(iOS 26.0, *)
    private func publishStaticLockScreenArtwork(
        image: UIImage, track: Track, generation: Int
    ) async {
        let square = MPMediaItemArtwork(boundsSize: image.size) { _ in image }
        guard dynamicTallGeneration != generation else {
            publishSquareBesideDynamicTall(square, generation: generation)
            return
        }
        // JPEG-encoding a 1536px cover must not hitch the main thread.
        let data = await Task.detached(priority: .utility) {
            image.jpegData(compressionQuality: 0.92)
        }.value
        guard artworkGeneration == generation else { return }
        guard let data else {
            staticOutcome = .failed
            resolveStaticUnavailable(generation: generation, squareImage: image)
            return
        }
        if dynamicTallGeneration == generation {
            publishSquareBesideDynamicTall(square, generation: generation)
            return
        }
        // Cached preview first; framing runs only on a cache miss.
        var previewData = await LockScreenArtworkStore.shared
            .cachedPreviewData(from: data)
        if previewData == nil {
            previewData = try? await LockScreenArtworkStore.shared
                .previewData(from: data)
        }
        guard artworkGeneration == generation else { return }
        if dynamicTallGeneration == generation {
            publishSquareBesideDynamicTall(square, generation: generation)
            return
        }
        guard let previewData, var preview = UIImage(data: previewData) else {
            staticOutcome = .failed
            resolveStaticUnavailable(generation: generation, squareImage: image)
            return
        }
        // Decode before the swap, not when the system first draws
        // the preview: an undecoded 1440×1920 PNG is the
        // grey-frame window on the Lock Screen. Foreground too:
        // a skip committed in the app and locked a moment later
        // must land on a decoded preview, not decode then.
        preview = await preview.byPreparingForDisplay() ?? preview
        guard artworkGeneration == generation else { return }
        if dynamicTallGeneration == generation {
            publishSquareBesideDynamicTall(square, generation: generation)
            return
        }
        let decodedSquare = await image.byPreparingForDisplay() ?? image
        guard artworkGeneration == generation else { return }
        if dynamicTallGeneration == generation {
            publishSquareBesideDynamicTall(square, generation: generation)
            return
        }
        stagedStaticArtwork = StagedStaticArtwork(
            id: UUID(), trackID: track.id,
            image: decodedSquare, preview: preview, previewData: previewData,
            data: data,
            coverIdentifier: LockScreenArtworkStore.identifier(data: data))
        staticOutcome = .ready
        if dynamicOutcome == .pending, dynamicExpectedFast {
            // A cached motion video is about to claim the 3:4 slot
            // and outranks this still. Hold whatever is published
            // (the previous song's fullscreen artwork, or nothing
            // yet on the first song) a moment longer and replace
            // it once, with whichever lands; the timeout bounds
            // the wait so a stuck lookup cannot strand the old
            // cover. Foreground too: publishing the still now and
            // the video a moment later is exactly the second
            // transition seen when the phone is locked between
            // the two.
            stagedStaticTimeoutTask?.cancel()
            stagedStaticTimeoutTask = Task { [weak self] in
                do { try await Task.sleep(for: .seconds(1.5)) } catch { return }
                guard let self, !Task.isCancelled,
                      self.artworkGeneration == generation else { return }
                self.commitStagedStaticArtwork(generation: generation)
            }
            return
        }
        commitStagedStaticArtwork(generation: generation)
    }

    #if os(iOS)
    /// Direction of a track change, read from the queue state at
    /// the moment `updateMetadata` runs (the player has already
    /// moved: `currentTrack`/`currentIndex` describe the new
    /// song). Conservative by design — anything ambiguous is
    /// `neutral` (the directionless frost fade) rather than a
    /// guessed cue that could read backwards:
    /// - FM only ever advances, so an FM change is `next`.
    /// - A play-next/inserted song leaves `currentIndex` pointing
    ///   at the previous song; that step is also `next`.
    /// - Otherwise the queue-index change decides, with
    ///   repeat-all wrap at either end counting as the step that
    ///   wraps (a two-song repeat-all queue wraps both ways, so
    ///   it is ambiguous and stays neutral).
    /// - A previous song occurring more than once in the queue
    ///   only counts when exactly one side is adjacent.
    /// - A previous song no longer in the queue (jumped away
    ///   from a play-next song, a replaced queue) is neutral.
    private func transitionDirection(
        from previous: Track, to track: Track
    ) -> LockScreenArtworkTransitionDirection {
        guard let player, player.currentTrack?.id == track.id else {
            return .neutral
        }
        if player.isFMMode { return .next }
        let queue = player.activeQueue
        let index = player.currentIndex
        guard queue.indices.contains(index) else { return .neutral }
        guard queue[index].id == track.id else {
            return queue[index].id == previous.id ? .next : .neutral
        }
        let wraps = player.repeatMode == .all && queue.count > 2
        let previousIndices = queue.indices.filter {
            queue[$0].id == previous.id
        }
        if previousIndices.count == 1,
           let previousIndex = previousIndices.first {
            if previousIndex == index { return .neutral }
            if player.repeatMode == .all, queue.count == 2 {
                return .neutral
            }
            if wraps, index == 0, previousIndex == queue.count - 1 {
                return .next
            }
            if wraps, index == queue.count - 1, previousIndex == 0 {
                return .previous
            }
            return index > previousIndex ? .next : .previous
        }
        let nextCandidate = (index > 0
                && queue[index - 1].id == previous.id)
            || (wraps && index == 0
                && queue[queue.count - 1].id == previous.id)
        let previousCandidate = (index + 1 < queue.count
                && queue[index + 1].id == previous.id)
            || (wraps && index == queue.count - 1
                && queue[0].id == previous.id)
        guard nextCandidate != previousCandidate else { return .neutral }
        return nextCandidate ? .next : .previous
    }
    #endif

    /// Commits a prepared still cover. On a track change with the
    /// previous song's static fullscreen artwork still held, the
    /// cover first goes through the transition encode: the held
    /// artwork stays published untouched while the transition
    /// video is prepared (however long the new cover took to
    /// load, it is fully ready before anything swaps), then the
    /// transition publishes in one assignment. Any failure,
    /// timeout, or ineligibility falls back to the plain static
    /// publish below, exactly as before transitions existed.
    /// A real tall motion video always outranks the transition:
    /// while one is expected fast the staged cover already waits
    /// for it, and if it lands during the encode it consumes the
    /// staged cover and the encode's result is discarded.
    @available(iOS 26.0, *)
    private func commitStagedStaticArtwork(
        generation: Int, allowTransition: Bool = true
    ) {
        guard artworkGeneration == generation,
              let staged = stagedStaticArtwork else { return }
        if transitionEncodeStagedID == staged.id {
            // Already encoding this cover's transition; the encode
            // task owns the commit (dynamic resolution and the
            // staged timeout both funnel through here).
            return
        }
        guard allowTransition,
              let published = publishedStaticLockScreen,
              published.trackID != staged.trackID,
              published.coverIdentifier != staged.coverIdentifier,
              info[MPNowPlayingInfoProperty3x4AnimatedArtwork] != nil,
              dynamicTallGeneration != generation,
              !UIAccessibility.isReduceMotionEnabled,
              !ProcessInfo.processInfo.isLowPowerModeEnabled,
              ProcessInfo.processInfo.thermalState == .nominal
                || ProcessInfo.processInfo.thermalState == .fair
        else {
            commitStagedStaticArtworkNow(generation: generation)
            return
        }
        // Covers only: no title/artist is drawn into the video.
        let spec = LockScreenArtworkTransitionSpec(
            fromPreviewData: published.previewData,
            toPreviewData: staged.previewData,
            direction: pendingTransitionDirection)
        let fromPreview = published.preview
        transitionEncodeStagedID = staged.id
        transitionEncodeTask = Task(priority: .userInitiated) { [weak self] in
            let url = await Self.prepareTransitionWithTimeout(spec: spec)
            guard let self else { return }
            if self.transitionEncodeStagedID == staged.id {
                self.transitionEncodeStagedID = nil
                self.transitionEncodeTask = nil
            }
            // Rapid skips, a motion video, a preference flip or a
            // stop may have superseded this cover while encoding:
            // only the still-staged cover of the current
            // generation may publish, so covers never cross.
            guard !Task.isCancelled,
                  self.artworkGeneration == generation,
                  self.stagedStaticArtwork?.id == staged.id else { return }
            if let url, self.dynamicTallGeneration != generation {
                self.publishTransitionArtwork(
                    url: url, spec: spec, fromPreview: fromPreview,
                    staged: staged, generation: generation)
            } else {
                self.commitStagedStaticArtworkNow(generation: generation)
            }
        }
    }

    /// Bounded transition encode: a slow or stuck encode must not
    /// strand the previous cover — past the timeout the plain
    /// static publish happens instead.
    @available(iOS 26.0, *)
    private nonisolated static func prepareTransitionWithTimeout(
        spec: LockScreenArtworkTransitionSpec
    ) async -> URL? {
        try? await withThrowingTaskGroup(of: URL.self) { group in
            group.addTask {
                try await LockScreenArtworkStore.shared
                    .prepareTransition(spec: spec)
            }
            group.addTask {
                try await Task.sleep(for: .seconds(5))
                throw URLError(.timedOut)
            }
            defer { group.cancelAll() }
            guard let url = try await group.next() else {
                throw URLError(.cannotCreateFile)
            }
            return url
        }
    }

    /// Publishes the encoded transition in one assignment: square
    /// cover, transition 3:4 (preview = previous cover, matching
    /// the video's first frame) and any deferred 1:1 move
    /// together. Then schedules the settle swap to the plain
    /// static artwork.
    @available(iOS 26.0, *)
    private func publishTransitionArtwork(
        url: URL, spec: LockScreenArtworkTransitionSpec,
        fromPreview: UIImage, staged: StagedStaticArtwork, generation: Int
    ) {
        guard artworkGeneration == generation,
              stagedStaticArtwork?.id == staged.id,
              dynamicTallGeneration != generation else { return }
        stagedStaticArtwork = nil
        stagedStaticTimeoutTask?.cancel()
        stagedStaticTimeoutTask = nil
        let artwork = MPMediaItemAnimatedArtwork(
            artworkID: "transition-"
                + LockScreenArtworkStore.transitionIdentifier(spec: spec),
            previewImageRequestHandler: { _ in fromPreview },
            videoAssetFileURLRequestHandler: { _ in
                FileManager.default.fileExists(atPath: url.path) ? url : nil
            }
        )
        let previousRequest = lockScreenArtworkRequest
        // The static request for the new cover is created by the
        // settle swap; until then no lazy encode backs the slot.
        lockScreenArtworkRequest = nil
        info[MPMediaItemPropertyArtwork] = MPMediaItemArtwork(
            boundsSize: staged.image.size) { _ in staged.image }
        squareArtworkGeneration = generation
        info[MPNowPlayingInfoProperty3x4AnimatedArtwork] = artwork
        staticTallGeneration = generation
        staticOutcome = .ready
        if let pending = pendingDynamicSquareArtwork {
            info[MPNowPlayingInfoProperty1x1AnimatedArtwork] = pending
            dynamicSquareGeneration = generation
            pendingDynamicSquareArtwork = nil
        } else if dynamicSquareGeneration != generation {
            info.removeValue(forKey: MPNowPlayingInfoProperty1x1AnimatedArtwork)
        }
        // The destination is the source frame for a further skip
        // during the animation: the next transition frosts over
        // from this cover, not the one before it.
        publishedStaticLockScreen = PublishedStaticLockScreen(
            trackID: staged.trackID, preview: staged.preview,
            previewData: staged.previewData,
            coverIdentifier: staged.coverIdentifier)
        publishInfoForcing()
        previousRequest?.cancel()
        Task {
            await LockScreenArtworkStore.shared.noteTransitionPublished(
                url: url, generation: generation)
        }
        transitionSettleStaged = staged
        transitionSettleTask?.cancel()
        transitionSettleTask = Task { [weak self] in
            // 0.9s of animation plus headroom for the system to
            // request and start the video. Settling earlier could
            // cut the transition mid-flight; much later strands
            // the previous cover wherever the preview is shown
            // instead of the video (Low Power, Reduce Motion
            // flipping on, a surface that never loads video).
            do { try await Task.sleep(for: .seconds(2.6)) } catch { return }
            guard let self, !Task.isCancelled,
                  self.artworkGeneration == generation,
                  self.transitionSettleStaged?.id == staged.id,
                  self.dynamicTallGeneration != generation,
                  self.staticTallGeneration == generation else { return }
            self.settleTransitionArtwork(staged: staged, generation: generation)
        }
    }

    /// Swaps the transition artwork for the plain static 3:4 of
    /// the same cover. The transition's final frame is that cover
    /// full-frame, so the swap is visually seamless apart from
    /// any system crossfade.
    @available(iOS 26.0, *)
    private func settleTransitionArtwork(
        staged: StagedStaticArtwork, generation: Int
    ) {
        guard artworkGeneration == generation,
              dynamicTallGeneration != generation else { return }
        transitionSettleTask?.cancel()
        transitionSettleTask = nil
        transitionSettleStaged = nil
        let preview = staged.preview
        let request = LockScreenArtworkRequest(
            id: UUID(), data: staged.data, generation: generation)
        let artwork = MPMediaItemAnimatedArtwork(
            artworkID: staged.coverIdentifier,
            previewImageRequestHandler: { _ in preview },
            videoAssetFileURLRequestHandler: { _ in await request.fileURL() }
        )
        lockScreenArtworkRequest = request
        info[MPNowPlayingInfoProperty3x4AnimatedArtwork] = artwork
        staticTallGeneration = generation
        staticOutcome = .ready
        publishInfoForcing()
        let data = staged.data
        Task {
            await LockScreenArtworkStore.shared.noteArtworkPublished(
                data: data, generation: generation)
        }
        scheduleLockScreenPrewarm(generation: generation)
    }

    private func cancelTransitionWork() {
        transitionEncodeTask?.cancel()
        transitionEncodeTask = nil
        transitionEncodeStagedID = nil
        transitionSettleTask?.cancel()
        transitionSettleTask = nil
        transitionSettleStaged = nil
    }

    /// Publishes a prepared still cover in one `nowPlayingInfo`
    /// assignment: square, 3:4 preview and any deferred 1:1 motion
    /// artwork move together, so no intermediate square-only or
    /// placeholder state is ever published. No-op once consumed.
    @available(iOS 26.0, *)
    private func commitStagedStaticArtworkNow(generation: Int) {
        guard artworkGeneration == generation,
              let staged = stagedStaticArtwork else { return }
        stagedStaticArtwork = nil
        stagedStaticTimeoutTask?.cancel()
        stagedStaticTimeoutTask = nil
        let square = MPMediaItemArtwork(boundsSize: staged.image.size) { _ in staged.image }
        guard dynamicTallGeneration != generation else {
            publishSquareBesideDynamicTall(square, generation: generation)
            return
        }
        let preview = staged.preview
        let request = LockScreenArtworkRequest(
            id: UUID(), data: staged.data, generation: generation)
        let artwork = MPMediaItemAnimatedArtwork(
            artworkID: staged.coverIdentifier,
            previewImageRequestHandler: { _ in preview },
            videoAssetFileURLRequestHandler: { _ in await request.fileURL() }
        )
        let previousRequest = lockScreenArtworkRequest
        lockScreenArtworkRequest = request
        info[MPMediaItemPropertyArtwork] = square
        squareArtworkGeneration = generation
        info[MPNowPlayingInfoProperty3x4AnimatedArtwork] = artwork
        staticTallGeneration = generation
        staticOutcome = .ready
        publishedStaticLockScreen = PublishedStaticLockScreen(
            trackID: staged.trackID, preview: staged.preview,
            previewData: staged.previewData,
            coverIdentifier: staged.coverIdentifier)
        if let pending = pendingDynamicSquareArtwork {
            info[MPNowPlayingInfoProperty1x1AnimatedArtwork] = pending
            dynamicSquareGeneration = generation
            pendingDynamicSquareArtwork = nil
        } else if dynamicSquareGeneration != generation {
            // A held 1:1 from the previous song must not outlive it.
            info.removeValue(forKey: MPNowPlayingInfoProperty1x1AnimatedArtwork)
        }
        publishInfoForcing()
        previousRequest?.cancel()
        let data = staged.data
        Task {
            await LockScreenArtworkStore.shared.noteArtworkPublished(
                data: data, generation: generation)
        }
        scheduleLockScreenPrewarm(generation: generation)
    }

    /// The tall motion video already owns the fullscreen slot; only
    /// the square cover (and a deferred 1:1) still needs publishing.
    /// No preview crop is computed for a static tall nobody will see.
    @available(iOS 26.0, *)
    private func publishSquareBesideDynamicTall(
        _ square: MPMediaItemArtwork, generation: Int
    ) {
        // The motion video owns the tall slot; no static cover is
        // on screen to transition from next time.
        publishedStaticLockScreen = nil
        info[MPMediaItemPropertyArtwork] = square
        squareArtworkGeneration = generation
        staticOutcome = .ready
        if let pending = pendingDynamicSquareArtwork {
            info[MPNowPlayingInfoProperty1x1AnimatedArtwork] = pending
            dynamicSquareGeneration = generation
            pendingDynamicSquareArtwork = nil
        } else if dynamicSquareGeneration != generation {
            info.removeValue(forKey: MPNowPlayingInfoProperty1x1AnimatedArtwork)
        }
        publishInfoForcing()
        scheduleLockScreenPrewarm(generation: generation)
    }

    /// Best-effort warm-up of the likely next song: fetch its cover
    /// into the image cache and compute its 3:4 preview ahead of
    /// time, so skipping to it replaces the held fullscreen
    /// artwork immediately instead of after a network fetch plus
    /// Vision framing. Background only — while the app is in the
    /// foreground nobody sees the Lock Screen, and the held
    /// previous artwork covers the switch whenever it happens;
    /// entering the background re-schedules this for the current
    /// song. Utility priority, a couple of seconds after the
    /// current artwork is up, cancelled by any track change. A
    /// wrong guess only wastes that one fetch; the preview cache
    /// is keyed by cover bytes, so nothing can show the wrong
    /// song's artwork. The video encode stays lazy.
    @available(iOS 26.0, *)
    private func scheduleLockScreenPrewarm(generation: Int) {
        lockScreenPrewarmTask?.cancel()
        lockScreenPrewarmTask = Task(priority: .utility) { [weak self] in
            do { try await Task.sleep(for: .seconds(2)) } catch { return }
            guard let self, !Task.isCancelled,
                  self.artworkGeneration == generation,
                  UIApplication.shared.applicationState != .active,
                  !ProcessInfo.processInfo.isLowPowerModeEnabled,
                  ProcessInfo.processInfo.thermalState == .nominal
                    || ProcessInfo.processInfo.thermalState == .fair,
                  self.lockScreenFullScreenSupported,
                  let current = self.representedTrack,
                  let next = self.player?.upcomingTracks.first,
                  next.id != current.id,
                  let url = next.album.picUrl?.resizedImageURL(1536)
            else { return }
            guard let image = await ImageCache.shared.image(for: url),
                  !Task.isCancelled,
                  self.artworkGeneration == generation else { return }
            let data = await Task.detached(priority: .utility) {
                image.jpegData(compressionQuality: 0.92)
            }.value
            guard let data, !Task.isCancelled,
                  self.artworkGeneration == generation else { return }
            // Cache hit inside: no framing runs for a known cover.
            guard let previewData = try? await LockScreenArtworkStore.shared
                .previewData(from: data),
                  !Task.isCancelled,
                  self.artworkGeneration == generation else { return }
            // Also pre-encode the transition into that song, so a
            // skip (or the natural advance) publishes it instantly
            // instead of holding the old cover through an encode.
            // Same guards as the commit path; a wrong guess only
            // wastes this one short encode, and the cache key
            // (the two covers plus direction) can never match a
            // different switch. The pre-warm is always the
            // next-direction variant: a previous skip between the
            // same covers misses this cache entry and encodes its
            // own direction at commit (or falls back to the static
            // publish on the encode timeout), never playing this
            // one backwards. Skipped when a motion video owns the
            // slot (no static source frame) or covers are identical.
            guard let published = self.publishedStaticLockScreen,
                  published.trackID == current.id,
                  published.trackID != next.id,
                  published.coverIdentifier
                    != LockScreenArtworkStore.identifier(data: data),
                  !UIAccessibility.isReduceMotionEnabled else { return }
            let spec = LockScreenArtworkTransitionSpec(
                fromPreviewData: published.previewData,
                toPreviewData: previewData,
                direction: .next)
            _ = try? await LockScreenArtworkStore.shared
                .prepareTransition(spec: spec)
        }
    }

    /// The motion lookup resolved without a usable video. If the
    /// still cover already failed or never existed, the held
    /// previous artwork has nothing left to wait for.
    @available(iOS 26.0, *)
    private func resolveDynamicNone(generation: Int) {
        guard artworkGeneration == generation,
              dynamicOutcome == .pending else { return }
        dynamicOutcome = .none
        if stagedStaticArtwork != nil {
            // The still cover was waiting on this lookup; it is the
            // replacement now.
            commitStagedStaticArtwork(generation: generation)
        } else if staticOutcome == .failed || staticOutcome == .unavailable {
            resolveStaticUnavailable(generation: generation, squareImage: nil)
        }
    }

    /// A matched motion video takes priority: tall fills the 3:4
    /// fullscreen slot (replacing the static encode); square fills
    /// only the 1:1 slot, leaving the static 3:4 fullscreen in place.
    /// Runs regardless of whether the song has a still cover; every
    /// exit resolves the dynamic outcome so held artwork is never
    /// left waiting on a lookup that already finished.
    @available(iOS 26.0, *)
    private func startDynamicArtworkTask(for track: Track, generation: Int) {
        let supportedKeys = MPNowPlayingInfoCenter.supportedAnimatedArtworkKeys
        let cached = MotionCoverStore.shared.cached(for: track)
        dynamicExpectedFast = cached != nil
        animatedArtworkTask = Task { [weak self] in
            if cached == nil {
                // Skipping through songs should not trigger Apple Music lookups for each track.
                do { try await Task.sleep(for: .milliseconds(600)) } catch { return }
            }
            guard let videoURL = await MotionCoverStore.shared.video(for: track),
                  !Task.isCancelled else {
                self?.resolveDynamicNone(generation: generation)
                return
            }

            let asset = AVURLAsset(url: videoURL)
            guard let videoTrack = try? await asset.loadTracks(withMediaType: .video).first,
                  !Task.isCancelled else {
                self?.resolveDynamicNone(generation: generation)
                return
            }
            let naturalSize = (try? await videoTrack.load(.naturalSize)) ?? .zero
            let transform = (try? await videoTrack.load(.preferredTransform)) ?? .identity
            let transformed = naturalSize.applying(transform)
            let width = abs(transformed.width)
            let height = abs(transformed.height)
            guard width > 0, height > 0 else {
                self?.resolveDynamicNone(generation: generation)
                return
            }

            let isTall = height > width * 1.15
            let key = isTall ? MPNowPlayingInfoProperty3x4AnimatedArtwork : MPNowPlayingInfoProperty1x1AnimatedArtwork
            guard supportedKeys.contains(key) else {
                self?.resolveDynamicNone(generation: generation)
                return
            }

            let generator = AVAssetImageGenerator(asset: asset)
            generator.appliesPreferredTrackTransform = true
            // Bound the preview decode; the video itself is untouched.
            generator.maximumSize = CGSize(width: 1080, height: 1440)
            let previewCGImage = try? await generator.image(at: .zero).image
            guard !Task.isCancelled else { return }
            // No preview frame, no publish: animated artwork whose
            // preview handler answers nil is exactly the grey /
            // square-fallback flash while the video loads. The
            // still cover (held previous, then this song's) stays
            // up instead, and the lookup is not cached as dead —
            // the next play retries it.
            guard let previewCGImage else {
                self?.resolveDynamicNone(generation: generation)
                return
            }
            // Pre-decode in the foreground too, so locking the
            // phone right after this publish does not decode the
            // preview on the Lock Screen's first frame.
            let previewImage = await UIImage(cgImage: previewCGImage)
                .byPreparingForDisplay() ?? UIImage(cgImage: previewCGImage)
            guard !Task.isCancelled else { return }

            let artworkID = "\(track.album.id)-\(videoURL.lastPathComponent)"
            let animatedArtwork = MPMediaItemAnimatedArtwork(
                artworkID: artworkID,
                previewImageRequestHandler: { _, completion in
                    completion(previewImage)
                },
                videoAssetFileURLRequestHandler: { _, completion in
                    completion(FileManager.default.fileExists(atPath: videoURL.path) ? videoURL : nil)
                }
            )

            guard let self, !Task.isCancelled,
                  self.artworkGeneration == generation else { return }
            if isTall {
                self.dynamicOutcome = .tall
                self.dynamicTallGeneration = generation
                // The motion video outranks any transition: cancel
                // its encode/settle so neither can publish over
                // this, and clear the static source frame.
                self.cancelTransitionWork()
                self.publishedStaticLockScreen = nil
                // The static encode (or held previous artwork) no
                // longer backs the screen, and a held 1:1 from the
                // previous song must not outlive it.
                let previousRequest = self.lockScreenArtworkRequest
                self.lockScreenArtworkRequest = nil
                self.staticTallGeneration = nil
                self.info[MPNowPlayingInfoProperty3x4AnimatedArtwork] = animatedArtwork
                if let staged = self.stagedStaticArtwork {
                    // The still cover was held for this video; its
                    // square rides along in the same publish and
                    // the staged 3:4 is discarded unpublished.
                    self.stagedStaticArtwork = nil
                    self.stagedStaticTimeoutTask?.cancel()
                    self.stagedStaticTimeoutTask = nil
                    self.info[MPMediaItemPropertyArtwork] = MPMediaItemArtwork(
                        boundsSize: staged.image.size) { _ in staged.image }
                    self.squareArtworkGeneration = generation
                    self.staticOutcome = .ready
                }
                if self.dynamicSquareGeneration != generation {
                    self.info.removeValue(
                        forKey: MPNowPlayingInfoProperty1x1AnimatedArtwork)
                }
                if self.staticOutcome == .failed
                    || self.staticOutcome == .unavailable {
                    // No still cover is coming: the held square goes
                    // in the same publish as the motion artwork.
                    if self.squareArtworkGeneration != generation {
                        self.info.removeValue(forKey: MPMediaItemPropertyArtwork)
                    }
                }
                self.publishInfoForcing()
                previousRequest?.cancel()
                // Whatever static file was protected before (this
                // song's or the held previous song's) is off screen.
                Task {
                    await LockScreenArtworkStore.shared.noteArtworkRemoved(
                        generation: generation)
                }
                if self.staticOutcome != .pending {
                    self.scheduleLockScreenPrewarm(generation: generation)
                }
            } else {
                self.dynamicOutcome = .square
                if self.staticOutcome == .pending {
                    // Publish together with the still cover, not
                    // mixed with the previous song's held artwork.
                    self.pendingDynamicSquareArtwork = animatedArtwork
                    return
                }
                if self.stagedStaticArtwork != nil {
                    // Still cover prepared but held for a tall
                    // video that turned out square: publish both
                    // together in the commit.
                    self.pendingDynamicSquareArtwork = animatedArtwork
                    self.commitStagedStaticArtwork(generation: generation)
                    return
                }
                self.info[MPNowPlayingInfoProperty1x1AnimatedArtwork] = animatedArtwork
                self.dynamicSquareGeneration = generation
                if self.staticOutcome == .failed
                    || self.staticOutcome == .unavailable {
                    if self.squareArtworkGeneration != generation {
                        self.info.removeValue(forKey: MPMediaItemPropertyArtwork)
                    }
                    if self.staticTallGeneration != generation {
                        self.removeLockScreenArtwork(
                            publish: false, keepSquareAnimated: true,
                            generation: generation)
                    }
                    self.publishInfoForcing()
                    self.scheduleLockScreenPrewarm(generation: generation)
                } else {
                    self.publishInfoForcing()
                }
            }
        }
    }
    #endif
}
