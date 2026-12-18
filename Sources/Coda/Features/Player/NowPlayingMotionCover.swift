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
///
/// Presentation is a small state machine so every skip kind crosses
/// through frosted glass instead of hard-swapping a single player:
///
/// - dynamic -> dynamic (known): the outgoing video is retained as
///   its own layer, frost rises over it while the incoming video
///   prerolls hidden, and only its first frame starts the crossing
///   (incoming fades in behind the clearing frost, outgoing fades
///   out under it, then the old layer is removed).
/// - static -> known dynamic: no still square is revealed; frost
///   holds over the previous page (the caller also holds the fluid
///   background) until the first frame, then the same crossing.
/// - unknown -> found dynamic: the still cover shows first; the
///   video prerolls hidden and only once its first frame is ready
///   does the takeover frost the still cover away over it. The
///   download is cached, so the next visit is the known path.
/// - dynamic -> static / failure / timeout: frost rises over the
///   outgoing video, then clears onto the still cover, which fades
///   in with the reveal instead of popping over the video.
///
/// `frostStrength` and `revealProgress` are the only animated
/// values; layer opacities, the incoming scale/shift cue and the
/// still card's takeover fade all derive from them, so button and
/// swipe skips share one reveal and neither can jump at handover.
@MainActor
final class MotionCoverModel: ObservableObject {
    /// Static square -> dynamic cover exchange. Slightly longer
    /// than the 0.55 release onto a still cover so the square
    /// visibly dissolves through the frost instead of reading
    /// as a direct swap, without holding the page up.
    static let crossingDuration = 0.68
    static let takeoverDuration = 0.75
    static let releaseDuration = 0.55

    enum Phase: Equatable {
        /// Settled: the cover (if any) simply owns the page.
        case idle
        /// Known incoming video still prerolling under rising frost.
        case holding
        /// First frame ready: incoming clearing in, outgoing out.
        case crossing
        /// Found video prerolling behind the still cover, unfrosted.
        case takeoverWaiting
        /// Still cover frosting away over the found video.
        case takeover
        /// Outgoing video frosting over before a static landing.
        case holdingOutgoing
        /// Frost clearing onto the still cover (static landing,
        /// failure or timeout); the outgoing layer fades out.
        case releasing
    }

    @Published private(set) var cover: MotionCover?
    /// Retained previous video during a crossing/release. A second
    /// player layer, paused and removed once fully faded; the
    /// brief double decode is bounded by the crossing duration.
    @Published private(set) var outgoingCover: MotionCover?
    @Published private(set) var phase: Phase = .idle
    @Published private(set) var frostStrength: Double = 0
    @Published private(set) var revealProgress: Double = 1
    @Published private var isReady = false
    /// Direction cue for the incoming reveal (next enlarges in
    /// from the right, previous shrinks in from the left). The
    /// page notes it before a skip; auto-advance defaults to next.
    private var revealIsNext = true
    /// A swipe commit is settling and has not landed yet. The
    /// reveal/release must not run ahead of the card: a crossing
    /// that cleared while the placeholder square was still
    /// sliding in left the landing frame to swap square for
    /// video at once, and a release that finished mid-settle let
    /// the outgoing background snap back when the offset reset.
    /// While pending, first-frame readiness and release requests
    /// are remembered and started by `noteSwipeLanded`.
    private var swipeLandingPending = false
    /// Invalidates the early-overlap timer below when the card
    /// lands, is grabbed or cancelled first.
    private var swipeGateGeneration = 0
    private var swipeRevealPending = false
    private var swipeReleasePending = false
    /// The swipe commit's expected song is known to have a
    /// motion cover. Its reveal starts at commit (the moment
    /// the first frame is ready), never behind the landing
    /// gate: gating it serialised settle -> placeholder sits
    /// -> crossing, which read as two settles no matter how
    /// much the gate was overlapped, because the stack fade
    /// and the opaque placeholder still only exchanged after
    /// landing. Unknown/static landings keep the gate.
    private var swipeKnownMotion = false
    /// Whether the outgoing hold is a known-static landing
    /// (release as soon as the card lands) or an unknown one
    /// (keep waiting for the lookup after landing).
    private var holdingOutgoingKnownStatic = false
    /// Album a prepared skip was leaving, so a skip that never
    /// landed can be told apart from a landed song still
    /// prerolling its known motion cover.
    private var preparedFromAlbumKey: String?
    /// When the current reveal/release started, to estimate how
    /// far it had got if another skip interrupts it.
    private var presentationStartedAt: Date?
    /// Duration of the reveal/release in flight, so an
    /// interrupting skip estimates its progress on the same
    /// clock the layers are actually animating on.
    private var presentationDuration = releaseDuration
    /// Retained outgoing layer's opacity while it is being
    /// re-raised under frost after an interrupted reveal,
    /// instead of jumping straight back to opaque.
    @Published private var outgoingOpacityOverride: Double?
    /// Album identity as the store keys it (artist + album), not the
    /// raw `AlbumRef`: the same album from another platform carries a
    /// different id/cover URL and must not flicker back to the still.
    private var albumKey: String?
    private var loadGeneration = 0
    /// Invalidates a swipe-commit preload when a newer skip or a
    /// restore supersedes it, so a stale cover never mounts.
    private var preloadGeneration = 0
    private var presentationGeneration = 0
    private var presentationTasks: [Task<Void, Never>] = []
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
    /// takes over through frost (see `takeover`).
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

    // MARK: - Derived presentation

    private static func smoothstep(_ value: Double) -> Double {
        let clamped = min(max(value, 0), 1)
        return clamped * clamped * (3 - 2 * clamped)
    }

    /// Crossing visibility, front-loaded: with the frost peak
    /// near-solid, a symmetric curve kept the incoming video
    /// invisible for the first half of the crossing, so the
    /// placeholder sat still and the dynamic cover then
    /// arrived as a second, separate settle.
    var revealFraction: Double {
        phase == .crossing
            ? Self.smoothstep(min(revealProgress * 1.25, 1))
            : Self.smoothstep(revealProgress)
    }

    /// Reveal fraction estimated from the clock, for handoffs
    /// that start mid-crossing: `revealFraction` reads the
    /// animation's target value, not its presentation value.
    var estimatedRevealFraction: Double {
        phase == .crossing
            ? Self.smoothstep(min(estimatedReveal * 1.25, 1))
            : Self.smoothstep(estimatedReveal)
    }

    /// Non-nil while a known-dynamic swipe landing is holding
    /// or crossing: the fraction the stack/placeholder exchange
    /// follows during the settle itself.
    var incomingSwipeReveal: Double? {
        guard swipeKnownMotion, swipeLandingPending else { return nil }
        switch phase {
        case .holding, .crossing: return revealFraction
        case .idle: return isReady ? 1 : nil
        case .takeoverWaiting, .takeover, .holdingOutgoing, .releasing:
            return nil
        }
    }

    /// Seconds left on the reveal/release clock, so a handoff
    /// that starts mid-crossing animates over the remainder
    /// instead of restarting a full second clock.
    var revealRemainingDuration: Double {
        guard let presentationStartedAt else { return presentationDuration }
        return min(max(presentationDuration
                       - Date().timeIntervalSince(presentationStartedAt), 0.12),
                   presentationDuration)
    }

    /// The incoming layer is only ever shown once its first frame
    /// is ready (crossing/takeover), or settled. While holding or
    /// waiting it prerolls at opacity 0, so no black/base-colour
    /// rectangle can flash ahead of the frame.
    var incomingOpacity: Double {
        switch phase {
        case .idle: return isReady ? 1 : 0
        case .crossing, .takeover: return revealFraction
        case .holding, .takeoverWaiting, .holdingOutgoing, .releasing:
            return 0
        }
    }

    /// The outgoing layer holds opaque under the frost, then fades
    /// over the crossing's second half so the incoming layer is
    /// already mostly clear before it goes; on a release it fades
    /// with the reveal onto the still cover.
    var outgoingOpacity: Double {
        if let outgoingOpacityOverride,
           phase == .holding || phase == .holdingOutgoing {
            return outgoingOpacityOverride
        }
        switch phase {
        case .crossing:
            return 1 - Self.smoothstep((revealProgress - 0.25) / 0.75)
        case .releasing, .takeover:
            // Takeover can inherit a retained outgoing layer
            // (late first frame during a release); fade it with
            // the reveal instead of dropping it at takeover start.
            return 1 - Self.smoothstep(revealProgress)
        case .holding, .holdingOutgoing:
            return 1
        case .idle, .takeoverWaiting:
            return 0
        }
    }

    /// Incoming settle cue, from the reveal progress. A takeover
    /// over the still cover only settles a touch, with no shift:
    /// the song did not change, only its cover came alive.
    var incomingScale: CGFloat {
        let reveal = CGFloat(revealFraction)
        if phase == .takeover { return 1.05 - 0.05 * reveal }
        let start: CGFloat = revealIsNext ? 1.08 : 0.92
        return start + (1 - start) * reveal
    }

    var incomingX: CGFloat {
        guard phase == .crossing else { return 0 }
        let reveal = CGFloat(revealFraction)
        return (revealIsNext ? 16 : -16) * (1 - reveal)
    }

    /// How the still card participates: `(progress, fadesOut)`.
    /// Takeover frosts it out over the video; a release fades it
    /// in as the frost clears. Nil leaves the card exactly as the
    /// swipe/button layers already draw it.
    var stillCardOverride: (progress: Double, fadesOut: Bool)? {
        // Suppression timed out while still holding/crossing: the
        // still card must not pop sharp over the frost in the gap
        // before the release/crossing fades it properly.
        let stillReleased = stillSuppressionKey == albumKey && !stillSuppressionValue
        switch phase {
        case .takeover: return (revealProgress, true)
        case .holdingOutgoing: return (0, false)
        case .releasing: return (revealProgress, false)
        case .holding: return stillReleased ? (0, false) : nil
        // Keep it hidden through the crossing: fading it out
        // from the reveal would first pop it fully opaque (the
        // hold above had it at 0) over the clearing frost.
        case .crossing: return stillReleased ? (0, false) : nil
        case .idle, .takeoverWaiting: return nil
        }
    }

    /// The motion stack (not the fluid background) owns the page:
    /// true while holding/crossing/taking over/releasing so the
    /// retained outgoing layer and frost survive a swipe landing
    /// resetting its offset, instead of jumping with `1 - progress`.
    var stackOwnsPage: Bool {
        switch phase {
        case .holding, .crossing, .takeover, .holdingOutgoing, .releasing:
            return true
        case .idle, .takeoverWaiting:
            return false
        }
    }

    func noteSkipDirection(next: Bool) { revealIsNext = next }

    /// Pure cache knowledge for a neighbour/expected track, with
    /// no memo side effect: `suppressesStillCover` memoizes one
    /// album and must not be polled for other songs.
    func knownMotion(for track: Track?) -> Bool {
        guard let track else { return false }
        return store.knowledge(for: track) == .cached
    }

    /// The layer actually on screen right now, retained as the
    /// outgoing layer of the next transition. Mid-crossing that
    /// is the incoming video (the song being left), not the
    /// retained layer under it; re-raising it from its current
    /// reveal opacity under the frost avoids both jumping back
    /// two songs and snapping straight to opaque.
    private func retainVisibleOutgoing() -> MotionCover? {
        switch phase {
        case .crossing, .takeover:
            guard let retained = cover ?? outgoingCover else { return nil }
            outgoingOpacityOverride = Self.smoothstep(estimatedReveal)
            return retained
        case .releasing:
            guard let retained = outgoingCover else { return nil }
            outgoingOpacityOverride = 1 - Self.smoothstep(estimatedReveal)
            return retained
        case .holding, .holdingOutgoing:
            // Already retained (prepared skip reconciling in
            // `load`): keep its opacity animation running.
            return outgoingCover ?? (isReady ? cover : nil)
        case .takeoverWaiting:
            return outgoingCover
        case .idle:
            return isReady ? cover : nil
        }
    }

    private var estimatedReveal: Double {
        guard let presentationStartedAt else { return revealProgress }
        return min(max(Date().timeIntervalSince(presentationStartedAt)
                       / presentationDuration, 0), 1)
    }

    /// Synchronous takeover before a button/swipe skip actually
    /// changes the track. Without it the track change flipped
    /// `immersive` off a frame before `load` (a view task) could
    /// retain the outgoing video, so the dynamic layer vanished,
    /// the still square flashed, and both came back under the
    /// frost — the blink at the start of every dynamic -> static
    /// button skip. Preparing first means the retained layer,
    /// frost and still suppression are already in place on the
    /// first frame of the new song; `load` then reconciles with
    /// the song that actually landed (expected tracks can miss).
    /// Timers are not armed here: a skip whose song is still
    /// loading must hold the frost, not release onto the song
    /// still playing; `load` arms them once it runs for the
    /// landed track. `swipe` additionally defers the reveal /
    /// release until the card lands (`noteSwipeLanded`).
    func prepareForSkip(to track: Track?, next: Bool, swipe: Bool) {
        revealIsNext = next
        preparedFromAlbumKey = albumKey
        let knowledge = track.map { store.knowledge(for: $0) }
        swipeKnownMotion = swipe && knowledge == .cached
        if swipe {
            swipeLandingPending = true
            swipeRevealPending = false
            swipeReleasePending = false
            // Overlap the reveal with the settle's tail instead
            // of serialising them: the card spring is visually
            // landed well before the fixed 0.55s landing timer,
            // and only then starting a 0.68s crossing read as
            // two settles — placeholder lands, sits, then the
            // dynamic cover settles in again (the reported
            // 二次回位, still present after the gate fixes
            // because the gate itself was the delay). Starting
            // the deferred transition at 0.30s lets the frost,
            // placeholder and video exchange as the card
            // arrives, one continuous motion; the landing
            // handoff then animates over the remaining clock.
            swipeGateGeneration += 1
            let gate = swipeGateGeneration
            Task { [weak self] in
                try? await Task.sleep(for: .seconds(self?.swipeKnownMotion == true ? 0 : 0.30))
                guard let self, self.swipeGateGeneration == gate,
                      self.swipeLandingPending else { return }
                // Unknown landing still resolving: keep the gate
                // so the lookup gets the full settle, exactly as
                // before; only a ready/known transition overlaps.
                // Known-dynamic reveal already starts at commit
                // (first frame / retained promotion); the gate
                // stays armed until landing so cancel/landing
                // semantics and the stack/placeholder exchange
                // keep one owner for the whole settle.
                if self.swipeKnownMotion { return }
                if self.phase == .holdingOutgoing,
                   !self.holdingOutgoingKnownStatic,
                   !self.swipeReleasePending { return }
                self.swipeLandingPending = false
                self.startDeferredSwipeTransition()
            }
        }
        // Same album keeps its video running; nothing to take over.
        if let track, let saved = store.cached(for: track), saved == cover?.url {
            return
        }
        let visibleOutgoing = retainVisibleOutgoing()
        if knowledge == .cached {
            beginHolding(outgoing: visibleOutgoing, armTimeout: false)
            // Swipe only: mount the incoming video hidden right
            // at commit so it prerolls while the card settles.
            // Waiting for the track change + `load` task left
            // the landed frosted placeholder sitting as a deep
            // grey square for most of a second before the first
            // frame, then the dynamic cover arrived all at
            // once. The reveal stays deferred to the landing
            // (`swipeLandingPending`), so prerolling early can
            // never reveal ahead of the card. A button skip
            // must not preload: nothing defers its reveal, and
            // the first frame would cross over the song still
            // playing. `load` keeps this cover (same URL) when
            // the landed track reconciles.
            if swipe, let track, let saved = store.cached(for: track) {
                preloadGeneration += 1
                let generation = preloadGeneration
                let expectedKey = Self.key(for: track)
                Task { [weak self] in
                    let loaded = await MotionCover.load(saved)
                    guard let self, let loaded,
                          self.preloadGeneration == generation,
                          self.phase == .holding,
                          self.albumKey == expectedKey
                            || self.albumKey == self.preparedFromAlbumKey
                            || self.swipeLandingPending else { return }
                    self.show(loaded)
                }
            }
        } else if let visibleOutgoing {
            beginHoldingOutgoing(visibleOutgoing,
                                 knownStatic: knowledge == .knownNone,
                                 armRelease: false)
        }
        // Static -> static/unknown: nothing on screen to retain;
        // `load` and a possible late takeover handle it as before.
    }

    /// The swipe card landed (settle finished, or the landed
    /// card was grabbed): start the reveal/release that was
    /// held back while it was sliding, so the placeholder
    /// square, dynamic layer and frost all exchange from the
    /// landing frame instead of ahead of it.
    func noteSwipeLanded() {
        swipeGateGeneration += 1
        guard swipeLandingPending else { return }
        swipeLandingPending = false
        startDeferredSwipeTransition()
    }

    /// The swipe never landed (sprung back from a no-preview
    /// hold, player closed mid-settle). If the song still
    /// playing is the one the frost was raised over, restore it
    /// exactly as it was; otherwise the landed song's transition
    /// simply starts now.
    func noteSwipeCancelled(currentTrack: Track?) {
        swipeGateGeneration += 1
        guard swipeLandingPending else { return }
        swipeLandingPending = false
        if let currentTrack, preparedFromAlbumKey == Self.key(for: currentTrack),
           phase == .holding || phase == .holdingOutgoing {
            restorePreparedSkip()
            return
        }
        startDeferredSwipeTransition()
    }

    private func startDeferredSwipeTransition() {
        if swipeRevealPending {
            swipeRevealPending = false
            switch phase {
            case .holding: beginCrossing()
            case .takeoverWaiting, .releasing, .idle: beginTakeover()
            case .crossing, .takeover, .holdingOutgoing: break
            }
            return
        }
        if swipeReleasePending {
            swipeReleasePending = false
            beginReleasing()
            return
        }
        if phase == .holdingOutgoing {
            if holdingOutgoingKnownStatic {
                beginReleasing()
            } else {
                // Unknown landing: the lookup has had the settle
                // duration already; give it a short bounded wait
                // past landing, released earlier the moment it
                // settles with no video.
                schedulePresentation(after: 0.45) { [weak self] in
                    guard let self, self.phase == .holdingOutgoing else { return }
                    self.beginReleasing()
                }
            }
        }
    }

    /// A prepared skip whose song never arrived (button timeout,
    /// swipe spring-back): clear the frost back onto the song
    /// still playing instead of leaving the page frosted over a
    /// transition that will never run. Only fires while the
    /// prepared state still describes that song.
    func restorePreparedSkipIfStillPlaying(_ track: Track?) {
        guard let track, preparedFromAlbumKey == Self.key(for: track),
              phase == .holding || phase == .holdingOutgoing else { return }
        // The button frost has already cleared by the time this
        // runs; fading the motion frost in its place would flash
        // a second frost pulse over the restored song.
        restorePreparedSkip(animatedFrost: false)
    }

    private func restorePreparedSkip(animatedFrost: Bool = true) {
        presentationGeneration += 1
        preloadGeneration += 1
        cancelPresentationTasks()
        swipeRevealPending = false
        swipeReleasePending = false
        outgoingOpacityOverride = nil
        var jump = Transaction()
        jump.disablesAnimations = true
        withTransaction(jump) {
            // A swipe preload may have mounted the incoming
            // video as `cover`; the song still playing is the
            // retained outgoing one (or none, static page).
            cover = outgoingCover
            isReady = cover != nil
            outgoingCover = nil
            phase = .idle
            revealProgress = 1
            if !animatedFrost { frostStrength = 0 }
        }
        if animatedFrost {
            withAnimation(.easeInOut(duration: 0.30)) { frostStrength = 0 }
        }
    }

    // MARK: - Loading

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
            swipeLandingPending = false
            cancelStillRelease()
            stillSuppressionKey = nil
            stillSuppressionValue = false
            clearPresentation()
            return show(nil)
        }
        let saved = store.cached(for: track)
        let knowledge = store.knowledge(for: track)
        let key = Self.key(for: track)
        // `albumKey` is assigned only after the outgoing layer is
        // retained and `show(nil)` has cleared readiness below:
        // assigning it here, while the previous song's video was
        // still marked ready, made `isReady(for:)` briefly true
        // for the incoming static song, and the button pulse
        // lifted its frost on that spurious ready edge — the
        // outgoing dynamic cover came back sharp under the new
        // title, then frosted over a second time for the real
        // release.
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
        // as long as the album played. A crossing already headed
        // for this same video is left to finish.
        if let saved, saved == cover?.url {
            albumKey = key
            // Preload first frame landed before `load`
            // reconciled: reveal was remembered, start it now
            // that the landed track is confirmed.
            if swipeLandingPending, swipeKnownMotion, swipeRevealPending,
               isReady, phase == .holding {
                swipeRevealPending = false
                beginCrossing()
            }
            return objectWillChange.send()
        }
        if knowledge != .cached { cancelStillRelease() }
        // Skipping back to the retained outgoing video before the
        // intermediate song ever revealed: promote that layer
        // back to current and clear the frost onto it, instead
        // of mounting the same URL as both layers at once.
        if knowledge == .cached, let saved, let retained = outgoingCover,
           saved == retained.url {
            albumKey = key
            presentationGeneration += 1
            cancelPresentationTasks()
            cancelStillRelease()
            var jump = Transaction()
            jump.disablesAnimations = true
            // A swipe back to the song just left is the one path
            // whose incoming video is already retained, and it
            // used to cross immediately, ignoring the swipe
            // landing gate every other known-dynamic landing
            // obeys: the reveal ran under the settling card
            // (stack fading with swipe progress), the frosted
            // placeholder landed as a static square, and the
            // landing handoff then ran the exchange a second
            // time — two settles instead of one smooth reveal.
            // Hold at the frost peak like a fresh holding cover
            // and let `noteSwipeLanded` start the crossing.
            // `isReady` is already true, so `markReady` will
            // never re-fire to arm the deferred reveal; arm it
            // here. Button skips (no landing pending) cross at
            // once exactly as before.
            //
            // The button crossing must not restart the reveal
            // from 0: the retained video is already on screen
            // opaque under the frost peak (outgoing opacity 1),
            // so resetting `revealProgress` dropped
            // `incomingOpacity` to 0 and re-armed the
            // scale/shift settle (0.94 / -12 for previous).
            // The button frost then cleared onto the
            // background/still layer first, and the video
            // faded and settled back in as a second, separate
            // settle — clicking previous to the dynamic song
            // just left needed two settles instead of one.
            // Keep the reveal complete so the layer stays
            // opaque and unshifted, and only the frost lifts,
            // once, over the same crossing duration as the
            // button pulse.
            // The swipe path keeps reveal 0: its placeholder
            // square is what landed, and the crossing at
            // landing exchanges it for the video.
            if !swipeLandingPending {
                presentationStartedAt = Date()
                presentationDuration = Self.crossingDuration
                outgoingOpacityOverride = nil
            }
            withTransaction(jump) {
                cover = retained
                outgoingCover = nil
                isReady = true
                phase = swipeLandingPending && !swipeKnownMotion
                    ? .holding : .crossing
                revealProgress = swipeLandingPending ? 0 : 1
            }
            if swipeLandingPending {
                if swipeKnownMotion {
                    // Known-dynamic swipe: cross from the commit
                    // instant, in step with the settling card,
                    // instead of holding the placeholder square
                    // opaque until landing and exchanging after.
                    beginCrossing()
                    return
                }
                swipeRevealPending = true
                withAnimation(.easeInOut(duration: 0.30)) {
                    frostStrength = 1
                }
                return
            }
            withAnimation(.easeInOut(duration: Self.crossingDuration)) {
                revealProgress = 1
            }
            withAnimation(.easeOut(duration: Self.crossingDuration * 0.72)) {
                frostStrength = 0
            }
            schedulePresentation(after: Self.crossingDuration + 0.08) { [weak self] in
                guard let self, self.phase == .crossing else { return }
                self.phase = .idle
            }
            return
        }
        // Retain the visible outgoing video before swapping the
        // incoming one in hidden. On a rapid re-skip the layer
        // already on screen (the retained outgoing) stays the
        // outgoing one; the never-revealed incoming is dropped.
        let visibleOutgoing = retainVisibleOutgoing()
        // Clear the incoming cover/readiness before the phase
        // change publishes, so no observer can see the new
        // album paired with the old video's ready flag.
        show(nil)
        albumKey = key
        if knowledge == .cached {
            beginHolding(outgoing: visibleOutgoing)
        } else if let visibleOutgoing {
            beginHoldingOutgoing(visibleOutgoing, knownStatic: knowledge == .knownNone)
        } else {
            clearPresentation()
        }
        if saved == nil {
            // Skipping through songs should not search for each of them.
            do { try await Task.sleep(for: .milliseconds(600)) } catch { return }
        }
        let url = await store.video(for: track)
        guard !Task.isCancelled, loadGeneration == generation else { return }
        guard let url else {
            // Settled without a video (none exists, or the cached
            // file turned out unusable): release the still cover
            // and clear any frost onto it.
            cancelStillRelease()
            recordStillSuppression(false, forKey: key)
            if phase == .holding || phase == .holdingOutgoing {
                beginReleasing()
            }
            return
        }
        // Found. Only a cover already held back (cached album)
        // gets the first-frame window, extended from here; an
        // unknown album's still cover is already on screen and
        // stays unfrosted until the video is ready, then frosts
        // away in the takeover — frosting it while the download
        // ran would blank the page it just filled.
        let heldBack = stillSuppressionKey == key && stillSuppressionValue
        if heldBack { armStillRelease(forKey: key, after: 3, force: true) }
        let loaded = await MotionCover.load(url)
        guard !Task.isCancelled, loadGeneration == generation else { return }
        if loaded == nil {
            cancelStillRelease()
            recordStillSuppression(false, forKey: key)
            if phase == .holding || phase == .holdingOutgoing {
                beginReleasing()
            }
        } else if phase == .holding {
            // Known incoming already holding under frost.
        } else if let outgoingCover {
            // Found while the outgoing video is still on screen
            // (dynamic -> unknown, found fast): it is known now,
            // so hold under frost and cross on the first frame
            // instead of clearing the outgoing layer abruptly.
            recordStillSuppression(true, forKey: key)
            armStillRelease(forKey: key, after: 3, force: true)
            beginHolding(outgoing: outgoingCover)
        } else {
            // Unknown album found (or a late arrival after a
            // release): preroll hidden behind the still cover.
            beginTakeoverWaiting()
        }
        show(loaded)
    }

    // MARK: - Presentation transitions

    private func cancelPresentationTasks() {
        for task in presentationTasks { task.cancel() }
        presentationTasks.removeAll()
    }

    private func schedulePresentation(after delay: Double,
                                      _ action: @escaping @MainActor () -> Void) {
        let generation = presentationGeneration
        let task = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(delay)) } catch { return }
            guard let self, !Task.isCancelled,
                  self.presentationGeneration == generation else { return }
            action()
        }
        presentationTasks.append(task)
    }

    /// Known incoming: frost rises over whatever is on screen
    /// (outgoing video, or the previous page held by the caller)
    /// and holds there until the first frame. Bounded: a video
    /// that never becomes ready releases onto the still cover
    /// instead of holding frost forever; a late first frame then
    /// takes over through frost (see `markReady`).
    private func beginHolding(outgoing: MotionCover?, armTimeout: Bool = true) {
        presentationGeneration += 1
        cancelPresentationTasks()
        var jump = Transaction()
        jump.disablesAnimations = true
        withTransaction(jump) {
            outgoingCover = outgoing
            phase = .holding
            revealProgress = 0
        }
        withAnimation(.easeInOut(duration: 0.30)) {
            frostStrength = 1
            if outgoingOpacityOverride != nil { outgoingOpacityOverride = 1 }
        }
        guard armTimeout else { return }
        schedulePresentation(after: 3.4) { [weak self] in
            guard let self, self.phase == .holding, !self.isReady else { return }
            self.recordStillSuppression(false, forKey: self.albumKey ?? "")
            self.beginReleasing()
        }
    }

    /// Dynamic -> static: frost the outgoing video over, then
    /// clear onto the still cover as soon as the frost peaks
    /// when the landing is known static (the still card is
    /// already allowed on screen; holding at peak only read as
    /// a black screen). An unknown landing keeps a bounded
    /// wait for the lookup, which releases earlier the moment
    /// it settles with no video. A swipe landing keeps its
    /// heading card; the frost crosses underneath it.
    private func beginHoldingOutgoing(_ outgoing: MotionCover,
                                      knownStatic: Bool,
                                      armRelease: Bool = true) {
        presentationGeneration += 1
        cancelPresentationTasks()
        holdingOutgoingKnownStatic = knownStatic
        var jump = Transaction()
        jump.disablesAnimations = true
        withTransaction(jump) {
            outgoingCover = outgoing
            phase = .holdingOutgoing
            revealProgress = 0
        }
        withAnimation(.easeInOut(duration: 0.30)) {
            frostStrength = 1
            if outgoingOpacityOverride != nil { outgoingOpacityOverride = 1 }
        }
        // A swipe landing owns the release timing (see
        // `noteSwipeLanded`); arming here would clear the frost
        // and outgoing layer ahead of the card.
        guard armRelease, !swipeLandingPending else { return }
        schedulePresentation(after: knownStatic ? 0.42 : 0.9) { [weak self] in
            guard let self, self.phase == .holdingOutgoing else { return }
            self.beginReleasing()
        }
    }

    private func beginTakeoverWaiting() {
        presentationGeneration += 1
        cancelPresentationTasks()
        var jump = Transaction()
        jump.disablesAnimations = true
        withTransaction(jump) {
            outgoingCover = nil
            phase = .takeoverWaiting
            revealProgress = 0
            frostStrength = 0
        }
        // A first frame that never lands must not leave a hidden
        // layer armed to take over minutes later over another
        // state; the still cover simply stays.
        schedulePresentation(after: 4) { [weak self] in
            guard let self, self.phase == .takeoverWaiting, !self.isReady else { return }
            self.clearPresentation()
        }
    }

    /// First frame ready under frost: incoming fades in behind
    /// the clearing frost and gradually sharpens as it lifts,
    /// outgoing fades out under it, and the old layer is removed
    /// only after it has fully faded.
    private func beginCrossing() {
        presentationGeneration += 1
        cancelPresentationTasks()
        outgoingOpacityOverride = nil
        presentationStartedAt = Date()
        presentationDuration = Self.crossingDuration
        phase = .crossing
        // One clock for every layer of the exchange (incoming,
        // outgoing, placeholder, frost, button pulse), so they
        // start and settle together.
        withAnimation(.easeInOut(duration: Self.crossingDuration)) {
            revealProgress = 1
        }
        // Frost lifts ahead of the reveal tail: holding it to
        // the full crossing hid the incoming video until late,
        // then let it pop clear as its own settle.
        withAnimation(.easeOut(duration: Self.crossingDuration * 0.72)) {
            frostStrength = 0
        }
        schedulePresentation(after: Self.crossingDuration + 0.08) { [weak self] in
            guard let self, self.phase == .crossing else { return }
            self.outgoingCover = nil
            self.phase = .idle
        }
    }

    /// Found video ready behind the still cover: frost rises
    /// over the still card (the caller blurs/fades it with the
    /// reveal) while the video fades in behind the frost, then
    /// the frost clears onto the sharp video. Two frost legs so
    /// the peak hides the card/video exchange.
    private func beginTakeover() {
        presentationGeneration += 1
        cancelPresentationTasks()
        // A late/remounted arrival can reach here with the reveal
        // already at 1 (settled still cover); restart it so the
        // video genuinely fades in behind the frost instead of
        // appearing sharp under a frost pulse.
        var jump = Transaction()
        jump.disablesAnimations = true
        withTransaction(jump) { revealProgress = 0 }
        outgoingOpacityOverride = nil
        presentationStartedAt = Date()
        presentationDuration = Self.takeoverDuration
        phase = .takeover
        withAnimation(.easeInOut(duration: Self.takeoverDuration)) {
            revealProgress = 1
        }
        withAnimation(.easeInOut(duration: 0.32)) { frostStrength = 1 }
        schedulePresentation(after: 0.32) { [weak self] in
            guard let self, self.phase == .takeover else { return }
            withAnimation(.easeInOut(duration: 0.48)) { self.frostStrength = 0 }
        }
        schedulePresentation(after: Self.takeoverDuration + 0.08) { [weak self] in
            guard let self, self.phase == .takeover else { return }
            self.outgoingCover = nil
            self.phase = .idle
        }
    }

    /// Frost clears onto the still cover, which fades in with
    /// the reveal; the outgoing video fades out under it and is
    /// removed only after the fade completes.
    private func beginReleasing() {
        // Held for the swipe landing: clearing ahead of the card
        // is what let the outgoing background snap back over it.
        if swipeLandingPending {
            swipeReleasePending = true
            return
        }
        presentationGeneration += 1
        cancelPresentationTasks()
        outgoingOpacityOverride = nil
        presentationStartedAt = Date()
        presentationDuration = Self.releaseDuration
        phase = .releasing
        withAnimation(.easeInOut(duration: Self.releaseDuration)) {
            revealProgress = 1
            frostStrength = 0
        }
        schedulePresentation(after: Self.releaseDuration + 0.08) { [weak self] in
            guard let self, self.phase == .releasing else { return }
            self.outgoingCover = nil
            self.phase = .idle
            // Settled back to the still cover: a later first
            // frame (timeout path) re-enters via takeover, which
            // resets the reveal itself.
            self.revealProgress = 1
        }
    }

    private func clearPresentation() {
        presentationGeneration += 1
        preloadGeneration += 1
        cancelPresentationTasks()
        swipeRevealPending = false
        swipeReleasePending = false
        outgoingOpacityOverride = nil
        var jump = Transaction()
        jump.disablesAnimations = true
        withTransaction(jump) {
            outgoingCover = nil
            phase = .idle
            frostStrength = 0
            revealProgress = 1
        }
    }

    /// Bounds every still-cover hold: a lookup that never settles
    /// and a video whose first frame never lands (corrupt file
    /// the structural check passed) must not leave the page on
    /// the blurred placeholder forever. After the window the
    /// still cover comes back, and if the video does become
    /// ready later it still takes over via `markReady`. Re-arming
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
        swipeGateGeneration += 1
        swipeLandingPending = false
        swipeRevealPending = false
        swipeReleasePending = false
        swipeKnownMotion = false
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
        // First frame landed while the swipe card is still
        // sliding: hold the reveal at the frost peak until the
        // card lands, then crossfade placeholder -> video from
        // the landing frame instead of swapping at it.
        if swipeLandingPending {
            if swipeKnownMotion, phase == .holding,
               albumKey != preparedFromAlbumKey {
                // Reveal from the commit instant (first frame
                // ready, landed track reconciled), overlapping
                // the whole settle: the stack rises and the
                // placeholder dissolves as the card arrives,
                // one continuous motion.
                beginCrossing()
                return
            }
            swipeRevealPending = true
            return
        }
        // The first frame is the reveal trigger in every path:
        // never reveal on the cover object alone.
        switch phase {
        case .holding:
            beginCrossing()
        case .takeoverWaiting, .releasing:
            // Found behind the still cover, or late after a
            // timeout release: frost the still cover away over
            // it instead of hard-fading the video in.
            beginTakeover()
        case .idle:
            // Ready with no transition armed (remounted after
            // rotation/lyrics while the still cover was showing):
            // take over through frost if the still card is up,
            // otherwise settle straight in.
            if outgoingCover == nil, revealProgress >= 1 {
                beginTakeover()
            }
        case .crossing, .takeover, .holdingOutgoing:
            break
        }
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

/// The dual motion layers: retained outgoing video under the
/// incoming one, opacities/scale/shift derived from the model's
/// frost/reveal state. Each layer is keyed by its URL so SwiftUI
/// never reuses one player view for the other video (which would
/// hard-swap its items under the frost).
struct NowPlayingMotionCoverStack: View {
    @ObservedObject var model: MotionCoverModel
    let playing: Bool
    let presented: Bool

    /// One drawn video layer. Outgoing and incoming live in a
    /// single `ForEach` keyed by URL, never in separate
    /// conditional branches: when `load` promoted the playing
    /// cover to the retained outgoing layer (`cover` -> nil,
    /// `outgoingCover` -> same URL), the branch swap recreated
    /// the `LoopingVideoView`, and its new player layer showed
    /// only the flat base colour for the frames until its
    /// first frame prerolled — the whole dynamic layer
    /// blinked out to a solid purple page at the start of
    /// every dynamic -> static button skip. Keyed by URL in
    /// one container, the same element (and player) simply
    /// changes role.
    private struct Layer: Identifiable {
        let cover: MotionCover
        let isIncoming: Bool
        var id: URL { cover.url }
    }

    private var layers: [Layer] {
        var layers: [Layer] = []
        if let outgoing = model.outgoingCover,
           outgoing.url != model.cover?.url {
            layers.append(Layer(cover: outgoing, isIncoming: false))
        }
        if let cover = model.cover {
            layers.append(Layer(cover: cover, isIncoming: true))
        }
        return layers
    }

    var body: some View {
        ZStack {
            ForEach(layers) { layer in
                let cover = layer.cover
                NowPlayingMotionCover(
                    cover: cover,
                    // Outgoing keeps playing under the frost.
                    // Incoming preroll runs even while `playing`
                    // is false (first frame, then hold); playback
                    // proper starts with the reveal or when
                    // settled.
                    playing: playing && presented
                        && (!layer.isIncoming
                            || model.phase == .crossing || model.phase == .takeover
                            || model.phase == .idle
                            || cover.url == model.outgoingCover?.url),
                    onReady: layer.isIncoming
                        ? { model.markReady(cover) } : {})
                    // Prepared skip, track not yet changed: the
                    // retained outgoing layer is this same video,
                    // drawn once here. Its opacity is the outgoing
                    // one (opaque under the rising frost), not the
                    // incoming preroll opacity — using the latter
                    // blanked the whole dynamic layer for the
                    // frames between prepare and `load`.
                    .opacity(layer.isIncoming
                        ? (cover.url == model.outgoingCover?.url
                            ? max(model.incomingOpacity, model.outgoingOpacity)
                            : model.incomingOpacity)
                        : model.outgoingOpacity)
                    .scaleEffect(layer.isIncoming ? model.incomingScale : 1)
                    .offset(x: layer.isIncoming ? model.incomingX : 0)
            }
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}

/// Full-screen frosted glass over the motion stack (and over the
/// held fluid background on a static -> known-dynamic skip):
/// material plus darkening, driven by the model's frost strength.
/// Mounted outside the swipe fade so it crosses a swipe landing
/// (`finishCommit` resetting the offset) without jumping, and
/// only lifts as the incoming cover clears behind it.
struct MotionCoverFrostLayer: View {
    @ObservedObject var model: MotionCoverModel
    let visible: Bool

    /// Incoming-dynamic phases peak more solid than a release
    /// onto a still cover.
    private var incomingDynamic: Bool {
        switch model.phase {
        case .holding, .crossing, .takeover: return true
        case .idle, .takeoverWaiting, .holdingOutgoing, .releasing:
            return false
        }
    }
    private var materialOpacity: Double { incomingDynamic ? 0.96 : 0.85 }
    private var veilOpacity: Double { incomingDynamic ? 0.22 : 0.16 }

    var body: some View {
        Group {
            if visible, model.frostStrength > 0.001 {
                ZStack {
                    // Thin material, lightly darkened: regular
                    // material plus a heavy black veil read as a
                    // black screen at peak, especially stacked
                    // with the button pulse. A static -> dynamic
                    // exchange peaks a touch more solid so the
                    // square visibly dissolves through it; the
                    // outgoing cover stays faintly visible
                    // behind the frost either way.
                    Rectangle().fill(.thinMaterial)
                        .opacity(materialOpacity * model.frostStrength)
                    Color.black.opacity(veilOpacity * model.frostStrength)
                }
                .ignoresSafeArea()
            }
        }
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
