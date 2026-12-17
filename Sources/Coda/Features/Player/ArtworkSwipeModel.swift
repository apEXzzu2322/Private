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
    /// swipe progress from it.
    var pageWidth: CGFloat = 0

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
        let previous: ArtworkSwipeSnapshot?
        let next: ArtworkSwipeSnapshot?
        /// -1 for next song, +1 for previous.
        let direction: CGFloat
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

    /// Signed swipe progress in pages, clamped to one page either way.
    var progress: CGFloat {
        guard pageWidth > 0 else { return 0 }
        return min(max(offset / pageWidth, -1), 1)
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
        offset = 0
        presentationOffset = 0
    }
}
