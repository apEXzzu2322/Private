import SwiftUI

/// Direction of a transport-button skip, for the frosted-glass
/// transition below. The incoming card settles from a slight
/// scale/shift cue: next grows in from the right, previous shrinks
/// in from the left (the lock-screen transition's direction cues).
enum ButtonSkipDirection {
    case previous
    case next

    var incomingScale: CGFloat { self == .next ? 1.06 : 0.94 }
    var incomingX: CGFloat { self == .next ? 18 : -18 }
    /// The artwork swipe's sign convention (-1 next, +1 previous),
    /// for reusing its arrival-snapshot lookup.
    var swipeDirection: CGFloat { self == .next ? -1 : 1 }
}

private func buttonSkipSmoothstep(_ value: CGFloat) -> CGFloat {
    let clamped = min(max(value, 0), 1)
    return clamped * clamped * (3 - 2 * clamped)
}

/// Frosted-glass transition for the previous/next transport buttons,
/// fully isolated from the artwork swipe: it only reads the swipe
/// model's snapshots (handed in by the player page) and never writes
/// its offset/frozen state, so swipe behaviour cannot change.
///
/// The outgoing cover frosts over (quantized blur + darkening +
/// desaturation) while the incoming cover fades in behind the frost
/// and gradually clears, settling from the direction's scale/shift
/// cue. Title/artist frost the same way, outgoing fully out before
/// the incoming fades in, never overlapping. The opaque overlay
/// hides the live card's instant track swap underneath and fades
/// out once the live artwork is in place.
///
/// Waiting: with no preview (FM refill, Qishui continuation, offline
/// scan) or an incoming image still loading, progress holds at the
/// frost point with the outgoing cover blurred and darkened until
/// the song/image arrives, bounded by a timeout that reveals the
/// live card — or, if the song never arrived (the skip failed),
/// clears the frost back onto the song still playing. No blank
/// flash, no hard jump either way.
///
/// Repeated taps never debounce: each begins a new generation at
/// once, continuing from the presentation progress on screen — the
/// previous incoming card becomes the outgoing one under its
/// current frost. A song landing that is not the expected one
/// (load failure advancing, auto-advance) is adopted as the
/// incoming card while still frosted, or fades the overlay out to
/// the live card once the reveal has begun.
@MainActor
final class ButtonSkipTransitionModel: ObservableObject {
    private enum Phase {
        case idle, frosting, holding, revealing, finishing, reversing
    }

    /// Progress where the outgoing cover is fully frosted and the
    /// transition can hold for a song/image still loading.
    static let holdProgress: CGFloat = 0.45

    @Published private(set) var isActive = false
    @Published private(set) var progress: CGFloat = 0
    @Published private(set) var overlayOpacity: Double = 1
    @Published private(set) var direction: ButtonSkipDirection = .next
    @Published private(set) var outgoing: ArtworkSwipeSnapshot?
    @Published private(set) var incoming: ArtworkSwipeSnapshot?
    @Published private(set) var incomingHasNoArtwork = false
    @Published private(set) var outgoingTitleVisible = true
    /// A motion cover owns (or is known to own) the page: a
    /// full-screen material frost pulses over the dual video
    /// layers and lifts when the new cover's first frame is
    /// ready; a static outgoing card is retained frosted under
    /// it and no incoming still card is revealed.
    @Published private(set) var isMotionPulse = false
    /// The outgoing song's motion cover owned the page, so there
    /// is no still card to frost: the full-screen pulse alone
    /// covers the exchange. When false on a motion pulse (static
    /// -> known dynamic), the outgoing still card is retained
    /// frosted in the artwork overlay and no incoming still card
    /// is ever revealed — the dynamic cover clears in behind the
    /// frost instead of a square box over it.
    @Published private(set) var outgoingMotion = false
    @Published private(set) var incomingKnownMotion = false
    @Published private(set) var outgoingStartScale: CGFloat = 1
    @Published private(set) var outgoingStartX: CGFloat = 0

    /// Latest presentation (visual) progress, written by the
    /// animatable layers; a repeated tap continues from here
    /// instead of the animation's destination value.
    var presentationProgress: CGFloat = 0

    private(set) var generation = 0
    private var phase: Phase = .idle
    private var expectedIdentityKey: String?
    private var incomingPicUrl: String?
    private var arrived = false
    private var liveArtworkReady = false
    private var incomingIsLiveResolution = false
    private var motionRevealScheduled = false
    /// The motion model already started its reveal/release
    /// before the song landed here; reveal on arrival instead
    /// of holding a second, unsynchronized timer at frost peak.
    private var motionRevealStarted = false
    /// The motion model reached idle (its frost fully lifted,
    /// outgoing layer removed). The button pulse must not end
    /// before this: ending swaps the visible frost from this
    /// pulse to the motion model's own layer, which pops a
    /// second frost pulse over the page if its strength is
    /// still up (unknown landing still waiting to release).
    private var motionSettled = false
    private var isFadingOut = false
    private var tasks: [Task<Void, Never>] = []

    private var incomingReady: Bool {
        guard let incoming else { return false }
        return incoming.image != nil || incomingPicUrl == nil
    }

    // MARK: - Lifecycle

    func begin(direction newDirection: ButtonSkipDirection,
               outgoing newOutgoing: ArtworkSwipeSnapshot,
               incoming newIncoming: ArtworkSwipeSnapshot?,
               incomingPicUrl newPicUrl: String?,
               motionPulse: Bool,
               outgoingMotion newOutgoingMotion: Bool = false,
               incomingKnownMotion newIncomingKnownMotion: Bool = false) {
        // Continuity for a tap landing mid-transition: continue
        // from the frost on screen, with the previous incoming
        // card as the one now being left.
        var start: CGFloat = 0
        var resolvedOutgoing = newOutgoing
        var titleVisible = true
        var startScale: CGFloat = 1
        var startX: CGFloat = 0
        if isActive {
            let presentation = min(max(presentationProgress, 0), 1)
            if phase == .reversing, let previousOutgoing = outgoing {
                // Clearing back onto the song still playing: it,
                // not the song that never landed, is being left.
                resolvedOutgoing = previousOutgoing
                start = presentation
            } else if presentation > Self.holdProgress, let previousIncoming = incoming {
                // Mid-reveal: the incoming card is partly clear;
                // map its remaining frost onto the outgoing phase
                // and keep its scale/shift as the starting point.
                let revealFraction = buttonSkipSmoothstep(
                    (presentation - Self.holdProgress) / (1 - Self.holdProgress))
                resolvedOutgoing = previousIncoming
                start = Self.holdProgress * (1 - revealFraction)
                startScale = direction.incomingScale
                    + (1 - direction.incomingScale) * revealFraction
                startX = direction.incomingX * (1 - revealFraction)
            } else if presentation <= Self.holdProgress {
                start = presentation
                if let previousIncoming = incoming {
                    // Its title had not faded in yet; swapping the
                    // card under the frost is invisible, but its
                    // title must not pop in just to fade out.
                    resolvedOutgoing = previousIncoming
                    titleVisible = false
                    startScale = direction.incomingScale
                    startX = direction.incomingX
                } else if let previousOutgoing = outgoing {
                    // Still waiting on the previous song: keep
                    // frosting the same card/title already on screen.
                    resolvedOutgoing = previousOutgoing
                    titleVisible = outgoingTitleVisible
                }
            }
        }

        cancelTasks()
        generation += 1
        let gen = generation
        var jump = Transaction()
        jump.disablesAnimations = true
        withTransaction(jump) {
            isActive = true
            direction = newDirection
            outgoing = resolvedOutgoing
            incoming = newIncoming
            incomingHasNoArtwork = newIncoming != nil && newPicUrl == nil
            outgoingTitleVisible = titleVisible
            isMotionPulse = motionPulse
            outgoingMotion = newOutgoingMotion
            incomingKnownMotion = newIncomingKnownMotion
            outgoingStartScale = startScale
            outgoingStartX = startX
            progress = start
            presentationProgress = start
            overlayOpacity = 1
        }
        expectedIdentityKey = newIncoming?.identityKey
        incomingPicUrl = newPicUrl
        arrived = false
        liveArtworkReady = false
        incomingIsLiveResolution = false
        motionRevealScheduled = false
        motionRevealStarted = false
        motionSettled = false
        isFadingOut = false
        phase = .frosting

        adoptCachedLiveResolutionImage()
        startIncomingImageLoad(generation: gen)
        extractIncomingColorsIfNeeded(generation: gen)
        schedule(gen, after: 5) { [weak self] in
            guard let self, self.phase == .frosting || self.phase == .holding else { return }
            // Bounded wait: reveal whatever landed, or clear the
            // frost back onto the song still playing if the skip
            // never arrived.
            if self.arrived { self.reveal(gen) } else { self.reverse(gen) }
        }

        if motionPulse {
            animateProgress(to: Self.holdProgress, duration: frostDuration(from: start))
            phase = .holding
        } else if incomingReady {
            reveal(gen)
        } else {
            animateProgress(to: Self.holdProgress, duration: frostDuration(from: start))
            phase = .holding
        }
    }

    /// The song actually landed (expected, or a failure/auto-advance
    /// landing adopted in its place). Called synchronously after
    /// the skip action when it lands at once, and from the player
    /// page's track-change observer otherwise.
    func noteTrackArrived(snapshot: ArtworkSwipeSnapshot, picUrl: String?,
                          motionReady: Bool, suppressesStill: Bool,
                          motionRevealStarted revealStarted: Bool = false,
                          motionSettled: Bool = false) {
        guard isActive else { return }
        let gen = generation
        if phase == .revealing || phase == .finishing {
            if snapshot.identityKey == expectedIdentityKey {
                arrived = true
                if incoming == nil {
                    incoming = snapshot
                    incomingPicUrl = picUrl
                    incomingHasNoArtwork = picUrl == nil
                    adoptCachedLiveResolutionImage()
                    startIncomingImageLoad(generation: gen)
                }
            } else {
                // Superseded after the reveal began: hand over to
                // the live card instead of clearing onto a song
                // that is no longer playing.
                fadeOut(gen)
            }
            return
        }
        guard phase == .frosting || phase == .holding || phase == .reversing else { return }
        if motionSettled { self.motionSettled = true }
        arrived = true
        expectedIdentityKey = snapshot.identityKey
        var merged = snapshot
        if incoming?.identityKey == snapshot.identityKey {
            if merged.image == nil { merged.image = incoming?.image }
            if merged.colors == nil { merged.colors = incoming?.colors }
        } else {
            liveArtworkReady = false
            incomingIsLiveResolution = false
        }
        incoming = merged
        incomingPicUrl = picUrl
        incomingHasNoArtwork = picUrl == nil
        adoptCachedLiveResolutionImage()
        startIncomingImageLoad(generation: gen)
        extractIncomingColorsIfNeeded(generation: gen)

        // A no-preview landing that turns out to have a known
        // motion cover upgrades to the full-screen pulse before
        // any still card can reveal: the outgoing card frosts
        // over and holds until the video's first frame.
        if !isMotionPulse, suppressesStill || motionReady {
            isMotionPulse = true
            incomingKnownMotion = true
            if phase == .frosting || phase == .holding {
                animateProgress(to: Self.holdProgress,
                                duration: frostDuration(from: presentationProgress))
                phase = .holding
            }
        }
        if isMotionPulse {
            guard !motionRevealScheduled else { return }
            motionRevealScheduled = true
            // The frost lift is driven by the motion model, not
            // by a parallel timer here: the old fixed 0.45s lift
            // cleared ahead of an unknown landing's release, so
            // the outgoing dynamic cover came back sharp under
            // the new title before fading. Reveal when its
            // crossing/release/takeover starts
            // (`noteMotionRevealStarted`), or at once if that
            // already happened / already settled before arrival.
            // Same-album video ready throughout: minimum pulse.
            // Every wait stays bounded so a motion state that
            // never moves cannot hold the frost forever.
            if revealStarted || motionRevealStarted || motionSettled {
                schedule(gen, after: motionReady ? 0.3 : 0.05) {
                    [weak self] in self?.reveal(gen)
                }
            } else if motionReady {
                schedule(gen, after: 0.3) { [weak self] in self?.reveal(gen) }
            } else {
                // A dynamic side may still be resolving an
                // unknown lookup; hold for its reveal signal
                // past the lookup window before giving up.
                let bound = suppressesStill || outgoingMotion
                    || incomingKnownMotion ? 3.2 : 1.8
                schedule(gen, after: bound) { [weak self] in self?.reveal(gen) }
            }
        } else if incomingReady {
            reveal(gen)
        }
    }

    /// The player page's own 1536 artwork load landed for the
    /// incoming song: the overlay can hand over without a
    /// resolution step, and a held frost can reveal on this image
    /// even if the preview load is still in flight.
    func noteLiveArtwork(identityKey: String?, image: PlatformImage) {
        guard isActive, let identityKey,
              identityKey == expectedIdentityKey || identityKey == incoming?.identityKey
        else { return }
        liveArtworkReady = true
        incomingIsLiveResolution = true
        if incoming != nil, incoming?.image == nil {
            incoming?.image = image
        }
        if phase == .finishing, !isMotionPulse || motionSettled {
            fadeOut(generation)
        } else if arrived, !isMotionPulse, incomingReady {
            reveal(generation)
        }
    }

    /// The new motion cover's first frame is ready; lift the frost.
    /// Only an incoming known-motion cover may lift it this way:
    /// on a dynamic -> static skip a ready edge can only be the
    /// outgoing video (or a stale pairing of it with the new
    /// album), and lifting on it cleared the frost onto the
    /// sharp outgoing cover before its release even started.
    func noteMotionReady() {
        guard isActive, isMotionPulse, arrived, incomingKnownMotion else { return }
        reveal(generation)
    }

    /// The motion model settled (phase idle, its frost gone):
    /// a reveal that finished ahead of it may now hand over.
    func noteMotionSettled() {
        guard isActive, isMotionPulse else { return }
        motionSettled = true
        if phase == .finishing { fadeOut(generation) }
    }

    /// The motion model started crossing/releasing/taking over:
    /// lift this frost in the same moment, over the same clock,
    /// so the outgoing layer, incoming layer, still card and
    /// frost all exchange together. Remembered if the song has
    /// not landed here yet.
    func noteMotionRevealStarted() {
        guard isActive, isMotionPulse else { return }
        motionRevealStarted = true
        guard arrived else { return }
        reveal(generation)
    }

    /// Immediate teardown (swipe took over, player closed, Reduce
    /// Motion enabled): no residue for the next transition.
    func cancel() {
        guard isActive else { return }
        generation += 1
        resetState()
    }

    // MARK: - Progress driving

    private func frostDuration(from start: CGFloat) -> Double {
        0.30 * Double(max(0.15, (Self.holdProgress - start) / Self.holdProgress))
    }

    private func animateProgress(to target: CGFloat, duration: Double) {
        withAnimation(.easeInOut(duration: duration)) { progress = target }
    }

    private func reveal(_ gen: Int) {
        guard gen == generation, isActive,
              phase == .frosting || phase == .holding || phase == .reversing else { return }
        phase = .revealing
        let remaining = Double(max(0, 1 - presentationProgress))
        // A motion pulse clears on the motion model's own
        // clock — the longer crossing when a dynamic cover is
        // clearing in, the release otherwise — so the single
        // frost layer and the cover exchange stay in step.
        // Incoming-dynamic frost clears on the motion frost's
        // own shortened leg (crossing * 0.72), not the full
        // crossing: the video is already front-loaded visible
        // by then, and holding this pulse to the full clock
        // read as a second settle after the cover arrived.
        let duration = isMotionPulse
            ? (incomingKnownMotion
               ? MotionCoverModel.crossingDuration * 0.72
               : MotionCoverModel.releaseDuration)
            : max(0.30, 0.62 * remaining)
        // Ease-in-out both ways: the frost clears gradually and
        // settles without a fast start snapping the card sharp.
        withAnimation(.easeInOut(duration: duration)) {
            progress = 1
        }
        schedule(gen, after: duration + 0.05) { [weak self] in
            self?.finishReveal(gen)
        }
    }

    private func reverse(_ gen: Int) {
        guard gen == generation, isActive,
              phase == .frosting || phase == .holding else { return }
        phase = .reversing
        withAnimation(.easeInOut(duration: 0.35)) { progress = 0 }
        schedule(gen, after: 0.40) { [weak self] in
            guard let self, self.phase == .reversing else { return }
            self.resetState()
        }
    }

    private func finishReveal(_ gen: Int) {
        guard gen == generation, isActive, phase == .revealing else { return }
        guard arrived else {
            phase = .holding
            animateProgress(to: Self.holdProgress, duration: 0.35)
            return
        }
        phase = .finishing
        // A motion pulse hands over only once the motion model
        // has settled: ending earlier swaps the visible frost
        // from this pulse to the motion model's own layer, and
        // if that strength is still up (unknown landing waiting
        // out its lookup) a second frost pulse pops over the
        // page. Bounded, so a motion state that never settles
        // cannot hold the overlay forever.
        if isMotionPulse, !motionSettled {
            schedule(gen, after: 3.5) { [weak self] in
                guard let self, self.phase == .finishing else { return }
                self.fadeOut(gen)
            }
            return
        }
        // Hand over at once when the live card already matches the
        // overlay (live artwork in, overlay already at live
        // resolution, no artwork to match, or a motion pulse over
        // the video). Otherwise the clear incoming card covers the
        // live placeholder a little longer, bounded by a grace
        // period, so the 1024 preview never steps to 1536 (or to
        // a placeholder) in plain sight.
        if isMotionPulse || liveArtworkReady || incomingIsLiveResolution
            || incoming == nil || incomingPicUrl == nil {
            fadeOut(gen)
        } else {
            schedule(gen, after: 1.2) { [weak self] in
                guard let self, self.phase == .finishing else { return }
                self.fadeOut(gen)
            }
        }
    }

    private func fadeOut(_ gen: Int) {
        guard gen == generation, isActive, !isFadingOut,
              phase == .revealing || phase == .finishing else { return }
        isFadingOut = true
        phase = .finishing
        // The overlay now matches the live card (size, corner,
        // shadow, scale, resolution), so this fade is only a
        // safety blend: keep it gentle and remove the overlay
        // strictly after it has fully faded, never mid-fade.
        withAnimation(.easeOut(duration: 0.28)) { overlayOpacity = 0 }
        schedule(gen, after: 0.32) { [weak self] in
            guard let self, self.isFadingOut else { return }
            self.resetState()
        }
    }

    private func resetState() {
        cancelTasks()
        var jump = Transaction()
        jump.disablesAnimations = true
        withTransaction(jump) {
            isActive = false
            progress = 0
            presentationProgress = 0
            overlayOpacity = 1
            outgoing = nil
            incoming = nil
            incomingHasNoArtwork = false
            outgoingTitleVisible = true
            isMotionPulse = false
            outgoingMotion = false
            incomingKnownMotion = false
            outgoingStartScale = 1
            outgoingStartX = 0
        }
        phase = .idle
        expectedIdentityKey = nil
        incomingPicUrl = nil
        arrived = false
        liveArtworkReady = false
        incomingIsLiveResolution = false
        motionRevealScheduled = false
        motionRevealStarted = false
        motionSettled = false
        isFadingOut = false
    }

    // MARK: - Incoming image / colors

    /// Prefer a resident 1536 copy (the live card's resolution) so
    /// the handover never steps in sharpness.
    private func adoptCachedLiveResolutionImage() {
        guard let incomingPicUrl,
              let url = incomingPicUrl.resizedImageURL(1536),
              let image = ImageCache.shared.cachedImage(for: url) else { return }
        incoming?.image = image
        incomingIsLiveResolution = true
    }

    private func startIncomingImageLoad(generation gen: Int) {
        guard let incomingPicUrl,
              let url = incomingPicUrl.resizedImageURL(1536),
              !incomingIsLiveResolution else { return }
        let task = Task { [weak self] in
            // A smaller resident variant surfaces first through the
            // preview handler, so a held frost can reveal on it
            // while the 1536 copy (coalesced with the live load)
            // finishes behind the clearing frost.
            let image = await ImageCache.shared.image(for: url) { preview in
                guard let self, self.generation == gen, self.isActive,
                      self.incoming?.image == nil else { return }
                self.incoming?.image = preview
                self.extractIncomingColorsIfNeeded(generation: gen)
                if self.arrived, !self.isMotionPulse { self.reveal(gen) }
            }
            guard let self, self.generation == gen, self.isActive,
                  let image else { return }
            self.incoming?.image = image
            self.incomingIsLiveResolution = true
            self.extractIncomingColorsIfNeeded(generation: gen)
            if self.phase == .finishing, !self.isMotionPulse || self.motionSettled {
                self.fadeOut(gen)
            } else if self.arrived, !self.isMotionPulse {
                self.reveal(gen)
            }
        }
        tasks.append(task)
    }

    private func extractIncomingColorsIfNeeded(generation gen: Int) {
        guard incoming?.colors == nil, let image = incoming?.image,
              let incomingPicUrl else { return }
        let task = Task { [weak self] in
            let colors = await ArtworkPalette.extractAsync(from: image, cacheKey: incomingPicUrl)
            guard let self, self.generation == gen, self.isActive,
                  self.incoming?.colors == nil else { return }
            self.incoming?.colors = colors
        }
        tasks.append(task)
    }

    // MARK: - Scheduling

    private func schedule(_ gen: Int, after delay: Double,
                          _ action: @escaping @MainActor () -> Void) {
        let task = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(delay)) } catch { return }
            guard let self, !Task.isCancelled,
                  self.generation == gen, self.isActive else { return }
            action()
        }
        tasks.append(task)
    }

    private func cancelTasks() {
        for task in tasks { task.cancel() }
        tasks.removeAll()
    }
}

// MARK: - Artwork overlay

#if os(iOS)
// The snapshot card it draws with is iOS-only, like the swipe.

/// The frosted card pair, laid over the live artwork layer
/// (portrait shared cover / split cover). Never hit-tests, so the
/// swipe gesture surface underneath is untouched. `baseScale` is
/// the resting paused shrink (portrait 0.74 / split 0.95), which
/// multiplies with the incoming card's own settle scale.
struct ButtonSkipArtworkOverlay: View {
    @ObservedObject var model: ButtonSkipTransitionModel
    let cardSize: CGFloat
    let cornerRadius: CGFloat
    let shadowOpacity: Double
    let shadowRadius: CGFloat
    let shadowY: CGFloat
    let baseScale: CGFloat

    var body: some View {
        Group {
            if model.isActive, !model.isMotionPulse || !model.outgoingMotion,
               let outgoing = model.outgoing {
                ButtonSkipArtworkCards(
                    progress: model.progress,
                    direction: model.direction,
                    outgoing: outgoing,
                    incoming: model.incoming,
                    incomingHasNoArtwork: model.incomingHasNoArtwork,
                    outgoingStartScale: model.outgoingStartScale,
                    outgoingStartX: model.outgoingStartX,
                    motionPulse: model.isMotionPulse,
                    cardSize: cardSize,
                    cornerRadius: cornerRadius,
                    shadowOpacity: shadowOpacity,
                    shadowRadius: shadowRadius,
                    shadowY: shadowY,
                    presentationBox: model
                )
                .scaleEffect(baseScale)
                .opacity(model.overlayOpacity)
            }
        }
        .frame(width: cardSize, height: cardSize)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}

private struct ButtonSkipArtworkCards: View, Animatable {
    var progress: CGFloat
    let direction: ButtonSkipDirection
    let outgoing: ArtworkSwipeSnapshot
    let incoming: ArtworkSwipeSnapshot?
    let incomingHasNoArtwork: Bool
    let outgoingStartScale: CGFloat
    let outgoingStartX: CGFloat
    /// Static -> known dynamic: retain only the outgoing card
    /// frosted; the incoming still card never renders.
    var motionPulse: Bool = false
    let cardSize: CGFloat
    let cornerRadius: CGFloat
    let shadowOpacity: Double
    let shadowRadius: CGFloat
    let shadowY: CGFloat
    let presentationBox: ButtonSkipTransitionModel

    var animatableData: CGFloat {
        get { progress }
        set { progress = newValue }
    }

    var body: some View {
        // `progress` is the presentation value while animating;
        // record it so a repeated tap continues from the frost on
        // screen (same pattern as the swipe cards).
        let _ = { presentationBox.presentationProgress = progress }()
        let hold = ButtonSkipTransitionModel.holdProgress
        let frost = buttonSkipSmoothstep(progress / hold)
        let reveal = buttonSkipSmoothstep((progress - hold) / (1 - hold))
        ZStack {
            card(outgoing, shadowOpacity: shadowOpacity)
                .scaleEffect((outgoingStartScale + (1 - outgoingStartScale) * frost)
                    * (1 + (motionPulse ? 0.05 : 0.03) * frost))
                .offset(x: outgoingStartX * (1 - frost))
                .blur(radius: Self.quantizedBlur(frost * (motionPulse ? 14 : 12)))
                .saturation(Double(1 - 0.35 * frost))
                .overlay { veil((motionPulse ? 0.38 : 0.32) * frost) }
                // Fade the outgoing card out over the reveal's
                // second half: held opaque through the first half
                // so the clear live cover cannot shine through the
                // still-translucent incoming card and weaken the
                // frost, then gone by reveal's end so its enlarged
                // blurred halo never lingers under the settled
                // card. With no incoming card to cover it (image
                // still loading at a forced reveal, or none
                // exists), the frost itself dissolves onto the
                // live card over the whole reveal instead.
                .opacity(Double(motionPulse
                    ? 1 - reveal
                    : incomingCardVisible
                    ? 1 - buttonSkipSmoothstep((reveal - 0.5) * 2)
                    : 1 - reveal))
            if incomingCardVisible, let incoming {
                // Same shadow parameters as the live card (passed
                // in by the overlay), fading in with the card's
                // own opacity, so the shadow is already at full
                // strength when the overlay hands over instead of
                // the live shadow suddenly appearing at removal.
                card(incoming, shadowOpacity: shadowOpacity)
                    .scaleEffect(direction.incomingScale
                        + (1 - direction.incomingScale) * reveal)
                    .offset(x: direction.incomingX * (1 - reveal))
                    .blur(radius: Self.quantizedBlur((1 - reveal) * 12))
                    .saturation(Double(0.65 + 0.35 * reveal))
                    .overlay { veil(0.32 * (1 - reveal)) }
                    .opacity(Double(reveal))
            }
        }
        .frame(width: cardSize, height: cardSize)
    }

    /// The incoming card only renders once it has an image (a
    /// placeholder fading in would flash), unless the song simply
    /// has no artwork and the placeholder is the live card too.
    private var incomingCardVisible: Bool {
        guard !motionPulse, let incoming else { return false }
        return incoming.image != nil || incomingHasNoArtwork
    }

    private func card(_ snapshot: ArtworkSwipeSnapshot,
                      shadowOpacity: Double) -> some View {
        ArtworkSwipeSnapshotCard(snapshot: snapshot, cardSize: cardSize,
                                 cornerRadius: cornerRadius,
                                 shadowOpacity: shadowOpacity,
                                 shadowRadius: shadowRadius, shadowY: shadowY)
    }

    private func veil(_ opacity: CGFloat) -> some View {
        RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
            .fill(.black.opacity(Double(opacity)))
            .frame(width: cardSize, height: cardSize)
            .allowsHitTesting(false)
    }

    /// Whole-step radii in 2pt increments: the large artwork is
    /// re-filtered only when the quantized radius changes, not at
    /// a new radius every frame.
    private static func quantizedBlur(_ radius: CGFloat) -> CGFloat {
        (radius / 2).rounded() * 2
    }
}

#endif

// MARK: - Metadata overlay

/// Title/artist frost, layered over the live metadata row without
/// touching the swipe's own metadata fade: while active the live
/// row (already showing the incoming song) is hidden, the outgoing
/// title blurs out over the first half and the incoming title
/// blurs in over the second, so they never overlap. A held frost
/// keeps the title blank until the song/image arrives, exactly
/// like the cover.
struct ButtonSkipMetadataLayer<Base: View>: View {
    @ObservedObject var model: ButtonSkipTransitionModel
    let titleFont: Font
    let subtitleFont: Font
    let alignment: HorizontalAlignment
    let width: CGFloat?
    let lineSpacing: CGFloat
    @ViewBuilder let base: () -> Base

    var body: some View {
        ButtonSkipMetadataFade(
            progress: model.isActive ? model.progress : 0,
            isActive: model.isActive,
            overlayOpacity: model.overlayOpacity,
            outgoing: model.outgoing,
            incoming: model.incoming,
            outgoingTitleVisible: model.outgoingTitleVisible,
            titleFont: titleFont,
            subtitleFont: subtitleFont,
            alignment: alignment,
            width: width,
            lineSpacing: lineSpacing,
            presentationBox: model
        ) {
            base()
        }
    }
}

private struct ButtonSkipMetadataFade<Base: View>: View, Animatable {
    var progress: CGFloat
    let isActive: Bool
    let overlayOpacity: Double
    let outgoing: ArtworkSwipeSnapshot?
    let incoming: ArtworkSwipeSnapshot?
    let outgoingTitleVisible: Bool
    let titleFont: Font
    let subtitleFont: Font
    let alignment: HorizontalAlignment
    let width: CGFloat?
    let lineSpacing: CGFloat
    let presentationBox: ButtonSkipTransitionModel
    @ViewBuilder let base: () -> Base

    var animatableData: CGFloat {
        get { progress }
        set { progress = newValue }
    }

    var body: some View {
        let _ = { if isActive { presentationBox.presentationProgress = progress } }()
        let outFraction = buttonSkipSmoothstep(progress * 2)
        let inFraction = buttonSkipSmoothstep(progress * 2 - 1)
        ZStack(alignment: Alignment(horizontal: alignment, vertical: .center)) {
            // During the final overlay fade the live row fades
            // back in as the snapshot title fades out, so a
            // superseded transition never swaps titles abruptly.
            base()
                .opacity(isActive ? 1 - overlayOpacity : 1)
                .allowsHitTesting(!isActive)
            if isActive, outgoingTitleVisible, let outgoing, progress < 0.5 {
                snapshotText(outgoing)
                    .blur(radius: (outFraction * 6).rounded())
                    .opacity(Double(1 - outFraction) * overlayOpacity)
            }
            if isActive, let incoming, progress > 0.5 {
                snapshotText(incoming)
                    .blur(radius: ((1 - inFraction) * 6).rounded())
                    .opacity(Double(inFraction) * overlayOpacity)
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
}

// MARK: - Background tint / motion pulse

/// Background tint for the button transition, parallel to (never
/// modifying) the swipe tint layer: ramps in with the frost,
/// crossfades outgoing to incoming palette, darkens at the frost
/// peak, and scales to zero as the reveal completes, over the
/// fluid background's own crossfade to the same colors.
struct ButtonSkipTintLayer: View {
    @ObservedObject var model: ButtonSkipTransitionModel

    var body: some View {
        Group {
            if model.isActive, !model.isMotionPulse {
                ButtonSkipTint(progress: model.progress,
                               from: model.outgoing?.colors ?? .fallback,
                               to: model.incoming?.colors,
                               overlayOpacity: model.overlayOpacity,
                               presentationBox: model)
            }
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}

private struct ButtonSkipTint: View, Animatable {
    var progress: CGFloat
    let from: ArtworkColors
    let to: ArtworkColors?
    let overlayOpacity: Double
    let presentationBox: ButtonSkipTransitionModel

    var animatableData: CGFloat {
        get { progress }
        set { progress = newValue }
    }

    var body: some View {
        let _ = { presentationBox.presentationProgress = progress }()
        let hold = ButtonSkipTransitionModel.holdProgress
        let ramp = buttonSkipSmoothstep(progress / hold)
        let crossfade = buttonSkipSmoothstep(progress)
        let reveal = buttonSkipSmoothstep((progress - hold) / (1 - hold))
        let peak = ramp * (1 - reveal)
        // The palette gradient also scales by (1 - reveal), so it
        // reaches zero exactly as the reveal completes — over the
        // fluid background's own crossfade to the same colors —
        // instead of still sitting at 55% strength and vanishing
        // only in the overlay's final fade.
        ZStack {
            gradient(from)
                .opacity(Double(0.55 * ramp * (1 - reveal) * (to == nil ? 1 : 1 - crossfade)))
            if let to {
                gradient(to)
                    .opacity(Double(0.55 * ramp * (1 - reveal) * crossfade))
            }
            Color.black.opacity(Double(0.26 * peak))
        }
        .opacity(overlayOpacity)
        .ignoresSafeArea()
    }

    private func gradient(_ colors: ArtworkColors) -> LinearGradient {
        LinearGradient(colors: [colors.primary, colors.secondary],
                       startPoint: .zero, endPoint: UnitPoint(x: 1, y: 1))
    }
}

/// Motion-cover fallback: a full-screen material frost plus
/// darkening pulse over the video (mounted above it in the
/// backdrop, below the controls), lifting when the new cover is
/// ready or the bounded wait expires. The title frost runs in the
/// metadata layer as usual; no second video is ever crossfaded.
struct ButtonSkipMotionPulseLayer: View {
    @ObservedObject var model: ButtonSkipTransitionModel

    var body: some View {
        Group {
            if model.isActive, model.isMotionPulse {
                ButtonSkipMotionPulse(progress: model.progress,
                                      overlayOpacity: model.overlayOpacity,
                                      incomingDynamic: model.incomingKnownMotion,
                                      presentationBox: model)
            }
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}

private struct ButtonSkipMotionPulse: View, Animatable {
    var progress: CGFloat
    let overlayOpacity: Double
    /// Static -> known dynamic peaks a touch more solid so the
    /// square visibly dissolves through the frost.
    let incomingDynamic: Bool
    let presentationBox: ButtonSkipTransitionModel

    var animatableData: CGFloat {
        get { progress }
        set { progress = newValue }
    }

    var body: some View {
        let _ = { presentationBox.presentationProgress = progress }()
        let hold = ButtonSkipTransitionModel.holdProgress
        let strength = buttonSkipSmoothstep(progress / hold)
            * (1 - buttonSkipSmoothstep((progress - hold) / (1 - hold)))
        ZStack {
            // Thin material at peak blurs the exchange underneath
            // (still card suppressed, video layers swapping)
            // without the regular material + heavy veil reading
            // as a black screen; the outgoing cover stays
            // faintly visible behind the frost.
            Rectangle().fill(.thinMaterial)
                .opacity(Double((incomingDynamic ? 0.96 : 0.85) * strength))
            Color.black.opacity(Double((incomingDynamic ? 0.22 : 0.16) * strength))
        }
        .opacity(overlayOpacity)
        .ignoresSafeArea()
    }
}
