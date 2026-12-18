// SPDX-License-Identifier: GPL-3.0-only
// Adapted from youshen2/MeloX NowPlayingPortraitArtwork.swift at
// 09713edb847a0f0a3515a34f779cc630d4fe5985. See ThirdPartyNotices/MeloX.md.
import SwiftUI

#if os(iOS)
/// Portrait artwork backed by the already-loaded cover image.
struct NowPlayingPortraitArtwork: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    let image: PlatformImage?
    let isArtworkPage: Bool
    let isPlaying: Bool
    /// Peak for the bounce played on mount, when this live card is
    /// handed back after a committed swipe settles: that landing
    /// feedback is gentler (1.02) than the default pop. Nil keeps
    /// the default. Only the mount bounce uses it — later bounces
    /// on the same mount (resume play, Reduce Motion off) always
    /// use the default peak, so the softer landing never leaks
    /// into unrelated playback feedback.
    var mountBouncePeak: CGFloat? = nil

    private static let defaultBouncePeak: CGFloat = 1.055

    @State private var bounceScale: CGFloat = 1
    /// The first bounce task run belongs to the mount; every later
    /// run is an `isPlaying` / Reduce Motion flip on the same
    /// mount. Consumed even when the mount run does not bounce
    /// (mounted paused), so a later resume still pops at default.
    @State private var bounceTaskHasRun = false

    var body: some View {
        // The rectangle sets the (square) bounds; the cover fills it from an
        // overlay so non-square artwork is center-cropped instead of growing
        // the view past the frame the parent assigned.
        Rectangle().fill(.white.opacity(0.06))
            .overlay {
                if let image {
                    Image(platformImage: image)
                        .resizable()
                        .aspectRatio(contentMode: .fill)
                } else {
                    Image(systemName: "music.note")
                        .font(.system(size: 48, weight: .light))
                        .foregroundStyle(.white.opacity(0.3))
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .clipped()
            .clipShape(RoundedRectangle(cornerRadius: isArtworkPage ? 12 : 5, style: .continuous))
            // Hairline glass edge, matching the swipe neighbour cards.
            .overlay {
                if isArtworkPage {
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .strokeBorder(.white.opacity(0.14), lineWidth: 0.5)
                }
            }
        .scaleEffect(bounceScale)
        // Static radius/offset, opacity-only change: animating the
        // shadow radius re-blurred this large card every frame of
        // the pause/play resize. The caller's smooth 0.48 (keyed
        // on isPlaying) now drives the opacity in sync with the
        // 0.74 scale; the header mini cover's shadow stays 0.
        .shadow(color: .black.opacity(shadowOpacity), radius: shadowRadius, y: shadowOffset)
        .task(id: shouldBounce) { await animateBounce() }
        .onChange(of: reduceMotion) { reduced in
            if reduced { resetBounce() }
        }
    }

    private var shouldBounce: Bool { isArtworkPage && isPlaying && !reduceMotion }
    private var shadowOpacity: Double { isArtworkPage ? (isPlaying ? 0.34 : 0.18) : 0 }
    // Radius/offset no longer switch with isPlaying (see above);
    // they scale down with the paused card instead.
    private var shadowRadius: CGFloat { isArtworkPage ? 26 : 0 }
    private var shadowOffset: CGFloat { isArtworkPage ? 15 : 0 }

    private func resetBounce() {
        var transaction = Transaction(animation: nil)
        transaction.disablesAnimations = true
        withTransaction(transaction) { bounceScale = 1 }
    }

    private func animateBounce() async {
        let peak = bounceTaskHasRun
            ? Self.defaultBouncePeak
            : (mountBouncePeak ?? Self.defaultBouncePeak)
        bounceTaskHasRun = true
        resetBounce()
        guard shouldBounce else { return }
        await Task.yield()
        guard !Task.isCancelled else { return }
        withAnimation(.easeOut(duration: 0.17)) { bounceScale = peak }
        do { try await Task.sleep(for: .milliseconds(170)) }
        catch { return }
        guard !Task.isCancelled else { return }
        if #available(iOS 17, *) {
            withAnimation(.spring(duration: 0.42, bounce: 0.24)) { bounceScale = 1 }
        } else {
            // iOS 16 has no duration/bounce spring API.
            withAnimation(.spring(response: 0.42, dampingFraction: 0.76)) { bounceScale = 1 }
        }
    }
}

struct PortraitArtworkFrameKey: PreferenceKey {
    static let defaultValue: CGRect = .zero
    static func reduce(value: inout CGRect, nextValue: () -> CGRect) {
        let next = nextValue()
        if next.width > 0, next.height > 0 { value = next }
    }
}

struct PortraitLyricsEntranceID: Equatable {
    let expanded: Bool
    let trackID: Int?
    let prepared: Bool
}
#endif
