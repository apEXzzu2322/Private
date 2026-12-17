#if os(iOS)
import SwiftUI
import UIKit

enum ArtworkSwipeMetrics {
    /// Gap between the current card and the adjacent one, as in a
    /// paging carousel: one page is card width + gap.
    static let gap: CGFloat = 24
}

/// The now-playing artwork card that skips tracks with a horizontal
/// swipe: left for the next song, right for the previous one. A tap
/// still opens/closes as before.
///
/// Paging feel: the card follows the finger 1:1, the adjacent song's
/// card slides in with it (rendered by `ArtworkSwipeCards` from the
/// shared model), and on release it either springs back or snaps one
/// page over with the flick's velocity and a soft rebound. The track
/// changes the moment a commit lifts off; the model freezes the
/// three cards/title/colors so the visuals settle onto the incoming
/// song and only then swap to the live state in one step.
///
/// The gestures are UIKit recognizers rather than a SwiftUI
/// `DragGesture`: the pan only begins when the drag is clearly
/// horizontal, so a vertical drag started on the cover still reaches
/// the sheet's swipe-to-dismiss, and a diagonal drag resolves to
/// whichever axis clearly dominates.
struct NowPlayingArtworkSwipe<Content: View>: View {
    let cardWidth: CGFloat
    let canGoPrevious: Bool
    var canGoNext: Bool = true
    let onOpen: (() -> Void)?
    let onPrevious: () -> Void
    let onNext: () -> Void
    /// When set, the offset and snapshots live here so sibling views
    /// (portrait overlay cover, background tint, title) can follow.
    var offsetModel: ArtworkSwipeOffsetModel? = nil
    /// Visual scale of the resting card (paused shrink). The gesture
    /// surface matches the card the user sees, not the layout frame.
    var surfaceScale: CGFloat = 1
    @ViewBuilder let content: () -> Content

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var offset: CGFloat = 0
    @State private var isSettling = false
    /// Invalidates pending settle completions when the view disappears or a
    /// new gesture takes over, so offset state can never be left stranded.
    @State private var settleGeneration = 0
    /// Offset when the current touch began, so a swipe can take over an
    /// in-flight settle animation from its visual position.
    @State private var dragBaseOffset: CGFloat = 0
    @StateObject private var internalModel = ArtworkSwipeOffsetModel()

    private var model: ArtworkSwipeOffsetModel { offsetModel ?? internalModel }
    private var pageWidth: CGFloat { cardWidth + ArtworkSwipeMetrics.gap }

    var body: some View {
        content()
            .overlay {
                // The surface follows the card partway as it is pulled
                // or settles, so a displaced card can still be grabbed
                // where it is seen; clamped so part of it always stays
                // inside the layout frame's hit area.
                ArtworkSwipeGestureLayer(
                    offset: offset,
                    cardWidth: cardWidth,
                    surfaceScale: surfaceScale,
                    onTap: handleTap,
                    onBegan: dragBegan,
                    onChanged: dragChanged,
                    onEnded: dragEnded,
                    onCancelled: dragCancelled
                )
                .accessibilityHidden(true)
            }
            .onAppear { model.pageWidth = pageWidth }
            .onChange(of: cardWidth) { _ in model.pageWidth = pageWidth }
            .onDisappear { resetSwipeState() }
            .accessibilityElement(children: .ignore)
            .accessibilityAddTraits(onOpen == nil ? [] : .isButton)
            .accessibilityAction { onOpen?() }
            .accessibilityAction(named: Text("下一首")) { if canGoNext { onNext() } }
            .accessibilityAction(named: Text("上一首")) { if canGoPrevious { onPrevious() } }
    }

    private func publish(_ value: CGFloat) {
        offset = value
        model.offset = value
    }

    private func resetSwipeState() {
        settleGeneration += 1
        isSettling = false
        dragBaseOffset = 0
        var jump = Transaction()
        jump.disablesAnimations = true
        withTransaction(jump) {
            offset = 0
            model.resetTransient()
        }
    }

    /// A tap while a committed skip is still settling must not close
    /// the player or cancel the skip: it lands the incoming card at
    /// once. A tap during a spring-back likewise just settles it.
    private func handleTap() {
        if let frozen = model.frozen {
            settleGeneration += 1
            finishCommit(direction: frozen.direction, generation: settleGeneration)
            isSettling = false
            return
        }
        if isSettling {
            settleGeneration += 1
            isSettling = false
            var jump = Transaction()
            jump.disablesAnimations = true
            withTransaction(jump) { publish(0) }
            model.presentationOffset = 0
            return
        }
        onOpen?()
    }

    /// Whether a preview card exists toward `direction` (-1 next,
    /// +1 previous). Without one (FM refill, Qishui continuation)
    /// the card rubber-bands instead of paging into empty space,
    /// but a committed flick still skips.
    private func hasPreview(direction: CGFloat) -> Bool {
        direction < 0 ? model.next != nil : model.previous != nil
    }

    /// Rubber-band resistance past one page or toward a side with no
    /// preview card, like a scroll view at its edge.
    private func resisted(_ dx: CGFloat) -> CGFloat {
        let blocked = (dx > 0 && (!canGoPrevious || !hasPreview(direction: 1)))
            || (dx < 0 && (!canGoNext || !hasPreview(direction: -1)))
        if blocked {
            // No preview card (FM refill, Qishui continuation, queue
            // end): a soft rubber band that still travels visibly
            // with the finger — a near-frozen card read as "cannot
            // swipe" on the last Qishui track — capped well short of
            // a page so it never pages into empty space.
            let cap = pageWidth * 0.42
            return (dx < 0 ? -1 : 1) * cap * (1 - exp(-abs(dx) / (pageWidth * 0.55)))
        }
        let limit = pageWidth
        guard abs(dx) > limit else { return dx }
        let excess = abs(dx) - limit
        return (dx < 0 ? -1 : 1) * (limit + 44 * (1 - exp(-excess / 90)))
    }

    private func dragBegan() {
        // Take over any in-flight snap/spring from where the card is
        // visually, not from the animation's destination value.
        settleGeneration += 1
        // Only a running settle has a presentation offset worth
        // taking over; at rest it must equal the model offset, and
        // trusting a stale mirror after the cards layer unmounted
        // (lyrics page, rotation) would jump the card on grab.
        let presentation = isSettling ? model.presentationOffset : model.offset
        isSettling = false
        if let frozen = model.frozen {
            // A commit already changed the track; rebase so the new
            // current card sits exactly where the incoming frozen
            // card was, then keep dragging from there. Dragging back
            // now heads for the song just left, as it should. Rotate
            // the trio first so the reverse preview/tint/title are
            // the song just left, not the stale neighbours.
            model.rotateAfterCommit(frozen)
            model.frozen = nil
            model.tintHold = nil
            dragBaseOffset = presentation - frozen.direction * pageWidth
        } else {
            dragBaseOffset = presentation
        }
        var jump = Transaction()
        jump.disablesAnimations = true
        withTransaction(jump) { publish(dragBaseOffset) }
    }

    private func dragChanged(_ dx: CGFloat) {
        publish(resisted(dragBaseOffset + dx))
    }

    private func dragCancelled() {
        // Cancellation (second finger, system interruption) after a
        // commit was grabbed mid-settle must never spring the frozen
        // trio back over the song already playing: land the commit.
        if let frozen = model.frozen {
            settleGeneration += 1
            let generation = settleGeneration
            isSettling = true
            let target = frozen.direction * pageWidth
            withAnimation(snapAnimation(velocity: 0, target: target)) {
                publish(target)
            }
            scheduleSettleEnd(generation: generation, after: 0.55) {
                finishCommit(direction: frozen.direction, generation: generation)
            }
            return
        }
        springBack(velocity: 0)
    }

    /// Native-feeling snap spring: response 0.42 with a soft rebound
    /// (damping fraction 0.86), carrying the release velocity.
    /// Interpolating-spring initial velocity is relative to the
    /// remaining distance (velocity / distance), as in CoverFlowView.
    private func snapAnimation(velocity vx: CGFloat, target: CGFloat) -> Animation {
        let distance = target - offset
        let initialVelocity = distance == 0 ? 0
            : min(max(Double(vx / distance), -10), 10)
        return .interpolatingSpring(mass: 1, stiffness: 224, damping: 25.7,
                                    initialVelocity: initialVelocity)
    }

    private func springBack(velocity vx: CGFloat) {
        settleGeneration += 1
        let generation = settleGeneration
        isSettling = true
        withAnimation(snapAnimation(velocity: vx, target: 0)) {
            publish(0)
        }
        scheduleSettleEnd(generation: generation, after: 0.5)
    }

    private func scheduleSettleEnd(generation: Int, after delay: TimeInterval,
                                   onFinish: (() -> Void)? = nil) {
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) {
            guard generation == settleGeneration else { return }
            isSettling = false
            if let onFinish {
                onFinish()
            } else {
                if offset != 0 { publish(0) }
                model.presentationOffset = 0
            }
        }
    }

    private func dragEnded(_ rawDx: CGFloat, _ dy: CGFloat, _ vx: CGFloat) {
        let dx = dragBaseOffset + rawDx
        dragBaseOffset = 0
        // Project where the flick would land, as scroll views do, so a short
        // fast swipe commits and a long slow drag past halfway also does.
        let projected = dx + vx * 0.22
        let threshold = min(110, pageWidth * 0.30)
        let commits = abs(dx) > 12
            && (abs(projected) > threshold || abs(dx) > cardWidth * 0.42)
            && (vx == 0 || (vx < 0) == (dx < 0) || abs(dx) > cardWidth * 0.42)
        let direction: CGFloat = dx < 0 ? -1 : 1
        // Release check: a drag that curved diagonal after locking springs
        // back instead of skipping; the sheet keeps its vertical drags.
        guard commits, abs(dx) > abs(dy) * 1.2,
              direction < 0 ? canGoNext : canGoPrevious else {
            springBack(velocity: vx)
            return
        }
        commit(direction: direction, velocity: vx)
    }

    private func commit(direction: CGFloat, velocity vx: CGFloat) {
        let action = direction < 0 ? onNext : onPrevious
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
        settleGeneration += 1
        let generation = settleGeneration
        if reduceMotion {
            action()
            var jump = Transaction()
            jump.disablesAnimations = true
            withTransaction(jump) { publish(0) }
            model.presentationOffset = 0
            return
        }
        isSettling = true
        // Freeze the trio before the track changes, then skip at
        // once so the audio follows the gesture; the frozen cards
        // snap one page over and hand back to the live state.
        model.frozen = ArtworkSwipeOffsetModel.Frozen(
            current: model.current, previous: model.previous,
            next: model.next, direction: direction)
        model.tintHold = nil
        action()
        let target = direction * pageWidth
        withAnimation(snapAnimation(velocity: vx, target: target)) {
            publish(target)
        }
        scheduleSettleEnd(generation: generation, after: 0.55) {
            finishCommit(direction: direction, generation: generation)
        }
    }

    private func finishCommit(direction: CGFloat, generation: Int) {
        let incoming = direction < 0 ? model.frozen?.next : model.frozen?.previous
        if let frozen = model.frozen {
            model.rotateAfterCommit(frozen)
        }
        if let incoming, let image = incoming.image {
            model.heldImage = (incoming.identityKey, image)
        }
        var jump = Transaction()
        jump.disablesAnimations = true
        withTransaction(jump) {
            publish(0)
            model.frozen = nil
        }
        model.presentationOffset = 0
        // The tint is already at the new song's colors; fade it out
        // over the fluid background's own crossfade, no step.
        if let colors = incoming?.colors {
            model.tintHold = ArtworkSwipeOffsetModel.TintHold(colors: colors, opacity: 0.55)
            withAnimation(.easeOut(duration: 0.5)) {
                model.tintHold?.opacity = 0
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.55) {
                guard generation == settleGeneration else { return }
                model.tintHold = nil
            }
        }
    }
}

/// The three paging cards: previous, current (the caller's content)
/// and next, all moving with the finger. Adjacent cards ease in
/// scale/opacity as they approach center; corner radius and shadow
/// match the current card so the trio reads as one floating set.
/// `Animatable` on the offset so a snap spring interpolates here
/// and the presentation offset can be recorded for mid-flight grabs.
struct ArtworkSwipeCards<Current: View>: View, Animatable {
    var offset: CGFloat
    let cardSize: CGFloat
    let pageWidth: CGFloat
    let previous: ArtworkSwipeSnapshot?
    let next: ArtworkSwipeSnapshot?
    let cornerRadius: CGFloat
    let shadowOpacity: Double
    let shadowRadius: CGFloat
    let shadowY: CGFloat
    /// Scale of an adjacent card once centered (paused shrink).
    var neighborBaseScale: CGFloat = 1
    /// A motion cover owns the page at rest: the still current card
    /// fades in only as a swipe pulls it away from center.
    var motionCoverReady: Bool = false
    /// A known motion cover is still loading: like `motionCoverReady`
    /// the still card stays hidden at rest (the blurred backdrop is
    /// the placeholder) so it never flashes before the video, and
    /// only fades in as a swipe pulls it away from center.
    var stillSuppressed: Bool = false
    var presentationBox: ArtworkSwipeOffsetModel? = nil
    @ViewBuilder let current: () -> Current

    var animatableData: CGFloat {
        get { offset }
        set { offset = newValue }
    }

    var body: some View {
        // `offset` here is the presentation value while an animation runs.
        // A `let` statement, not a bare assignment: this body is a
        // ViewBuilder, where an assignment expression would be read as a
        // `()` view.
        let _ = { presentationBox?.presentationOffset = offset }()
        let progress = pageWidth > 0
            ? min(abs(offset) / pageWidth, 1) : 0
        // The two cards are always one page apart (card + 24pt gap),
        // so they can never overlap; the outgoing card blurs and
        // dims as it leaves, the incoming one starts blurred and
        // clears as it centers. Blur radii are quantized to whole
        // points and capped at 10 (under the gap, so the blur halo
        // never reaches the other card) instead of re-filtering the
        // large artwork at a new radius every frame. Without a
        // heading card (rubber band) the current card stays clear.
        let heading = offset < 0 ? next : previous
        let currentBlur = heading == nil ? 0 : (progress * 10).rounded()
        ZStack {
            // Only the heading side renders, so at rest no adjacent
            // card peeks beside the current one in landscape layouts.
            if offset > 0, let previous {
                neighborCard(previous, progress: progress)
                    .offset(x: offset - pageWidth)
            }
            current()
                .scaleEffect(1 - 0.02 * progress)
                .blur(radius: currentBlur)
                .opacity(motionCoverReady || stillSuppressed
                    ? Double(progress)
                    : Double(1 - 0.18 * progress))
                .offset(x: offset)
            if offset < 0, let next {
                neighborCard(next, progress: progress)
                    .offset(x: offset + pageWidth)
            }
        }
        .frame(width: cardSize, height: cardSize)
    }

    private func neighborCard(_ snapshot: ArtworkSwipeSnapshot,
                              progress: CGFloat) -> some View {
        ArtworkSwipeSnapshotCard(snapshot: snapshot, cardSize: cardSize,
                                 cornerRadius: cornerRadius,
                                 shadowOpacity: shadowOpacity,
                                 shadowRadius: shadowRadius, shadowY: shadowY)
            .scaleEffect(neighborBaseScale * (0.96 + 0.04 * progress))
            .blur(radius: ((1 - progress) * 10).rounded())
            .opacity(Double(min(1, progress * 1.6)))
    }
}

/// A still cover card with the player page's corner radius and
/// floating shadow; placeholder while its image loads.
struct ArtworkSwipeSnapshotCard: View {
    let snapshot: ArtworkSwipeSnapshot
    let cardSize: CGFloat
    let cornerRadius: CGFloat
    let shadowOpacity: Double
    let shadowRadius: CGFloat
    let shadowY: CGFloat

    var body: some View {
        Rectangle().fill(.white.opacity(0.06))
            .overlay {
                if let image = snapshot.image {
                    Image(platformImage: image)
                        .resizable()
                        .aspectRatio(contentMode: .fill)
                } else {
                    Image(systemName: "music.note")
                        .font(.system(size: 48, weight: .light))
                        .foregroundStyle(.white.opacity(0.3))
                }
            }
            .frame(width: cardSize, height: cardSize)
            .clipped()
            .clipShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
            // Same hairline glass edge as the current card, so the
            // trio reads as one floating set at every progress.
            .overlay {
                RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                    .strokeBorder(.white.opacity(0.14), lineWidth: 0.5)
            }
            .shadow(color: .black.opacity(shadowOpacity), radius: shadowRadius, y: shadowY)
    }
}

/// Observing wrapper around `ArtworkSwipeCards`: only this layer
/// redraws per finger movement. While a commit settles, the frozen
/// current card replaces the live content (the track has already
/// changed underneath); afterwards the held incoming image covers
/// until the page's own artwork load lands.
struct ArtworkSwipeCardsLayer<Current: View>: View {
    @ObservedObject var model: ArtworkSwipeOffsetModel
    let cardSize: CGFloat
    let cornerRadius: CGFloat
    let shadowOpacity: Double
    let shadowRadius: CGFloat
    let shadowY: CGFloat
    var neighborBaseScale: CGFloat = 1
    var motionCoverReady: Bool = false
    var stillSuppressed: Bool = false
    let liveImage: PlatformImage?
    let liveIdentityKey: String?
    /// The neighbour scale actually drawn. `neighborBaseScale`
    /// flips with `isPlaying` the moment a commit starts playback
    /// (paused 0.95 -> playing 1); drawn raw, the incoming card
    /// jumped bigger mid-settle / on landing. Easing the drawn
    /// value with the live card's own spring lands it at the live
    /// card's scale exactly as the frozen trio hands over.
    @State private var drawnNeighborScale: CGFloat?
    @ViewBuilder let current: (PlatformImage?) -> Current

    var body: some View {
        let displayedImage = liveImage
            ?? model.heldImage.flatMap { $0.identityKey == liveIdentityKey ? $0.image : nil }
        ArtworkSwipeCards(
            offset: model.offset,
            cardSize: cardSize,
            pageWidth: model.pageWidth > 0
                ? model.pageWidth : cardSize + ArtworkSwipeMetrics.gap,
            previous: model.frozen?.previous ?? model.previous,
            next: model.frozen?.next ?? model.next,
            cornerRadius: cornerRadius,
            shadowOpacity: shadowOpacity,
            shadowRadius: shadowRadius,
            shadowY: shadowY,
            neighborBaseScale: drawnNeighborScale ?? neighborBaseScale,
            motionCoverReady: motionCoverReady,
            stillSuppressed: stillSuppressed,
            presentationBox: model
        ) {
            if let frozenCurrent = model.frozen?.current {
                ArtworkSwipeSnapshotCard(snapshot: frozenCurrent, cardSize: cardSize,
                                         cornerRadius: cornerRadius,
                                         shadowOpacity: shadowOpacity,
                                         shadowRadius: shadowRadius, shadowY: shadowY)
            } else {
                current(displayedImage)
            }
        }
        .onAppear { drawnNeighborScale = neighborBaseScale }
        .onChange(of: neighborBaseScale) { scale in
            withAnimation(AppAnimation.bouncy) { drawnNeighborScale = scale }
        }
    }
}

/// Background tint that follows swipe progress: the gradient colors
/// interpolate from the current song's palette to the heading
/// song's, fading in with progress, so the backdrop is already at
/// the new song's colors when the card lands. Sits above the fluid
/// background, below the motion cover.
struct ArtworkSwipeTintLayer: View {
    @ObservedObject var model: ArtworkSwipeOffsetModel
    /// Nil while the current song's palette is not extracted yet:
    /// the tint then fades straight to the heading colors instead
    /// of borrowing the previous song's palette.
    let currentColors: ArtworkColors?

    var body: some View {
        ArtworkSwipeTint(offset: model.offset,
                         pageWidth: model.pageWidth,
                         from: model.frozen?.current?.colors ?? currentColors
                             ?? model.headingSnapshot?.colors ?? .fallback,
                         to: model.headingSnapshot?.colors,
                         hold: model.tintHold)
            .allowsHitTesting(false)
            .accessibilityHidden(true)
    }
}

private struct ArtworkSwipeTint: View, Animatable {
    var offset: CGFloat
    let pageWidth: CGFloat
    let from: ArtworkColors
    let to: ArtworkColors?
    let hold: ArtworkSwipeOffsetModel.TintHold?

    var animatableData: CGFloat {
        get { offset }
        set { offset = newValue }
    }

    var body: some View {
        // Smoothstepped so the palette eases away from the current
        // song and settles into the heading one instead of tracking
        // the finger linearly at both ends.
        let raw = pageWidth > 0 ? min(abs(offset) / pageWidth, 1) : 0
        let progress = raw * raw * (3 - 2 * raw)
        Group {
            if let to, progress > 0 {
                LinearGradient(
                    colors: [Self.lerp(from.primary, to.primary, progress),
                             Self.lerp(from.secondary, to.secondary, progress)],
                    startPoint: .zero, endPoint: UnitPoint(x: 1, y: 1))
                    .opacity(Double(progress) * 0.55)
            } else if let hold {
                LinearGradient(colors: [hold.colors.primary, hold.colors.secondary],
                               startPoint: .zero, endPoint: UnitPoint(x: 1, y: 1))
                    .opacity(hold.opacity)
            }
        }
        .ignoresSafeArea()
    }

    private static func lerp(_ a: Color, _ b: Color, _ t: CGFloat) -> Color {
        var ar: CGFloat = 0, ag: CGFloat = 0, ab: CGFloat = 0, aa: CGFloat = 0
        var br: CGFloat = 0, bg: CGFloat = 0, bb: CGFloat = 0, ba: CGFloat = 0
        UIColor(a).getRed(&ar, green: &ag, blue: &ab, alpha: &aa)
        UIColor(b).getRed(&br, green: &bg, blue: &bb, alpha: &ba)
        return Color(red: Double(ar + (br - ar) * t),
                     green: Double(ag + (bg - ag) * t),
                     blue: Double(ab + (bb - ab) * t))
    }
}

/// Fades the motion cover out as a swipe leaves center (the still
/// cards take over), and back in as it returns, tied to the same
/// presentation offset as the cards.
struct ArtworkSwipeMotionFade<Content: View>: View, Animatable {
    var offset: CGFloat
    let pageWidth: CGFloat
    let immersive: Bool
    @ViewBuilder let content: () -> Content

    var animatableData: CGFloat {
        get { offset }
        set { offset = newValue }
    }

    var body: some View {
        let progress = pageWidth > 0 ? min(abs(offset) / pageWidth, 1) : 0
        content()
            .opacity(immersive ? Double(1 - progress) : 0)
    }
}

/// Observing wrapper for `ArtworkSwipeMotionFade`, so the fade
/// follows the finger without re-evaluating the backdrop.
struct ArtworkSwipeMotionLayer<Content: View>: View {
    @ObservedObject var model: ArtworkSwipeOffsetModel
    let immersive: Bool
    @ViewBuilder let content: () -> Content

    var body: some View {
        ArtworkSwipeMotionFade(offset: model.offset,
                               pageWidth: model.pageWidth,
                               immersive: immersive) {
            content()
        }
    }
}

/// The gesture surface tracks the card's offset (clamped) and
/// matches its resting visual scale. `Animatable` on the offset,
/// like the cards: while a settle spring runs the surface follows
/// the presentation (visual) position, not the animation's target,
/// so a mid-settle grab lands on the card the user actually sees.
private struct ArtworkSwipeGestureLayer: View, Animatable {
    var offset: CGFloat
    let cardWidth: CGFloat
    let surfaceScale: CGFloat
    var onTap: () -> Void
    var onBegan: () -> Void
    var onChanged: (CGFloat) -> Void
    var onEnded: (CGFloat, CGFloat, CGFloat) -> Void
    var onCancelled: () -> Void

    var animatableData: CGFloat {
        get { offset }
        set { offset = newValue }
    }

    var body: some View {
        ArtworkSwipeGestureSurface(
            onTap: onTap, onBegan: onBegan, onChanged: onChanged,
            onEnded: onEnded, onCancelled: onCancelled
        )
        .frame(width: cardWidth * surfaceScale,
               height: cardWidth * surfaceScale)
        .offset(x: min(max(offset, -cardWidth * 0.5), cardWidth * 0.5))
    }
}

/// A pan that stays `.possible` until the drag's axis is clear, so a
/// diagonal start is not judged dead at the first sample (the old
/// `gestureRecognizerShouldBegin` gate failed the whole touch), and
/// a vertical drag still reaches the sheet's swipe-to-dismiss
/// because this recognizer never begins for it. Vertical wins ties:
/// it locks out earlier and at a shallower ratio than horizontal
/// locks in. A sustained diagonal fails after 44pt either way.
private final class ArtworkHorizontalPan: UIPanGestureRecognizer {
    /// The one touch tracked; extra fingers never re-seed the
    /// start point (a jump) or reach `super` (maximum one touch).
    private weak var activeTouch: UITouch?
    private var startPoint: CGPoint?

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent) {
        guard activeTouch == nil, touches.count == 1,
              let touch = touches.first else { return }
        activeTouch = touch
        super.touchesBegan(touches, with: event)
        startPoint = touch.location(in: nil)
    }

    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent) {
        guard let activeTouch, touches.contains(activeTouch) else {
            if activeTouch == nil, state == .possible { state = .failed }
            return
        }
        guard state == .possible else {
            super.touchesMoved([activeTouch], with: event)
            return
        }
        guard let startPoint else {
            state = .failed
            return
        }
        let point = activeTouch.location(in: nil)
        let dx = point.x - startPoint.x
        let dy = point.y - startPoint.y
        let ax = abs(dx), ay = abs(dy)
        if ax >= 10, ax >= ay * 1.4 {
            // No super call on this sample: `.began` must be
            // delivered before any `.changed`.
            state = .began
        } else if (ay >= 10 && ay >= ax * 1.15) || hypot(dx, dy) >= 44 {
            state = .failed
        }
        // Otherwise stay possible: more travel will decide.
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent) {
        guard let activeTouch, touches.contains(activeTouch) else { return }
        self.activeTouch = nil
        startPoint = nil
        super.touchesEnded([activeTouch], with: event)
    }

    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent) {
        guard let activeTouch, touches.contains(activeTouch) else { return }
        self.activeTouch = nil
        startPoint = nil
        super.touchesCancelled([activeTouch], with: event)
    }

    override func reset() {
        activeTouch = nil
        startPoint = nil
        super.reset()
    }
}

/// Tap and horizontal pan recognizers over the artwork card.
private struct ArtworkSwipeGestureSurface: UIViewRepresentable {
    var onTap: () -> Void
    var onBegan: () -> Void
    var onChanged: (CGFloat) -> Void
    var onEnded: (CGFloat, CGFloat, CGFloat) -> Void
    var onCancelled: () -> Void

    func makeCoordinator() -> Coordinator { Coordinator(parent: self) }

    func makeUIView(context: Context) -> UIView {
        let view = UIView()
        view.backgroundColor = .clear
        view.isAccessibilityElement = false
        view.accessibilityElementsHidden = true
        let pan = ArtworkHorizontalPan(target: context.coordinator,
                                       action: #selector(Coordinator.handlePan(_:)))
        pan.delegate = context.coordinator
        // Single finger only: a second touch must not shift the
        // centroid mid-drag or cancel a committed skip's settle.
        pan.minimumNumberOfTouches = 1
        pan.maximumNumberOfTouches = 1
        let tap = UITapGestureRecognizer(target: context.coordinator,
                                         action: #selector(Coordinator.handleTap(_:)))
        tap.numberOfTouchesRequired = 1
        tap.require(toFail: pan)
        view.addGestureRecognizer(pan)
        view.addGestureRecognizer(tap)
        return view
    }

    func updateUIView(_ view: UIView, context: Context) {
        context.coordinator.parent = self
    }

    final class Coordinator: NSObject, UIGestureRecognizerDelegate {
        var parent: ArtworkSwipeGestureSurface
        /// Translation at lock-in: reported travel starts at zero so
        /// the card does not jump by the pre-lock distance.
        private var baseTranslation: CGPoint = .zero
        private var lockedHorizontal = false

        init(parent: ArtworkSwipeGestureSurface) { self.parent = parent }

        @objc func handleTap(_ gesture: UITapGestureRecognizer) {
            guard gesture.state == .ended else { return }
            parent.onTap()
        }

        @objc func handlePan(_ gesture: UIPanGestureRecognizer) {
            // Window coordinates: the card itself moves with the finger.
            let translation = gesture.translation(in: nil)
            switch gesture.state {
            case .began:
                lockedHorizontal = true
                baseTranslation = translation
                parent.onBegan()
            case .changed:
                guard lockedHorizontal else { return }
                parent.onChanged(translation.x - baseTranslation.x)
            case .ended:
                let wasLocked = lockedHorizontal
                lockedHorizontal = false
                guard wasLocked else { return }
                parent.onEnded(translation.x - baseTranslation.x,
                               translation.y - baseTranslation.y,
                               gesture.velocity(in: nil).x)
            case .cancelled, .failed:
                let wasLocked = lockedHorizontal
                lockedHorizontal = false
                // A pan that never locked horizontal (vertical drag
                // handed to the sheet) must not spring the card.
                if wasLocked { parent.onCancelled() }
            default:
                break
            }
        }

        func gestureRecognizer(
            _ gestureRecognizer: UIGestureRecognizer,
            shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer
        ) -> Bool {
            false
        }
    }
}
#endif
