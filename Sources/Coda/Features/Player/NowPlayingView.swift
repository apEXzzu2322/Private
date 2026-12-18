import Combine
import SwiftUI

#if os(iOS)
// SPDX-License-Identifier: GPL-3.0-only
// Motion adapted from youshen2/MeloX at 09713edb847a0f0a3515a34f779cc630d4fe5985:
// NowPlayingMotionSpec.swift and the shared overlay in NowPlayingView.swift.
// See ThirdPartyNotices/MeloX.md for iOS 16 and renderer adaptations.
private enum PortraitPageMotion {
    static func artwork(reduced: Bool) -> Animation? {
        guard !reduced else { return nil }
        return smooth(duration: 0.30)
    }

    static func lyricsSpatial(reduced: Bool) -> Animation? {
        guard !reduced else { return nil }
        return .interpolatingSpring(mass: 1, stiffness: 350, damping: 40, initialVelocity: 0)
    }

    static func opacity(reduced: Bool) -> Animation? {
        reduced ? nil : .timingCurve(0.42, 0, 0.58, 1, duration: 0.18)
    }

    static func header(presented: Bool, reduced: Bool) -> Animation? {
        guard !reduced else { return nil }
        return smooth(duration: presented ? 0.40 : 0.24).delay(presented ? 0.08 : 0)
    }

    static func smooth(duration: Double) -> Animation {
        if #available(iOS 17, *) { return .smooth(duration: duration) }
        // No-bounce spring fallback for the physical iPad on iPadOS 16.
        return .spring(response: duration, dampingFraction: 1)
    }

    /// Pause shrink / play grow of the cover: same 0.48s and the same
    /// landing as `smooth(duration: 0.48)`, but front-loaded so the
    /// card visibly answers the tap in the first frames instead of
    /// easing in slowly. Amplitude (0.74) and the bounce landing
    /// feedback are unchanged.
    static var playPauseScale: Animation {
        .timingCurve(0.22, 1, 0.36, 1, duration: 0.48)
    }
}
#endif

/// Immersive full-window now-playing page: artwork-driven flowing backdrop,
/// large artwork on the left, big synced lyrics on the right.
struct NowPlayingView: View {
    let onOpenDestination: (Destination) -> Void
    let backgroundColorScheme: ColorScheme

    @EnvironmentObject private var player: PlayerService
    @EnvironmentObject private var account: AccountStore
    @EnvironmentObject private var settings: SettingsManager
    #if os(macOS)
    @EnvironmentObject private var artworkStore: NowPlayingArtworkStore
    #endif
    #if os(iOS)
    @Environment(\.dismissNowPlayingAction) private var dismissNowPlayingAction
    @Environment(\.dismissNowPlayingThenAction) private var dismissNowPlayingThenAction
    #endif

    @Environment(\.accessibilityReduceMotion) private var reducePlayerMotion
    @ScaledMetric(relativeTo: .title3) private var iPadMetadataHeight: CGFloat = 56
    #if os(iOS)
    // Restore the last explicit lyric/artwork choice across presentations and launches.
    @AppStorage("player.singleColumnLyricsVisible") private var showsSingleColumnLyrics = true
    @State private var loadedArtwork = CachedImageState()
    @State private var loadedArtworkColors: ArtworkColors = .fallback
    @StateObject private var motionCover = MotionCoverModel()
    /// Track whose square still cover is already on screen because a
    /// swipe commit showed it as the incoming card: it stays until
    /// the motion cover is ready instead of vanishing at landing
    /// into the placeholder. Cleared on any other track change and
    /// when the player closes, so opening/button skips still hold
    /// the square back.
    @State private var stillCoverShownTrackKey: String?
    /// Swipe offset for the expanded portrait cover, observed only by the
    /// cover overlay so finger movement never re-evaluates the whole page.
    @StateObject private var artworkSwipeOffset = ArtworkSwipeOffsetModel()
    /// Frosted-glass transition for the previous/next buttons,
    /// isolated from the swipe above: it only reads its snapshots.
    @StateObject private var buttonSkipTransition = ButtonSkipTransitionModel()
    /// Invalidates pending motion-background handoff cleanups
    /// when a newer swipe/reveal supersedes them.
    @State private var motionHandoffGeneration = 0
    /// Last settled fluid-background inputs. While a known motion
    /// cover is still prerolling, the backdrop keeps showing the
    /// previous song's image/colors instead of swapping to the
    /// incoming song's ahead of its dynamic cover (which read as
    /// a dynamic background behind a still square). Released
    /// when the video is ready or the hold times out.
    @State private var heldBackdropImage: PlatformImage?
    @State private var heldBackdropColors: ArtworkColors?
    @State private var heldBackdropKey: String?
    @State private var portraitLyricsEntrancePresented = true
    @State private var portraitLyricsEntranceStartedAt: ContinuousClock.Instant?
    @State private var portraitLyricsExitStartedAt: ContinuousClock.Instant?
    @State private var portraitPreparedLyricsTrackID: Int?
    @State private var portraitControlsCollapsed = false
    @State private var portraitControlsHeight: CGFloat = 320
    @State private var portraitControlsActivityGeneration = 0
    @State private var portraitControlsInteractionActive = false
    @State private var qualityPopoverPresented = false
    /// The page kept behind the large artwork. Closing a panel to the artwork
    /// keeps that panel until its exit finishes; only then do the lyrics load
    /// behind the artwork, so no switch ever passes through them.
    @State private var portraitPageBehindArtwork: NowPlayingContentPage = .lyrics
    /// The artwork state before the current update; onChange refreshes it
    /// after the render, so a switch away from the artwork still reads true.
    @State private var portraitArtworkWasShown = false
    @Environment(\.accessibilityVoiceOverEnabled) private var playerVoiceOverEnabled
    #endif
    @State private var showLyricsOnMobile = false
    private enum IPadPanel: String { case lyrics, queue, comments }
    @AppStorage("player.activePanel") private var iPadPanelRaw: String = IPadPanel.lyrics.rawValue
    private var iPadPanel: IPadPanel {
        get { IPadPanel(rawValue: iPadPanelRaw) ?? .lyrics }
        nonmutating set { iPadPanelRaw = newValue.rawValue }
    }
    @State private var iPadComments: SongCommentsStore?
    @State private var playlistTrack: Track?

    #if os(iOS)
    private static let portraitMiniArtworkSize: CGFloat = 48
    #endif

    var body: some View {
        GeometryReader { geo in
            ZStack {
                #if os(iOS)
                NowPlayingTouchShield()
                    .ignoresSafeArea()
                #endif
                backdrop(size: geo.size)

                #if os(iOS)
                if usesPortraitLayout(size: geo.size) {
                    portraitLayout(size: geo.size)
                } else {
                    regularLayout(size: geo.size)
                }
                #else
                if geo.size.width < WindowLayout.singleColumnPlayerWidth {
                    compactLayout(size: geo.size)
                } else {
                    regularLayout(size: geo.size)
                }
                #endif
            }
            // Pin to the screen width so an intrinsically-wide child can never
            // stretch the ZStack and push the corner overlays off-screen.
            .frame(width: geo.size.width)
            .environment(\.playlistPanelSelected, playlistTrack != nil)
            #if os(macOS)
            .overlay(alignment: .top) {
                DesktopPlayerHandle(close: close)
                    .padding(.top, NowPlayingSplitGeometry.verticalInset(height: geo.size.height))
            }
            #endif

        }
        #if os(iOS)
        // The iPad player is an overlay. A preferredColorScheme would escape
        // to the app window, then flip the browsing page when this view exits.
        .environment(\.colorScheme, .dark)
        .preferredColorScheme(UIDevice.current.userInterfaceIdiom == .pad ? nil : .dark)
        #else
        .environment(\.colorScheme, .dark)
        #endif
        #if os(iOS)
        .modifier(OfflinePlaybackAlert(player: player, onDownloads: { openTrackDestination(.downloaded) },
            enabled: player.showNowPlaying))
        .modifier(MeteredDownloadAlert(enabled: player.showNowPlaying))
        #endif
        #if os(iOS)
        .task(id: currentArtworkURL) {
            await loadArtwork()
        }
        .task(id: swipeNeighborKey) {
            await loadSwipeNeighbors()
        }
        .task(id: player.currentTrack?.id) {
            await player.loadCurrentLyricsIfNeeded()
        }
        .task(id: MotionCoverRequest(trackID: player.currentTrack?.id, enabled: motionCoverEnabled,
                                     presented: player.showNowPlaying)) {
            // Browsing never triggers a lookup, and the cover stays in place
            // while the closing page animates away.
            guard player.showNowPlaying else { return }
            await motionCover.load(motionCoverEnabled ? player.currentTrack : nil)
        }
        .onChange(of: player.currentTrack?.identityKey) { key in
            // Only the swipe commit's own incoming song has already
            // shown its square card; every other arrival may hold
            // it back for the motion cover. A different song
            // arriving mid-settle (auto-advance, a button skip)
            // was not shown by the frozen trio and must not be
            // marked as if it had been.
            let frozen = artworkSwipeOffset.frozen
            let incoming = frozen?.incoming
            let isArrival = frozen != nil && incoming == nil
                && key != nil && key != frozen?.current?.identityKey
            stillCoverShownTrackKey = incoming?.identityKey == key || isArrival ? key : nil
            // Reveal direction cue: a swipe commit's direction, or
            // the button transition's; auto-advance keeps next.
            if let frozen {
                motionCover.noteSkipDirection(next: frozen.direction < 0)
            } else if buttonSkipTransition.isActive {
                motionCover.noteSkipDirection(
                    next: buttonSkipTransition.direction == .next)
            }
            // Button transition: the landed song (expected, or a
            // failure/auto-advance landing) reveals the frost.
            if let key, let track = player.currentTrack {
                buttonSkipTransition.noteTrackArrived(
                    snapshot: arrivalSnapshot(track: track, key: key,
                                              direction: buttonSkipTransition.direction.swipeDirection),
                    picUrl: track.album.picUrl,
                    motionReady: motionCover.isReady(for: track),
                    suppressesStill: motionCoverEnabled
                        && motionCover.suppressesStillCover(for: track),
                    motionRevealStarted: motionCover.phase == .crossing
                        || motionCover.phase == .takeover
                        || motionCover.phase == .releasing,
                    // Settled means no motion layer is still on
                    // screen or waiting: phase idle alone also
                    // describes the prepared skip that failed to
                    // retain the outgoing video, and shortcutting
                    // the frost lift on it revealed the sharp
                    // outgoing cover before its release.
                    motionSettled: motionCover.phase == .idle
                        && motionCover.outgoingCover == nil
                        && (motionCover.cover == nil
                            || motionCover.isReady(for: track))
                        && !motionCover.suppressesStillCover(for: track))
            }
            // Keep the swipe model's current snapshot in step here
            // too: `loadArtwork` is keyed by artwork URL, so a
            // same-album skip never re-ran it and the next commit
            // froze the previous song as its outgoing card.
            syncSwipeCurrentSnapshot()
            guard let frozen, let key else { return }
            if isArrival, let track = player.currentTrack {
                // A no-preview commit's song finally loaded: hand
                // it to the swipe so it pages in from the hold
                // instead of swapping in over the outgoing card.
                artworkSwipeOffset.noteArrival(
                    arrivalSnapshot(track: track, key: key, direction: frozen.direction))
            } else if let incoming, key != incoming.identityKey,
                      key != frozen.current?.identityKey {
                // The committed song failed to load and playback
                // advanced past it (or auto-advance / a button skip
                // landed mid-settle): the frozen trio no longer
                // describes the playing song, so reset the swipe
                // clean instead of landing it over the wrong track
                // and carrying the residue into every later swipe.
                artworkSwipeOffset.requestReset()
            }
        }
        .onChange(of: player.showNowPlaying) { shown in
            if !shown {
                buttonSkipTransition.cancel()
                stillCoverShownTrackKey = nil
                // Same-album reopen must recompute still-cover
                // suppression and re-arm its release timer.
                motionCover.playerClosed()
            }
        }
        #if os(iOS)
        // A swipe taking over cancels the button transition at
        // once (read-only check; the swipe state is never written
        // by it), and enabling Reduce Motion ends it outright.
        .onChange(of: artworkSwipeOffset.frozen != nil || artworkSwipeOffset.offset != 0) { swiping in
            if swiping {
                buttonSkipTransition.cancel()
                motionHandoffGeneration += 1
            }
        }
        .onChange(of: reducePlayerMotion) { reduced in
            if reduced { buttonSkipTransition.cancel() }
        }
        .onChange(of: motionCover.isReady(for: player.currentTrack)) { ready in
            if ready {
                buttonSkipTransition.noteMotionReady()
                // The artwork load landed while this cover was
                // prerolling, so `noteSettledBackdrop` held the
                // previous song's backdrop and never re-ran after
                // the reveal; record the settled inputs now, or
                // the next known-motion skip would hold a backdrop
                // from two songs ago.
                if let artworkImage {
                    noteSettledBackdrop(image: artworkImage, colors: colors)
                }
            }
            syncMotionSwipeHandoff()
        }
        .onChange(of: motionCover.phase) { phase in
            // Button frost lifts with the motion reveal itself,
            // never on a parallel timer.
            if phase == .crossing || phase == .takeover || phase == .releasing {
                buttonSkipTransition.noteMotionRevealStarted()
            }
            if phase == .idle {
                buttonSkipTransition.noteMotionSettled()
            }
            syncMotionSwipeHandoff()
            // Same stale-hold after a timeout/failure release
            // (no ready edge ever fires): settling back to the
            // still cover makes this song the held backdrop.
            if phase == .idle, let artworkImage {
                noteSettledBackdrop(image: artworkImage, colors: colors)
            }
        }
        .onChange(of: artworkSwipeOffset.frozen == nil) { landed in
            if landed { syncMotionSwipeHandoff() }
        }
        .onChange(of: artworkSwipeOffset.offset == 0) { atRest in
            // A grab mid-reveal that springs home re-enters the
            // handoff here, so a retained placeholder can never
            // be left sitting over the settled dynamic cover.
            if atRest { syncMotionSwipeHandoff() }
        }
        .onChange(of: buttonSkipTransition.isActive) { active in
            // A prepared button skip whose song never arrived
            // (timeout reverse / swipe takeover): clear the
            // motion frost back onto the song still playing.
            if !active {
                motionCover.restorePreparedSkipIfStillPlaying(player.currentTrack)
            }
        }
        .onChange(of: portraitShowsArtwork) { shows in
            if !shows, buttonSkipTransition.isMotionPulse {
                buttonSkipTransition.cancel()
            }
        }
        .onDisappear { buttonSkipTransition.cancel() }
        #endif
        #endif
        .onAppear {
            if iPadPanel == .comments, let track = player.currentTrack, iPadComments?.trackID != track.id {
                iPadComments = SongCommentsStore(trackID: track.id)
            }
        }
        .onChange(of: player.currentTrack?.id) { _ in
            if playlistTrack != nil { playlistTrack = player.currentTrack }
            iPadComments = iPadPanel == .comments
                ? player.currentTrack.map { SongCommentsStore(track: $0) } : nil
        }
        #if os(macOS)
        .onExitCommand {
            close()
        }
        #endif
    }

    /// The artwork swipe model for metadata crossfades; iOS only,
    /// macOS rows keep the plain metadata.
    private var swipeModelForRow: ArtworkSwipeOffsetModel? {
        #if os(iOS)
        artworkSwipeOffset
        #else
        nil
        #endif
    }

    /// The button-transition model for metadata rows; iOS only,
    /// macOS rows keep the plain metadata.
    private var buttonSkipModelForRow: ButtonSkipTransitionModel? {
        #if os(iOS)
        buttonSkipTransition
        #else
        nil
        #endif
    }

    private var hasLyricsColumn: Bool {
        if let lyrics = player.lyrics, !lyrics.isEmpty { return true }
        return player.lyrics == nil // still loading — keep layout stable
    }

    private func close() {
        #if os(iOS)
        if let dismissNowPlayingAction {
            dismissNowPlayingAction()
        } else {
            withAnimation(NowPlayingPresentationMetrics.presentationAnimation) {
                player.showNowPlaying = false
            }
        }
        #else
        player.showNowPlaying = false
        #endif
    }

    private func openTrackDestination(_ destination: Destination) {
        #if os(iOS)
        if UIDevice.current.userInterfaceIdiom == .pad,
           player.showNowPlaying,
           let dismissThen = dismissNowPlayingThenAction {
            dismissThen.perform { onOpenDestination(destination) }
            return
        }
        #endif
        onOpenDestination(destination)
    }

    // MARK: - Backdrop

    private var artworkImage: PlatformImage? {
        #if os(macOS)
        artworkStore.artwork
        #else
        loadedArtwork.image(for: currentArtworkURL)
        #endif
    }

    private var colors: ArtworkColors {
        #if os(macOS)
        artworkStore.colors
        #else
        // Keep the outgoing song's colors until the new cover's are
        // extracted, so the background crossfades instead of flashing the
        // fallback palette on every skip.
        loadedArtworkColors
        #endif
    }

    private func backdrop(size: CGSize) -> some View {
        #if os(iOS)
        let immersive = showsMotionCover(size: size)
        #else
        let immersive = false
        #endif
        // Hold the previous song's fluid background while a known
        // motion cover prerolls: swapping image/colors at the
        // track change put the incoming song's background behind
        // the frost/still card before its dynamic cover arrived.
        #if os(iOS)
        let holdingKnownMotion = motionCoverEnabled && portraitShowsArtwork
            && usesPortraitLayout(size: size)
            && motionCover.suppressesStillCover(for: player.currentTrack)
            && !motionCover.isReady(for: player.currentTrack)
            && heldBackdropImage != nil
        let backdropArtwork = holdingKnownMotion ? heldBackdropImage : artworkImage
        let backdropKey = holdingKnownMotion ? heldBackdropKey
            : player.currentTrack?.album.picUrl
        let backdropColors = holdingKnownMotion
            ? (heldBackdropColors ?? colors) : colors
        #else
        let backdropArtwork = artworkImage
        let backdropKey = player.currentTrack?.album.picUrl
        let backdropColors = colors
        #endif
        // The flowing background rests while the motion cover hides it.
        return NowPlayingFluidBackground(
            artwork: backdropArtwork,
            artworkKey: backdropKey,
            colors: backdropColors,
            playing: player.isPlaying && !immersive)
            .environment(\.colorScheme, backgroundColorScheme)
            #if os(iOS)
            .overlay {
                // Button-skip tint, parallel to the swipe tint.
                ButtonSkipTintLayer(model: buttonSkipTransition)
                if usesPortraitLayout(size: size),
                   motionCover.cover != nil || motionCover.outgoingCover != nil {
                    // Dual layers (retained outgoing + incoming),
                    // mounted but paused behind the lyrics, so
                    // returning to the artwork shows a frame at
                    // once. A cover swipe fades the stack out as
                    // the still cards take over; a motion
                    // transition keeps it mounted across landing.
                    ArtworkSwipeMotionLayer(
                        model: artworkSwipeOffset, immersive: immersive,
                        stackOwnsPage: motionCover.stackOwnsPage
                            && portraitShowsArtwork,
                        incomingReveal: motionCover.incomingSwipeReveal) {
                        NowPlayingMotionCoverStack(
                            model: motionCover,
                            playing: player.isPlaying,
                            presented: player.showNowPlaying
                                && (immersive || motionCover.stackOwnsPage))
                    }
                }
                // Swipe-progress tint above the motion stack:
                // background colors travel to the heading song
                // with the finger and are visible doing so,
                // instead of the old dynamic interface staying
                // fully itself until the card lands and only
                // then changing colour. Only the current song's
                // own extracted palette may seed the swipe tint;
                // `colors` deliberately keeps the outgoing
                // song's until extraction lands, which would
                // tint a swipe with the previous song. The tint
                // hold fades over the landing reveal, so a
                // dynamic cover clears in already wearing the
                // heading song's colours.
                ArtworkSwipeTintLayer(
                    model: artworkSwipeOffset,
                    currentColors: artworkSwipeOffset.current?.identityKey == player.currentTrack?.identityKey
                        ? artworkSwipeOffset.current?.colors : nil)
                // Frosted glass over the motion stack / held
                // background, below the controls. Outside the
                // swipe fade, so it crosses a swipe landing and
                // only lifts as the incoming cover clears.
                // One frost layer only: while a button-skip pulse
                // is active it is the frost (continuous from the
                // tap, no swap dip); the motion model's own layer
                // serves swipe/auto-advance. Stacking both doubled
                // the material and darkening into a black screen.
                MotionCoverFrostLayer(
                    model: motionCover,
                    visible: portraitShowsArtwork && usesPortraitLayout(size: size)
                        && !(buttonSkipTransition.isActive
                             && buttonSkipTransition.isMotionPulse))
                // Motion-cover button skip: material frost pulse
                // over the video, below the controls.
                ButtonSkipMotionPulseLayer(model: buttonSkipTransition)
            }
            .onChange(of: usesPortraitLayout(size: size)) { portrait in
                if !portrait, buttonSkipTransition.isMotionPulse {
                    buttonSkipTransition.cancel()
                }
            }
            #endif
    }

    #if os(iOS)
    private struct MotionCoverRequest: Equatable {
        let trackID: Int?
        let enabled: Bool
        let presented: Bool
    }

    /// iPhone and iPad share the portrait artwork page and its
    /// motion-cover stack, so the dynamic cover (and its frosted
    /// static/dynamic exchange) runs identically on both. The
    /// landscape split layout never mounts the backdrop stack and
    /// keeps its static square card beside the lyrics.
    private var motionCoverEnabled: Bool {
        settings.motionCoverEnabled && !reducePlayerMotion
    }

    /// The artwork page is filled by the motion cover. Until its first frame
    /// is ready the still cover stays.
    private func showsMotionCover(size: CGSize) -> Bool {
        motionCover.isReady(for: player.currentTrack) && portraitShowsArtwork && usesPortraitLayout(size: size)
    }

    private var currentArtworkURL: URL? {
        player.currentTrack?.album.picUrl?.resizedImageURL(1536)
    }

    private func loadArtwork() async {
        syncSwipeCurrentSnapshot()
        guard let urlString = player.currentTrack?.album.picUrl,
              let url = currentArtworkURL else {
            loadedArtwork = CachedImageState()
            withAnimation(.easeInOut(duration: 0.45)) { loadedArtworkColors = .fallback }
            return
        }
        loadedArtwork = CachedImageState(url: url)
        let image = await ImageCache.shared.image(for: url) { preview in
            applyArtwork(preview, for: url, cacheKey: urlString)
        }
        if let image {
            let extracted = await ArtworkPalette.extractAsync(from: image, cacheKey: urlString)
            guard !Task.isCancelled, currentArtworkURL == url else { return }
            loadedArtwork.finish(image, for: url)
            buttonSkipTransition.noteLiveArtwork(
                identityKey: player.currentTrack?.identityKey, image: image)
            noteSettledBackdrop(image: image, colors: extracted)
            withAnimation(.easeInOut(duration: 0.45)) { loadedArtworkColors = extracted }
            syncSwipeCurrentSnapshot(image: image, colors: extracted)
        }
    }

    private func applyArtwork(_ image: PlatformImage, for url: URL, cacheKey: String) {
        guard !Task.isCancelled, currentArtworkURL == url else { return }
        loadedArtwork.finish(image, for: url)
        let extracted = ArtworkPalette.extract(from: image, cacheKey: cacheKey)
        noteSettledBackdrop(image: image, colors: extracted)
        withAnimation(.easeInOut(duration: 0.45)) { loadedArtworkColors = extracted }
        syncSwipeCurrentSnapshot(image: image, colors: extracted)
    }

    /// Records the settled backdrop inputs, unless this artwork
    /// belongs to a known motion cover still prerolling — then
    /// the previous song's inputs stay held until its reveal.
    private func noteSettledBackdrop(image: PlatformImage, colors: ArtworkColors) {
        if motionCoverEnabled,
           motionCover.suppressesStillCover(for: player.currentTrack),
           !motionCover.isReady(for: player.currentTrack) {
            return
        }
        heldBackdropImage = image
        heldBackdropColors = colors
        heldBackdropKey = player.currentTrack?.album.picUrl
    }

    /// Drives the swipe-landing motion handoff: the background
    /// stack opacity captured at landing and the retained
    /// frosted placeholder exchange in step with the motion
    /// model's own reveal/release, instead of snapping when
    /// the swipe offset resets. Holding states keep the landed
    /// frame exactly (placeholder up, stack down, frost peak)
    /// until the first frame or lookup settles.
    private func syncMotionSwipeHandoff() {
        guard artworkSwipeOffset.motionStackHandoffOpacity != nil
                || artworkSwipeOffset.landedMotionPlaceholder != nil else { return }
        // Still sliding: the finger/settle owns the visuals.
        guard artworkSwipeOffset.frozen == nil else { return }
        motionHandoffGeneration += 1
        let generation = motionHandoffGeneration
        let phase = motionCover.phase
        let ready = motionCover.isReady(for: player.currentTrack)
        func scheduleClear(after delay: Double) {
            Task { @MainActor in
                try? await Task.sleep(for: .seconds(delay))
                guard generation == motionHandoffGeneration,
                      artworkSwipeOffset.frozen == nil,
                      artworkSwipeOffset.offset == 0 else { return }
                var jump = Transaction()
                jump.disablesAnimations = true
                withTransaction(jump) { artworkSwipeOffset.clearMotionHandoff() }
            }
        }
        switch phase {
        case .crossing, .takeover:
            // Dynamic clearing in: stack up, placeholder down,
            // on the reveal's own clock. The reveal now overlaps
            // the settle tail, so by landing it is part-way
            // through: animate over the remaining clock only,
            // and start the placeholder at the opacity matching
            // the reveal fraction — restarting a full clock, or
            // snapping the placeholder back to opaque at
            // landing, was the second settle.
            let remaining = motionCover.revealRemainingDuration
            var jump = Transaction()
            jump.disablesAnimations = true
            withTransaction(jump) {
                artworkSwipeOffset.landedMotionPlaceholderOpacity =
                    1 - motionCover.estimatedRevealFraction
            }
            withAnimation(.easeInOut(duration: remaining)) {
                artworkSwipeOffset.motionStackHandoffOpacity = 1
                artworkSwipeOffset.landedMotionPlaceholderOpacity = 0
            }
            scheduleClear(after: remaining + 0.08)
        case .releasing:
            // Static landing: stack stays down (the outgoing
            // dynamic background never returns), placeholder
            // dissolves onto the still card fading in beneath.
            withAnimation(.easeInOut(duration: 0.45)) {
                artworkSwipeOffset.landedMotionPlaceholderOpacity = 0
            }
            scheduleClear(after: 0.7)
        case .idle:
            if ready {
                // Same-album / already-revealed dynamic: gentle
                // crossfade from placeholder to video.
                withAnimation(.easeInOut(duration: 0.38)) {
                    artworkSwipeOffset.motionStackHandoffOpacity = 1
                    artworkSwipeOffset.landedMotionPlaceholderOpacity = 0
                }
                scheduleClear(after: 0.46)
            } else {
                withAnimation(.easeInOut(duration: 0.35)) {
                    artworkSwipeOffset.landedMotionPlaceholderOpacity = 0
                }
                scheduleClear(after: 0.43)
            }
        case .holding, .holdingOutgoing, .takeoverWaiting:
            // Bounded by the motion model's own timeouts, which
            // move the phase on and re-enter here.
            break
        }
    }

    // MARK: - Artwork swipe neighbors

    /// Keeps the swipe model's current snapshot in step with the
    /// page, so a commit can freeze it before the track changes.
    private func syncSwipeCurrentSnapshot(image: PlatformImage? = nil,
                                          colors: ArtworkColors? = nil) {
        guard let track = player.currentTrack else {
            artworkSwipeOffset.current = nil
            return
        }
        var snapshot = artworkSwipeOffset.current?.identityKey == track.identityKey
            ? artworkSwipeOffset.current!
            : ArtworkSwipeSnapshot(identityKey: track.identityKey, title: track.name,
                                   artist: track.artistNames)
        if snapshot.image == nil, let held = artworkSwipeOffset.heldImage,
           held.identityKey == track.identityKey {
            snapshot.image = held.image
        }
        if let image { snapshot.image = image }
        if let colors { snapshot.colors = colors }
        artworkSwipeOffset.current = snapshot
    }

    /// The arriving song's card for a no-preview commit. The page's
    /// own artwork load has usually not landed yet at the track
    /// change, so `artworkImage` alone slid a placeholder in even
    /// when the cover was already known: fall back to the held
    /// image, a same-identity snapshot that already carries one
    /// (the incoming-side preview first), then any resident
    /// in-memory cache size, largest first. Placeholder only when
    /// no copy exists anywhere; the live 1536 load replaces a
    /// smaller stand-in at landing via the held image.
    private func arrivalSnapshot(track: Track, key: String,
                                 direction: CGFloat) -> ArtworkSwipeSnapshot {
        let candidates = [
            direction < 0 ? artworkSwipeOffset.next : artworkSwipeOffset.previous,
            artworkSwipeOffset.current,
            artworkSwipeOffset.previous,
            artworkSwipeOffset.next,
            artworkSwipeOffset.frozen?.previous,
            artworkSwipeOffset.frozen?.next,
        ]
        let matching = candidates.compactMap { $0 }
            .first { $0.identityKey == key && $0.image != nil }
        var cached: PlatformImage?
        if let picUrl = track.album.picUrl {
            for size in [1536, 1024, 800, 768, 512, 384, 240] {
                if let url = picUrl.resizedImageURL(size),
                   let image = ImageCache.shared.cachedImage(for: url) {
                    cached = image
                    break
                }
            }
        }
        var snapshot = ArtworkSwipeSnapshot(
            identityKey: key, title: track.name, artist: track.artistNames,
            image: artworkImage
                ?? artworkSwipeOffset.heldImage.flatMap {
                    $0.identityKey == key ? $0.image : nil
                }
                ?? matching?.image
                ?? cached)
        snapshot.colors = matching?.colors
        return snapshot
    }

    private var swipePreviousTrack: Track? {
        PlaybackAdvancePlan.previousIndex(
            queueCount: player.activeQueue.count, currentIndex: player.currentIndex,
            isFM: player.isFMMode, repeatMode: player.repeatMode
        ).map { player.activeQueue[$0] }
    }

    /// The song `next()` would land on, when knowable ahead of time
    /// (see `PlayerService.nextPreviewTrack`): offline skips,
    /// FM/Qishui continuations and waits have no preview; the card
    /// rubber-bands there and a flick still skips where it can.
    private var swipeNextTrack: Track? { player.nextPreviewTrack }

    private struct SwipeNeighborKey: Equatable {
        let currentKey: String?
        let previousKey: String?
        let previousPic: String?
        let nextKey: String?
        let nextPic: String?
        /// A commit onto the same identity (single track looping)
        /// changes none of the above, yet `rotateAfterCommit`
        /// cleared the far preview; its generation forces the
        /// reload that restores it.
        let reloadGeneration: Int
    }

    private var swipeNeighborKey: SwipeNeighborKey {
        SwipeNeighborKey(currentKey: player.currentTrack?.identityKey,
                         previousKey: swipePreviousTrack?.identityKey,
                         previousPic: swipePreviousTrack?.album.picUrl,
                         nextKey: swipeNextTrack?.identityKey,
                         nextPic: swipeNextTrack?.album.picUrl,
                         reloadGeneration: artworkSwipeOffset.neighborReloadGeneration)
    }

    /// Preloads both adjacent cards (image + palette) so a swipe
    /// never waits on the network mid-gesture. Titles land first;
    /// images fill in as they arrive.
    private func loadSwipeNeighbors() async {
        let previousTrack = swipePreviousTrack
        let nextTrack = swipeNextTrack
        // Keep a same-identity snapshot's image/colors while the
        // reload runs: clearing them first flashed the placeholder
        // on a card that was already showing its cover.
        artworkSwipeOffset.previous = previousTrack.map { track in
            artworkSwipeOffset.previous?.identityKey == track.identityKey
                ? artworkSwipeOffset.previous!
                : ArtworkSwipeSnapshot(identityKey: track.identityKey, title: track.name, artist: track.artistNames)
        }
        artworkSwipeOffset.next = nextTrack.map { track in
            artworkSwipeOffset.next?.identityKey == track.identityKey
                ? artworkSwipeOffset.next!
                : ArtworkSwipeSnapshot(identityKey: track.identityKey, title: track.name, artist: track.artistNames)
        }
        async let previousLoaded = Self.loadSwipeSnapshot(previousTrack)
        async let nextLoaded = Self.loadSwipeSnapshot(nextTrack)
        let (previous, next) = await (previousLoaded, nextLoaded)
        guard !Task.isCancelled else { return }
        if let previous, artworkSwipeOffset.previous?.identityKey == previous.identityKey {
            artworkSwipeOffset.previous = previous
        }
        if let next, artworkSwipeOffset.next?.identityKey == next.identityKey {
            artworkSwipeOffset.next = next
        }
    }

    private static func loadSwipeSnapshot(_ track: Track?) async -> ArtworkSwipeSnapshot? {
        guard let track else { return nil }
        var snapshot = ArtworkSwipeSnapshot(identityKey: track.identityKey, title: track.name,
                                            artist: track.artistNames)
        guard let picUrl = track.album.picUrl,
              let url = picUrl.resizedImageURL(1024) else { return snapshot }
        if let image = await ImageCache.shared.image(for: url) {
            snapshot.image = image
            snapshot.colors = await ArtworkPalette.extractAsync(from: image, cacheKey: picUrl)
        }
        return snapshot
    }

    /// Swipe commit skip: prepare the motion takeover before
    /// the track changes and defer its reveal/release until
    /// the card lands, so the background, placeholder square
    /// and frost exchange from the landing frame. Card geometry
    /// and finger following are untouched.
    private func swipeSkip(next: Bool) {
        let expectedTrack = next ? swipeNextTrack : swipePreviousTrack
        motionHandoffGeneration += 1
        if motionCoverEnabled {
            artworkSwipeOffset.landingPlaceholderIdentityKey =
                motionCover.knownMotion(for: expectedTrack)
                ? expectedTrack?.identityKey : nil
            motionCover.prepareForSkip(to: expectedTrack, next: next, swipe: true)
        }
        if next { player.next() } else { player.previous() }
    }

    // MARK: - Button skip transition

    /// Previous/next transport buttons on the iOS player page:
    /// skip at once (never debounced), wrapped in the frosted-glass
    /// transition. Strictly isolated from the swipe — it only
    /// reads the swipe model's snapshots and checks its state;
    /// while a swipe is in flight, with Reduce Motion, or when
    /// there is nowhere to skip to, the plain skip runs exactly as
    /// before (including the queue-end toast). `motionContext` is
    /// the portrait artwork page, the only place a motion cover
    /// can own the screen; there the transition is the material
    /// pulse instead of the card frost.
    private func buttonSkip(next: Bool, motionContext: Bool) {
        let canSkip = next ? canSwipeToNext : canSwipeToPrevious
        guard canSkip, let current = player.currentTrack, !reducePlayerMotion,
              artworkSwipeOffset.frozen == nil, artworkSwipeOffset.offset == 0,
              artworkSwipeOffset.presentationOffset == 0 else {
            if next { player.next() } else { player.previous() }
            return
        }
        let expectedTrack = next ? swipeNextTrack : swipePreviousTrack
        var outgoing = artworkSwipeOffset.current?.identityKey == current.identityKey
            ? artworkSwipeOffset.current!
            : ArtworkSwipeSnapshot(identityKey: current.identityKey, title: current.name,
                                   artist: current.artistNames)
        if outgoing.image == nil { outgoing.image = artworkImage }
        let incoming: ArtworkSwipeSnapshot? = expectedTrack.map { track in
            let neighbor = next ? artworkSwipeOffset.next : artworkSwipeOffset.previous
            if let neighbor, neighbor.identityKey == track.identityKey { return neighbor }
            return ArtworkSwipeSnapshot(identityKey: track.identityKey, title: track.name,
                                        artist: track.artistNames)
        }
        // Full-screen frost whenever either side is dynamic:
        // outgoing ready/held, or the expected song is known to
        // have a motion cover (static -> known dynamic must not
        // reveal its still square over the dynamic background).
        let outgoingMotion = motionCover.isReady(for: current)
            || motionCover.stackOwnsPage
        let incomingKnownMotion = motionCover.knownMotion(for: expectedTrack)
        let motionPulse = motionContext && portraitShowsArtwork && motionCoverEnabled
            && (outgoingMotion
                || motionCover.suppressesStillCover(for: current)
                || incomingKnownMotion)
        // Take over the motion layers before the track changes,
        // so the first frame of the new song already has the
        // retained outgoing video, frost and still suppression
        // in place instead of blinking through the gap before
        // `load` runs.
        if motionPulse {
            motionCover.prepareForSkip(to: expectedTrack, next: next, swipe: false)
        } else {
            motionCover.noteSkipDirection(next: next)
        }
        buttonSkipTransition.begin(direction: next ? .next : .previous,
                                   outgoing: outgoing,
                                   incoming: incoming,
                                   incomingPicUrl: expectedTrack?.album.picUrl,
                                   motionPulse: motionPulse,
                                   outgoingMotion: outgoingMotion,
                                   incomingKnownMotion: incomingKnownMotion)
        if next { player.next() } else { player.previous() }
        // Queue/play-next skips land synchronously; continuations
        // (FM/Qishui/offline) arrive through the track-change
        // observer while the frost holds.
        if let landed = player.currentTrack,
           landed.identityKey == expectedTrack?.identityKey
               || (expectedTrack == nil && landed.identityKey != current.identityKey) {
            buttonSkipTransition.noteTrackArrived(
                snapshot: arrivalSnapshot(track: landed, key: landed.identityKey,
                                          direction: next ? -1 : 1),
                picUrl: landed.album.picUrl,
                motionReady: motionCover.isReady(for: landed),
                suppressesStill: motionCoverEnabled
                    && motionCover.suppressesStillCover(for: landed),
                motionRevealStarted: motionCover.phase == .crossing
                    || motionCover.phase == .takeover
                    || motionCover.phase == .releasing,
                motionSettled: motionCover.phase == .idle
                    && motionCover.outgoingCover == nil
                    && (motionCover.cover == nil
                        || motionCover.isReady(for: landed))
                    && !motionCover.suppressesStillCover(for: landed))
            if let artworkImage {
                buttonSkipTransition.noteLiveArtwork(
                    identityKey: landed.identityKey, image: artworkImage)
            }
        }
    }
    #endif

    // MARK: - Layouts

    /// Slider dimensions shared across devices; the iPhone also uses this spacing rhythm.
    private struct ControlMetrics {
        let scale: CGFloat
        init(width: CGFloat) { scale = min(1.15, max(0.95, width / 356)) }
        init(scale: CGFloat) { self.scale = scale }
        var progressHeight: CGFloat { 52 * scale }
        var progressGap: CGFloat { 24 * scale }
        var transportHeight: CGFloat { 82 * scale }
        var transportGap: CGFloat { 36 * scale }
        var volumeHeight: CGFloat { 32 * scale }
        var utilityGap: CGFloat { 4 * scale }
        var utilityHeight: CGFloat { 50 * scale }
        var trackHeight: CGFloat { 7 * scale }
        var totalHeight: CGFloat { 280 * scale }
    }

    private func playbackControls<Utility: View>(width: CGFloat, animated: Bool = false,
                                                 metrics: ControlMetrics? = nil,
                                                 buttonSkipMotionContext: Bool = false,
                                                 @ViewBuilder utility: () -> Utility) -> some View {
        let metrics = metrics ?? ControlMetrics(width: width)
        return VStack(spacing: 0) {
            controlLayer(animated: animated, offset: 180, showDelay: 0.025, hideDelay: 0.075) {
                NowPlayingScrubber(showsRemainingTime: true, rowHeight: metrics.progressHeight,
                                   trackHeight: metrics.trackHeight,
                                   onQualityPopoverChanged: { qualityPopoverPresented = $0 })
            }
            Color.clear.frame(height: metrics.progressGap)
            controlLayer(animated: animated, offset: 165, showDelay: 0.05, hideDelay: 0.05) {
                #if os(iOS)
                PlayerTransportControls(
                    width: width, height: metrics.transportHeight,
                    onPrevious: { buttonSkip(next: false, motionContext: buttonSkipMotionContext) },
                    onNext: { buttonSkip(next: true, motionContext: buttonSkipMotionContext) })
                #else
                PlayerTransportControls(width: width, height: metrics.transportHeight)
                #endif
            }
            Color.clear.frame(height: metrics.transportGap)
            controlLayer(animated: animated, offset: 148, showDelay: 0.075, hideDelay: 0.025) {
                volumeControl(rowHeight: metrics.volumeHeight, trackHeight: metrics.trackHeight)
            }
            Color.clear.frame(height: metrics.utilityGap)
            controlLayer(animated: animated, offset: 128, showDelay: 0.10, hideDelay: 0) {
                utility().frame(height: metrics.utilityHeight)
            }
        }
        .frame(width: width)
        .fixedSize(horizontal: false, vertical: true)
    }

    @ViewBuilder
    private func controlLayer<Content: View>(animated: Bool, offset: CGFloat,
                                             showDelay: Double, hideDelay: Double,
                                             @ViewBuilder content: () -> Content) -> some View {
        #if os(iOS)
        if animated {
            portraitControlLayer(offset: offset, showDelay: showDelay, hideDelay: hideDelay, content: content)
        } else {
            content()
        }
        #else
        content()
        #endif
    }

    @ViewBuilder
    private func regularLayout(size: CGSize) -> some View {
        #if os(iOS)
        if UIDevice.current.userInterfaceIdiom == .phone {
            phoneRegularLayout(size: size)
        } else {
            iPadRegularLayout(size: size)
        }
        #else
        desktopRegularLayout(size: size)
        #endif
    }

    private func usesPortraitLayout(size: CGSize) -> Bool {
        #if os(iOS)
        return size.width < 600 || size.height > size.width
        #else
        return false
        #endif
    }

    private func singleColumnTrackHeader(width: CGFloat) -> some View {
        #if os(iOS)
        let artworkSize = Self.portraitMiniArtworkSize
        #else
        let artworkSize: CGFloat = 72
        #endif
        return HStack(alignment: .center, spacing: Theme.Spacing.control) {
            #if os(iOS)
            portraitArtworkLink(size: artworkSize, expanded: false)
            #else
            artworkView(size: artworkSize, cornerRadius: 12)
            #endif
            let actionsWidth: CGFloat = player.currentTrack == nil ? 0 : 88 + 2 * Theme.Spacing.small
            NowPlayingTrackInfoRow(
                onOpenDestination: openTrackDestination,
                largeMetadata: true,
                usesPortraitHeaderSizing: true,
                usesQueueRowSizing: true,
                movesMoreToDeviceRow: true,
                showsMoreBesideFavorite: true,
                metadataWidth: max(0, width - artworkSize - Theme.Spacing.control - actionsWidth),
                onAddToPlaylist: togglePlaylistPanel
            )
            .frame(maxWidth: .infinity)
        }
        .frame(width: width)
        .frame(minHeight: artworkSize)
        .fixedSize(horizontal: false, vertical: true)
    }

    #if os(iOS)
    /// Shared vertical composition for iPad portrait and iPhone. The viewport
    /// reuses the landscape panels while the controls keep their own space.
    private func portraitLayout(size: CGSize) -> some View {
        portraitControlsAutoHide(portraitLayoutContent(size: size), showsArtwork: portraitShowsArtwork)
    }

    private var portraitShowsArtwork: Bool {
        !showsSingleColumnLyrics && iPadPanel == .lyrics && playlistTrack == nil
    }

    /// The playback controls float over the lyrics and fade out after 3s of
    /// inactivity while playing. Shared by iPhone portrait and landscape.
    private func portraitControlsAutoHide<Content: View>(_ content: Content, showsArtwork: Bool) -> some View {
        content
            .onPreferenceChange(PortraitControlsHeightKey.self) { height in
                if height > 0 { portraitControlsHeight = height }
            }
            // Rotation swaps the layout subtree; keep the remembered collapse
            // state and only restart the idle timer. Artwork mode always shows them.
            .onAppear {
                if showsArtwork { registerPortraitControlsActivity() } else { restartPortraitControlsIdleTimer() }
            }
            .onChange(of: player.showNowPlaying) { shown in
                if shown { registerPortraitControlsActivity() }
            }
            .onChange(of: iPadPanel) { _ in registerPortraitControlsActivity() }
            .onChange(of: playlistTrack?.id) { _ in registerPortraitControlsActivity() }
            .onChange(of: usesPortraitLyricsInterface) { usesLyrics in
                // A track change clears lyrics while the next ones load; keep
                // collapsed controls hidden then. Reveal only for a song without lyrics.
                if usesLyrics || player.lyrics == nil {
                    restartPortraitControlsIdleTimer()
                } else {
                    registerPortraitControlsActivity()
                }
            }
            .onChange(of: player.currentTrack?.id) { _ in restartPortraitControlsIdleTimer() }
            .onChange(of: player.isPlaying) { _ in registerPortraitControlsActivity() }
            .onChange(of: playerVoiceOverEnabled) { _ in registerPortraitControlsActivity() }
            .onChange(of: qualityPopoverPresented) { _ in registerPortraitControlsActivity() }
            .task(id: portraitControlsActivityGeneration) {
                guard !showsArtwork, player.isPlaying, usesPortraitLyricsInterface, !portraitControlsCollapsed,
                      !playerVoiceOverEnabled, !portraitControlsInteractionActive, !qualityPopoverPresented else { return }
                do { try await Task.sleep(for: .seconds(3)) }
                catch { return }
                guard !Task.isCancelled, usesPortraitLyricsInterface, !qualityPopoverPresented else { return }
                setPortraitControlsVisible(false)
            }
    }

    private func portraitLayoutContent(size: CGSize) -> some View {
        let isNarrow = size.width < 600
        let inset: CGFloat = isNarrow ? 24 : min(72, size.width * 0.06)
        let width = max(0, min(size.width - inset * 2, 960))
        // The header and panels share the progress bar's width, as on Mac.
        let contentWidth = portraitControlsWidth(availableWidth: width)
        let showsFullControls = iPadPanel == .lyrics && playlistTrack == nil
        let showsArtwork = !showsSingleColumnLyrics && showsFullControls
        let lyricsVisible = !showsArtwork && portraitLyricsEntrancePresented
        // Lyrics, comments, queue and playlist are independent pages: the
        // artwork switches straight to a panel and back, never via the lyrics.
        let contentPage = currentContentPage
        let displayedPage = showsArtwork ? portraitPageBehindArtwork : contentPage
        let trackID = player.currentTrack?.id
        let lyricsPrepared = !showsFullControls || player.lyrics?.isEmpty != false
            || portraitPreparedLyricsTrackID == trackID
        let topPadding: CGFloat = UIDevice.current.userInterfaceIdiom == .pad ? 64 : 34
        let bottomPadding: CGFloat = 8
        let availableHeight = max(0, size.height - topPadding - bottomPadding)
        let metrics = ControlMetrics(width: contentWidth)
        let controlsHeight = metrics.progressHeight + metrics.progressGap
            + metrics.transportHeight + metrics.transportGap
            + metrics.volumeHeight + metrics.utilityGap + metrics.utilityHeight
        let artworkAreaHeight = max(0, availableHeight - controlsHeight - iPadMetadataHeight - 32)
        let expandedCoverSize = max(0, min(width, artworkAreaHeight))
        let expandedArtworkFrame = CGRect(
            x: (width - expandedCoverSize) / 2,
            y: (artworkAreaHeight - expandedCoverSize) / 2,
            width: expandedCoverSize,
            height: expandedCoverSize
        )
        return ZStack(alignment: .bottom) {
            // Keep the lyric viewport alive across artwork toggles. Recreating
            // its native text hosts during the transition stalls the first frames.
            VStack(spacing: isNarrow ? Theme.Spacing.small : Theme.Spacing.component) {
                singleColumnTrackHeader(width: contentWidth)
                .offset(y: showsArtwork && !reducePlayerMotion ? 40 : 0)
                .opacity(showsArtwork ? 0 : 1)
                .animation(PortraitPageMotion.header(presented: !showsArtwork, reduced: reducePlayerMotion),
                           value: showsArtwork)

                // Pages crossfade only while the panel is on screen; a page
                // chosen from the artwork is in place before the panel appears.
                playbackContentPanel(page: displayedPage,
                                     animated: !showsArtwork && !portraitArtworkWasShown)
                    .environment(\.nowPlayingLyricsPresented, !showsArtwork)
                    .environment(\.nowPlayingLyricsInitialFocusPrepared, {
                        guard player.currentTrack?.id == trackID else { return }
                        portraitPreparedLyricsTrackID = trackID
                    })
                    .environment(\.nowPlayingLyricsInterface, usesPortraitLyricsInterface ? NowPlayingLyricsInterface(
                        isVisible: !portraitControlsCollapsed,
                        bottomOverlayHeight: portraitControlsHeight,
                        onVisibilityChange: { setPortraitControlsVisible($0) },
                        onInteraction: togglePortraitControlsFromTap
                    ) : nil)
                    .padding(.bottom, usesPortraitLyricsInterface ? 0 : portraitControlsHeight)
                    // As on Mac, lyrics, comments, queue and playlist panels
                    // start at the header's leading edge with no own gutter.
                    .environment(\.nowPlayingFlushPanelEdges, true)
                    .environment(\.nowPlayingHeaderSpacing, isNarrow ? Theme.Spacing.small : Theme.Spacing.component)
                    .overlay(alignment: .bottomTrailing) {
                        if iPadPanel == .lyrics && playlistTrack == nil {
                            iPadLyricsAnnotationButtons
                                .offset(y: portraitControlsCollapsed ? 64 : -portraitControlsHeight)
                                .scaleEffect(portraitControlsCollapsed ? 0.82 : 1)
                                .opacity(portraitControlsCollapsed ? 0 : 1)
                                .allowsHitTesting(!portraitControlsCollapsed)
                                .accessibilityHidden(portraitControlsCollapsed)
                                .animation(portraitInterfaceAnimation(duration: 0.24,
                                    delay: portraitControlsCollapsed ? 0.10 : 0), value: portraitControlsCollapsed)
                        }
                    }
                    .layoutPriority(-1)
                    .scaleEffect(!lyricsVisible && !reducePlayerMotion ? 0.90 : 1)
                    .animation(PortraitPageMotion.lyricsSpatial(reduced: reducePlayerMotion), value: lyricsVisible)
                    .opacity(lyricsVisible ? 1 : 0)
                    .animation(PortraitPageMotion.opacity(reduced: reducePlayerMotion), value: lyricsVisible)
            }
            .frame(width: contentWidth)
            .allowsHitTesting(!showsArtwork)
            .accessibilityHidden(showsArtwork)

            portraitArtworkContent(width: width, availableHeight: availableHeight, controlsHeight: controlsHeight, coverSize: expandedCoverSize)
                .offset(y: showsArtwork || reducePlayerMotion ? 0 : -300)
                .opacity(showsArtwork ? 1 : 0)
                .allowsHitTesting(showsArtwork)
                .accessibilityHidden(!showsArtwork)
                .animation(reducePlayerMotion ? nil : PortraitPageMotion.smooth(
                    duration: showsArtwork ? 0.22 : 0.24).delay(showsArtwork ? 0.07 : 0), value: showsArtwork)

            // One controls tree remains in place for both content presentations.
            Group {
                if showsFullControls {
                    portraitPlaybackControls(width: width, allowsArtwork: true)
                } else {
                    portraitUtilityBar(allowsArtwork: true)
                        .frame(width: portraitControlsWidth(availableWidth: width),
                               height: ControlMetrics(width: portraitControlsWidth(availableWidth: width)).utilityHeight)
                }
            }
            .background {
                GeometryReader { controls in
                    Color.clear.preference(key: PortraitControlsHeightKey.self, value: controls.size.height)
                }
            }
            .allowsHitTesting(!showsFullControls || !portraitControlsCollapsed)
            .accessibilityHidden(showsFullControls && portraitControlsCollapsed)
        }
        .frame(width: width)
        .overlay {
            portraitSharedArtwork(
                expanded: showsArtwork,
                expandedFrame: expandedArtworkFrame,
                headerLeading: (width - contentWidth) / 2
            )
        }
        .padding(.top, topPadding)
        .padding(.bottom, bottomPadding)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .clipped()
        .onChange(of: contentPage) { page in
            if !showsArtwork { portraitPageBehindArtwork = page }
        }
        .onAppear {
            portraitArtworkWasShown = showsArtwork
            if !showsArtwork { portraitPageBehindArtwork = contentPage }
        }
        .onChange(of: showsArtwork) { expanded in
            LyricBlurGate.shared.beginArtworkTransition()
            portraitArtworkWasShown = expanded
            registerPortraitControlsActivity()
            if !expanded { portraitPageBehindArtwork = contentPage }
            if expanded {
                portraitLyricsExitStartedAt = .now
                portraitLyricsEntrancePresented = false
                portraitLyricsEntranceStartedAt = nil
            } else {
                // Reversing an unfinished exit continues immediately.
                let reversesExit = portraitLyricsExitStartedAt.map {
                    $0.duration(to: .now) < .seconds(0.18)
                } ?? false
                portraitLyricsEntrancePresented = reversesExit || reducePlayerMotion
                portraitLyricsEntranceStartedAt = .now
            }
        }
        .task(id: showsArtwork) {
            guard showsArtwork, portraitPageBehindArtwork != .lyrics else { return }
            do { try await Task.sleep(for: .seconds(0.6)) } catch { return }
            guard showsArtwork else { return }
            portraitPageBehindArtwork = .lyrics
        }
        .task(id: PortraitLyricsEntranceID(expanded: showsArtwork, trackID: trackID, prepared: lyricsPrepared)) {
            guard !showsArtwork, !portraitLyricsEntrancePresented else { return }
            await Task.yield()
            let start = portraitLyricsEntranceStartedAt ?? .now
            let deadline = start.advanced(by: .seconds(reducePlayerMotion ? 0 : lyricsPrepared ? 0.07 : 0.35))
            do {
                let remaining = ContinuousClock.now.duration(to: deadline)
                if remaining > .zero { try await Task.sleep(for: remaining) }
                try Task.checkCancellation()
            } catch { return }
            portraitLyricsEntrancePresented = true
        }
        .accessibilityIdentifier("portraitNowPlaying")
    }

    /// Artwork occupies the space above metadata and the same playback controls.
    /// Its size is computed deterministically from the container size so no
    /// hidden duplicate view tree or PreferenceKey loop is needed.
    private func portraitArtworkContent(width: CGFloat, availableHeight: CGFloat, controlsHeight: CGFloat, coverSize: CGFloat) -> some View {
        let controlsWidth = portraitControlsWidth(availableWidth: width)
        return VStack(spacing: 0) {
            portraitArtworkLink(size: coverSize, expanded: true)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            NowPlayingTrackInfoRow(
                onOpenDestination: openTrackDestination,
                largeMetadata: true,
                usesPortraitHeaderSizing: true,
                movesMoreToDeviceRow: true,
                showsMoreBesideFavorite: true,
                metadataWidth: max(0, controlsWidth - portraitMetadataActionsWidth),
                onAddToPlaylist: togglePlaylistPanel,
                swipeModel: swipeModelForRow,
                buttonSkipModel: buttonSkipModelForRow
            )
            .frame(width: controlsWidth, alignment: .leading)
            .frame(minHeight: iPadMetadataHeight)
            .fixedSize(horizontal: false, vertical: true)
            .padding(.top, 20)
            .padding(.bottom, 12)
            Color.clear.frame(height: controlsHeight)
                .accessibilityHidden(true)
        }
        .frame(width: width, height: availableHeight)
    }

    /// One overlay travels between the expanded artwork frame and the 48pt song
    /// header; page details animate independently underneath it (original logic).
    @ViewBuilder
    private func portraitSharedArtwork(expanded: Bool, expandedFrame: CGRect, headerLeading: CGFloat) -> some View {
        if expandedFrame.width > 0 {
            let miniSize = Self.portraitMiniArtworkSize
            let frame = expanded ? expandedFrame : CGRect(x: headerLeading, y: 0, width: miniSize, height: miniSize)
            let pausedInset = expanded && !player.displayIsPlaying ? frame.width * (1 - 0.74) / 2 : 0
            let displayedFrame = frame.insetBy(dx: pausedInset, dy: pausedInset)
            let motionReady = motionCover.isReady(for: player.currentTrack)
            // Known motion cover still loading: hold the square
            // still cover back (blurred backdrop placeholder) so it
            // does not flash before the video fades in. The lyrics
            // header's small cover is never held back.
            // A swipe heading with a known motion cover showed a
            // frosted placeholder, not its still square, so the
            // swipe exemption must not unsuppress the square at
            // landing; unknown albums keep the exemption until
            // the found video takes over through frost.
            let suppressStill = motionCoverEnabled
                && (stillCoverShownTrackKey != player.currentTrack?.identityKey
                    || motionCover.knownMotion(for: player.currentTrack))
                && motionCover.suppressesStillCover(for: player.currentTrack)
            // Heading frost placeholders. Mid-settle the frozen
            // heading's knowledge is the one captured at commit
            // (`landingPlaceholderIdentityKey`, set from the
            // expected track before the skip fired): the live
            // current track lags the commit and can carry
            // different album metadata than the preview, so
            // asking it flipped the heading card from frosted
            // placeholder to sharp still square mid-settle, then
            // back to the frosted placeholder at landing — the
            // deep-grey box that jumped in over the landed card.
            // A no-preview arrival has no captured key; its
            // knowledge is the landed track's.
            let frozen = artworkSwipeOffset.frozen
            let frozenHeadingKnown = frozen?.incoming.map {
                $0.identityKey == artworkSwipeOffset.landingPlaceholderIdentityKey
            } ?? false
            let previousMotionKnown = motionCoverEnabled && expanded && (
                frozen != nil
                    ? frozen!.direction > 0 && frozen!.incoming != nil
                        && (frozenHeadingKnown
                            || motionCover.knownMotion(for: player.currentTrack))
                    : motionCover.knownMotion(for: swipePreviousTrack))
            let nextMotionKnown = motionCoverEnabled && expanded && (
                frozen != nil
                    ? frozen!.direction < 0 && frozen!.incoming != nil
                        && (frozenHeadingKnown
                            || motionCover.knownMotion(for: player.currentTrack))
                    : motionCover.knownMotion(for: swipeNextTrack))
            // A swipe already landed this song's sharp still card:
            // the dynamic -> static release must not hide it at
            // landing and re-frost it (the frost crosses underneath
            // the card instead). Button/auto-advance landings have
            // no shown card and keep the full frost exchange, and
            // a found video's takeover still frosts the card out.
            let swipeLandedStill = stillCoverShownTrackKey
                == player.currentTrack?.identityKey
                && !motionCover.knownMotion(for: player.currentTrack)
                && (motionCover.phase == .holdingOutgoing
                    || motionCover.phase == .releasing)
            let stillOverride = swipeLandedStill
                ? nil : motionCover.stillCardOverride
            // The card keeps its full layout size while paused and
            // shrinks by transform inside `PortraitSwipeableArtwork`
            // (0.74 scale, same smooth 0.48): animating the frame /
            // card width instead relaid out and resampled the large
            // cover and re-blurred its shadow every frame, which is
            // what made pause/play stutter. `displayedFrame` still
            // sizes the container so the expanded <-> header travel
            // starts from the paused size exactly as before; the
            // fixed-size card simply overflows it, centered, and
            // the container snap on pause/play is invisible because
            // its center never moves. No isPlaying animation here:
            // it would animate this frame again. The scale/shadow
            // animation lives inside `PortraitSwipeableArtwork`.
            ZStack {
                PortraitSwipeableArtwork(model: artworkSwipeOffset, image: artworkImage,
                                         identityKey: player.currentTrack?.identityKey,
                                         isArtworkPage: expanded, isPlaying: player.displayIsPlaying,
                                         cardWidth: frame.width,
                                         motionReady: expanded && motionReady,
                                         suppressStill: expanded && suppressStill,
                                         previousMotionKnown: previousMotionKnown,
                                         nextMotionKnown: nextMotionKnown,
                                         stillOverrideProgress: expanded
                                             ? stillOverride?.progress : nil,
                                         stillOverrideFadesOut: stillOverride?
                                             .fadesOut ?? false,
                                         headingRevealFraction:
                                             motionCover.incomingSwipeReveal ?? 0)
                if expanded {
                    // Button-skip frost over the cover layer; the
                    // paused 0.74 shrink multiplies inside it.
                    ButtonSkipArtworkOverlay(
                        model: buttonSkipTransition, cardSize: frame.width,
                        cornerRadius: 12,
                        shadowOpacity: player.displayIsPlaying ? 0.34 : 0.18,
                        shadowRadius: 26, shadowY: 15,
                        baseScale: player.displayIsPlaying ? 1 : 0.74)
                        .animation(reducePlayerMotion ? nil
                                   : PortraitPageMotion.playPauseScale,
                                   value: player.displayIsPlaying)
                }
            }
                .frame(width: displayedFrame.width, height: displayedFrame.height)
                .position(x: displayedFrame.midX, y: displayedFrame.midY)
                .animation(PortraitPageMotion.artwork(reduced: reducePlayerMotion), value: expanded)
                .allowsHitTesting(false)
                .accessibilityHidden(true)
        }
    }

    @ViewBuilder
    private func portraitArtworkLink(size: CGFloat, expanded: Bool) -> some View {
        if !expanded {
            Button {
                var transaction = Transaction(animation: nil)
                transaction.disablesAnimations = true
                withTransaction(transaction) {
                    portraitControlsCollapsed = false
                }
                showsSingleColumnLyrics = false
                playlistTrack = nil
                iPadPanel = .lyrics
            } label: {
                Color.clear
                    .frame(width: size, height: size)
                    .contentShape(RoundedRectangle(cornerRadius: 5, style: .continuous))
            }
            .buttonStyle(.plain)
            .noFocusRing()
            .accessibilityLabel("返回专辑封面")
            .accessibilityIdentifier("portraitSmallArtwork")
        } else {
            // Tap closes, horizontal swipe skips; the visible cover lives in
            // the shared overlay and follows via `artworkSwipeOffset`.
            // Paused, the overlay card shrinks to 0.74 — the gesture
            // surface and page width match the card actually seen.
            let effectiveSize = player.displayIsPlaying ? size : size * 0.74
            NowPlayingArtworkSwipe(
                cardWidth: effectiveSize,
                canGoPrevious: canSwipeToPrevious,
                canGoNext: canSwipeToNext,
                onOpen: { close() },
                onPrevious: { player.previous() },
                onNext: { player.next() },
                onCommitPrevious: { swipeSkip(next: false) },
                onCommitNext: { swipeSkip(next: true) },
                onCommitLanding: { motionCover.noteSwipeLanded() },
                onCommitCancelled: {
                    motionCover.noteSwipeCancelled(currentTrack: player.currentTrack)
                    artworkSwipeOffset.clearMotionHandoff()
                },
                offsetModel: artworkSwipeOffset
            ) {
                Color.clear
                    .frame(width: effectiveSize, height: effectiveSize)
                    .contentShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
            }
            .accessibilityLabel("收起正在播放")
            .accessibilityHint("左右滑动切换上一首或下一首")
            .accessibilityIdentifier("portraitLargeArtwork")
        }
    }

    private var portraitMetadataActionsWidth: CGFloat {
        player.currentTrack == nil ? 0 : 88 + 2 * Theme.Spacing.small
    }

    private var usesPortraitLyricsInterface: Bool {
        iPadPanel == .lyrics && playlistTrack == nil && player.lyrics?.isEmpty == false
    }

    private func portraitControlsWidth(availableWidth: CGFloat) -> CGFloat {
        UIDevice.current.userInterfaceIdiom == .pad
            ? max(0, availableWidth) : max(0, min(availableWidth - 16, 420))
    }

    private func portraitPlaybackControls(width: CGFloat, allowsArtwork: Bool,
                                          metrics: ControlMetrics? = nil) -> some View {
        let controlsWidth = portraitControlsWidth(availableWidth: width)
        return playbackControls(width: controlsWidth, animated: true, metrics: metrics,
                                buttonSkipMotionContext: allowsArtwork) {
            portraitUtilityBar(allowsArtwork: allowsArtwork)
        }
        .background {
            Color.clear.contentShape(Rectangle()).onTapGesture {}
        }
        .background {
            NowPlayingControlsTouchObserver(isEnabled: !portraitControlsCollapsed) { active in
                portraitControlsInteractionActive = active
            }
        }
        .onChange(of: portraitControlsInteractionActive) { _ in
            // Cancel the pending hide on touch-down; start a fresh idle interval
            // on release (including gesture cancellation), even after a long hold.
            registerPortraitControlsActivity()
        }
    }

    private func portraitControlLayer<Content: View>(
        offset: CGFloat, showDelay: Double, hideDelay: Double,
        @ViewBuilder content: () -> Content
    ) -> some View {
        content()
            .offset(y: portraitControlsCollapsed && !reducePlayerMotion ? offset : 0)
            .opacity(portraitControlsCollapsed ? 0 : 1)
            .animation(portraitInterfaceAnimation(duration: 0.24,
                delay: portraitControlsCollapsed ? hideDelay : showDelay), value: portraitControlsCollapsed)
    }

    private func portraitInterfaceAnimation(duration: Double, delay: Double = 0) -> Animation? {
        guard !reducePlayerMotion else { return nil }
        if #available(iOS 17, *) {
            return .smooth(duration: duration).delay(delay)
        }
        // SwiftUI's smooth spring is unavailable on the deployment target.
        return .timingCurve(0.4, 0, 0.2, 1, duration: duration).delay(delay)
    }

    private func registerPortraitControlsActivity() {
        portraitControlsActivityGeneration &+= 1
        withAnimation(portraitInterfaceAnimation(duration: 0.34)) {
            portraitControlsCollapsed = false
        }
    }

    /// Restarts the 3s idle interval without revealing collapsed controls.
    private func restartPortraitControlsIdleTimer() {
        portraitControlsActivityGeneration &+= 1
    }

    /// A tap on blank lyric space toggles the controls. Hiding by hand also
    /// works while paused; VoiceOver keeps them visible.
    private func togglePortraitControlsFromTap() {
        guard !portraitControlsCollapsed, usesPortraitLyricsInterface, !playerVoiceOverEnabled,
              !portraitControlsInteractionActive, !qualityPopoverPresented else {
            registerPortraitControlsActivity()
            return
        }
        portraitControlsActivityGeneration &+= 1
        withAnimation(portraitInterfaceAnimation(duration: 0.34)) {
            portraitControlsCollapsed = true
        }
    }

    private func setPortraitControlsVisible(_ visible: Bool) {
        if visible {
            registerPortraitControlsActivity()
        } else {
            guard player.isPlaying, usesPortraitLyricsInterface, !playerVoiceOverEnabled,
                  !portraitControlsCollapsed, !portraitControlsInteractionActive, !qualityPopoverPresented else { return }
            portraitControlsActivityGeneration &+= 1
            withAnimation(portraitInterfaceAnimation(duration: 0.34)) {
                portraitControlsCollapsed = true
            }
        }
    }

    private func portraitUtilityBar(allowsArtwork: Bool) -> some View {
        HStack(spacing: 0) {
            CurrentPlaybackDeviceButton()
                .layoutPriority(-1)
            Spacer(minLength: 12)
            HStack(spacing: Theme.Spacing.small) {
                iPadPanelButton("text.bubble", label: "歌曲评论", selected: iPadPanel == .comments && playlistTrack == nil) {
                    if let track = player.currentTrack, iPadComments?.trackID != track.id {
                        iPadComments = SongCommentsStore(track: track)
                    }
                    iPadPanel = iPadPanel == .comments && playlistTrack == nil ? .lyrics : .comments
                    playlistTrack = nil
                }
                .disabled(player.currentTrack == nil)
                iPadPanelButton("list.bullet", label: "待播清单", selected: iPadPanel == .queue && playlistTrack == nil) {
                    iPadPanel = iPadPanel == .queue && playlistTrack == nil ? .lyrics : .queue
                    playlistTrack = nil
                }
                iPadPanelButton("quote.bubble", label: "歌词",
                                selected: iPadPanel == .lyrics && playlistTrack == nil
                                    && (!allowsArtwork || showsSingleColumnLyrics)) {
                    // Only the resident page layers animate. Do not propagate
                    // a layout animation into the lyric glyphs or volume slider.
                    var transaction = Transaction(animation: nil)
                    transaction.disablesAnimations = true
                    withTransaction(transaction) {
                        portraitControlsCollapsed = false
                    }
                    if allowsArtwork {
                        showsSingleColumnLyrics = iPadPanel == .lyrics && playlistTrack == nil
                            ? !showsSingleColumnLyrics : true
                    }
                    playlistTrack = nil
                    iPadPanel = .lyrics
                }
                .accessibilityValue(iPadPanel == .lyrics && playlistTrack == nil
                    && (!allowsArtwork || showsSingleColumnLyrics) ? "已显示" : "已收起")
                .accessibilityHint(allowsArtwork ? "切换歌词与大封面" : "显示歌词")
                .accessibilityIdentifier("portraitLyricsToggle")
            }
            .fixedSize(horizontal: true, vertical: false)
        }
    }

    #endif

    private var currentContentPage: NowPlayingContentPage {
        if let playlistTrack { return .playlist(playlistTrack) }
        switch iPadPanel {
        case .lyrics: return .lyrics
        case .queue: return .queue
        case .comments: return .comments
        }
    }

    private var playbackContentPanel: some View {
        playbackContentPanel(page: currentContentPage, animated: true)
    }

    /// Shows exactly one page. Only the outgoing and incoming pages take part
    /// in a switch; nothing else is mounted underneath.
    private func playbackContentPanel(page: NowPlayingContentPage, animated: Bool) -> some View {
        ZStack {
            switch page {
            case .playlist(let track):
                NowPlayingAddToPlaylistColumn(track: track) { playlistTrack = nil }
                    .id(track.id)
                    .transition(.opacity)
            case .comments:
                if let track = player.currentTrack, let comments = iPadComments,
                   comments.trackID == track.id {
                    SongCommentsColumn(track: track, model: comments)
                        .id(track.id)
                        .transition(.opacity)
                }
            case .queue:
                IOSInlinePlaybackQueueView()
                    .transition(.opacity)
            case .lyrics:
                lyricsPanelContent
                    .transition(.opacity)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .animation(animated ? .easeInOut(duration: 0.24) : nil, value: page)
    }

    @ViewBuilder
    private var lyricsPanelContent: some View {
        if hasLyricsColumn || player.lyrics?.isInstrumental == true {
            lyricsColumn
        } else {
            VStack(spacing: Theme.Spacing.control) {
                Image(systemName: "quote.bubble")
                    .font(.system(size: 32, weight: .light))
                Text("暂无歌词")
                    .font(.subheadline)
            }
            .foregroundStyle(.white.opacity(0.5))
        }
    }

    private func iPadRegularLayout(size: CGSize) -> some View {
        #if os(macOS)
        let allowsHidingVolume = true
        #else
        let allowsHidingVolume = false
        #endif
        // Cover, controls and gaps are solved together so tall viewports
        // scale and center the column instead of leaving a hole above the footer.
        let plan = NowPlayingSplitColumnPlan(size: size, metadataHeight: iPadMetadataHeight,
                                             allowsHidingVolume: allowsHidingVolume)
        let layout = plan.geometry
        let footerHeight = plan.footerHeight
        return HStack(spacing: 0) {
            playbackControlColumn(plan: plan, columnWidth: layout.halfWidth,
                                  onAddToPlaylist: togglePlaylistPanel)
                .frame(height: layout.contentHeight, alignment: .top)
            VStack(spacing: Theme.Spacing.small) {
                playbackContentPanel
                    .environment(\.nowPlayingFlushPanelEdges, true)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                HStack {
                    Spacer(minLength: 0)
                    splitLyricsAnnotationButtons
                }
                .frame(height: footerHeight, alignment: .bottom)
                .accessibilityElement(children: .contain)
                .accessibilityIdentifier("splitPlayerRightFooter")
            }
            .frame(width: layout.panelWidth, height: layout.contentHeight)
            .padding(.trailing, layout.horizontalInset)
        }
        .frame(width: size.width, height: layout.contentHeight, alignment: .top)
        .padding(.top, layout.top)
        .padding(.bottom, layout.verticalInset)
        .frame(width: size.width, height: size.height, alignment: .top)
    }

    #if os(iOS)
    /// iPhone landscape: the left column only carries the artwork and song
    /// actions; the right column mirrors portrait, with the playback controls
    /// floating over the lyrics and fading out after 3s of inactivity.
    private func phoneRegularLayout(size: CGSize) -> some View {
        // Same split rules as iPad and Mac: the halves meet at the centered
        // handle, and the cover keeps equal margins on both sides.
        let metadataSpacing: CGFloat = 14
        func geometry(reserving reserved: CGFloat) -> NowPlayingSplitGeometry {
            NowPlayingSplitGeometry(size: size, reservedLeftHeight: reserved,
                                    handleWidth: NowPlayingPresentationMetrics.indicatorWidth,
                                    handleToContentSpacing: 16,
                                    preferredHorizontalInset: 20)
        }
        // Content height does not depend on the reserved height.
        let contentHeight = geometry(reserving: 0).contentHeight
        // Landscape height is scarce; size the controls by height so the
        // lyrics keep a usable band while the controls are showing.
        let metrics = ControlMetrics(scale: min(1, max(0.72, contentHeight * 0.62 / 280)))
        // The song row shares its center line with the right column's bottom
        // utility bar (device, comments, queue, lyrics), so the playlist and
        // favorite buttons sit level with them. A taller row may reach into
        // the bottom inset rather than shrink the cover.
        let rowBottomInset = max(-geometry(reserving: 0).verticalInset,
                                 (metrics.utilityHeight - iPadMetadataHeight) / 2)
        let rowHeight = iPadMetadataHeight + metadataSpacing + rowBottomInset
        let layout = geometry(reserving: rowHeight)
        let leftWidth = layout.halfWidth
        let rightWidth = layout.panelWidth
        let coverSize = max(0, min(layout.playerWidth, contentHeight - rowHeight))
        let content = HStack(spacing: 0) {
            VStack(spacing: 0) {
                artworkView(size: coverSize, swipesTracks: true)
                    .accessibilityIdentifier("landscapePlayerArtwork")
                Spacer(minLength: metadataSpacing)
                NowPlayingTrackInfoRow(onOpenDestination: openTrackDestination,
                                       largeMetadata: true, movesMoreToDeviceRow: true,
                                       showsMoreBesideFavorite: true,
                                       metadataWidth: max(0, coverSize - portraitMetadataActionsWidth),
                                       metadataLineSpacing: 1,
                                       onAddToPlaylist: togglePlaylistPanel,
                                       swipeModel: swipeModelForRow,
                                       buttonSkipModel: buttonSkipModelForRow)
                    .frame(width: coverSize, height: iPadMetadataHeight)
                    .offset(y: -rowBottomInset)
            }
            .frame(width: leftWidth, height: contentHeight)

            landscapeLyricsColumn(width: rightWidth, metrics: metrics)
                .frame(width: rightWidth, height: contentHeight)
                .padding(.trailing, layout.horizontalInset)
        }
        .frame(width: size.width, height: contentHeight, alignment: .top)
        .padding(.top, layout.top)
        .padding(.bottom, layout.verticalInset)
        .frame(width: size.width, height: size.height, alignment: .top)
        .background {
            // All blank page space, including the margins and safe-area
            // edges, toggles the controls like blank lyric space. The
            // artwork, buttons and lyric lines keep their own taps.
            Color.clear
                .contentShape(Rectangle())
                .onTapGesture { togglePortraitControlsFromTap() }
                .ignoresSafeArea()
                .accessibilityHidden(true)
        }
        .accessibilityIdentifier("landscapeNowPlaying")
        return portraitControlsAutoHide(content, showsArtwork: false)
    }

    private func landscapeLyricsColumn(width: CGFloat, metrics: ControlMetrics) -> some View {
        // portraitControlsWidth subtracts 16pt on iPhone; add it back so the
        // controls span the whole column.
        let controlsWidth = width + 16
        let showsFullControls = iPadPanel == .lyrics && playlistTrack == nil
        return ZStack(alignment: .bottom) {
            playbackContentPanel
                .environment(\.nowPlayingLyricsInterface, usesPortraitLyricsInterface ? NowPlayingLyricsInterface(
                    isVisible: !portraitControlsCollapsed,
                    bottomOverlayHeight: portraitControlsHeight,
                    onVisibilityChange: { setPortraitControlsVisible($0) },
                    onInteraction: togglePortraitControlsFromTap
                ) : nil)
                .padding(.bottom, usesPortraitLyricsInterface ? 0 : portraitControlsHeight)
                .environment(\.nowPlayingFlushPanelEdges, true)
                .overlay(alignment: .bottomTrailing) {
                    if iPadPanel == .lyrics && playlistTrack == nil {
                        iPadLyricsAnnotationButtons
                            .offset(y: portraitControlsCollapsed ? 64 : -portraitControlsHeight)
                            .scaleEffect(portraitControlsCollapsed ? 0.82 : 1)
                            .opacity(portraitControlsCollapsed ? 0 : 1)
                            .allowsHitTesting(!portraitControlsCollapsed)
                            .accessibilityHidden(portraitControlsCollapsed)
                            .animation(portraitInterfaceAnimation(duration: 0.24,
                                delay: portraitControlsCollapsed ? 0.10 : 0), value: portraitControlsCollapsed)
                    }
                }

            // Playlist, comments and queue panels keep only the bottom bar, as in portrait.
            Group {
                if showsFullControls {
                    portraitPlaybackControls(width: controlsWidth, allowsArtwork: false, metrics: metrics)
                } else {
                    portraitUtilityBar(allowsArtwork: false)
                        .frame(width: portraitControlsWidth(availableWidth: controlsWidth),
                               height: metrics.utilityHeight)
                }
            }
            .background {
                GeometryReader { controls in
                    Color.clear.preference(key: PortraitControlsHeightKey.self, value: controls.size.height)
                }
            }
            .allowsHitTesting(!showsFullControls || !portraitControlsCollapsed)
            .accessibilityHidden(showsFullControls && portraitControlsCollapsed)
        }
    }
    #endif

    private func lyricsPanelSelected(singleColumn: Bool) -> Bool {
        #if os(macOS)
        return iPadPanel == .lyrics && playlistTrack == nil
            && (!singleColumn || showLyricsOnMobile)
        #else
        return iPadPanel == .lyrics && playlistTrack == nil
        #endif
    }

    private func playbackPanelButtons(singleColumn: Bool = false) -> some View {
        HStack(spacing: Theme.Spacing.small) {
                iPadPanelButton("text.bubble", label: "歌曲评论", selected: iPadPanel == .comments && playlistTrack == nil) {
                    if let track = player.currentTrack, iPadComments?.trackID != track.id {
                        iPadComments = SongCommentsStore(track: track)
                    }
                    iPadPanel = iPadPanel == .comments && playlistTrack == nil ? .lyrics : .comments
                    playlistTrack = nil
                }
                .disabled(player.currentTrack == nil)
                iPadPanelButton("list.bullet", label: "播放队列", selected: iPadPanel == .queue && playlistTrack == nil) {
                    iPadPanel = iPadPanel == .queue && playlistTrack == nil ? .lyrics : .queue
                    playlistTrack = nil
                }
                iPadPanelButton("quote.bubble", label: "歌词", selected: lyricsPanelSelected(singleColumn: singleColumn)) {
                    #if os(macOS)
                    // A second tap returns the single-column player to its large artwork.
                    showLyricsOnMobile = singleColumn ? !lyricsPanelSelected(singleColumn: true) : true
                    #else
                    showLyricsOnMobile = true
                    #endif
                    playlistTrack = nil
                    iPadPanel = .lyrics
                }
        }
    }

    private var splitLyricsAnnotationButtons: some View {
        HStack(spacing: Theme.Spacing.small) {
            if iPadPanel == .lyrics && playlistTrack == nil {
                lyricsAnnotationButtonContents
            }
        }
        .frame(height: 44)
        .accessibilityIdentifier("splitLyricsAnnotationControls")
    }

    private func togglePlaylistPanel() {
        playlistTrack = playlistTrack == nil ? player.currentTrack : nil
    }

    private var iPadLyricsAnnotationButtons: some View {
        VStack(spacing: Theme.Spacing.small) {
            lyricsAnnotationButtonContents
        }
    }

    @ViewBuilder
    private var lyricsAnnotationButtonContents: some View {
        if hasLyricsRomaji {
            iPadPanelButton("", label: "罗马音",
                            selected: settings.lyricsAnnotation == .romaji,
                            customIcon: Image("LyricsRomaji").renderingMode(.template)) {
                settings.lyricsAnnotation = settings.lyricsAnnotation == .romaji ? .off : .romaji
            }
            .accessibilityValue(settings.lyricsAnnotation == .romaji ? "已显示" : "已隐藏")
            .accessibilityHint("切换罗马音的显示")
            .accessibilityIdentifier("iPadLyricsRomajiButton")
        }
        if hasLyricsTranslation {
            iPadPanelButton("translate", label: "歌词翻译",
                            selected: settings.showLyricsTranslation,
                            customIcon: Image("LyricsLanguages").renderingMode(.template)) {
                settings.showLyricsTranslation.toggle()
            }
            .accessibilityValue(settings.showLyricsTranslation ? "已显示" : "已隐藏")
            .accessibilityHint("切换歌词翻译的显示")
            .accessibilityIdentifier("iPadLyricsTranslationButton")
        }
    }

    private var hasLyricsRomaji: Bool {
        player.lyrics?.lines.contains { line in
            guard let romaji = line.romaji else { return false }
            return !romaji.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        } == true
    }

    private var hasLyricsTranslation: Bool {
        player.lyrics?.lines.contains { line in
            guard let translation = line.translation else { return false }
            return !translation.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        } == true
    }

    private func iPadPanelButton(_ icon: String, label: String, selected: Bool,
                                 customIcon: Image? = nil,
                                 action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Group {
                if let customIcon {
                    customIcon.resizable()
                        .scaledToFit()
                        .frame(width: 22, height: 16)
                } else {
                    Image(systemName: icon)
                        .font(.system(size: 16, weight: .medium))
                }
            }
                .foregroundStyle(.white.opacity(selected ? 1 : 0.65))
                .frame(width: 44, height: 44)
                .background {
                    Circle()
                        .fill(.white.opacity(selected ? 0.16 : 0))
                        .padding(3)
                }
                .contentShape(Rectangle())
        }
        .buttonStyle(.pressable)
        .animation(reducePlayerMotion ? nil : .easeInOut(duration: 0.2), value: selected)
        .accessibilityLabel(label)
        .accessibilityAddTraits(selected ? [.isSelected] : [])
    }

    private func playbackControlColumn(plan: NowPlayingSplitColumnPlan, columnWidth: CGFloat,
                                       onAddToPlaylist: (() -> Void)? = nil) -> some View {
        let controlsWidth = plan.controlsWidth
        let trackHeight = 7 * min(1.1, plan.scale)
        return VStack(spacing: 0) {
            Color.clear.frame(height: plan.topPadding)
            artworkView(size: plan.coverSize, swipesTracks: true)
                .accessibilityIdentifier("splitPlayerArtwork")
                .padding(.bottom, plan.artworkGap)
            VStack(spacing: 0) {
                NowPlayingTrackInfoRow(onOpenDestination: openTrackDestination,
                                       largeMetadata: true, movesMoreToDeviceRow: true,
                                       showsMoreBesideFavorite: true,
                                       metadataScale: plan.scale * iPadMetadataHeight
                                           / NowPlayingSplitColumnPlan.baseMetadataHeight,
                                       onAddToPlaylist: onAddToPlaylist,
                                       swipeModel: swipeModelForRow,
                                       buttonSkipModel: buttonSkipModelForRow)
                    .frame(height: plan.metadataHeight)
                    .padding(.bottom, plan.metadataGap)
                NowPlayingScrubber(showsRemainingTime: true, rowHeight: plan.progressHeight,
                                   trackHeight: trackHeight)
                    .padding(.bottom, plan.progressGap)
                #if os(iOS)
                PlayerTransportControls(
                    width: controlsWidth, height: plan.transportHeight,
                    maxGlyphScale: plan.scale,
                    onPrevious: { buttonSkip(next: false, motionContext: false) },
                    onNext: { buttonSkip(next: true, motionContext: false) })
                #else
                PlayerTransportControls(width: controlsWidth, height: plan.transportHeight,
                                        maxGlyphScale: plan.scale)
                #endif
                if plan.showsVolume {
                    volumeControl(rowHeight: plan.volumeHeight, trackHeight: trackHeight)
                        .padding(.top, plan.transportGap)
                }
            }
            .fixedSize(horizontal: false, vertical: true)
            .frame(width: controlsWidth)
            Spacer(minLength: NowPlayingSplitColumnPlan.minimumFooterGap)
            HStack {
                CurrentPlaybackDeviceButton()
                    .layoutPriority(-1)
                Spacer(minLength: 0)
                playbackPanelButtons()
            }
            .frame(width: controlsWidth, height: 44)
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("splitPlayerLeftFooter")
        }
        .frame(width: columnWidth)
    }

    private func volumeControl(rowHeight: CGFloat,
                               trackHeight: CGFloat = NowPlayingSliderStyle.trackHeight) -> some View {
        HStack(spacing: Theme.Spacing.control) {
            Image(systemName: "speaker.fill").font(.system(size: 13))
            #if os(iOS) && !targetEnvironment(simulator)
            IOSSystemVolumeSlider(trackHeight: trackHeight, showsLevelIcon: true).frame(height: rowHeight)
            #else
            // The simulator has no system volume route (MPVolumeView shows
            // "No Volume Available"), so drive the in-app gain there instead.
            PlayerSlider(fraction: Double(player.volume), trackHeight: trackHeight,
                         onChanged: { player.volume = Float($0) },
                         onEnded: { player.volume = Float($0) })
                .frame(height: rowHeight)
            PlayerVolumeIcon(volume: Double(player.volume))
            #endif
        }
        .foregroundStyle(.white.opacity(0.6))
        .frame(height: rowHeight)
    }

    private func desktopRegularLayout(size: CGSize) -> some View {
        iPadRegularLayout(size: size)
    }

    private func compactLayout(size: CGSize) -> some View {
        let width = max(0, min(size.width - 64, 420))
        let artworkDim = max(0, min(width, size.height - 420))
        let metrics = ControlMetrics(width: width)
        let showsContentPanel = showLyricsOnMobile || playlistTrack != nil || iPadPanel != .lyrics
        return VStack(spacing: Theme.Spacing.small) {
            if showsContentPanel {
                singleColumnTrackHeader(width: width)
                playbackContentPanel
                    .environment(\.nowPlayingFlushPanelEdges, true)
                    .environment(\.nowPlayingHeaderSpacing, Theme.Spacing.small)
                    .frame(maxHeight: .infinity)
            } else {
                artworkView(size: artworkDim)
                    .frame(maxHeight: .infinity)
            }
            if !showsContentPanel {
                NowPlayingTrackInfoRow(onOpenDestination: openTrackDestination,
                                       largeMetadata: true, usesPortraitHeaderSizing: true,
                                       movesMoreToDeviceRow: true, showsMoreBesideFavorite: true,
                                       onAddToPlaylist: togglePlaylistPanel)
            }
            NowPlayingScrubber(showsRemainingTime: true, rowHeight: metrics.progressHeight,
                               trackHeight: metrics.trackHeight)
                .frame(width: width)
            PlayerTransportControls(width: width)
            volumeControl(rowHeight: metrics.volumeHeight, trackHeight: metrics.trackHeight)
            HStack {
                CurrentPlaybackDeviceButton(showsName: false)
                Spacer()
                playbackPanelButtons(singleColumn: true)
            }
        }
        .frame(width: width)
        .padding(.top, 34)
        .padding(.bottom, 16)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    // MARK: - Views

    private func artworkView(size: CGFloat, cornerRadius: CGFloat? = nil,
                             swipesTracks: Bool = false) -> some View {
        Group {
            #if os(iOS)
            if swipesTracks, player.currentTrack != nil {
                swipeableArtwork(size: size, cornerRadius: cornerRadius)
            } else {
                tappableArtwork(size: size, cornerRadius: cornerRadius)
            }
            #else
            tappableArtwork(size: size, cornerRadius: cornerRadius)
            #endif
        }
    }

    #if os(iOS)
    private var canSwipeToPrevious: Bool {
        PlaybackAdvancePlan.previousIndex(
            queueCount: player.activeQueue.count, currentIndex: player.currentIndex,
            isFM: player.isFMMode, repeatMode: player.repeatMode) != nil
    }

    private var canSwipeToNext: Bool {
        // No-preview continuations (FM refill, Qishui feed, offline
        // skip) still swipe; waits and the queue end do not.
        player.canAdvanceToNext
    }

    /// Landscape artwork: swipe left/right to skip, tap to minimize now playing.
    private func swipeableArtwork(size: CGFloat, cornerRadius: CGFloat?) -> some View {
        return NowPlayingArtworkSwipe(
            cardWidth: size,
            canGoPrevious: canSwipeToPrevious,
            canGoNext: canSwipeToNext,
            onOpen: { close() },
            onPrevious: { player.previous() },
            onNext: { player.next() },
            offsetModel: artworkSwipeOffset,
            surfaceScale: player.displayIsPlaying ? 1 : 0.95
        ) {
            ArtworkSwipeCardsLayer(
                model: artworkSwipeOffset,
                cardSize: size,
                cornerRadius: cornerRadius ?? min(18, max(6, size * 18 / 340)),
                shadowOpacity: 0.45,
                shadowRadius: 36,
                shadowY: 18,
                neighborBaseScale: player.displayIsPlaying ? 1 : 0.95,
                liveImage: artworkImage,
                liveIdentityKey: player.currentTrack?.identityKey
            ) { displayed, _ in
                artworkSurface(size: size, cornerRadius: cornerRadius, image: displayed)
            }
        }
        .overlay {
            // Button-skip frost over the cover layer; never
            // hit-tests, so the swipe surface below is untouched.
            // The paused 0.95 shrink multiplies inside it.
            ButtonSkipArtworkOverlay(
                model: buttonSkipTransition, cardSize: size,
                cornerRadius: cornerRadius ?? min(18, max(6, size * 18 / 340)),
                shadowOpacity: 0.45, shadowRadius: 36, shadowY: 18,
                baseScale: player.displayIsPlaying ? 1 : 0.95)
                .animation(AppAnimation.bouncy, value: player.displayIsPlaying)
        }
        .accessibilityLabel("收起正在播放")
        .accessibilityHint("左右滑动切换上一首或下一首")
    }
    #endif

    @ViewBuilder
    private func tappableArtwork(size: CGFloat, cornerRadius: CGFloat?) -> some View {
        Button {
            close()
        } label: {
            artworkSurface(size: size, cornerRadius: cornerRadius)
        }
        .buttonStyle(.plain)
        .noFocusRing()
        .accessibilityLabel("收起正在播放")
    }

    private func artworkSurface(size: CGFloat, cornerRadius: CGFloat? = nil,
                                image: PlatformImage? = nil) -> some View {
        Rectangle()
            .fill(.white.opacity(0.06))
            .overlay {
                Image(systemName: "music.note")
                    .font(.system(size: 48, weight: .light))
                    .foregroundStyle(.white.opacity(0.3))
            }
            .overlay {
                if let image = image ?? artworkImage {
                    Image(platformImage: image)
                        .resizable()
                        .aspectRatio(contentMode: .fill)
                        .frame(width: size, height: size)
                        .clipped()
                        .transition(.opacity)
                }
            }
            .modifier(PlayerArtworkFrame(size: size, style: .detail, cornerRadius: cornerRadius))
        .shadow(color: .black.opacity(0.45), radius: 36, y: 18)
        .animation(.easeIn(duration: 0.25), value: artworkImage != nil)
        .scaleEffect(player.displayIsPlaying ? 1 : 0.95)
        .animation(AppAnimation.bouncy, value: player.displayIsPlaying)
    }

    // MARK: - Lyrics column

    @ViewBuilder
    private var lyricsColumn: some View {
        if let lyrics = player.lyrics, !lyrics.isEmpty {
            AppleMusicLyricsColumn(lyrics: lyrics)
                .id(player.currentTrack?.id)
        } else if player.lyrics?.isInstrumental == true {
            VStack(spacing: 10) {
                Image(systemName: "music.quarternote.3")
                    .font(.system(size: 36, weight: .light))
                    .foregroundStyle(.white.opacity(0.4))
                Text("纯音乐，请欣赏")
                    .font(.system(size: 15))
                    .foregroundStyle(.white.opacity(0.6))
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if player.lyrics != nil {
            Text("暂无歌词")
                .foregroundStyle(.white.opacity(0.6))
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            VStack(spacing: Theme.Spacing.control) {
                #if os(iOS)
                if player.lyricsLoadFailed {
                    Text("歌词加载失败")
                        .foregroundStyle(.white.opacity(0.6))
                    Button("重新加载") {
                        Task { await player.loadCurrentLyricsIfNeeded() }
                    }
                    .buttonStyle(.bordered)
                    .tint(.white)
                } else {
                    ProgressView().controlSize(.small).tint(.white)
                }
                #else
                ProgressView().controlSize(.small).tint(.white)
                #endif
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }


}


/// The main lyric line. Renders karaoke-style per-character highlighting from
/// verbatim (`yrc`) timings, driven live by the player, when the line is active
/// and verbatim data exists; otherwise a plain line.
///
/// Whether the line carries furigana is `LyricText`'s decision; the wipe is
/// handed down as per-character opacity so it reads the same either way.
struct LyricMainText: View {
    let line: LyricLine
    let isActive: Bool
    let size: CGFloat
    let weight: Font.Weight
    let verbatim: Bool
    var alignment: NSTextAlignment = .left
    var inactiveOpacity: Double = 0.45

    var body: some View {
        let words = line.words ?? []
        let wordTimed = verbatim && !words.isEmpty
        let karaoke = isActive && wordTimed
        // The same static Core Text typesetting owns row geometry in both
        // modes: SwiftUI's Text may wrap elsewhere, so the line would rewrap
        // when it activates. The resting ink also keeps one color; brightening
        // it while it fades out would flash the unsung words.
        LyricText(
            line: line, size: size, weight: weight,
            color: .white.opacity(isActive && !wordTimed ? 1 : (verbatim ? min(inactiveOpacity, 0.25) : inactiveOpacity)),
            alignment: alignment,
            coreTextLayout: wordTimed
        )
        .opacity(karaoke ? 0 : 1)
        .overlay(alignment: alignment == .right ? .topTrailing : .topLeading) {
            if karaoke {
                ActiveKaraokeLyricText(line: line, words: words, size: size, weight: weight, alignment: alignment)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }
        }
        .accessibilityRepresentation { Text(line.text.isEmpty ? "♪" : line.text) }
    }

    /// One opacity per character of `line.text`: sung characters are bright,
    /// the current one fades in, unsung stay dim.
    static func alphas(for line: LyricLine, words: [LyricWord], at time: TimeInterval) -> [Double] {
        let syllables = words.map {
            LyricSyllable(text: $0.text, startTime: $0.start, endTime: $0.end)
        }
        let timing = TimedLyricTextBuilder.attributes(from: syllables)
        let alphas = timing.map {
            let progress = LyricHighlightRevealProgress.progress(
                playbackTime: time, timing: $0, detectionMode: .character,
                durationThreshold: 0.95)
            return 0.28 + 0.72 * progress
        }
        let joined = words.map(\.text).joined()
        guard joined.count != line.text.count else { return alphas }
        let leading = joined.count - joined.drop(while: \.isWhitespace).count
        return Array(alphas.dropFirst(leading).prefix(line.text.count))
    }
}

private struct ActiveKaraokeLyricText: View {
    let line: LyricLine
    let words: [LyricWord]
    let size: CGFloat
    let weight: Font.Weight
    var alignment: NSTextAlignment = .left
    @EnvironmentObject private var player: PlayerService
    @ObservedObject private var cursor = PlayerService.shared.lyricsCursor
    @ObservedObject private var windowVisibility = MainWindowVisibility.shared
    @ObservedObject private var blurGate = LyricBlurGate.shared
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.nowPlayingLyricsPresented) private var lyricsPresented

    private var allowsAnimation: Bool {
        #if os(iOS)
        // KaraokeLineView suspends on didEnterBackground and resumes on
        // didBecomeActive itself. On iPadOS 16 the scenePhase environment
        // inside the equatable lyric row stays `.background` after returning,
        // which froze the active line's wipe.
        return true
        #else
        // A visible Mac window keeps singing when another app takes focus.
        return scenePhase != .background
        #endif
    }

    var body: some View {
        // Native display-link drawing on iOS too: SwiftUI never receives a
        // playback tick or re-lays out LazyVStack during a karaoke wipe.
        KaraokeLyricLine(
            line: line, words: words, size: size, weight: weight,
            alignment: alignment,
            revision: cursor.seekRevision,
            playing: lyricsPresented && player.isPlaying && windowVisibility.isVisible && allowsAnimation && !blurGate.suppressed
        )
        .padding(-24) // Native drawing reserves room for glow and lifted ascenders.
    }
}

// MARK: - Track info row

private struct NowPlayingTrackInfoRow: View {
    @EnvironmentObject private var player: PlayerService
    @EnvironmentObject private var account: AccountStore
    @Environment(\.playlistPanelSelected) private var playlistPanelSelected
    @ScaledMetric(relativeTo: .title3) private var portraitSubtitleFontSize: CGFloat = 17
    @State private var showAddToPlaylist = false
    let onOpenDestination: (Destination) -> Void
    var metadataOnly = false
    var actionsOnly = false
    var largeMetadata = false
    var usesPortraitHeaderSizing = false
    var usesQueueRowSizing = false
    var movesMoreToDeviceRow = false
    var showsMoreBesideFavorite = false
    var metadataWidth: CGFloat? = nil
    /// Split player: metadata text follows the cover scale (Dynamic Type included).
    var metadataScale: CGFloat? = nil
    var metadataLineSpacing: CGFloat? = nil
    var onAddToPlaylist: (() -> Void)? = nil
    /// When set (iOS artwork pages), title/artist crossfade to the
    /// heading song with swipe progress, in step with the cards.
    var swipeModel: ArtworkSwipeOffsetModel? = nil
    /// When set (iOS artwork pages), title/artist frost through a
    /// button skip in an independent layer over the swipe fade.
    var buttonSkipModel: ButtonSkipTransitionModel? = nil

    private var titleFont: Font {
        if usesQueueRowSizing { return Theme.Typography.body.weight(.medium) }
        if let metadataScale { return .system(size: 17 * metadataScale, weight: .semibold) }
        return usesPortraitHeaderSizing ? .title3.weight(.semibold) : (largeMetadata ? Theme.Typography.cardTitle : Theme.Typography.trackTitle)
    }

    private var subtitleFont: Font {
        if usesQueueRowSizing { return Theme.Typography.secondary }
        if let metadataScale { return .system(size: 15 * metadataScale) }
        return usesPortraitHeaderSizing ? .system(size: portraitSubtitleFontSize) : Theme.Typography.secondary
    }

    var body: some View {
        Group {
            if metadataOnly {
                metadata(alignment: .center, textAlignment: .center)
                    .padding(.horizontal, 48)
            } else if actionsOnly {
                if let track = player.currentTrack {
                    HStack {
                        favoriteButton(for: track)
                        Spacer()
                        NowPlayingTrackMoreMenu(track: track, circleBackgroundDiameter: 34, onOpenDestination: onOpenDestination)
                            .equatable()
                    }
                }
            } else {
                HStack(spacing: Theme.Spacing.small) {
                    metadata(alignment: .leading, textAlignment: .leading)
                        .frame(width: metadataWidth, alignment: .leading)
                        .clipped()
                        .frame(maxWidth: .infinity, alignment: .leading)

                    if let track = player.currentTrack {
                        HStack(spacing: 2) {
                            favoriteButton(for: track)
                            if !movesMoreToDeviceRow || showsMoreBesideFavorite {
                                NowPlayingTrackMoreMenu(track: track, circleBackgroundDiameter: 34, onOpenDestination: onOpenDestination)
                                    .equatable()
                            }
                        }
                    }
                }
            }
        }
        .sheet(isPresented: $showAddToPlaylist) {
            if let track = player.currentTrack {
                AddToPlaylistSheet(track: track)
            }
        }
    }

    private func metadata(
        alignment: HorizontalAlignment,
        textAlignment: TextAlignment
    ) -> some View {
        let trackID = player.currentTrack?.id ?? 0
        let trackName = player.currentTrack?.name ?? ""
        let artistNames = player.currentTrack?.artistNames ?? ""
        let base = Group {
            if let availableWidth = metadataWidth, availableWidth > 0 {
                SyncedMarqueePair(
                    resetKey: "\(trackID)-\(trackName)-\(artistNames)-\(usesQueueRowSizing)",
                    spacing: metadataLineSpacing ?? (usesQueueRowSizing ? Theme.Spacing.tight : 1),
                    alignment: alignment,
                    showsSecondary: player.currentTrack != nil
                ) {
                    Text(trackName)
                        .font(titleFont)
                        .foregroundStyle(.white.opacity(usesQueueRowSizing ? 0.95 : 1))
                        .lineLimit(1)
                } secondary: {
                    if let track = player.currentTrack {
                        NowPlayingTrackDestinationLinks(
                            track: track,
                            font: subtitleFont,
                            color: .white.opacity(usesQueueRowSizing ? 0.55 : 0.62),
                            onOpenDestination: onOpenDestination
                        )
                    }
                }
                .frame(width: availableWidth, alignment: Alignment(horizontal: alignment, vertical: .center))
            } else {
                VStack(alignment: alignment, spacing: metadataLineSpacing ?? (usesPortraitHeaderSizing ? 1 : Theme.Spacing.tight)) {
                    HStack(spacing: 6) {
                        Text(trackName)
                            .font(titleFont)
                            .foregroundStyle(.white)
                            .lineLimit(1)
                    }
                    if let track = player.currentTrack {
                        NowPlayingTrackDestinationLinks(
                            track: track,
                            font: subtitleFont,
                            color: .white.opacity(0.62),
                            onOpenDestination: onOpenDestination
                        )
                    }
                }
            }
        }
        .multilineTextAlignment(textAlignment)
        let content = Group {
            if let swipeModel {
                SwipeMetadataFadeLayer(model: swipeModel, titleFont: titleFont,
                                       subtitleFont: subtitleFont, alignment: alignment,
                                       width: metadataWidth,
                                       lineSpacing: metadataLineSpacing
                                           ?? (usesPortraitHeaderSizing ? 1 : Theme.Spacing.tight)) {
                    base
                }
            } else {
                base
            }
        }
        return Group {
            if let buttonSkipModel {
                ButtonSkipMetadataLayer(
                    model: buttonSkipModel, titleFont: titleFont,
                    subtitleFont: subtitleFont, alignment: alignment,
                    width: metadataWidth,
                    lineSpacing: metadataLineSpacing
                        ?? (usesPortraitHeaderSizing ? 1 : Theme.Spacing.tight)) {
                    content
                }
            } else {
                content
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("immersiveTrackMetadata")
    }

    /// 「收藏」 replaces the separate heart and add-to-playlist buttons; it
    /// opens every playlist of the user's, 「我喜欢」 included.
    private func favoriteButton(for track: Track) -> some View {
        PlayerFavoriteButton(
            track: track, size: 16, weight: .semibold, side: 44, tint: .white,
            isSelected: playlistPanelSelected || showAddToPlaylist,
            circleBackgroundDiameter: 34,
            onOpen: { if let onAddToPlaylist { onAddToPlaylist() } else { showAddToPlaylist = true } }
        )
        .accessibilityIdentifier("iPadAddToPlaylistButton")
    }
}

/// Title/artist fade tied to artwork swipe progress: the live
/// metadata fades fully out before the heading song's fades in,
/// so the two never overlap. The heading artist is plain text during the swipe;
/// the live row's destination links return once it lands. Only this
/// layer observes the swipe model, never the whole row.
private struct SwipeMetadataFadeLayer<Base: View>: View {
    @ObservedObject var model: ArtworkSwipeOffsetModel
    let titleFont: Font
    let subtitleFont: Font
    let alignment: HorizontalAlignment
    let width: CGFloat?
    let lineSpacing: CGFloat
    @ViewBuilder let base: () -> Base

    var body: some View {
        SwipeMetadataFade(offset: model.offset, pageWidth: model.effectivePageWidth,
                          heading: model.headingSnapshot,
                          frozenOutgoing: model.frozen?.current,
                          isSettling: model.frozen != nil,
                          titleFont: titleFont, subtitleFont: subtitleFont,
                          alignment: alignment, width: width,
                          lineSpacing: lineSpacing) {
            base()
        }
    }
}

private struct SwipeMetadataFade<Base: View>: View, Animatable {
    var offset: CGFloat
    let pageWidth: CGFloat
    let heading: ArtworkSwipeSnapshot?
    /// The song being left, frozen at commit. While settling the
    /// live `base` already shows the incoming song, so fading
    /// `base` out over the first half and the heading in over the
    /// second faded the new title out and back in (a fast flick
    /// committed at low progress made it flash twice). The frozen
    /// outgoing snapshot is the one that fades out; `base` stays
    /// hidden (layout only) until the settle lands.
    let frozenOutgoing: ArtworkSwipeSnapshot?
    let isSettling: Bool
    let titleFont: Font
    let subtitleFont: Font
    let alignment: HorizontalAlignment
    let width: CGFloat?
    let lineSpacing: CGFloat
    @ViewBuilder let base: () -> Base

    var animatableData: CGFloat {
        get { offset }
        set { offset = newValue }
    }

    var body: some View {
        let progress = pageWidth > 0 ? min(abs(offset) / pageWidth, 1) : 0
        ZStack(alignment: Alignment(horizontal: alignment, vertical: .center)) {
            // Without a heading snapshot (FM/Qishui continuation)
            // there is nothing to crossfade to: dim slightly with
            // the rubber band instead of fading the title away.
            // With one, the titles never overlap: the outgoing
            // title fades fully out over the first half of the
            // swipe, the incoming one only fades in over the
            // second half (smoothstepped at both ends).
            // Settling toward a known heading: the frozen outgoing
            // title continues the exact fade the finger started
            // (same curve, same progress), so commit changes
            // nothing on screen however fast the flick was. With
            // no frozen outgoing snapshot there is nothing to fade
            // out: `base` already shows the incoming song, so it
            // stays fully up instead of leaving the title blank
            // for the first half of the settle.
            let settlingToHeading = isSettling && heading != nil && frozenOutgoing != nil
            let settlingWithoutFrozen = isSettling && frozenOutgoing == nil
            // Frosted title exchange, same non-overlapping halves
            // as the fade: outgoing blurs out over the first
            // half, incoming blurs in over the second. Radii are
            // quantized to whole points like the button title.
            base()
                .blur(radius: heading == nil || settlingToHeading
                    || settlingWithoutFrozen
                    ? 0 : (Self.smoothstep(progress * 2) * 6).rounded())
                .opacity(Double(settlingToHeading ? 0
                    : settlingWithoutFrozen ? 1
                    : heading == nil
                    ? 1 - progress * 0.35
                    : 1 - Self.smoothstep(progress * 2)))
                .allowsHitTesting(!isSettling
                    && (heading == nil || progress < 0.5))
            if settlingToHeading, let frozenOutgoing, progress < 0.5 {
                snapshotText(frozenOutgoing)
                    .blur(radius: (Self.smoothstep(progress * 2) * 6).rounded())
                    .opacity(Double(1 - Self.smoothstep(progress * 2)))
            }
            if let heading, progress > 0.5, !settlingWithoutFrozen {
                snapshotText(heading)
                    .blur(radius: ((1 - Self.smoothstep(progress * 2 - 1)) * 6).rounded())
                    .opacity(Double(Self.smoothstep(progress * 2 - 1)))
            }
        }
    }

    private func snapshotText(_ snapshot: ArtworkSwipeSnapshot) -> some View {
        VStack(alignment: alignment, spacing: lineSpacing) {
            Text(snapshot.title)
                .font(titleFont)
                .foregroundStyle(.white)
                .lineLimit(1)
            Text(snapshot.artist)
                .font(subtitleFont)
                .foregroundStyle(.white.opacity(0.62))
                .lineLimit(1)
        }
        .frame(width: width, alignment: Alignment(horizontal: alignment, vertical: .center))
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    private static func smoothstep(_ value: CGFloat) -> CGFloat {
        let clamped = min(max(value, 0), 1)
        return clamped * clamped * (3 - 2 * clamped)
    }
}

struct NowPlayingTrackMoreMenu: View, Equatable {
    // Do NOT observe `PlayerService` via `@EnvironmentObject` here: playback and
    // lyric ticks would invalidate this view while the iOS `UIMenu` is open,
    // causing UIKit to rebuild the menu, jump back to the top, and drop taps on
    // items like "下载…".
    private var player: PlayerService { .shared }
    let track: Track
    var tint: Color = .white
    var accessibilityID = "immersiveMoreMenu"
    var showsLyricsAdjustment = true
    var showsPlaybackControls = false
    var showsPlaybackPanels = false
    var usesPortraitStyle = true
    var compactButtonSize: CGFloat? = nil
    var circleBackgroundDiameter: CGFloat? = nil
    var onAddToPlaylist: (() -> Void)? = nil
    var onOpenDestination: ((Destination) -> Void)? = nil

    #if os(macOS)
    @EnvironmentObject private var settings: SettingsManager
    @State private var showsMorePopover = false
    #endif

    static func == (lhs: NowPlayingTrackMoreMenu, rhs: NowPlayingTrackMoreMenu) -> Bool {
        lhs.track.id == rhs.track.id
            && lhs.track.name == rhs.track.name
            && lhs.track.provider == rhs.track.provider
            && lhs.track.album.id == rhs.track.album.id
            && lhs.tint == rhs.tint
            && lhs.accessibilityID == rhs.accessibilityID
            && lhs.showsLyricsAdjustment == rhs.showsLyricsAdjustment
            && lhs.showsPlaybackControls == rhs.showsPlaybackControls
            && lhs.showsPlaybackPanels == rhs.showsPlaybackPanels
            && lhs.usesPortraitStyle == rhs.usesPortraitStyle
            && lhs.compactButtonSize == rhs.compactButtonSize
            && lhs.circleBackgroundDiameter == rhs.circleBackgroundDiameter
    }

    var body: some View {
        menu
    }

    @ViewBuilder
    private var menu: some View {
        #if os(macOS)
        Button { showsMorePopover.toggle() } label: {
            moreButtonLabel
        }
        .buttonStyle(.pressable)
        .popover(isPresented: $showsMorePopover, arrowEdge: .bottom) {
            VStack(alignment: .leading, spacing: 8) {
                if showsPlaybackPanels {
                    Button {
                        player.activePanel = player.activePanel == .lyrics ? nil : .lyrics
                        showsMorePopover = false
                    } label: { Label("歌词", systemImage: "quote.bubble") }
                    Button {
                        settings.showDesktopLyrics.toggle()
                        showsMorePopover = false
                    } label: { Label("桌面歌词", systemImage: "inset.filled.bottomthird.square") }
                    Button {
                        player.activePanel = player.activePanel == .queue ? nil : .queue
                        showsMorePopover = false
                    } label: { Label("播放列表", systemImage: "list.bullet") }
                    .disabled(player.isFMMode)
                    Divider()
                }
                menuContents
            }
            .padding(12)
            .frame(width: 286)
            .buttonStyle(LyricsMoreMenuRowStyle())
            // Submenus reuse the row button style so they match the other rows.
            .menuStyle(.button)
            .menuIndicator(.hidden)
            .labelStyle(.titleAndIcon)
        }
        .accessibilityLabel("更多操作")
        .accessibilityIdentifier(accessibilityID)
        #else
        Menu {
            menuContents
        } label: {
            moreButtonLabel
        }
        .menuOrder(.fixed)
        .tint(.white)
        .preferredColorScheme(.dark)
        .buttonStyle(.pressable)
        .frame(width: 44, height: 44)
        .contentShape(Rectangle())
        .accessibilityLabel("更多操作")
        .accessibilityIdentifier(accessibilityID)
        #endif
    }

    private var moreButtonLabel: some View {
        let side = circleBackgroundDiameter != nil ? 44 : (compactButtonSize ?? (usesPortraitStyle ? 40 : 44))
        return Image(systemName: "ellipsis")
            .font(circleBackgroundDiameter != nil
                  ? .system(size: 16, weight: .semibold)
                  : (compactButtonSize != nil
                     ? .system(size: 16.5, weight: .semibold)
                     : (usesPortraitStyle ? .title3.weight(.semibold) : .system(size: 22, weight: .medium))))
            .foregroundStyle(tint)
            .frame(width: side, height: side)
            .background {
                if let diameter = circleBackgroundDiameter {
                    Circle()
                        .fill(.white.opacity(0.16))
                        .frame(width: diameter, height: diameter)
                }
            }
            .contentShape(Circle())
    }

    @ViewBuilder
    private var menuContents: some View {
        if usesPortraitStyle {
            portraitMenuContents
        } else {
            standardMenuContents
        }
    }

    @ViewBuilder
    private var portraitMenuContents: some View {
        if showsPlaybackControls {
            playbackControls
            Divider()
        }
        LyricsSourceMenu()
        if showsLyricsAdjustment {
            lyricsTimingControls
        }
        #if os(iOS)
        Divider()
        SleepTimerMenu(player: player)
        #else
        Divider()
        #endif
        StudioPresetMenu()
        // Cloud tracks have no download row; keep its dividers
        // with it so the menu never shows two in a row.
        if track.platformSong?.kugou?.cloud == nil {
            Divider()
            TrackDownloadActions(track: track, showsIcons: true, inlineSources: true,
                                 onOpenDestination: onOpenDestination)
        }
        Divider()
        if track.album.id != 0 {
            let album = track.album
            Button { onOpenDestination?(.album(album.id)) } label: {
                Label("查看专辑", systemImage: "music.note.list")
            }
        }
        let validArtists = track.artists.filter { $0.id != 0 }
        if validArtists.count == 1, let artist = validArtists.first {
            Button { onOpenDestination?(.artist(artist.id)) } label: {
                Label("查看歌手", systemImage: "music.mic")
            }
        } else if !validArtists.isEmpty {
            Menu {
                ForEach(validArtists) { artist in
                    Button(artist.name) { onOpenDestination?(.artist(artist.id)) }
                }
            } label: { Label("查看歌手", systemImage: "music.mic") }
        }
    }

    @ViewBuilder
    private var standardMenuContents: some View {
        if showsPlaybackControls {
            playbackControls
            Divider()
        }
        if let onAddToPlaylist {
            Button {
                #if os(macOS)
                showsMorePopover = false
                #endif
                onAddToPlaylist()
            } label: {
                Label("添加到歌单", systemImage: "text.badge.plus")
            }
        }
        // Same 音效预设 + download submenus as the portrait menu:
        // the standard menu (iPad split / desktop popover) must
        // not fall back to the sheet picker or lose Studio.
        StudioPresetMenu()
        TrackDownloadActions(track: track, showsIcons: true, inlineSources: true,
                             onOpenDestination: onOpenDestination)
        Divider()
        Button {
            Platform.copyToPasteboard(string: track.musicShareURL?.absoluteString ?? "")
            ToastCenter.shared.show(String(localized: "链接已复制"))
            #if os(macOS)
            showsMorePopover = false
            #endif
        } label: {
            Label("复制链接", systemImage: "link")
        }

        Divider()
        LyricsSourceMenu()
        if showsLyricsAdjustment {
            Divider()
            lyricsTimingControls
        }
        #if os(iOS)
        if !showsLyricsAdjustment {
            Divider()
        }
        SleepTimerMenu(player: player)
        #endif
    }

    @ViewBuilder
    private var playbackControls: some View {
        if player.isFMMode {
            Button { player.fmTrash() } label: {
                Label("不喜欢，换一首", systemImage: "trash")
            }
        } else {
            #if os(macOS)
            Button { player.cycleQueueOrder() } label: {
                Label(player.queueOrder.controlHelp, systemImage: player.queueOrder.symbolName)
            }
            #else
            Toggle(isOn: Binding(get: { player.shuffleEnabled }, set: { _ in player.toggleShuffle() })) {
                Label("随机播放", systemImage: "shuffle")
            }
            #endif
            Button { player.cycleRepeatMode() } label: {
                Label(player.repeatMode == .one ? "单曲循环" : (player.repeatMode == .off ? "循环关闭" : "列表循环"),
                      systemImage: player.repeatMode == .one ? "repeat.1" : "repeat")
            }
        }
        #if os(iOS)
        Button {
            player.activePanel = player.activePanel == .queue ? nil : .queue
        } label: {
            Label("播放列表", systemImage: "list.bullet")
        }
        .disabled(player.isFMMode)
        #endif
    }

    @ViewBuilder
    private var lyricsTimingControls: some View {
        #if os(iOS)
        if #available(iOS 16.4, *) {
            lyricsTimingButtons.menuActionDismissBehavior(.disabled)
        } else {
            lyricsTimingButtons
        }
        #else
        VStack(alignment: .leading, spacing: 10) {
            Text("歌词时间调节")
                .font(.caption)
                .foregroundStyle(.secondary)
            HStack(spacing: 6) {
                timingButton("-0.2s", symbol: "arrow.left") {
                    player.adjustLyricsTiming(by: -2)
                }
                timingButton("还原", symbol: "arrow.counterclockwise") {
                    player.setLyricsTiming(steps: 0)
                }
                timingButton("+0.2s", symbol: "arrow.right") {
                    player.adjustLyricsTiming(by: 2)
                }
            }
        }
        .padding(.vertical, 4)
        .disabled(player.lyrics?.isEmpty != false || player.currentTrack?.id != track.id)
        #endif
    }

    #if os(macOS)
    private func timingButton(_ title: LocalizedStringKey, symbol: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            VStack(spacing: 7) {
                Image(systemName: symbol)
                    .font(.system(size: 21, weight: .medium))
                    .frame(height: 25)
                Text(title)
                    .font(.system(size: 11))
                    .lineLimit(1)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 10)
            .contentShape(RoundedRectangle(cornerRadius: 8))
        }
        .buttonStyle(.plain)
        .background(.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 8))
        .accessibilityLabel(title)
    }
    #endif

    #if os(iOS)
    private var lyricsTimingButtons: some View {
        ControlGroup {
            Button {
                player.adjustLyricsTiming(by: -2)
            } label: {
                lyricsTimingLabel("-0.2s", image: "LyricsTimingEarlier")
            }
            .accessibilityLabel("歌词快了，延后零点二秒")

            Button {
                player.setLyricsTiming(steps: 0)
            } label: {
                lyricsTimingLabel("还原", image: "LyricsTimingReset")
            }
            .accessibilityLabel("还原歌词时间")

            Button {
                player.adjustLyricsTiming(by: 2)
            } label: {
                lyricsTimingLabel("+0.2s", image: "LyricsTimingLater")
            }
            .accessibilityLabel("歌词慢了，提前零点二秒")
        }
        .disabled(player.lyrics?.isEmpty != false || player.currentTrack?.id != track.id)
    }

    private func lyricsTimingLabel(_ title: String, image: String) -> some View {
        Label {
            Text(title)
                .font(.system(size: 12))
        } icon: {
            Image(image)
                .renderingMode(.template)
                .resizable()
                .scaledToFit()
                .frame(width: 20, height: 20)
                .foregroundStyle(.white)
        }
    }
    #endif

}


#if os(macOS)
struct LyricsMoreMenuRowStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 8)
            .padding(.vertical, 7)
            .contentShape(RoundedRectangle(cornerRadius: 6))
            .background(configuration.isPressed ? Color.primary.opacity(0.1) : .clear,
                        in: RoundedRectangle(cornerRadius: 6))
    }
}
#endif

// MARK: - Scrubber (white-on-dark variant)

/// What the scrubber's refresh task depends on; a change restarts it.
private struct ScrubberTick: Equatable {
    var interval: TimeInterval
    var running: Bool
}

struct NowPlayingScrubber: View {
    var showsRemainingTime = false
    var rowHeight: CGFloat = 44
    var trackHeight: CGFloat = NowPlayingSliderStyle.trackHeight
    var tint: Color = .white
    var showsQualityControl = true
    var alignsWithTrackSummary = false
    var onQualityPopoverChanged: ((Bool) -> Void)? = nil
    @EnvironmentObject private var player: PlayerService
    @ObservedObject private var clock = PlayerService.shared.clock
    @ObservedObject private var cacheProgress = PlayerService.shared.cacheProgress
    @ObservedObject private var windowVisibility = MainWindowVisibility.shared
    @ObservedObject private var blurGate = LyricBlurGate.shared
    @Environment(\.scenePhase) private var scenePhase

    @State private var isDragging = false
    @State private var dragProgress: Double = 0
    @State private var dragDuration: TimeInterval = 0
    @State private var dragTrackID: Int?
    @State private var cancelledDuringGesture = false
    @State private var tick: UInt = 0
    /// The quality badge's drawn capsule in the row; `.null` when hidden.
    @State private var qualityBadgeFrame: CGRect = .null

    private var updatesContinuously: Bool {
        player.isPlaying && !player.isBuffering && !isDragging && !blurGate.suppressed
            && windowVisibility.isVisible && scenePhase != .background
    }

    var body: some View {
        // Read the engine clock without publishing per-frame playback updates
        // to the rest of the player; see `refreshInterval(width:)` for the rate.
        // No TimelineView: on macOS a running one, whatever its schedule, kept
        // the hosting view re-laying out the whole window on every display
        // frame for as long as music played. A sleeping task bumps `tick`, and
        // reading it here re-runs this body, which samples the live clock.
        let _ = tick
        GeometryReader { geo in
            let interval = refreshInterval(width: geo.size.width)
            let duration = isDragging ? dragDuration : player.duration
            let position = isDragging ? dragProgress : player.livePlaybackTime
            let elapsed = position.isFinite ? max(position, 0) : clock.progress
            let fraction = duration.isFinite && duration > 0 ? min(elapsed / duration, 1) : 0
            scrubber(fraction: fraction, elapsed: elapsed, size: geo.size)
                #if os(iOS)
                // iOS 16: a finger's ~30pt contact radius on the quality badge
                // reaches the seek bar right above it, so the touch lands on
                // the slider (which ignores touches starting outside it) and
                // the badge's Button never fires; a Pencil tap still works.
                // This row is not on the badge's hit path, so when the badge
                // takes the tap itself (Pencil, iOS 17+) this does not run.
                // Only a tap whose point is on the drawn badge counts.
                .contentShape(Rectangle())
                .simultaneousGesture(SpatialTapGesture(coordinateSpace: .named(NowPlayingQualityControl.rowSpace)).onEnded { value in
                    guard showsQualityControl, qualityBadgeFrame.contains(value.location) else { return }
                    NowPlayingQualityControl.open(player: player)
                })
                #endif
                .task(id: ScrubberTick(interval: interval, running: updatesContinuously)) {
                    guard updatesContinuously else { return }
                    while !Task.isCancelled {
                        try? await Task.sleep(for: .seconds(interval))
                        guard !Task.isCancelled else { return }
                        self.tick &+= 1
                    }
                }
        }
        .frame(height: rowHeight)
        // Keep quality controls outside the seek gesture's subtree.
        .overlay(alignment: .bottom) {
            if showsQualityControl {
                NowPlayingQualityControl(
                    visibleFrame: $qualityBadgeFrame,
                    onPopoverPresentationChanged: onQualityPopoverChanged
                )
                    .frame(width: NowPlayingQualityControl.slotSize.width,
                           height: NowPlayingQualityControl.slotSize.height)
            }
        }
        .coordinateSpace(name: NowPlayingQualityControl.rowSpace)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("nowPlayingProgress")
        .onChange(of: player.currentTrack?.id) { _ in
            if isDragging {
                cancelledDuringGesture = true
                cancelScrubbing()
            }
        }
        .onDisappear { cancelScrubbing() }
    }

    private var streamingCacheProgress: Double? {
        guard player.localAudioPlaybackKind == nil,
              let progress = cacheProgress.fraction,
              progress > 0, progress < 1 else {
            return nil
        }
        return progress
    }

    private func scrubber(fraction: Double, elapsed: TimeInterval, size: CGSize) -> some View {
        VStack(spacing: 5) {
            PlayerSlider(fraction: fraction, bufferedFraction: streamingCacheProgress,
                         fillColor: tint,
                         bufferedColor: tint.opacity(0.32),
                         trackColor: tint.opacity(NowPlayingSliderStyle.trackOpacity),
                         trackHeight: trackHeight, onChanged: { value in
                guard !cancelledDuringGesture else { return }
                if !isDragging {
                    guard player.duration.isFinite, player.duration > 0 else { return }
                    dragDuration = player.duration
                    dragTrackID = player.currentTrack?.id
                    isDragging = true
                    player.isScrubbing = true
                }
                guard dragTrackID == player.currentTrack?.id else {
                    cancelledDuringGesture = true
                    cancelScrubbing()
                    return
                }
                dragProgress = value * dragDuration
            }, onEnded: { value in
                if isDragging, dragTrackID == player.currentTrack?.id {
                    player.seek(to: value * dragDuration)
                }
                cancelScrubbing()
                cancelledDuringGesture = false
            }, onCancelled: {
                cancelScrubbing()
                cancelledDuringGesture = false
            })
            .frame(height: 24)
            // The dock title is centered 9.5pt above the summary's midpoint.
            .offset(y: alignsWithTrackSummary ? -(16 + 3) / 2 : 0)

            if !alignsWithTrackSummary {
                timeLabels(elapsed: elapsed)
            }
        }
        .frame(width: size.width, height: size.height)
        .overlay {
            if alignsWithTrackSummary {
                // Match the dock's 18pt title + 3pt gap above its 16pt artist line.
                timeLabels(elapsed: elapsed).offset(y: (18 + 3) / 2)
            }
        }
    }

    /// Steps the fill about half a point (a pixel on Retina) at a time: a
    /// four-minute song on a 400 pt bar moves under 2 pt a second, so a fixed
    /// 30 Hz spent most ticks re-rendering and re-laying out the window for no
    /// visible change. Never slower than the time labels need, never faster
    /// than 30 Hz.
    private func refreshInterval(width: CGFloat) -> TimeInterval {
        let duration = player.duration
        guard duration.isFinite, duration > 0, width > 0 else { return 1.0 / 30 }
        return min(max(duration / Double(width) * 0.5, 1.0 / 30), 0.25)
    }

    private func timeLabels(elapsed: TimeInterval) -> some View {
        HStack {
            Text(Formatters.duration(elapsed))
                .accessibilityIdentifier("nowPlayingElapsedTime")
            Spacer()
            if showsRemainingTime {
                Text("−" + Formatters.duration(max(0, player.duration - elapsed)))
                    .accessibilityIdentifier("nowPlayingRemainingTime")
            } else {
                Text(Formatters.duration(player.duration))
            }
        }
        .font(Theme.Typography.caption.monospacedDigit())
        .foregroundStyle(tint.opacity(0.55))
    }

    private func cancelScrubbing() {
        guard isDragging else { return }
        isDragging = false
        dragTrackID = nil
        dragDuration = 0
        player.isScrubbing = false
    }


}

// MARK: - Mini lyrics (compact now-playing)



/// Lyrics sources in the … menu, as a native nested submenu:
/// the system presents it (wider capsule, right-aligned) with
/// no custom positioning. Shared by the iPad/iPhone detail
/// controls and the desktop detail menu.
///
/// It must not observe `PlayerService`/`PluginManager` directly:
/// playback and lyric ticks publish constantly, and each publish
/// rebuilt the open `UIMenu`, collapsing the expanded submenu
/// back to its row (the same hazard `NowPlayingTrackMoreMenu`
/// avoids). `LyricsSourceMenuModel` republishes only when a
/// lyrics-source field actually changes.
private struct LyricsSourceMenu: View {
    @ObservedObject private var model = LyricsSourceMenuModel.shared

    var body: some View {
        Menu {
            ForEach(model.currentSources) { source in
                Button {
                    Task { await PlayerService.shared.selectLyricsSource(source) }
                } label: {
                    if source == model.snapshot.selected {
                        Label(source.title, systemImage: "checkmark")
                    } else {
                        Text(source.title)
                    }
                }
                .disabled(model.snapshot.withoutLyrics.contains(source))
            }
            // Always present: the title row appearing when a parse
            // lands changed the row count and rebuilt the open
            // menu, collapsing this expanded submenu.
            Divider()
            Text(model.currentTitle.isEmpty ? "当前：—" : model.currentTitle)
        } label: {
            Label("歌词来源", systemImage: "quote.bubble")
        }
        .disabled(!model.snapshot.hasTrack)
        .accessibilityIdentifier("lyricsSourceMenu")
    }
}

/// Deduplicated lyrics-source state for `LyricsSourceMenu`:
/// subscribes only to the fields the submenu shows and publishes
/// only when the structural snapshot changes, so an expanded
/// submenu is never rebuilt by playback ticks or by a lyrics
/// parse landing. The 当前 title is kept outside the published
/// snapshot for exactly that reason: a parse finishing (interim
/// then final, format settling, loading flipping) changed only
/// the title, and publishing it rebuilt the open menu and
/// collapsed the expanded submenu. It — and the source list,
/// which a parse can append the resolved source to — updates
/// silently and is read fresh whenever the menu is presented
/// or the snapshot does publish.
@MainActor
private final class LyricsSourceMenuModel: ObservableObject {
    static let shared = LyricsSourceMenuModel()

    struct Snapshot: Equatable {
        var selected: LyricsSource = .automatic
        var withoutLyrics: Set<LyricsSource> = []
        var hasTrack = false
    }

    @Published private(set) var snapshot = Snapshot()
    private(set) var currentSources: [LyricsSource] = []
    private(set) var currentTitle = ""
    private var subscriptions: [AnyCancellable] = []

    private init() {
        snapshot = Self.makeSnapshot()
        currentSources = Self.makeSources()
        currentTitle = Self.makeTitle()
        let player = PlayerService.shared
        // `@Published` sends before the value is stored, so hop a
        // turn before re-reading the fields. No `$lyrics`: the
        // parse itself changes only the title, which the
        // resolved/loading flips after it already refresh.
        let refresh: () -> Void = { [weak self] in
            DispatchQueue.main.async { self?.refresh() }
        }
        subscriptions = [
            player.$currentTrack.sink { _ in refresh() },
            player.$lyricsSource.sink { _ in refresh() },
            player.$resolvedLyricsSource.sink { _ in refresh() },
            player.$lyricsSourcesWithoutLyrics.sink { _ in refresh() },
            player.$lyricsSourceLoading.sink { _ in refresh() },
            PluginManager.shared.$lyricProviders.sink { _ in refresh() },
        ]
    }

    private func refresh() {
        currentSources = Self.makeSources()
        currentTitle = Self.makeTitle()
        let next = Self.makeSnapshot()
        if next != snapshot { snapshot = next }
    }

    private static func makeSnapshot() -> Snapshot {
        let player = PlayerService.shared
        var snapshot = Snapshot()
        snapshot.selected = player.lyricsSource
        snapshot.withoutLyrics = player.lyricsSourcesWithoutLyrics
        snapshot.hasTrack = player.currentTrack != nil
        return snapshot
    }

    private static func makeSources() -> [LyricsSource] {
        let player = PlayerService.shared
        return LyricsSource.menuSources(
            including: [player.lyricsSource, player.resolvedLyricsSource].compactMap { $0 })
    }

    private static func makeTitle() -> String {
        let player = PlayerService.shared
        let mode = LyricsSource.saved(for: player.currentTrack?.id ?? 0)
        if mode == .automatic && player.lyricsSourceLoading {
            return "自动优选中…"
        }
        guard let source = player.resolvedLyricsSource else { return "" }
        let wordTimed = player.lyrics?.lines.contains { ($0.words?.count ?? 0) > 1 } == true
        let format = player.lyrics?.isInstrumental == true ? "纯音乐" : (wordTimed ? "逐字歌词" : "逐行歌词")
        return "当前：\(source.title) · \(format)"
    }
}

/// Studio 调音 presets in the … menu, as a native nested
/// submenu exactly like `LyricsSourceMenu`: the system presents
/// it and scrolls the long preset list within the menu's
/// height. The row shows no current preset name, only the
/// chevron; the current preset is checkmarked inside. Picking
/// a preset enables Studio tuning with it (关闭 disables it);
/// both persist through `StudioTuningController`, the same
/// state Settings → 通用 edits.
private struct StudioPresetMenu: View {
    // Deduplicated snapshot, not the controller: its `custom`
    // publishes on every settings-slider edit, and each publish
    // rebuilt the open menu and collapsed this submenu.
    @ObservedObject private var model = StudioPresetMenuModel.shared
    private var controller: StudioTuningController { .shared }

    /// Grouped once, as in `StudioTuningSettingsSection`.
    private static let groupedPresets: [(category: AudioEffectCategory, presets: [AudioEffectPreset])] =
        AudioEffectCategory.allCases.filter { $0 != .custom }.map { category in
            (category, AudioEffectPreset.builtInPresets.filter { $0.category == category })
        }

    /// The preset a checkmark belongs on while tuning is enabled; an
    /// unknown saved id falls back to flat, as `controller.preset` does.
    private var checkedPresetID: String? { model.snapshot.checkedPresetID }

    var body: some View {
        Menu {
            Button {
                controller.enabled = false
            } label: {
                presetLabel("关闭", checked: !model.snapshot.enabled)
            }
            Divider()
            presetButton(id: AudioEffectPreset.flat.id, name: AudioEffectPreset.flat.name)
            ForEach(Self.groupedPresets, id: \.category) { group in
                Section {
                    ForEach(group.presets) { preset in
                        presetButton(id: preset.id, name: preset.name)
                    }
                } header: {
                    Text(group.category.rawValue)
                }
            }
            Divider()
            presetButton(id: StudioTuningController.customID, name: "自定义")
        } label: {
            Label("音效预设", systemImage: "slider.horizontal.3")
        }
        .accessibilityIdentifier("studioPresetMenu")
    }

    private func presetButton(id: String, name: String) -> some View {
        Button {
            // Preset first, then enable, so the broadcast on enabling
            // already carries the picked preset.
            if controller.presetID != id { controller.presetID = id }
            if !controller.enabled { controller.enabled = true }
        } label: {
            presetLabel(name, checked: checkedPresetID == id)
        }
    }

    @ViewBuilder
    private func presetLabel(_ name: String, checked: Bool) -> some View {
        if checked {
            Label(name, systemImage: "checkmark")
        } else {
            Text(name)
        }
    }
}

/// Deduplicated preset state for `StudioPresetMenu`: subscribes
/// only to the two fields the submenu shows and publishes only
/// when the visible snapshot changes.
@MainActor
private final class StudioPresetMenuModel: ObservableObject {
    static let shared = StudioPresetMenuModel()

    struct Snapshot: Equatable {
        var enabled = false
        /// The preset a checkmark belongs on while tuning is
        /// enabled; an unknown saved id falls back to flat, as
        /// `StudioTuningController.preset` does.
        var checkedPresetID: String?
    }

    @Published private(set) var snapshot = Snapshot()
    private var subscriptions: [AnyCancellable] = []

    private init() {
        snapshot = Self.makeSnapshot()
        let controller = StudioTuningController.shared
        // `@Published` sends before the value is stored, so hop a
        // turn before re-reading the fields.
        let refresh: () -> Void = { [weak self] in
            DispatchQueue.main.async { self?.refresh() }
        }
        subscriptions = [
            controller.$enabled.sink { _ in refresh() },
            controller.$presetID.sink { _ in refresh() },
        ]
    }

    private func refresh() {
        let next = Self.makeSnapshot()
        if next != snapshot { snapshot = next }
    }

    private static func makeSnapshot() -> Snapshot {
        let controller = StudioTuningController.shared
        var snapshot = Snapshot(enabled: controller.enabled)
        if controller.enabled {
            snapshot.checkedPresetID =
                controller.presetID == StudioTuningController.customID
                || controller.presetID == AudioEffectPreset.flat.id
                || AudioEffectPreset.builtInPresets.contains { $0.id == controller.presetID }
                ? controller.presetID
                : AudioEffectPreset.flat.id
        }
        return snapshot
    }
}

#if os(iOS)
private struct PortraitControlsHeightKey: PreferenceKey {
    static let defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        value = max(value, nextValue())
    }
}
#endif

enum NowPlayingContentPage: Equatable {
    case lyrics, queue, comments
    case playlist(Track)
}

private struct PlaylistPanelSelectedKey: EnvironmentKey {
    static let defaultValue = false
}

private extension EnvironmentValues {
    var playlistPanelSelected: Bool {
        get { self[PlaylistPanelSelectedKey.self] }
        set { self[PlaylistPanelSelectedKey.self] = newValue }
    }
}

#if os(macOS)
/// The player's top handle: click to close, or drag down to pull the player
/// away and release past the threshold to close it.
private struct DesktopPlayerHandle: View {
    let close: () -> Void
    @Environment(\.desktopNowPlayingDrag) private var drag
    @State private var isDragging = false
    @State private var isHovering = false

    var body: some View {
        Capsule().fill(.white.opacity(isDragging || isHovering ? 0.6 : 0.38))
            .frame(width: 44, height: NowPlayingSplitGeometry.handleHeight)
            .frame(width: 120, height: 24, alignment: .top)
            .contentShape(Rectangle())
            .animation(.easeOut(duration: 0.15), value: isDragging || isHovering)
            .onHover { isHovering = $0 }
            .gesture(
                // Global space: the surface moves under the pointer while dragging.
                DragGesture(minimumDistance: 0, coordinateSpace: .global)
                    .onChanged { value in
                        let moved = abs(value.translation.height) > 3 || abs(value.translation.width) > 3
                        guard isDragging || moved else { return }
                        isDragging = true
                        drag?.changed(value.translation.height)
                    }
                    .onEnded { value in
                        guard isDragging else {
                            close()
                            return
                        }
                        isDragging = false
                        let shouldClose = drag?.ended(value.translation.height,
                                                      value.predictedEndTranslation.height) ?? false
                        if shouldClose { close() }
                    }
            )
            .accessibilityElement()
            .accessibilityLabel("收起播放页")
            .accessibilityHint("向下拖动或点按以收起")
            .accessibilityAddTraits(.isButton)
            .accessibilityAction { close() }
    }
}
#endif

#if DEBUG
#Preview("正在播放") {
    let player = PlayerService.shared
    let _ = player.configurePreviewIfNeeded()
    #if os(macOS)
    NowPlayingView(onOpenDestination: { _ in }, backgroundColorScheme: .dark)
        .environmentObject(player)
        .environmentObject(AccountStore.shared)
        .environmentObject(SettingsManager.shared)
        .environmentObject(ToastCenter.shared)
        .environmentObject(NowPlayingArtworkStore())
        .tint(Theme.accent)
        .frame(width: 1000, height: 680)
    #else
    NowPlayingView(onOpenDestination: { _ in }, backgroundColorScheme: .dark)
        .environmentObject(player)
        .environmentObject(AccountStore.shared)
        .environmentObject(SettingsManager.shared)
        .environmentObject(ToastCenter.shared)
        .environmentObject(NowPlayingArtworkStore())
        .tint(Theme.accent)
    #endif
}
#endif

#if os(iOS)
/// The shared portrait cover, observing only the swipe offset model so a
/// finger drag redraws this cover alone, not the whole player page.
/// On the artwork page it is the center card of the paging trio; as
/// the lyrics header it stays a single small cover. The motion cover
/// takes over the page at rest — the still cards fade in with swipe
/// progress (see `ArtworkSwipeCards.motionCoverReady`).
private struct PortraitSwipeableArtwork: View {
    @ObservedObject var model: ArtworkSwipeOffsetModel
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let image: PlatformImage?
    let identityKey: String?
    let isArtworkPage: Bool
    let isPlaying: Bool
    let cardWidth: CGFloat
    let motionReady: Bool
    var suppressStill: Bool = false
    var previousMotionKnown: Bool = false
    var nextMotionKnown: Bool = false
    var stillOverrideProgress: Double? = nil
    var stillOverrideFadesOut: Bool = false
    var headingRevealFraction: Double = 0

    var body: some View {
        if isArtworkPage {
            // Paused shrink is transform-only: current and neighbour
            // cards scale to 0.74 around their own centers (offsets
            // and page spacing untouched, so swipe geometry is the
            // same as the old layout shrink), and the shadow keeps
            // a static radius/offset — only its opacity eases, so
            // no per-frame shadow re-blur. The radius/offset scale
            // with the card, landing softer than the old paused
            // 14/8 while the opacity still lightens to 0.18.
            ArtworkSwipeCardsLayer(
                model: model,
                cardSize: cardWidth,
                cornerRadius: 12,
                shadowOpacity: isPlaying ? 0.34 : 0.18,
                shadowRadius: 26,
                shadowY: 15,
                neighborBaseScale: isPlaying ? 1 : 0.74,
                currentBaseScale: isPlaying ? 1 : 0.74,
                motionCoverReady: motionReady,
                stillSuppressed: suppressStill,
                previousMotionKnown: previousMotionKnown,
                nextMotionKnown: nextMotionKnown,
                stillOverrideProgress: stillOverrideProgress,
                stillOverrideFadesOut: stillOverrideFadesOut,
                headingRevealFraction: headingRevealFraction,
                liveImage: image,
                liveIdentityKey: identityKey
            ) { displayed, followsFrozen in
                // A live mount handed back by a settled swipe lands
                // with a gentler bounce; a fresh page entry keeps
                // the default pop.
                NowPlayingPortraitArtwork(image: displayed, isArtworkPage: true,
                                          isPlaying: isPlaying,
                                          mountBouncePeak: followsFrozen ? 1.02 : nil)
            }
            .animation(.easeInOut(duration: 0.35), value: motionReady || suppressStill)
            .animation(reduceMotion ? nil : PortraitPageMotion.playPauseScale,
                       value: isPlaying)
        } else {
            NowPlayingPortraitArtwork(image: image, isArtworkPage: false,
                                      isPlaying: isPlaying)
        }
    }
}
#endif
