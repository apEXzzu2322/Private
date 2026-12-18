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
    /// Commit-only skip actions (a swipe that actually pages),
    /// distinct from the accessibility actions above: the player
    /// page prepares the motion-cover takeover and defers its
    /// reveal until `onCommitLanding`, which an accessibility
    /// skip — no card ever slides — must not arm.
    var onCommitPrevious: (() -> Void)? = nil
    var onCommitNext: (() -> Void)? = nil
    /// The committed card landed (settle finished, tapped home,
    /// or grabbed after the track already changed).
    var onCommitLanding: (() -> Void)? = nil
    /// A committed skip never landed (sprung back from a
    /// no-preview hold, surface torn down mid-settle).
    var onCommitCancelled: (() -> Void)? = nil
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
    @State private var isDragging = false
    /// A no-preview commit (FM/Qishui/offline load) has slid the
    /// outgoing card partway out and is waiting for the song to
    /// arrive; the frozen trio stays up until it does, a timeout
    /// springs back, or the user grabs/taps.
    @State private var isHoldingForArrival = false
    /// Direction of a no-preview commit whose `action()` already
    /// fired but whose song has not landed yet (still loading, or
    /// arrived mid-drag and not yet paged in). While set, a repeat
    /// commit the same way must not fire the action again — grabbing
    /// the held card and flicking it again, or releasing after the
    /// arrival landed under the finger, would otherwise skip twice
    /// for one song. Cleared when the commit lands, is superseded,
    /// or the load is presumed dead after the hold timeout.
    @State private var pendingArrivalDirection: CGFloat?
    /// Invalidates the pending-arrival expiry when the pending
    /// commit lands or is replaced, like `settleGeneration`.
    @State private var pendingArrivalGeneration = 0
    @StateObject private var internalModel = ArtworkSwipeOffsetModel()

    private var model: ArtworkSwipeOffsetModel { offsetModel ?? internalModel }
    private var pageWidth: CGFloat { cardWidth + ArtworkSwipeMetrics.gap }
    /// Geometry for the gesture/settle in flight: captured at
    /// drag/commit time so an `isPlaying` flip mid-settle (loading
    /// song starting/failing changes the resting card width) can
    /// never change the spacing or landing target under the cards.
    private var geometryWidth: CGFloat { model.activePageWidth ?? pageWidth }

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
            .onAppear {
                model.pageWidth = pageWidth
                if let frozen = model.frozen {
                    // Adopt a settle another surface started (layout
                    // switch) at its model position. The other
                    // surface's settle timer may never fire here
                    // (its state is gone with it), so arm our own:
                    // without one the frozen trio would sit at the
                    // adopted offset forever.
                    var jump = Transaction()
                    jump.disablesAnimations = true
                    withTransaction(jump) { offset = model.offset }
                    settleGeneration += 1
                    let generation = settleGeneration
                    if frozen.incoming != nil {
                        isSettling = true
                        let target = frozen.direction * geometryWidth
                        if offset != target {
                            withAnimation(snapAnimation(velocity: 0, target: target)) {
                                publish(target)
                            }
                        }
                        scheduleSettleEnd(generation: generation, after: 0.55) {
                            finishCommit(direction: frozen.direction, generation: generation)
                        }
                    } else {
                        // Adopted mid-hold (or mid slide-out): the
                        // committed song is still loading. Guard
                        // against a repeat skip and bound the wait
                        // exactly like a hold this surface entered.
                        if pendingArrivalDirection != frozen.direction {
                            markPendingArrival(direction: frozen.direction)
                        }
                        isSettling = false
                        enterArrivalHold(generation: generation)
                    }
                } else if model.offset != 0 || offset != 0 {
                    // Residual offset with no frozen trio is corrupt
                    // state from an interrupted settle: never carry
                    // it into the next swipe.
                    resetSwipeState()
                }
            }
            .onChange(of: cardWidth) { _ in model.pageWidth = pageWidth }
            .onChange(of: model.resetGeneration) { _ in handleExternalReset() }
            .onChange(of: model.arrivalGeneration) { _ in handleArrival() }
            .onChange(of: model.frozen == nil) { isNil in
                // Another surface's teardown reset the model under
                // a settle this surface adopted: sync home instead
                // of stranding the card at the adopted offset with
                // no settle timer running. A live spring-back has a
                // nonzero presentation offset and is left alone.
                guard isNil, isSettling || isHoldingForArrival, !isDragging,
                      model.offset == 0, model.presentationOffset == 0,
                      offset != 0 else { return }
                settleGeneration += 1
                isSettling = false
                isHoldingForArrival = false
                clearPendingArrival()
                var jump = Transaction()
                jump.disablesAnimations = true
                withTransaction(jump) { publish(0) }
                model.activePageWidth = nil
            }
            .onDisappear { resetSwipeState() }
            .accessibilityElement(children: .ignore)
            .accessibilityAddTraits(onOpen == nil ? [] : .isButton)
            .accessibilityAction { onOpen?() }
            .accessibilityAction(named: Text("下一首")) {
                if canGoNext, pendingArrivalDirection != -1 { onNext() }
            }
            .accessibilityAction(named: Text("上一首")) {
                if canGoPrevious, pendingArrivalDirection != 1 { onPrevious() }
            }
    }

    private func publish(_ value: CGFloat) {
        offset = value
        model.offset = value
    }

    private func resetSwipeState() {
        if model.frozen != nil { onCommitCancelled?() }
        settleGeneration += 1
        isSettling = false
        isDragging = false
        isHoldingForArrival = false
        clearPendingArrival()
        dragBaseOffset = 0
        var jump = Transaction()
        jump.disablesAnimations = true
        withTransaction(jump) {
            offset = 0
            model.resetTransient()
        }
    }

    /// Records a fired-but-unlanded no-preview commit and bounds
    /// it: if the song never arrives (load failed silently, or the
    /// frozen trio was already sprung home by a tap/grab so no
    /// arrival will ever be signalled), the guard expires with the
    /// hold timeout instead of blocking that direction forever.
    /// An arrival already injected into the trio is exempt: it
    /// lands via `finishCommit`, however long the finger holds it.
    private func markPendingArrival(direction: CGFloat) {
        pendingArrivalDirection = direction
        pendingArrivalGeneration += 1
        let generation = pendingArrivalGeneration
        DispatchQueue.main.asyncAfter(deadline: .now() + 5.55) {
            guard generation == pendingArrivalGeneration,
                  pendingArrivalDirection != nil,
                  model.frozen?.incoming == nil else { return }
            clearPendingArrival()
            if !isDragging, model.frozen != nil {
                springBack(velocity: 0)
            }
        }
    }

    private func clearPendingArrival() {
        pendingArrivalDirection = nil
        pendingArrivalGeneration += 1
    }

    /// A tap while a committed skip is still settling must not close
    /// the player or cancel the skip: it lands the incoming card at
    /// once. A tap during a spring-back likewise just settles it.
    private func handleTap() {
        if let frozen = model.frozen {
            if frozen.incoming != nil {
                settleGeneration += 1
                finishCommit(direction: frozen.direction, generation: settleGeneration)
                isSettling = false
            } else {
                // Still waiting for the committed song to load:
                // there is no incoming card to land, so spring the
                // outgoing card home instead of popping it to
                // center. The load, when it lands, swaps cleanly.
                springBack(velocity: 0)
            }
            return
        }
        if isSettling {
            settleGeneration += 1
            isSettling = false
            var jump = Transaction()
            jump.disablesAnimations = true
            withTransaction(jump) { publish(0) }
            model.presentationOffset = 0
            model.activePageWidth = nil
            return
        }
        onOpen?()
    }

    /// The track changed under a frozen settle to a song this
    /// swipe did not commit to (the committed song failed to load
    /// and playback advanced, auto-advance, a button skip). Drop
    /// the frozen trio and spring the live card home from wherever
    /// it is, with the captured geometry, so no stale snapshot or
    /// offset survives into the next swipe.
    private func handleExternalReset() {
        guard model.frozen != nil || model.offset != 0 else { return }
        // Superseded by a song this swipe did not commit to: the
        // pending skip is done, one way or the other.
        clearPendingArrival()
        if isDragging {
            // The finger owns the offset; just unfreeze so the drag
            // continues over the song actually playing.
            model.frozen = nil
            isHoldingForArrival = false
            return
        }
        springBack(velocity: 0)
    }

    /// A no-preview commit's song arrived: inject it into the
    /// frozen trio's empty side and page it in from wherever the
    /// outgoing card currently is (mid-settle or held partway
    /// out), then land exactly like a previewed commit.
    private func handleArrival() {
        guard var frozen = model.frozen, frozen.incoming == nil,
              let arrival = model.arrivalSnapshot else { return }
        if frozen.direction < 0 { frozen.next = arrival } else { frozen.previous = arrival }
        model.frozen = frozen
        if isDragging {
            // Landed under the finger: the release must page this
            // card in, not fire the skip again. Re-arm the guard
            // in case it already expired during a long drag.
            if pendingArrivalDirection != frozen.direction {
                markPendingArrival(direction: frozen.direction)
            }
            return
        }
        isHoldingForArrival = false
        settleGeneration += 1
        let generation = settleGeneration
        isSettling = true
        let target = frozen.direction * geometryWidth
        withAnimation(snapAnimation(velocity: 0, target: target)) {
            publish(target)
        }
        scheduleSettleEnd(generation: generation, after: 0.55) {
            finishCommit(direction: frozen.direction, generation: generation)
        }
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
            let cap = geometryWidth * 0.42
            return (dx < 0 ? -1 : 1) * cap * (1 - exp(-abs(dx) / (geometryWidth * 0.55)))
        }
        let limit = geometryWidth
        guard abs(dx) > limit else { return dx }
        let excess = abs(dx) - limit
        return (dx < 0 ? -1 : 1) * (limit + 44 * (1 - exp(-excess / 90)))
    }

    private func dragBegan() {
        // Take over any in-flight snap/spring from where the card is
        // visually, not from the animation's destination value.
        settleGeneration += 1
        isDragging = true
        isHoldingForArrival = false
        // Freeze the geometry for this drag and any settle it
        // commits to, even if the resting card width changes
        // underneath (loading song starting/failing).
        if model.activePageWidth == nil { model.activePageWidth = pageWidth }
        // Only a running settle has a presentation offset worth
        // taking over; at rest it must equal the model offset, and
        // trusting a stale mirror after the cards layer unmounted
        // (lyrics page, rotation) would jump the card on grab.
        // Clamp either way: a stale mirror must never rebase the
        // card outside one page.
        let rawPresentation = isSettling ? model.presentationOffset : model.offset
        let presentation = min(max(rawPresentation, -geometryWidth), geometryWidth)
        isSettling = false
        if let frozen = model.frozen {
            model.tintHold = nil
            if frozen.incoming != nil {
                // A commit already changed the track; rebase so the
                // new current card sits exactly where the incoming
                // frozen card was, then keep dragging from there.
                // Dragging back now heads for the song just left, as
                // it should. Rotate the trio first so the reverse
                // preview/tint/title are the song just left, not the
                // stale neighbours. The skip has landed, so a fresh
                // commit from this drag is a new skip, not a repeat.
                // The grab is the landing for the motion handoff:
                // capture it and start the deferred reveal before
                // rebasing, exactly like `finishCommit`.
                model.landMotionHandoff(incoming: frozen.incoming)
                onCommitLanding?()
                model.frozen = nil
                clearPendingArrival()
                model.rotateAfterCommit(frozen)
                dragBaseOffset = presentation - frozen.direction * geometryWidth
            } else {
                // No incoming card yet (the committed song is still
                // loading): the outgoing card is still the current
                // one, so keep dragging from its exact position —
                // rebasing by a page here teleported it across the
                // center and poisoned every later swipe. Keep the
                // frozen trio (unlike a landed commit above) so an
                // arrival under the finger still injects into it
                // and the release can page it in; dropping it here
                // is what let a re-flick fire the skip a second
                // time. The pending guard covers that re-flick.
                if pendingArrivalDirection != frozen.direction {
                    markPendingArrival(direction: frozen.direction)
                }
                dragBaseOffset = presentation
            }
        } else {
            dragBaseOffset = presentation
        }
        // Fold any running motion-background handoff into the
        // opacity this drag fades from, at its presentation
        // value, so grabbing mid-reveal never jumps the stack.
        model.beginMotionStackDrag()
        var jump = Transaction()
        jump.disablesAnimations = true
        withTransaction(jump) { publish(dragBaseOffset) }
    }

    private func dragChanged(_ dx: CGFloat) {
        publish(resisted(dragBaseOffset + dx))
    }

    private func dragCancelled() {
        isDragging = false
        // Cancellation (second finger, system interruption) after a
        // commit was grabbed mid-settle must never spring the frozen
        // trio back over the song already playing: land the commit.
        // With no incoming card yet there is nothing to land, so
        // spring home instead of paging into empty space.
        if let frozen = model.frozen, frozen.incoming != nil {
            settleGeneration += 1
            let generation = settleGeneration
            isSettling = true
            let target = frozen.direction * geometryWidth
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
        isHoldingForArrival = false
        // A spring-back never lands a commit: any frozen trio it
        // interrupts (no-preview hold, external track change) is
        // dropped so its snapshots cannot leak into the next swipe.
        // If the arrival had already landed in the trio (released
        // back to center after it arrived under the finger), the
        // pending skip is done and its guard clears with it; with
        // no incoming yet the guard stays until expiry, so a
        // re-flick cannot fire the still-loading skip again.
        if let incoming = model.frozen?.incoming {
            clearPendingArrival()
            // The track already changed: this spring home is the
            // motion landing, not a cancellation.
            model.landMotionHandoff(incoming: incoming)
            onCommitLanding?()
        } else if model.frozen != nil {
            onCommitCancelled?()
        }
        model.frozen = nil
        if model.activePageWidth == nil { model.activePageWidth = pageWidth }
        withAnimation(snapAnimation(velocity: vx, target: 0)) {
            publish(0)
        }
        // A drag that grabbed the stack mid-handoff faded it
        // from a partial base; settle that base home with the
        // card so the resting background is fully itself again.
        if model.motionStackHandoffOpacity == nil,
           model.motionStackBaseOpacity != 1 {
            withAnimation(.easeInOut(duration: 0.45)) {
                model.motionStackBaseOpacity = 1
            }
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
                model.activePageWidth = nil
            }
        }
    }

    private func dragEnded(_ rawDx: CGFloat, _ dy: CGFloat, _ vx: CGFloat) {
        isDragging = false
        let dx = dragBaseOffset + rawDx
        dragBaseOffset = 0
        // Project where the flick would land, as scroll views do, so a short
        // fast swipe commits and a long slow drag past halfway also does.
        let projected = dx + vx * 0.22
        let threshold = min(110, geometryWidth * 0.30)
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
        // A no-preview commit this way already fired and its song
        // has not landed: this release (grabbed from the hold and
        // flicked again, or let go after the arrival landed under
        // the finger) resumes that commit's visuals instead of
        // firing the action a second time and skipping twice.
        // The opposite direction is a new intent, not a repeat,
        // and falls through to a normal commit below.
        if pendingArrivalDirection == direction {
            resumePendingCommit(direction: direction, velocity: vx)
            return
        }
        let action = direction < 0 ? (onCommitNext ?? onNext)
            : (onCommitPrevious ?? onPrevious)
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
        settleGeneration += 1
        let generation = settleGeneration
        if reduceMotion {
            action()
            onCommitLanding?()
            var jump = Transaction()
            jump.disablesAnimations = true
            withTransaction(jump) { publish(0) }
            model.presentationOffset = 0
            model.frozen = nil
            model.activePageWidth = nil
            isHoldingForArrival = false
            clearPendingArrival()
            return
        }
        isSettling = true
        if model.activePageWidth == nil { model.activePageWidth = pageWidth }
        // Freeze the trio before the track changes, then skip at
        // once so the audio follows the gesture; the frozen cards
        // snap one page over and hand back to the live state.
        model.frozen = ArtworkSwipeOffsetModel.Frozen(
            current: model.current, previous: model.previous,
            next: model.next, direction: direction)
        model.tintHold = nil
        model.clearArrivalSnapshot()
        action()
        // Read the incoming side after the action: a delayed
        // arrival may already have been injected into the trio.
        let hasIncoming = model.frozen?.incoming != nil
        // No incoming card: the fired skip is unlanded until its
        // arrival pages in, so guard it against a repeat. With an
        // incoming card the track has already changed and any
        // earlier pending skip is superseded.
        if hasIncoming {
            clearPendingArrival()
        } else {
            markPendingArrival(direction: direction)
        }
        // With no preview card the committed song is still loading
        // (FM/Qishui/offline): slide the outgoing card partway out
        // and hold there instead of paging into empty space and
        // popping back to center when the settle timer fires —
        // that pop, and the stale state it left, is what broke
        // every later swipe once a loading song was touched. The
        // arrival pages the new card in from the hold; a timeout
        // springs home if the load fails or never lands.
        let target = hasIncoming
            ? direction * geometryWidth
            : direction * max(geometryWidth * 0.42,
                              min(abs(offset), geometryWidth * 0.6))
        withAnimation(snapAnimation(velocity: vx, target: target)) {
            publish(target)
        }
        scheduleSettleEnd(generation: generation, after: 0.55) {
            if model.frozen?.incoming != nil {
                finishCommit(direction: direction, generation: generation)
            } else {
                enterArrivalHold(generation: generation)
            }
        }
    }

    /// A repeat commit toward a still-unlanded skip: no second
    /// action, just put the visuals back where that commit left
    /// them — page the arrival in if it landed under the finger,
    /// re-enter the hold if it is still loading, or spring home
    /// if the trio was already dropped (tap/spring-back) and the
    /// arrival will simply swap the live card at center.
    private func resumePendingCommit(direction: CGFloat, velocity vx: CGFloat) {
        guard let frozen = model.frozen else {
            springBack(velocity: vx)
            return
        }
        settleGeneration += 1
        let generation = settleGeneration
        isSettling = true
        if model.activePageWidth == nil { model.activePageWidth = pageWidth }
        if frozen.incoming != nil {
            isHoldingForArrival = false
            let target = frozen.direction * geometryWidth
            withAnimation(snapAnimation(velocity: vx, target: target)) {
                publish(target)
            }
            scheduleSettleEnd(generation: generation, after: 0.55) {
                finishCommit(direction: frozen.direction, generation: generation)
            }
        } else {
            let target = direction * max(geometryWidth * 0.42,
                                         min(abs(offset), geometryWidth * 0.6))
            withAnimation(snapAnimation(velocity: vx, target: target)) {
                publish(target)
            }
            scheduleSettleEnd(generation: generation, after: 0.55) {
                if model.frozen?.incoming != nil {
                    finishCommit(direction: direction, generation: generation)
                } else {
                    enterArrivalHold(generation: generation)
                }
            }
        }
    }

    /// The outgoing card is held partway out waiting for the
    /// committed song. Bounded: if the load fails (track never
    /// changes) or takes too long, spring home and clear every
    /// transient so the next swipe starts clean; a later arrival
    /// then simply swaps the live card at center.
    private func enterArrivalHold(generation: Int) {
        guard model.frozen?.incoming == nil else { return }
        isHoldingForArrival = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 5) {
            guard generation == settleGeneration, isHoldingForArrival,
                  model.frozen?.incoming == nil else { return }
            // Timed out: the load is presumed dead, so the repeat
            // guard lifts with the hold.
            clearPendingArrival()
            springBack(velocity: 0)
        }
    }

    private func finishCommit(direction: CGFloat, generation: Int) {
        isHoldingForArrival = false
        clearPendingArrival()
        let incoming = model.frozen?.incoming
        // Capture the motion background/placeholder exactly as
        // drawn and start the deferred motion reveal before the
        // offset resets below: resetting first snapped the
        // background stack back to opaque over the landed card.
        model.landMotionHandoff(incoming: incoming)
        onCommitLanding?()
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
        model.activePageWidth = nil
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
    /// Resting scale of the current card (paused shrink), applied
    /// as a transform around its own center so the pause/play
    /// resize never relayouts the card or moves the trio offsets.
    /// Covers the frozen outgoing card too, since it renders in
    /// the current slot. Default 1 keeps other layouts unchanged.
    var currentBaseScale: CGFloat = 1
    /// A motion cover owns the page at rest: the still current card
    /// fades in only as a swipe pulls it away from center.
    var motionCoverReady: Bool = false
    /// A known motion cover is still loading: like `motionCoverReady`
    /// the still card stays hidden at rest (the blurred backdrop is
    /// the placeholder) so it never flashes before the video, and
    /// only fades in as a swipe pulls it away from center.
    var stillSuppressed: Bool = false
    var presentationBox: ArtworkSwipeOffsetModel? = nil
    /// A committed song is still loading, so there is no heading
    /// card: the outgoing card still blurs/fades as it leaves
    /// instead of sliding out sharp and popping back.
    var outgoingBlursWithoutHeading: Bool = false
    /// Heading song has a known (cached) motion cover: its card
    /// is a frosted placeholder, never the sharp still square —
    /// the dynamic cover clears in behind frost after landing.
    var previousMotionKnown: Bool = false
    var nextMotionKnown: Bool = false
    /// Still-card takeover/release driven by the motion model
    /// (found video frosting the still out, or frost clearing
    /// onto it). Applied by the layer only at rest, never to the
    /// frozen trio, so finger-following visuals are unchanged.
    var stillOverrideProgress: Double? = nil
    var stillOverrideFadesOut: Bool = false
    /// Frosted placeholder retained past a known-dynamic
    /// landing, faded out over the dynamic cover's reveal so
    /// the square dissolves instead of swapping in one frame.
    /// Slides/fades with the card if grabbed mid-reveal.
    var landedPlaceholder: ArtworkSwipeSnapshot? = nil
    var landedPlaceholderOpacity: Double = 0
    /// Known-dynamic heading reveal fraction, running from the
    /// swipe commit: the frosted placeholder dissolves with it
    /// during the settle itself, instead of landing opaque and
    /// exchanging afterwards as a second settle.
    var headingRevealFraction: Double = 0
    @ViewBuilder let current: () -> Current

    /// Offset plus the takeover/release progress, so the card's
    /// blur is computed from the presentation value and stays
    /// quantized instead of re-filtering at a new radius every
    /// frame of the reveal animation.
    var animatableData: AnimatablePair<AnimatablePair<CGFloat, CGFloat>, CGFloat> {
        get {
            AnimatablePair(
                AnimatablePair(offset, CGFloat(stillOverrideProgress ?? 0)),
                CGFloat(headingRevealFraction))
        }
        set {
            offset = newValue.first.first
            if stillOverrideProgress != nil {
                stillOverrideProgress = Double(newValue.first.second)
            }
            headingRevealFraction = Double(newValue.second)
        }
    }

    var body: some View {
        // `offset` here is the presentation value while an animation runs.
        // A `let` statement, not a bare assignment: this body is a
        // ViewBuilder, where an assignment expression would be read as a
        // `()` view.
        let _ = {
            presentationBox?.presentationOffset = offset
            presentationBox?.headingMotionRevealFraction = headingRevealFraction
        }()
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
        let currentBlur = heading == nil && !outgoingBlursWithoutHeading
            ? 0 : (progress * 10).rounded()
        ZStack {
            // Only the heading side renders, so at rest no adjacent
            // card peeks beside the current one in landscape layouts.
            if offset > 0, let previous {
                neighborCard(previous, progress: progress,
                             motionKnown: previousMotionKnown,
                             dissolve: previousMotionKnown
                                 ? 1 - headingRevealFraction : 1)
                    .offset(x: offset - pageWidth)
            }
            current()
                .scaleEffect(currentBaseScale * (1 - 0.02 * progress)
                             * overrideScale)
                .blur(radius: currentBlur + overrideBlur)
                .saturation(overrideSaturation)
                .opacity(overrideOpacity ?? (motionCoverReady || stillSuppressed
                    ? Double(progress)
                    : Double(1 - (heading == nil && outgoingBlursWithoutHeading
                        ? 0.45 : 0.18) * progress)))
                .offset(x: offset)
            if let landedPlaceholder {
                // Exactly the frosted heading card that just
                // landed, now dissolving over the dynamic cover
                // as it clears in behind the frost.
                neighborCard(landedPlaceholder, progress: 1, motionKnown: true)
                    .opacity(landedPlaceholderOpacity * Double(1 - progress))
                    .offset(x: offset)
            }
            if offset < 0, let next {
                neighborCard(next, progress: progress,
                             motionKnown: nextMotionKnown,
                             dissolve: nextMotionKnown
                                 ? 1 - headingRevealFraction : 1)
                    .offset(x: offset + pageWidth)
            }
        }
        .frame(width: cardSize, height: cardSize)
    }

    private func neighborCard(_ snapshot: ArtworkSwipeSnapshot,
                              progress: CGFloat,
                              motionKnown: Bool = false,
                              dissolve: Double = 1) -> some View {
        Group {
            if motionKnown {
                // Frosted placeholder: the cover blurred under
                // material, so the heading reads as frosted
                // glass waiting for the dynamic cover, not a
                // sharp still square. Kept light — heavy blur
                // plus material plus a dark veil read as a deep
                // grey box while it waited for the first frame.
                // Geometry, scale, blur-with-progress and
                // opacity follow the exact same finger curve as
                // a still card.
                ArtworkSwipeSnapshotCard(snapshot: snapshot, cardSize: cardSize,
                                         cornerRadius: cornerRadius,
                                         shadowOpacity: shadowOpacity,
                                         shadowRadius: shadowRadius, shadowY: shadowY)
                    .blur(radius: 12)
                    .saturation(0.85)
                    .overlay {
                        RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                            .fill(.regularMaterial)
                            .opacity(0.40)
                        RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                            .fill(.black.opacity(0.14))
                    }
                    .clipShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
                    // The clip took the snapshot card's own shadow
                    // with it; redraw the same floating shadow.
                    .shadow(color: .black.opacity(shadowOpacity),
                            radius: shadowRadius, y: shadowY)
            } else {
                ArtworkSwipeSnapshotCard(snapshot: snapshot, cardSize: cardSize,
                                         cornerRadius: cornerRadius,
                                         shadowOpacity: shadowOpacity,
                                         shadowRadius: shadowRadius, shadowY: shadowY)
            }
        }
        .scaleEffect(neighborBaseScale * (0.96 + 0.04 * progress))
        .blur(radius: ((1 - progress) * 10).rounded())
        .opacity(Double(min(1, progress * 1.6)) * min(max(dissolve, 0), 1))
    }

    private var overrideOpacity: Double? {
        guard let stillOverrideProgress else { return nil }
        let reveal = stillOverrideProgress
        let smooth = reveal * reveal * (3 - 2 * reveal)
        return stillOverrideFadesOut ? 1 - smooth : smooth
    }

    /// The still square grows a touch as it dissolves into
    /// the dynamic cover, so the exchange reads as the square
    /// opening into the video rather than a plain fade.
    private var overrideScale: CGFloat {
        guard let stillOverrideProgress, stillOverrideFadesOut else { return 1 }
        return 1 + 0.035 * CGFloat(stillOverrideProgress)
    }

    private var overrideBlur: CGFloat {
        guard let stillOverrideProgress else { return 0 }
        let fraction = stillOverrideFadesOut
            ? stillOverrideProgress : 1 - stillOverrideProgress
        return (CGFloat(fraction) * 12 / 2).rounded() * 2
    }

    private var overrideSaturation: Double {
        guard let stillOverrideProgress else { return 1 }
        let fraction = stillOverrideFadesOut
            ? stillOverrideProgress : 1 - stillOverrideProgress
        return 1 - 0.35 * fraction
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
    /// See `ArtworkSwipeCards.currentBaseScale`.
    var currentBaseScale: CGFloat = 1
    var motionCoverReady: Bool = false
    var stillSuppressed: Bool = false
    var previousMotionKnown: Bool = false
    var nextMotionKnown: Bool = false
    var stillOverrideProgress: Double? = nil
    var stillOverrideFadesOut: Bool = false
    var headingRevealFraction: Double = 0
    let liveImage: PlatformImage?
    let liveIdentityKey: String?
    /// The neighbour scale actually drawn. `neighborBaseScale`
    /// flips with `isPlaying` the moment a commit starts playback
    /// (paused 0.95 -> playing 1); drawn raw, the incoming card
    /// jumped bigger mid-settle / on landing. Easing the drawn
    /// value with the live card's own spring lands it at the live
    /// card's scale exactly as the frozen trio hands over.
    @State private var drawnNeighborScale: CGFloat?
    /// True once a frozen settle has replaced the live card in
    /// this layer, so the next live mount is the swipe handing
    /// the card back (a commit landing, a mid-settle grab, a
    /// spring-back) rather than a fresh page entry. Passed to
    /// `current` so the portrait card can soften only that
    /// mount's bounce. Never reset while this layer lives: the
    /// layer unmounts with the artwork page, and the live card
    /// itself tells its later playback-flip bounces apart.
    @State private var liveMountFollowsFrozen = false
    /// The live image, and whether this live mount follows a
    /// frozen settle (see `liveMountFollowsFrozen`).
    @ViewBuilder let current: (PlatformImage?, Bool) -> Current

    var body: some View {
        let displayedImage = liveImage
            ?? model.heldImage.flatMap { $0.identityKey == liveIdentityKey ? $0.image : nil }
        ArtworkSwipeCards(
            offset: model.offset,
            cardSize: cardSize,
            // Spacing is the captured settle geometry, or the live
            // card's own width + gap — never a stale model value
            // from a previous card width, which overlapped cards.
            pageWidth: model.activePageWidth ?? cardSize + ArtworkSwipeMetrics.gap,
            previous: model.frozen?.previous ?? model.previous,
            next: model.frozen?.next ?? model.next,
            cornerRadius: cornerRadius,
            shadowOpacity: shadowOpacity,
            shadowRadius: shadowRadius,
            shadowY: shadowY,
            neighborBaseScale: drawnNeighborScale ?? neighborBaseScale,
            currentBaseScale: currentBaseScale,
            motionCoverReady: motionCoverReady,
            stillSuppressed: stillSuppressed,
            presentationBox: model,
            outgoingBlursWithoutHeading: model.frozen.map { $0.incoming == nil } ?? false,
            previousMotionKnown: previousMotionKnown,
            nextMotionKnown: nextMotionKnown,
            stillOverrideProgress: model.frozen == nil ? stillOverrideProgress : nil,
            stillOverrideFadesOut: stillOverrideFadesOut,
            landedPlaceholder: model.frozen == nil
                ? model.landedMotionPlaceholder : nil,
            landedPlaceholderOpacity: model.landedMotionPlaceholderOpacity,
            headingRevealFraction: headingRevealFraction
        ) {
            if let frozenCurrent = model.frozen?.current {
                ArtworkSwipeSnapshotCard(snapshot: frozenCurrent, cardSize: cardSize,
                                         cornerRadius: cornerRadius,
                                         shadowOpacity: shadowOpacity,
                                         shadowRadius: shadowRadius, shadowY: shadowY)
            } else {
                current(displayedImage, liveMountFollowsFrozen)
            }
        }
        .onAppear {
            drawnNeighborScale = neighborBaseScale
            // Adopting a settle another surface started (rotation,
            // layout switch): the live mount after it is still the
            // swipe handing the card back.
            if model.frozen != nil { liveMountFollowsFrozen = true }
            // A remount mid-settle (lyrics page, rotation) draws at
            // the model offset with no animation running, so that
            // is the presentation position a grab must rebase from.
            model.presentationOffset = model.offset
        }
        .onChange(of: neighborBaseScale) { scale in
            withAnimation(AppAnimation.bouncy) { drawnNeighborScale = scale }
        }
        .onChange(of: model.frozen == nil) { isNil in
            if !isNil { liveMountFollowsFrozen = true }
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
                         pageWidth: model.effectivePageWidth,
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
    /// A motion transition (holding/crossing/takeover/release)
    /// owns the stack. While a finger/settle is moving the
    /// offset the swipe fade still applies exactly as before;
    /// the difference is only at rest after landing, where the
    /// retained outgoing layer and frost must not jump when
    /// `finishCommit` resets the offset to zero.
    var stackOwnsPage: Bool = false
    /// Landed handoff opacity (`ArtworkSwipeOffsetModel`),
    /// -1 when no handoff is running. Animated by the player
    /// page in step with the motion reveal; part of the
    /// animatable data so its presentation value can be
    /// recorded for a mid-reveal grab.
    var handoffOpacity: Double = -1
    /// Known-dynamic swipe reveal fraction, -1 when the landing
    /// is not one. While it runs the stack rises with the
    /// reveal instead of fading to zero with swipe progress
    /// and only fading back in after landing — that serial
    /// exchange was the second settle.
    var incomingReveal: Double = -1
    /// Opacity a drag grabbed mid-handoff fades from.
    var baseOpacity: Double = 1
    var presentationBox: ArtworkSwipeOffsetModel? = nil
    @ViewBuilder let content: () -> Content

    var animatableData: AnimatablePair<AnimatablePair<CGFloat, CGFloat>, CGFloat> {
        get {
            AnimatablePair(AnimatablePair(offset, CGFloat(handoffOpacity)),
                           CGFloat(incomingReveal))
        }
        set {
            offset = newValue.first.first
            handoffOpacity = Double(newValue.first.second)
            incomingReveal = Double(newValue.second)
        }
    }

    var body: some View {
        let progress = pageWidth > 0 ? min(abs(offset) / pageWidth, 1) : 0
        // Slightly front-loaded: the dynamic background gives
        // way to the heading song's tint/fluid background early
        // in the swipe instead of staying the old song's
        // interface until the card nearly lands. Card geometry
        // and finger following are untouched.
        let swipeFade = pow(Double(1 - progress), 1.35)
        let opacity = handoffOpacity >= 0
            ? min(max(handoffOpacity, 0), 1)
            : incomingReveal >= 0
                ? swipeFade + (1 - swipeFade)
                    * min(max(incomingReveal, 0), 1)
                : immersive || stackOwnsPage ? baseOpacity * swipeFade : 0
        let _ = { presentationBox?.presentationMotionStackOpacity = opacity }()
        content()
            .opacity(opacity)
    }
}

/// Observing wrapper for `ArtworkSwipeMotionFade`, so the fade
/// follows the finger without re-evaluating the backdrop.
struct ArtworkSwipeMotionLayer<Content: View>: View {
    @ObservedObject var model: ArtworkSwipeOffsetModel
    let immersive: Bool
    var stackOwnsPage: Bool = false
    var incomingReveal: Double? = nil
    @ViewBuilder let content: () -> Content

    var body: some View {
        ArtworkSwipeMotionFade(offset: model.offset,
                               pageWidth: model.effectivePageWidth,
                               immersive: immersive,
                               stackOwnsPage: stackOwnsPage,
                               handoffOpacity: model.motionStackHandoffOpacity ?? -1,
                               incomingReveal: incomingReveal ?? -1,
                               baseOpacity: model.motionStackBaseOpacity,
                               presentationBox: model) {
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
