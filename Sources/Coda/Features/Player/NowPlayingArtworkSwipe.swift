#if os(iOS)
import SwiftUI
import UIKit

/// Carries the artwork swipe offset to a sibling view (the portrait layout
/// draws the cover in an overlay above the gesture surface) without
/// re-evaluating the whole player on every finger movement: only views
/// observing this model redraw per frame.
final class ArtworkSwipeOffsetModel: ObservableObject {
    @Published var offset: CGFloat = 0
    /// Latest presentation (visual) offset, written by the transform as an
    /// animation runs; lets a new swipe take over mid-flight without a jump.
    var presentationOffset: CGFloat = 0
}

/// The now-playing artwork card that skips tracks with a horizontal swipe:
/// left for the next song, right for the previous one. A tap still opens/
/// closes as before. The card follows the finger with edge resistance, flies
/// out on a committed swipe and the new song's card springs in from the
/// other side carrying the flick's velocity.
///
/// The gestures are UIKit recognizers rather than a SwiftUI `DragGesture`:
/// the pan only begins when the drag is clearly horizontal, so a vertical
/// drag started on the cover still reaches the sheet's swipe-to-dismiss,
/// and a diagonal drag resolves to whichever axis clearly dominates.
struct NowPlayingArtworkSwipe<Content: View>: View {
    let cardWidth: CGFloat
    let canGoPrevious: Bool
    var canGoNext: Bool = true
    let onOpen: (() -> Void)?
    let onPrevious: () -> Void
    let onNext: () -> Void
    /// When set, the offset is published here instead of transforming the
    /// content (portrait: the visible cover is a sibling overlay).
    var offsetModel: ArtworkSwipeOffsetModel? = nil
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
    @State private var presentationBox = ArtworkSwipeOffsetModel()

    var body: some View {
        content()
            .overlay {
                ArtworkSwipeGestureSurface(
                    isEnabled: true,
                    onTap: onOpen,
                    onBegan: dragBegan,
                    onChanged: dragChanged,
                    onEnded: dragEnded,
                    onCancelled: dragCancelled
                )
                .accessibilityHidden(true)
            }
            .modifier(ArtworkSwipeTransform(offset: offsetModel == nil ? offset : 0,
                                            cardWidth: cardWidth,
                                            presentationBox: offsetModel == nil ? presentationBox : nil))
            .onDisappear { resetSwipeState() }
            .accessibilityElement(children: .ignore)
            .accessibilityAddTraits(onOpen == nil ? [] : .isButton)
            .accessibilityAction { onOpen?() }
            .accessibilityAction(named: Text("下一首")) { if canGoNext { onNext() } }
            .accessibilityAction(named: Text("上一首")) { if canGoPrevious { onPrevious() } }
    }

    private var travel: CGFloat { cardWidth + 80 }

    private func publish(_ value: CGFloat) {
        offset = value
        offsetModel?.offset = value
    }

    private func resetSwipeState() {
        settleGeneration += 1
        isSettling = false
        var jump = Transaction()
        jump.disablesAnimations = true
        withTransaction(jump) { publish(0) }
    }

    /// Rubber-band resistance past the card's travel or toward a side with
    /// no song, like a scroll view at its edge.
    private func resisted(_ dx: CGFloat) -> CGFloat {
        let blocked = (dx > 0 && !canGoPrevious) || (dx < 0 && !canGoNext)
        if blocked {
            return dx * 0.32
        }
        let limit = travel
        guard abs(dx) > limit else { return dx }
        let excess = abs(dx) - limit
        return (dx < 0 ? -1 : 1) * (limit + 44 * (1 - exp(-excess / 90)))
    }

    private func dragBegan() {
        // Take over any in-flight fly-out/spring from where the card is
        // visually, not from the animation's destination value.
        settleGeneration += 1
        isSettling = false
        dragBaseOffset = offsetModel?.presentationOffset ?? presentationBox.presentationOffset
        var jump = Transaction()
        jump.disablesAnimations = true
        withTransaction(jump) { publish(dragBaseOffset) }
    }

    private func dragChanged(_ dx: CGFloat) {
        publish(resisted(dragBaseOffset + dx))
    }

    private func dragCancelled() {
        springBack(velocity: 0)
    }

    private func springBack(velocity vx: CGFloat) {
        // Interpolating-spring initial velocity is relative to the
        // remaining distance (velocity / distance), as in CoverFlowView.
        // Stiffness/damping match response 0.42, dampingFraction 0.82.
        let distance = -offset
        let initialVelocity = distance == 0 ? 0
            : min(max(Double(vx / distance), -10), 10)
        settleGeneration += 1
        let generation = settleGeneration
        withAnimation(.interpolatingSpring(mass: 1, stiffness: 224, damping: 24.5,
                                           initialVelocity: initialVelocity)) {
            publish(0)
        }
        scheduleSettleEnd(generation: generation, after: 0.45)
    }

    private func scheduleSettleEnd(generation: Int, after delay: TimeInterval) {
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) {
            guard generation == settleGeneration else { return }
            isSettling = false
            if offset != 0 { publish(0) }
        }
    }

    private func dragEnded(_ rawDx: CGFloat, _ dy: CGFloat, _ vx: CGFloat) {
        let dx = dragBaseOffset + rawDx
        dragBaseOffset = 0
        // Project where the flick would land, as scroll views do, so a short
        // fast swipe commits and a long slow drag past halfway also does.
        let projected = dx + vx * 0.22
        let threshold = min(96, cardWidth * 0.26)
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
        let action = direction < 0 ? onNext : onPrevious
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
        isSettling = true
        settleGeneration += 1
        let generation = settleGeneration
        if reduceMotion {
            action()
            withAnimation(.easeOut(duration: 0.2)) { publish(0) }
            scheduleSettleEnd(generation: generation, after: 0.22)
            return
        }
        // Fly out at a pace matching the flick instead of a fixed duration.
        let remaining = max(travel - abs(offset), 40)
        let speed = max(abs(vx), 900)
        let outDuration = min(max(Double(remaining / speed), 0.12), 0.26)
        withAnimation(.easeOut(duration: outDuration)) {
            publish(direction * travel)
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + outDuration) {
            guard generation == settleGeneration else { return }
            action()
            var jump = Transaction()
            jump.disablesAnimations = true
            withTransaction(jump) { publish(-direction * travel) }
            DispatchQueue.main.async {
                guard generation == settleGeneration else { return }
                // Incoming card springs in with a hint of overshoot; the
                // background crossfades on the same track change.
                withAnimation(.spring(response: 0.48, dampingFraction: 0.84)) {
                    publish(0)
                }
                scheduleSettleEnd(generation: generation, after: 0.5)
            }
        }
    }
}

/// Follow-finger transform shared by the swipe content and the portrait
/// overlay cover: slight shrink and fade as the card leaves center.
struct ArtworkSwipeTransform: ViewModifier, Animatable {
    var offset: CGFloat
    let cardWidth: CGFloat
    var presentationBox: ArtworkSwipeOffsetModel? = nil

    var animatableData: CGFloat {
        get { offset }
        set { offset = newValue }
    }

    func body(content: Content) -> some View {
        // `offset` here is the presentation value while an animation runs.
        // A `let` statement, not a bare assignment: this body is a
        // ViewBuilder, where an assignment expression would be read as a
        // `()` view.
        let _ = { presentationBox?.presentationOffset = offset }()
        let fraction = min(abs(offset) / max(cardWidth, 1), 1)
        content
            .scaleEffect(1 - fraction * 0.05)
            .opacity(Double(1 - fraction * 0.55))
            .offset(x: offset)
    }
}

/// Tap and horizontal pan recognizers over the artwork card.
private struct ArtworkSwipeGestureSurface: UIViewRepresentable {
    var isEnabled: Bool
    var onTap: (() -> Void)?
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
        let pan = UIPanGestureRecognizer(target: context.coordinator,
                                         action: #selector(Coordinator.handlePan(_:)))
        pan.delegate = context.coordinator
        let tap = UITapGestureRecognizer(target: context.coordinator,
                                         action: #selector(Coordinator.handleTap(_:)))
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
        /// Axis lock for the current touch: once horizontal wins, vertical
        /// drift neither moves the card nor hands the touch to the sheet.
        private var lockedHorizontal = false

        init(parent: ArtworkSwipeGestureSurface) { self.parent = parent }

        @objc func handleTap(_ gesture: UITapGestureRecognizer) {
            guard gesture.state == .ended, parent.isEnabled else { return }
            parent.onTap?()
        }

        @objc func handlePan(_ gesture: UIPanGestureRecognizer) {
            // Window coordinates: the card itself moves with the finger.
            let translation = gesture.translation(in: nil)
            switch gesture.state {
            case .began:
                lockedHorizontal = true
                parent.onBegan()
            case .changed:
                guard lockedHorizontal else { return }
                parent.onChanged(translation.x)
            case .ended:
                let wasLocked = lockedHorizontal
                lockedHorizontal = false
                guard wasLocked else { return }
                parent.onEnded(translation.x, translation.y, gesture.velocity(in: nil).x)
            case .cancelled, .failed:
                lockedHorizontal = false
                parent.onCancelled()
            default:
                break
            }
        }

        func gestureRecognizerShouldBegin(_ gesture: UIPanGestureRecognizer) -> Bool {
            guard let pan = gesture as? UIPanGestureRecognizer else { return true }
            guard parent.isEnabled else { return false }
            // Clearly horizontal only: a mostly-vertical drag must stay with
            // the sheet's swipe-to-dismiss, and a diagonal one must not
            // half-commit to either. Slow drags still qualify once their
            // direction is unambiguous.
            let velocity = pan.velocity(in: nil)
            let translation = pan.translation(in: nil)
            let horizontal = max(abs(velocity.x), abs(translation.x) * 8)
            let vertical = max(abs(velocity.y), abs(translation.y) * 8)
            return horizontal > vertical * 1.4 && horizontal > 24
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
