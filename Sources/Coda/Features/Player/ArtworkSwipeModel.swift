import Foundation
import SwiftUI

/// One song as the artwork swipe sees it: enough to draw the adjacent
/// card, crossfade the title and tint the background without touching
/// the player while a finger is down.
struct ArtworkSwipeSnapshot {
    /// Cross-platform identity (`Track.identityKey`): a bare id
    /// would let another platform's same-id song inherit this
    /// snapshot's cover/title.
    let identityKey: String
    let title: String
    let artist: String
    var image: PlatformImage?
    var colors: ArtworkColors?
}

/// Shared state for the now-playing artwork swipe, observed only by
/// the small views that move with the finger (cards, background tint,
/// title crossfade) so a drag never re-evaluates the whole player.
///
/// Cross-platform on purpose: the metadata row that crossfades is
/// shared with macOS, where the model simply stays nil.
final class ArtworkSwipeOffsetModel: ObservableObject {
    /// Finger-following offset of the current card; one page is
    /// `pageWidth` (card + gap). Negative heads for the next song.
    @Published var offset: CGFloat = 0
    /// Latest presentation (visual) offset, written by the cards as
    /// an animation runs; lets a new swipe take over mid-flight
    /// without a jump.
    var presentationOffset: CGFloat = 0
    /// Card width + gap, set by the swipe surface; observers derive
    /// swipe progress from it. Published so title/tint/cards redraw
    /// when the resting geometry changes (rotation, paused shrink)
    /// instead of spacing cards by a stale page width.
    @Published var pageWidth: CGFloat = 0
    /// Geometry captured when a drag/settle begins and held until it
    /// lands. `isPlaying` flipping mid-settle (a loading song starts
    /// or fails) changes the resting card width; spacing/targets
    /// must keep the captured page width or the incoming card lands
    /// off-center (or overlaps, when the card grows) and then jumps
    /// stiffly to center when the offset resets.
    @Published var activePageWidth: CGFloat?
    /// Page width every observer must use right now.
    var effectivePageWidth: CGFloat { activePageWidth ?? pageWidth }
    /// Bumped when the track changes underneath a frozen settle to
    /// a song the swipe did not commit to (load failure advancing,
    /// auto-advance, a button skip): the gesture surface observes
    /// this and springs the transient state clean instead of
    /// landing the frozen trio over the wrong song.
    @Published private(set) var resetGeneration = 0
    /// Bumped when a no-preview commit's song finally arrives
    /// (FM/Qishui/offline load) while the outgoing card is held
    /// partway out; `arrivalSnapshot` is that song, injected into
    /// the frozen trio so it slides in like any incoming card.
    @Published private(set) var arrivalGeneration = 0
    private(set) var arrivalSnapshot: ArtworkSwipeSnapshot?

    func requestReset() { resetGeneration += 1 }

    func noteArrival(_ snapshot: ArtworkSwipeSnapshot) {
        arrivalSnapshot = snapshot
        arrivalGeneration += 1
    }

    func clearArrivalSnapshot() { arrivalSnapshot = nil }

    /// The songs a swipe would land on, preloaded by the player page.
    /// Nil when the next song is not knowable ahead of time (FM refill,
    /// Qishui feed continuation): the card then rubber-bands and a
    /// committed flick still skips, just without a preview card.
    @Published var previous: ArtworkSwipeSnapshot?
    @Published var next: ArtworkSwipeSnapshot?
    /// Bumped when `rotateAfterCommit` clears the far preview, so
    /// the player page reloads the neighbours even when the commit
    /// landed on the same identity it left (a single track looping,
    /// duplicates): the neighbour key is identity-based and would
    /// otherwise compare equal, leaving the cleared preview gone.
    @Published private(set) var neighborReloadGeneration = 0
    /// The current song, kept in sync by the player page so a commit
    /// can freeze all three cards before the track actually changes.
    var current: ArtworkSwipeSnapshot?

    /// Frozen cards/title/colors while a committed swipe settles.
    /// The track changes the moment the finger lifts (audio follows
    /// the gesture), but the visuals keep showing the frozen trio
    /// until the incoming card lands, then swap in one step.
    struct Frozen {
        let current: ArtworkSwipeSnapshot?
        /// Var so a delayed arrival can be injected into the side
        /// that had no preview card when the commit lifted off.
        var previous: ArtworkSwipeSnapshot?
        var next: ArtworkSwipeSnapshot?
        /// -1 for next song, +1 for previous.
        let direction: CGFloat

        var incoming: ArtworkSwipeSnapshot? {
            direction < 0 ? next : previous
        }
    }
    @Published var frozen: Frozen?

    /// After a commit lands, the background tint (already at the new
    /// song's colors) fades out over the fluid background's own
    /// crossfade instead of stepping off.
    struct TintHold {
        let colors: ArtworkColors
        var opacity: Double
    }
    @Published var tintHold: TintHold?

    /// The incoming card's image, held after a commit until the
    /// player page's own artwork load catches up, so the landed card
    /// never flashes the placeholder.
    var heldImage: (identityKey: String, image: PlatformImage)?

    /// Motion-background handoff across a swipe landing. While a
    /// finger/settle moves, the motion stack fades with swipe
    /// progress; `finishCommit` then resets the offset to zero in
    /// one step, which used to snap the stack straight back to
    /// opaque (dynamic -> static: the old dynamic background
    /// flashed back over the landed still card; static -> known
    /// dynamic: the dynamic cover popped in over its square
    /// placeholder). The landed opacity is therefore captured
    /// here before the reset and animated to its resting value
    /// by the player page in step with the motion reveal, so the
    /// background exchange is one continuous crossfade. Nil means
    /// no handoff is running and the stack derives its opacity
    /// from the offset as before.
    @Published var motionStackHandoffOpacity: Double?
    /// Opacity the stack fades from when a new drag grabs the
    /// card mid-handoff: the presentation opacity at grab time,
    /// so the finger takes over from exactly what is on screen
    /// instead of jumping back to opaque. Restored to 1 when a
    /// spring-back settles home.
    @Published var motionStackBaseOpacity: Double = 1
    /// Latest presentation (visual) stack opacity, written by the
    /// fade layer as animations run, like `presentationOffset`.
    var presentationMotionStackOpacity: Double = 1
    /// Identity of a heading song known to have a motion cover:
    /// its frosted square placeholder is retained past landing
    /// (below) instead of vanishing the frame the offset resets.
    var landingPlaceholderIdentityKey: String?
    /// The retained frosted placeholder card and its opacity,
    /// faded out by the player page as the dynamic cover fades
    /// in behind it, so static -> known dynamic dissolves
    /// instead of swapping square for video in one frame.
    @Published var landedMotionPlaceholder: ArtworkSwipeSnapshot?
    @Published var landedMotionPlaceholderOpacity: Double = 0
    /// Presentation reveal fraction of the heading known-motion
    /// placeholder, written by the cards as the crossing runs
    /// during the settle, so landing retains the placeholder at
    /// exactly the opacity it was drawn with instead of
    /// snapping it back to opaque for a second exchange.
    var headingMotionRevealFraction: Double = 0

    /// A commit is landing (settle finished, or the landed card
    /// was grabbed mid-settle): capture the stack opacity and
    /// placeholder exactly as drawn, before the offset resets.
    func landMotionHandoff(incoming: ArtworkSwipeSnapshot?) {
        motionStackHandoffOpacity = min(max(presentationMotionStackOpacity, 0), 1)
        if let incoming, incoming.identityKey == landingPlaceholderIdentityKey {
            landedMotionPlaceholder = incoming
            landedMotionPlaceholderOpacity =
                min(max(1 - headingMotionRevealFraction, 0), 1)
        } else {
            landedMotionPlaceholder = nil
            landedMotionPlaceholderOpacity = 0
        }
        landingPlaceholderIdentityKey = nil
    }

    /// A new drag takes over: fold any running handoff into the
    /// base opacity the finger fade starts from. The retained
    /// placeholder stays mounted and slides/fades with the card
    /// (see `ArtworkSwipeCards`), so grabbing mid-reveal never
    /// pops it off.
    func beginMotionStackDrag() {
        if motionStackHandoffOpacity != nil {
            motionStackBaseOpacity = min(max(presentationMotionStackOpacity, 0), 1)
            motionStackHandoffOpacity = nil
        }
    }

    /// Handoff finished (or never applied): back to deriving the
    /// stack opacity from the offset.
    func clearMotionHandoff() {
        motionStackHandoffOpacity = nil
        motionStackBaseOpacity = 1
        landedMotionPlaceholder = nil
        landedMotionPlaceholderOpacity = 0
        landingPlaceholderIdentityKey = nil
        headingMotionRevealFraction = 0
    }

    /// Signed swipe progress in pages, clamped to one page either way.
    var progress: CGFloat {
        guard effectivePageWidth > 0 else { return 0 }
        return min(max(offset / effectivePageWidth, -1), 1)
    }

    /// The snapshot a swipe in the current direction is heading for,
    /// frozen-aware.
    var headingSnapshot: ArtworkSwipeSnapshot? {
        if let frozen {
            return frozen.direction < 0 ? frozen.next : frozen.previous
        }
        return offset < 0 ? next : previous
    }

    var currentSnapshot: ArtworkSwipeSnapshot? {
        frozen?.current ?? current
    }

    /// After a committed swipe lands (or is grabbed mid-settle), rotate
    /// the trio around the incoming song at once. The player page
    /// reloads neighbours asynchronously; until it does, `previous` /
    /// `next` still describe the song just left, so a fast reverse
    /// swipe would preview — and tint/title-crossfade to — the wrong
    /// song. The far side is unknown until the reload lands, so it
    /// rubber-bands instead of showing a stale card. No-op when the
    /// reload already landed (neighbours no longer match the frozen
    /// trio), so fresh previews are never clobbered.
    func rotateAfterCommit(_ frozen: Frozen) {
        let incoming = frozen.direction < 0 ? frozen.next : frozen.previous
        guard let incoming else { return }
        let stale = previous?.identityKey == frozen.previous?.identityKey
            && next?.identityKey == frozen.next?.identityKey
        guard stale else { return }
        if frozen.direction < 0 {
            previous = frozen.current
            next = nil
        } else {
            next = frozen.current
            previous = nil
        }
        current = incoming
        neighborReloadGeneration += 1
        if let image = incoming.image {
            heldImage = (incoming.identityKey, image)
        }
    }

    /// Clears every transient swipe visual in one step: offset and its
    /// presentation mirror together, so a later grab never rebases
    /// onto a stale mid-animation position.
    func resetTransient() {
        frozen = nil
        tintHold = nil
        arrivalSnapshot = nil
        activePageWidth = nil
        offset = 0
        presentationOffset = 0
        clearMotionHandoff()
        presentationMotionStackOpacity = 1
    }
}
