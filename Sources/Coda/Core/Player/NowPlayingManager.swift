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
    #endif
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
            if !player.isPlaying { player.togglePlayPause() }
            return .success
        }
        center.pauseCommand.addTarget { [weak player] _ in
            PlaybackDiagnostics.note("remote pause playing=\(player?.isPlaying == true)")
            guard let player, player.hasCurrentTrack else { return .noActionableNowPlayingItem }
            if player.isPlaying { player.togglePlayPause() }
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
        #endif
        if sameArtwork {
            info[MPMediaItemPropertyArtwork] = previousInfo[MPMediaItemPropertyArtwork]
        }
        #if os(iOS)
        if #available(iOS 26.0, *), lockScreenFullScreenSupported,
           sameArtwork || track.album.picUrl != nil {
            // Hold the previous song's fullscreen artwork across the
            // switch instead of dropping to the square cover; the new
            // animated artwork replaces it, and a failure removes it.
            info[MPNowPlayingInfoProperty3x4AnimatedArtwork] =
                previousInfo[MPNowPlayingInfoProperty3x4AnimatedArtwork]
            info[MPNowPlayingInfoProperty1x1AnimatedArtwork] =
                previousInfo[MPNowPlayingInfoProperty1x1AnimatedArtwork]
        }
        #endif
        MPNowPlayingInfoCenter.default().nowPlayingInfo = info
        MPNowPlayingInfoCenter.default().playbackState = .playing
        elapsedAnchor = (0.0, 1.0, ProcessInfo.processInfo.systemUptime)
        refreshLikeState()

        guard !sameArtwork else { return }
        artworkGeneration += 1
        let generation = artworkGeneration
        artworkTask?.cancel()
        #if os(iOS)
        animatedArtworkTask?.cancel()
        animatedArtworkTask = nil
        dynamicTallGeneration = nil
        dynamicSquareGeneration = nil
        if #available(iOS 26.0, *),
           (!lockScreenFullScreenSupported || track.album.picUrl == nil) {
            removeLockScreenArtwork(publish: false)
        }
        #endif
        startArtworkTasks(for: track, generation: generation)
    }

    /// Square cover always; on iOS 26 with the fullscreen setting on,
    /// also the 3:4 animated artwork — a matched tall motion video
    /// when there is one, otherwise the still cover encoded as a
    /// short 3:4 video (a square still alone never triggers the
    /// fullscreen Lock Screen). Below iOS 26 / setting off: square
    /// only, exactly as before.
    private func startArtworkTasks(for track: Track, generation: Int) {
        #if os(iOS)
        let fullScreen = lockScreenFullScreenSupported
        #else
        let fullScreen = false
        #endif
        // 1536px when fullscreen so the same fetch feeds the square
        // cover, the player page and the 3:4 encode; 1024px otherwise
        // (the lock screen's tap-to-fullscreen needs high-res art).
        guard let url = track.album.picUrl?.resizedImageURL(fullScreen ? 1536 : 1024) else {
            #if os(iOS)
            if #available(iOS 26.0, *) { removeLockScreenArtwork(publish: true) }
            #endif
            return
        }
        artworkTask = Task { [weak self] in
            let apply: ImageCache.CachedImageHandler = { [weak self] image in
                guard let self, !Task.isCancelled,
                      self.artworkGeneration == generation else { return }
                let artwork = MPMediaItemArtwork(boundsSize: image.size) { _ in image }
                self.info[MPMediaItemPropertyArtwork] = artwork
                MPNowPlayingInfoCenter.default().nowPlayingInfo = self.info
            }
            let image = await ImageCache.shared.image(for: url, onCachedImage: apply)
            guard !Task.isCancelled, let self,
                  self.artworkGeneration == generation else { return }
            guard let image else {
                // No cover at all: drop the held fullscreen artwork
                // instead of showing the previous song all song.
                #if os(iOS)
                if #available(iOS 26.0, *), fullScreen {
                    self.removeLockScreenArtwork(publish: true)
                }
                #endif
                return
            }
            apply(image)
            #if os(iOS)
            if #available(iOS 26.0, *), fullScreen {
                await self.publishStaticLockScreenArtwork(
                    image: image, track: track, generation: generation)
            }
            #endif
        }
        #if os(iOS)
        if #available(iOS 26.0, *), fullScreen,
           SettingsManager.shared.motionCoverEnabled {
            startDynamicArtworkTask(for: track, generation: generation)
        }
        #endif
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
        MPNowPlayingInfoCenter.default().nowPlayingInfo = info
        MPNowPlayingInfoCenter.default().playbackState = rate > 0 ? .playing : .paused
    }

    func clear() {
        metadataTrackID = nil
        representedTrack = nil
        artworkGeneration += 1
        artworkTask?.cancel()
        artworkTask = nil
        #if os(iOS)
        animatedArtworkTask?.cancel()
        animatedArtworkTask = nil
        dynamicTallGeneration = nil
        dynamicSquareGeneration = nil
        if #available(iOS 26.0, *) { removeLockScreenArtwork(publish: false) }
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
        let rate = player.isPlaying ? 1.0 : 0.0
        info[MPNowPlayingInfoPropertyElapsedPlaybackTime] = elapsed
        info[MPNowPlayingInfoPropertyPlaybackRate] = rate
        elapsedAnchor = (elapsed, rate, ProcessInfo.processInfo.systemUptime)
        MPNowPlayingInfoCenter.default().nowPlayingInfo = info
    }

    /// Fullscreen artwork is possible right now: iOS 26, setting on,
    /// and the system accepts 3:4 animated artwork.
    private var lockScreenFullScreenSupported: Bool {
        guard #available(iOS 26.0, *) else { return false }
        return SettingsManager.shared.lockScreenFullScreenArtworkEnabled
            && MPNowPlayingInfoCenter.supportedAnimatedArtworkKeys
                .contains(MPNowPlayingInfoProperty3x4AnimatedArtwork)
    }

    /// Re-applies the fullscreen / motion settings to the current
    /// song when a toggle flips. Off drops the animated artwork and
    /// leaves the square cover; on rebuilds it for the same song.
    @available(iOS 26.0, *)
    func applyLockScreenArtworkPreference() {
        artworkGeneration += 1
        let generation = artworkGeneration
        artworkTask?.cancel()
        animatedArtworkTask?.cancel()
        animatedArtworkTask = nil
        dynamicTallGeneration = nil
        dynamicSquareGeneration = nil
        removeLockScreenArtwork(publish: false)
        guard let track = representedTrack, !info.isEmpty else { return }
        MPNowPlayingInfoCenter.default().nowPlayingInfo = info
        startArtworkTasks(for: track, generation: generation)
    }

    /// Drops the animated artwork (both slots) and cancels the static
    /// encode request backing it. The square cover is untouched.
    @available(iOS 26.0, *)
    private func removeLockScreenArtwork(publish: Bool) {
        lockScreenArtworkRequest?.cancel()
        lockScreenArtworkRequest = nil
        info.removeValue(forKey: MPNowPlayingInfoProperty3x4AnimatedArtwork)
        info.removeValue(forKey: MPNowPlayingInfoProperty1x1AnimatedArtwork)
        Task { await LockScreenArtworkStore.shared.noteArtworkRemoved() }
        if publish, !info.isEmpty {
            MPNowPlayingInfoCenter.default().nowPlayingInfo = info
        }
    }

    /// Publishes the still cover as 3:4 animated artwork, unless a
    /// tall motion video already owns the slot for this generation.
    /// The preview crop is awaited first (cached after the first
    /// song) so the system never falls back to the square while it
    /// waits; the video itself encodes lazily when the system asks.
    @available(iOS 26.0, *)
    private func publishStaticLockScreenArtwork(
        image: UIImage, track: Track, generation: Int
    ) async {
        guard dynamicTallGeneration != generation else { return }
        // JPEG-encoding a 1536px cover must not hitch the main thread.
        let data = await Task.detached(priority: .utility) {
            image.jpegData(compressionQuality: 0.92)
        }.value
        guard let data, artworkGeneration == generation,
              dynamicTallGeneration != generation else { return }
        let preview = (try? await LockScreenArtworkStore.shared.previewData(from: data))
            .flatMap(UIImage.init(data:))
        guard artworkGeneration == generation,
              dynamicTallGeneration != generation else { return }
        guard let preview else {
            // Unusable cover bytes: no fullscreen for this song, and
            // the held previous artwork must not stay up.
            if dynamicTallGeneration != generation {
                removeLockScreenArtwork(publish: true)
            }
            return
        }
        let request = LockScreenArtworkRequest(id: UUID(), data: data)
        let artwork = MPMediaItemAnimatedArtwork(
            artworkID: LockScreenArtworkStore.identifier(data: data),
            previewImageRequestHandler: { _ in preview },
            videoAssetFileURLRequestHandler: { _ in await request.fileURL() }
        )
        let previousRequest = lockScreenArtworkRequest
        lockScreenArtworkRequest = request
        info[MPNowPlayingInfoProperty3x4AnimatedArtwork] = artwork
        if dynamicSquareGeneration != generation {
            // A held 1:1 from the previous song must not outlive it.
            info.removeValue(forKey: MPNowPlayingInfoProperty1x1AnimatedArtwork)
        }
        MPNowPlayingInfoCenter.default().nowPlayingInfo = info
        previousRequest?.cancel()
        Task { await LockScreenArtworkStore.shared.noteArtworkPublished(data: data) }
    }

    /// A matched motion video takes priority: tall fills the 3:4
    /// fullscreen slot (replacing the static encode); square fills
    /// only the 1:1 slot, leaving the static 3:4 fullscreen in place.
    @available(iOS 26.0, *)
    private func startDynamicArtworkTask(for track: Track, generation: Int) {
        let supportedKeys = MPNowPlayingInfoCenter.supportedAnimatedArtworkKeys
        let cached = MotionCoverStore.shared.cached(for: track)
        animatedArtworkTask = Task { [weak self] in
            if cached == nil {
                // Skipping through songs should not trigger Apple Music lookups for each track.
                do { try await Task.sleep(for: .milliseconds(600)) } catch { return }
            }
            guard let videoURL = await MotionCoverStore.shared.video(for: track),
                  !Task.isCancelled else { return }

            let asset = AVURLAsset(url: videoURL)
            guard let videoTrack = try? await asset.loadTracks(withMediaType: .video).first,
                  !Task.isCancelled else { return }
            let naturalSize = (try? await videoTrack.load(.naturalSize)) ?? .zero
            let transform = (try? await videoTrack.load(.preferredTransform)) ?? .identity
            let transformed = naturalSize.applying(transform)
            let width = abs(transformed.width)
            let height = abs(transformed.height)
            guard width > 0, height > 0 else { return }

            let isTall = height > width * 1.15
            let key = isTall ? MPNowPlayingInfoProperty3x4AnimatedArtwork : MPNowPlayingInfoProperty1x1AnimatedArtwork
            guard supportedKeys.contains(key) else { return }

            let generator = AVAssetImageGenerator(asset: asset)
            generator.appliesPreferredTrackTransform = true
            let previewCGImage = try? await generator.image(at: .zero).image
            guard !Task.isCancelled else { return }
            let previewImage = previewCGImage.map { UIImage(cgImage: $0) }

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
            var previousRequest: LockScreenArtworkRequest?
            if isTall {
                self.dynamicTallGeneration = generation
                // The static encode no longer backs the screen, and a
                // held 1:1 from the previous song must not outlive it.
                previousRequest = self.lockScreenArtworkRequest
                self.lockScreenArtworkRequest = nil
                self.info.removeValue(forKey: MPNowPlayingInfoProperty1x1AnimatedArtwork)
                Task { await LockScreenArtworkStore.shared.noteArtworkRemoved() }
            } else {
                self.dynamicSquareGeneration = generation
            }
            self.info[key] = animatedArtwork
            MPNowPlayingInfoCenter.default().nowPlayingInfo = self.info
            previousRequest?.cancel()
        }
    }
    #endif
}
