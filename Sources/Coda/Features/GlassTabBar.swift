import QuartzCore
import SwiftUI

enum IOSTab: Hashable {
    case home, explore, library, search
}

extension IOSTab {
    /// Bottom navigation order shared by iPhone and compact windows.
    static let barItems: [GlassTabBar.Item] = [
        .init(tab: .home, title: "推荐", icon: "house"),
        .init(tab: .explore, title: "探索", icon: "safari"),
        .init(tab: .search, title: "搜索", icon: "magnifyingglass"),
        .init(tab: .library, title: "音乐库", icon: NavigationSymbol.library),
    ]
}

private struct CompactWindowLayoutKey: EnvironmentKey {
    static let defaultValue = false
}

extension EnvironmentValues {
    var compactWindowLayout: Bool {
        get { self[CompactWindowLayoutKey.self] }
        set { self[CompactWindowLayoutKey.self] = newValue }
    }
}

/// The phone presentation is shared by iPhone and every compact app window.
struct PhonePageLayout: DynamicProperty {
    var contentInset: CGFloat { isEnabled ? Theme.Spacing.phonePage : Theme.Layout.contentInset }
    @Environment(\.compactWindowLayout) private var compactWindowLayout
    var isEnabled: Bool {
        #if os(iOS)
        UIDevice.current.userInterfaceIdiom == .phone || compactWindowLayout
        #else
        compactWindowLayout
        #endif
    }
}

enum WindowLayout {
    static let compactWidth: CGFloat = 760
    /// Hysteresis band around `compactWidth` to prevent rapid layout flipping during window drag.
    static let compactHysteresis: CGFloat = 16
    /// Width at which the center player capsule expands to full desktop/iPad controls.
    static let expandedChromeWidth: CGFloat = 1080
    /// Maximum width of the floating three-segment landscape bar on very wide screens.
    static let landscapeBarMaxWidth: CGFloat = 1360
    #if os(macOS)
    // Playback needs more room for two columns than browsing with a sidebar.
    static let singleColumnPlayerWidth: CGFloat = 1180
    #endif
    static let minimumWidth: CGFloat = 360

    static func resolveCompact(width: CGFloat, current: Bool) -> Bool {
        guard width > 0 else { return current }
        if current {
            return width < compactWidth + compactHysteresis
        } else {
            return width < compactWidth - compactHysteresis
        }
    }
}


/// The navigation capsule stays fully expanded; every tab, search included,
/// is a regular item in it.
struct GlassTabBar: View {
    struct Item: Identifiable {
        let tab: IOSTab
        let title: LocalizedStringKey
        let icon: String
        var id: IOSTab { tab }
    }

    let items: [Item]
    @Binding var selection: IOSTab
    var onReselect: (IOSTab) -> Void = { _ in }

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    /// Finger x (in content space) while actively dragging the pill; nil at rest.
    @State private var dragX: CGFloat?
    @State private var isDragging = false

    private let innerInset: CGFloat = 4
    private let contentHeight: CGFloat = 56
    private var settle: Animation {
        reduceMotion ? .easeOut(duration: 0.15) : .spring(response: 0.35, dampingFraction: 0.82)
    }

    var body: some View {
        GeometryReader { geo in
            let count = max(items.count, 1)
            let cellW = max(geo.size.width, 1) / CGFloat(count)
            let selectedIndex = items.firstIndex { $0.tab == selection } ?? 0
            let restX = cellW * (CGFloat(selectedIndex) + 0.5)
            let pillX = isDragging
                ? min(max(dragX ?? restX, cellW / 2), geo.size.width - cellW / 2)
                : restX

            ZStack(alignment: .leading) {
                selectionPill
                    .frame(width: cellW - 8, height: contentHeight)
                    .position(x: pillX, y: geo.size.height / 2)
                    .animation(isDragging ? nil : settle, value: selection)
                    .animation(settle, value: isDragging)

                ForEach(Array(items.enumerated()), id: \.element.id) { index, item in
                    Button {
                        if selection == item.tab {
                            onReselect(item.tab)
                        } else {
                            selection = item.tab
                        }
                    } label: {
                        itemLabel(item)
                            .animation(isDragging ? nil : settle, value: selection == item.tab)
                    }
                    .buttonStyle(.plain)
                    .accessibilityAddTraits(selection == item.tab ? .isSelected : [])
                    .frame(width: cellW, height: contentHeight)
                    .position(x: cellW * (CGFloat(index) + 0.5), y: contentHeight / 2)
                }
            }
            .contentShape(Rectangle())
            .simultaneousGesture(dragGesture(cellW: cellW, count: count))
        }
        .frame(height: contentHeight)
        .padding(innerInset)
        .blocksTouchPassThrough(in: Capsule())
        .modifier(LegacyTabSurface())
    }

    private func itemLabel(_ item: GlassTabBar.Item) -> some View {
        TabBarItemLabel(title: Text(item.title), icon: item.icon, isSelected: selection == item.tab)
    }

    private var selectionPill: some View { TabSelectionPill() }

    private func index(for x: CGFloat, cellW: CGFloat, count: Int) -> Int {
        min(max(Int(x / cellW), 0), count - 1)
    }

    private func dragGesture(cellW: CGFloat, count: Int) -> some Gesture {
        DragGesture(minimumDistance: 8)
            .onChanged { value in
                // Wait for a clear horizontal intent before "lifting" the pill,
                // so a plain tap slides rather than teleporting to the finger.
                guard abs(value.translation.width) > abs(value.translation.height), !items.isEmpty else { return }
                if !isDragging && abs(value.translation.width) < 8 { return }
                isDragging = true
                dragX = value.location.x
                let tab = items[index(for: value.location.x, cellW: cellW, count: count)].tab
                if tab != selection { selection = tab }   // live switch, pill tracks finger
            }
            .onEnded { value in
                guard isDragging, !items.isEmpty else { return }
                let tab = items[index(for: value.location.x, cellW: cellW, count: count)].tab
                if selection != tab { selection = tab }
                withAnimation(settle) {
                    dragX = nil
                    isDragging = false
                }
            }
    }
}

/// One tab bar item: icon over title, tinted when selected.
struct TabBarItemLabel: View {
    struct Metrics {
        var iconSize: CGFloat = 23
        var libraryIconSize: CGFloat = 26
        var titleSize: CGFloat = 10
        var spacing: CGFloat = 3

        static let regular = Metrics()
    }

    /// Nil shows the icon alone; give the item an accessibility label then.
    let title: Text?
    let icon: String
    let isSelected: Bool
    var metrics: Metrics = .regular

    var body: some View {
        VStack(spacing: metrics.spacing) {
            Group {
                if icon == NavigationSymbol.library {
                    LibraryStackIcon().frame(width: metrics.libraryIconSize, height: metrics.libraryIconSize)
                } else {
                    Image(systemName: icon)
                        .font(.system(size: metrics.iconSize, weight: .semibold))
                        .symbolVariant(.fill)
                }
            }
            if let title {
                title
                    .font(.system(size: metrics.titleSize, weight: .semibold))
                    .lineLimit(1)
            }
        }
        .foregroundStyle(isSelected
                         ? AnyShapeStyle(Theme.accent)
                         : AnyShapeStyle(Color.primary.opacity(0.8)))
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .contentShape(Rectangle())
    }
}

/// The sliding indicator — a bar-height capsule with Telegram's faint tint.
struct TabSelectionPill: View {
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        Capsule(style: .continuous)
            .fill(colorScheme == .dark
                  ? Color.white.opacity(0.10)
                  : Color.black.opacity(0.075))
    }
}

/// Shared floating glass material for the tab capsule.
struct LegacyTabSurface: ViewModifier {
    func body(content: Content) -> some View {
        content.modifier(FloatingGlassSurface(shape: Capsule(), interactive: true))
    }
}

/// Renders mini-player content inside either a system-owned tab accessory or
/// the material-backed compatibility overlay used before iOS 26.
///
/// Do not add a background for `bottomAccessory` or `inlineAccessory`: the
/// tab view owns their Liquid Glass surface and adding another material creates
/// a visibly nested card.
struct IOSMiniPlayerBar: View {
    enum Presentation {
        case bottomAccessory
        case inlineAccessory
        case legacyOverlay
        case compactOverlay

        var isInline: Bool { self == .inlineAccessory || self == .compactOverlay }
        var drawsBackground: Bool { self == .legacyOverlay || self == .compactOverlay }
    }

    @EnvironmentObject private var player: PlayerService
    let presentation: Presentation
    /// Marks the bar as the Now Playing zoom source (bars that draw their own glass).
    var transitionNamespace: Namespace.ID? = nil
    /// Type and control color; nil follows the surrounding color scheme.
    var ink: Color? = nil

    var body: some View {
        // No bar-wide expand gesture: it fired together with the
        // capsule controls (play/pause, transport) and, inline,
        // duplicated the carousel's own swipe-up. The summary area
        // owns the expand drag; inline the carousel pan does.
        playerBarSurface
    }

    @ViewBuilder
    private var playerBarSurface: some View {
        if presentation.drawsBackground {
            // The zoom source wraps the glass, so the surface travels with the content. Keep
            // this out of a GlassEffectContainer: that lifts the glass into the container's
            // own views, and the zoom then flies a bare bar on an opaque white backing.
            content
                .blocksTouchPassThrough(in: Capsule())
                .modifier(FloatingGlassSurface(shape: Capsule(), interactive: true, isZoomSource: transitionNamespace != nil))
                .modifier(MiniPlayerZoomSource(namespace: transitionNamespace))
        } else {
            content
        }
    }

    // Cover, type, control sizes and spacing follow MeloX's iOS mini player.
    private var content: some View {
        HStack(spacing: presentation.isInline ? 8 : 6) {
            MiniPlayerSwipeCarousel(
                current: currentTrackSnapshot,
                previous: presentation.isInline ? previousTrackSnapshot : nil,
                next: presentation.isInline ? nextTrackSnapshot : nil,
                isInline: presentation.isInline,
                isFMMode: player.isFMMode,
                hasContinuation: player.canAdvanceToNext && player.nextPreviewTrack == nil,
                hasCurrentTrack: player.hasCurrentTrack,
                artworkSize: artworkSize,
                accessibilityLabel: nowPlayingAccessibilityLabel,
                onTap: showNowPlaying,
                onNext: player.next,
                onPrevious: player.previous,
                onSwipeUp: showNowPlaying
            )
            // Expand drag only from the summary area, never from the
            // transport/play controls beside it. Inline, the UIKit
            // carousel pan already owns swipe-up (single trigger).
            .simultaneousGesture(verticalExpandGesture,
                                 including: presentation.isInline ? .none : .all)

            if !presentation.isInline {
                PlayerTransportButton(icon: "backward.fill", label: "上一首", size: controlIconSize,
                                      width: controlSize, tint: ink ?? PlayerControlAppearance.barTint, height: controlSize, disabled: player.isFMMode,
                                      action: player.previous)
                    .transition(.identity)
            }

            PlayerPlayPauseButton(isPlaying: player.displayIsPlaying, isLoading: player.showsPlaybackLoading,
                                  size: controlIconSize, width: controlSize, tint: ink ?? PlayerControlAppearance.barTint,
                                  height: controlSize, action: player.togglePlayPause)

            if !presentation.isInline {
                PlayerTransportButton(icon: "forward.fill", label: "下一首", size: controlIconSize,
                                      width: controlSize, tint: ink ?? PlayerControlAppearance.barTint, height: controlSize, action: player.next)
                    .transition(presentation.drawsBackground ? .identity : .opacity)
            }
        }
        .padding(.leading, presentation.isInline ? 15 : 16)
        .padding(.trailing, presentation.isInline ? 8 : 20)
        .padding(.vertical, presentation.isInline ? 3 : 6)
        .frame(maxWidth: .infinity, maxHeight: presentation.drawsBackground ? .infinity : nil)
        .animation(nil, value: presentation.isInline)
    }

    private var currentTrackSnapshot: MiniPlayerTrackSnapshot {
        MiniPlayerTrackSnapshot(
            identityKey: player.currentTrack?.identityKey ?? "none",
            name: player.currentTrack?.name ?? String(localized: "未在播放"),
            artistNames: player.currentTrack?.artistNames ?? "Coda",
            picUrl: player.currentTrack?.album.picUrl
        )
    }

    private var previousTrackSnapshot: MiniPlayerTrackSnapshot? {
        guard let idx = PlaybackAdvancePlan.previousIndex(
            queueCount: player.activeQueue.count,
            currentIndex: player.currentIndex,
            isFM: player.isFMMode,
            repeatMode: player.repeatMode
        ), player.activeQueue.indices.contains(idx) else { return nil }
        return MiniPlayerTrackSnapshot(track: player.activeQueue[idx])
    }

    private var nextTrackSnapshot: MiniPlayerTrackSnapshot? {
        // Same preview the player page shows: the song a manual
        // next() would land on, nil for offline/FM/Qishui
        // continuations and waits.
        player.nextPreviewTrack.map(MiniPlayerTrackSnapshot.init(track:))
    }

    private var artworkSize: CGFloat {
        presentation.isInline ? 24 : 32
    }

    /// 32pt hit area with a 17pt symbol so controls sit comfortably inside the capsule radius.
    private let controlSize: CGFloat = 32
    private let controlIconSize: CGFloat = 17

    private var nowPlayingAccessibilityLabel: String {
        let title = player.currentTrack?.name ?? String(localized: "正在播放")
        guard let artist = player.currentTrack?.artistNames, !artist.isEmpty else {
            return title
        }
        return "\(title)，\(artist)"
    }

    private var verticalExpandGesture: some Gesture {
        DragGesture(minimumDistance: 12)
            .onEnded { value in
                // Strict direction lock: only a clearly vertical drag expands;
                // a diagonal one must not steal a horizontal skip (or vice versa).
                let vertical = max(abs(value.translation.height),
                                   abs(value.predictedEndTranslation.height))
                let horizontal = max(abs(value.translation.width),
                                     abs(value.predictedEndTranslation.width))
                guard vertical > horizontal * 1.4 else { return }
                #if os(iOS)
                guard NowPlayingPresentationMetrics.shouldExpandFromMiniPlayer(
                    translation: value.translation.height,
                    predictedTranslation: value.predictedEndTranslation.height
                ) else { return }
                #else
                guard value.translation.height < -24 || value.predictedEndTranslation.height < -60 else { return }
                #endif
                showNowPlaying()
            }
    }

    private func showNowPlaying() {
        // The bar stays visible while idle; there is no player page to open yet.
        guard player.hasCurrentTrack else { return }
        #if os(iOS)
        if #available(iOS 18.0, *) {
            player.showNowPlaying = true
        } else {
            withAnimation(NowPlayingPresentationMetrics.presentationAnimation) {
                player.showNowPlaying = true
            }
        }
        #else
        withAnimation(AppAnimation.smooth) { player.showNowPlaying = true }
        #endif
    }
}

private struct MiniPlayerTrackSnapshot: Equatable {
    /// Cross-platform identity, not the bare id: another platform's
    /// same-id song must not compare equal and keep this cover.
    let identityKey: String
    let name: String
    let artistNames: String
    let picUrl: String?

    init(identityKey: String, name: String, artistNames: String, picUrl: String?) {
        self.identityKey = identityKey
        self.name = name
        self.artistNames = artistNames
        self.picUrl = picUrl
    }

    init(track: Track) {
        self.identityKey = track.identityKey
        self.name = track.name
        self.artistNames = track.artistNames
        self.picUrl = track.album.picUrl
    }
}

/// Isolated swipe carousel. On iOS inline mode, uses a native UIKit
/// `UIPanGestureRecognizer` + `CGAffineTransform` carousel so dragging runs at
/// locked 120Hz with zero SwiftUI or Liquid Glass re-evaluations per frame.
private struct MiniPlayerSwipeCarousel: View {
    let current: MiniPlayerTrackSnapshot
    let previous: MiniPlayerTrackSnapshot?
    let next: MiniPlayerTrackSnapshot?
    let isInline: Bool
    let isFMMode: Bool
    /// No-preview advance (Qishui/FM continuation, offline skip):
    /// no preview card, but a committed swipe still advances.
    /// False while a continuation is already loading (`next()`
    /// would wait), so the swipe springs back instead.
    var hasContinuation: Bool = false
    let hasCurrentTrack: Bool
    let artworkSize: CGFloat
    let accessibilityLabel: String
    let onTap: () -> Void
    let onNext: () -> Void
    let onPrevious: () -> Void
    let onSwipeUp: () -> Void

    var body: some View {
        #if os(iOS)
        if isInline {
            IOSInlineMiniPlayerCarousel(
                current: current,
                previous: previous,
                next: next,
                isFMMode: isFMMode,
                hasContinuation: hasContinuation,
                hasCurrentTrack: hasCurrentTrack,
                artworkSize: artworkSize,
                onTap: onTap,
                onNext: onNext,
                onPrevious: onPrevious,
                onSwipeUp: onSwipeUp
            )
            .frame(maxWidth: .infinity)
            .frame(height: max(artworkSize, 28))
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(accessibilityLabel)
            .accessibilityHint("点按打开正在播放，左右滑动切歌")
            .accessibilityAddTraits(.isButton)
        } else {
            expandedSummaryButton
        }
        #else
        expandedSummaryButton
        #endif
    }

    private var expandedSummaryButton: some View {
        Button(action: onTap) {
            MiniPlayerCurrentRow(track: current, isInline: isInline, artworkSize: artworkSize)
                .equatable()
                .contentShape(Rectangle())
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .buttonStyle(.plain)
        .clipped()
        .accessibilityLabel(accessibilityLabel)
        .accessibilityHint("打开正在播放")
    }
}

#if os(iOS)
/// A pan that stays `.possible` until the drag's axis is clear, so a
/// diagonal start is not judged dead at the first sample (the old
/// `gestureRecognizerShouldBegin` gate failed the whole touch even
/// when it later turned clearly horizontal or upward). Horizontal
/// (skip) and upward (expand) lock in; downward or a sustained
/// diagonal fails, leaving the touch to whatever else owns it.
private final class MiniPlayerDirectionalPan: UIPanGestureRecognizer {
    private var startPoint: CGPoint?

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent) {
        super.touchesBegan(touches, with: event)
        if numberOfTouches == 1 {
            startPoint = touches.first?.location(in: nil)
        }
    }

    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent) {
        guard state == .possible else {
            super.touchesMoved(touches, with: event)
            return
        }
        guard numberOfTouches == 1, let startPoint,
              let point = touches.first?.location(in: nil) else {
            state = .failed
            return
        }
        let dx = point.x - startPoint.x
        let dy = point.y - startPoint.y
        let ax = abs(dx), ay = abs(dy)
        if (ax >= 10 && ax >= ay * 1.4) || (dy <= -10 && ay >= ax * 1.4) {
            state = .began
        } else if (dy >= 10 && ay >= ax * 1.15) || hypot(dx, dy) >= 44 {
            state = .failed
        }
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent) {
        startPoint = nil
        super.touchesEnded(touches, with: event)
    }

    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent) {
        startPoint = nil
        super.touchesCancelled(touches, with: event)
    }

    override func reset() {
        startPoint = nil
        super.reset()
    }
}

private struct IOSInlineMiniPlayerCarousel: UIViewRepresentable {
    let current: MiniPlayerTrackSnapshot
    let previous: MiniPlayerTrackSnapshot?
    let next: MiniPlayerTrackSnapshot?
    let isFMMode: Bool
    var hasContinuation: Bool = false
    let hasCurrentTrack: Bool
    let artworkSize: CGFloat
    let onTap: () -> Void
    let onNext: () -> Void
    let onPrevious: () -> Void
    let onSwipeUp: () -> Void

    func makeUIView(context: Context) -> CarouselView {
        CarouselView()
    }

    func updateUIView(_ view: CarouselView, context: Context) {
        view.onTap = onTap
        view.onNext = onNext
        view.onPrevious = onPrevious
        view.onSwipeUp = onSwipeUp
        view.isFMMode = isFMMode
        view.hasContinuation = hasContinuation
        view.hasCurrentTrack = hasCurrentTrack
        view.update(current: current, previous: previous, next: next, artworkSize: artworkSize)
    }

    final class CarouselView: UIView, UIGestureRecognizerDelegate {
        var onTap: (() -> Void)?
        var onNext: (() -> Void)?
        var onPrevious: (() -> Void)?
        var onSwipeUp: (() -> Void)?
        var isFMMode = false
        var hasContinuation = false
        var hasCurrentTrack = false

        private let trackStrip = UIView()
        private let prevSlot = SlotView(allowsMarquee: false)
        private let currentSlot = SlotView(allowsMarquee: true)
        private let nextSlot = SlotView(allowsMarquee: false)

        private var hasPrev = false
        private var hasNext = false
        private var currentSlotArtworkSize: CGFloat = 24
        private var currentSnapshot: MiniPlayerTrackSnapshot?
        private var previousSnapshot: MiniPlayerTrackSnapshot?
        private var nextSnapshot: MiniPlayerTrackSnapshot?
        private var isCommitting = false
        /// A committed skip fires at once (audio follows the gesture);
        /// SwiftUI updates arriving while the strip settles are held
        /// here and reconciled on landing, so the incoming slot is
        /// never repainted mid-flight and a second touch grabbing
        /// the strip cannot cancel the skip already committed.
        private var pendingUpdate: (current: MiniPlayerTrackSnapshot,
                                    previous: MiniPlayerTrackSnapshot?,
                                    next: MiniPlayerTrackSnapshot?,
                                    artworkSize: CGFloat)?
        private var committedNext: Bool?
        private var committedIncoming: MiniPlayerTrackSnapshot?
        private var committedOutgoing: MiniPlayerTrackSnapshot?
        /// Bumped whenever a strip animation is interrupted or replaced, so a
        /// stale completion can neither reset state nor fire a second skip.
        private var stripAnimationGeneration = 0
        private var isStripAnimating = false
        private var lastLayoutWidth: CGFloat = 0
        /// Translation at `.began`, after rebasing onto an interrupted
        /// animation's visual offset; axis lock uses movement since then.
        private var dragStartTranslation: CGPoint = .zero
        private var dragAxis: Axis?
        private let gap: CGFloat = 12
        private let haptic = UIImpactFeedbackGenerator(style: .light)

        private enum Axis { case horizontal, vertical, rejected }

        override init(frame: CGRect) {
            super.init(frame: frame)
            backgroundColor = .clear
            clipsToBounds = true

            trackStrip.backgroundColor = .clear
            addSubview(trackStrip)
            trackStrip.addSubview(prevSlot)
            trackStrip.addSubview(currentSlot)
            trackStrip.addSubview(nextSlot)

            let pan = MiniPlayerDirectionalPan(target: self, action: #selector(handlePan(_:)))
            pan.delegate = self
            pan.cancelsTouchesInView = false
            // Single finger only: a second touch must not shift the
            // centroid or cancel a committed skip.
            pan.minimumNumberOfTouches = 1
            pan.maximumNumberOfTouches = 1
            addGestureRecognizer(pan)

            let tap = UITapGestureRecognizer(target: self, action: #selector(handleTap))
            tap.numberOfTouchesRequired = 1
            tap.require(toFail: pan)
            addGestureRecognizer(tap)
        }

        required init?(coder: NSCoder) { fatalError() }

        private var pageWidth: CGFloat {
            max(bounds.width, 120) + gap
        }

        override func layoutSubviews() {
            super.layoutSubviews()
            // A width change (rotation, inline/expanded swap) invalidates the
            // page width any in-flight offset was computed against; drop the
            // residual offset instead of leaving the strip stranded.
            if abs(bounds.width - lastLayoutWidth) > 0.5 {
                lastLayoutWidth = bounds.width
                if isStripAnimating || trackStrip.transform != .identity {
                    dragAxis = nil
                    if isCommitting {
                        settleCommitInstantly()
                    } else {
                        stripAnimationGeneration += 1
                        isStripAnimating = false
                        trackStrip.layer.removeAllAnimations()
                        trackStrip.transform = .identity
                    }
                }
            }
            let w = bounds.width
            let h = bounds.height
            let pw = pageWidth
            trackStrip.bounds = CGRect(x: 0, y: 0, width: w, height: h)
            trackStrip.center = CGPoint(x: w / 2, y: h / 2)
            prevSlot.frame = CGRect(x: -pw, y: 0, width: w, height: h)
            currentSlot.frame = CGRect(x: 0, y: 0, width: w, height: h)
            nextSlot.frame = CGRect(x: pw, y: 0, width: w, height: h)
        }

        func update(
            current: MiniPlayerTrackSnapshot,
            previous: MiniPlayerTrackSnapshot?,
            next: MiniPlayerTrackSnapshot?,
            artworkSize: CGFloat
        ) {
            if isCommitting {
                pendingUpdate = (current, previous, next, artworkSize)
                return
            }
            hasPrev = previous != nil
            hasNext = next != nil
            currentSlotArtworkSize = artworkSize

            if currentSnapshot != current {
                currentSnapshot = current
                currentSlot.configure(track: current, artworkSize: artworkSize)
            }
            if previousSnapshot != previous {
                previousSnapshot = previous
                prevSlot.isHidden = previous == nil
                if let previous { prevSlot.configure(track: previous, artworkSize: artworkSize) }
            }
            if nextSnapshot != next {
                nextSnapshot = next
                nextSlot.isHidden = next == nil
                if let next { nextSlot.configure(track: next, artworkSize: artworkSize) }
            }
        }

        @objc private func handleTap() {
            // A tap mid-commit lands the incoming slot; it neither
            // expands the player nor cancels the committed skip.
            if isCommitting {
                settleCommitInstantly()
                return
            }
            onTap?()
        }

        /// Rotates the slots around the committed incoming track and
        /// reconciles any held SwiftUI update. The skip itself has
        /// already fired; this only settles the visuals.
        private func landCommit() {
            let incoming = committedIncoming
            let outgoing = committedOutgoing
            let wasNext = committedNext ?? true
            committedNext = nil
            committedIncoming = nil
            committedOutgoing = nil
            if let incoming, currentSnapshot == outgoing {
                let incomingSlot = wasNext ? nextSlot : prevSlot
                currentSnapshot = incoming
                currentSlot.adopt(from: incomingSlot, track: incoming)
                if wasNext {
                    previousSnapshot = outgoing
                    hasPrev = outgoing != nil
                    prevSlot.isHidden = outgoing == nil
                    if let outgoing {
                        prevSlot.configure(track: outgoing,
                                           artworkSize: currentSlotArtworkSize)
                    }
                    nextSnapshot = nil
                    hasNext = false
                    nextSlot.isHidden = true
                } else {
                    nextSnapshot = outgoing
                    hasNext = outgoing != nil
                    nextSlot.isHidden = outgoing == nil
                    if let outgoing {
                        nextSlot.configure(track: outgoing,
                                           artworkSize: currentSlotArtworkSize)
                    }
                    previousSnapshot = nil
                    hasPrev = false
                    prevSlot.isHidden = true
                }
            }
            if let pending = pendingUpdate {
                pendingUpdate = nil
                update(current: pending.current, previous: pending.previous,
                       next: pending.next, artworkSize: pending.artworkSize)
            }
        }

        private func settleCommitInstantly() {
            stripAnimationGeneration += 1
            isStripAnimating = false
            isCommitting = false
            trackStrip.layer.removeAllAnimations()
            trackStrip.transform = .identity
            landCommit()
            currentSlot.resumeMarquee()
        }


        func gestureRecognizer(
            _ gestureRecognizer: UIGestureRecognizer,
            shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer
        ) -> Bool {
            false
        }

        @objc private func handlePan(_ pan: UIPanGestureRecognizer) {
            guard hasCurrentTrack else { return }
            let velocity = pan.velocity(in: self)

            switch pan.state {
            case .began:
                // A new swipe may start while the previous commit/spring is
                // still animating. Take over from the strip's visual position
                // instead of dropping the gesture (which left the bar
                // unresponsive or snapping back under the finger).
                if isStripAnimating {
                    let visualX = trackStrip.layer.presentation()?.transform.m41
                        ?? trackStrip.transform.tx
                    stripAnimationGeneration += 1
                    isStripAnimating = false
                    trackStrip.layer.removeAllAnimations()
                    if isCommitting, committedIncoming != nil {
                        // Grabbing a committed skip: the track already
                        // changed, so rotate the slots around the
                        // incoming song and rebase — dragging back now
                        // heads for the song just left. The skip is
                        // never cancelled by this second touch.
                        let wasNext = committedNext ?? true
                        isCommitting = false
                        landCommit()
                        let rebased = visualX + (wasNext ? pageWidth : -pageWidth)
                        trackStrip.transform = CGAffineTransform(translationX: rebased, y: 0)
                        pan.setTranslation(CGPoint(x: rebased, y: 0), in: self)
                    } else {
                        isCommitting = false
                        trackStrip.transform = CGAffineTransform(translationX: visualX, y: 0)
                        pan.setTranslation(CGPoint(x: visualX, y: 0), in: self)
                    }
                } else {
                    // Rebase onto the strip's resting offset so the
                    // pre-lock travel does not jump the strip.
                    pan.setTranslation(CGPoint(x: trackStrip.transform.tx, y: 0), in: self)
                }
                dragAxis = nil
                dragStartTranslation = pan.translation(in: self)
                haptic.prepare()
                currentSlot.pauseMarquee()

            case .changed:
                let translation = pan.translation(in: self)
                if dragAxis == nil {
                    // Lock only once one axis clearly dominates; a sustained
                    // diagonal locks to neither and triggers nothing.
                    let movedX = abs(translation.x - dragStartTranslation.x)
                    let movedY = abs(translation.y - dragStartTranslation.y)
                    // The directional pan already locked the axis to
                    // begin; only a few more points confirm it here,
                    // so the strip follows without a jump.
                    guard max(movedX, movedY) >= 4 else { return }
                    if movedX > movedY * 1.4 {
                        dragAxis = .horizontal
                    } else if movedY > movedX * 1.4 {
                        dragAxis = .vertical
                    } else if max(movedX, movedY) >= 28 {
                        dragAxis = .rejected
                    } else {
                        return
                    }
                }
                guard dragAxis == .horizontal else { return }
                let pw = pageWidth
                let dx: CGFloat
                if translation.x < 0 {
                    // Continuation (FM/Qishui) has no preview card but
                    // must still travel visibly, or the last track
                    // reads as unswipeable.
                    dx = hasNext ? max(-pw, translation.x)
                        : rubberBand(translation.x, limit: hasContinuation ? 44 : 18)
                } else {
                    dx = hasPrev ? min(pw, translation.x) : rubberBand(translation.x, limit: 14)
                }
                trackStrip.transform = CGAffineTransform(translationX: dx, y: 0)

            case .cancelled, .failed:
                // A cancelled gesture (system interruption, another recognizer
                // winning) must never commit a skip or an expand.
                dragAxis = nil
                if trackStrip.transform != .identity {
                    springBack()
                } else {
                    currentSlot.resumeMarquee()
                }

            case .ended:
                let translation = pan.translation(in: self)
                let axis = dragAxis
                dragAxis = nil

                if axis == .vertical {
                    // Re-verify at release: a drag that curved diagonal
                    // after locking must not expand.
                    let movedX = abs(translation.x - dragStartTranslation.x)
                    let movedY = abs(translation.y - dragStartTranslation.y)
                    if movedY > movedX * 1.2,
                       translation.y < -24 || velocity.y < -360 {
                        onSwipeUp?()
                    }
                    // An interrupted commit may have left a residual offset.
                    if trackStrip.transform != .identity { springBack() }
                    else { currentSlot.resumeMarquee() }
                    return
                }

                guard axis == .horizontal else {
                    if trackStrip.transform != .identity { springBack() }
                    else { currentSlot.resumeMarquee() }
                    return
                }

                // Same release check for skips: curved-diagonal drags spring back.
                let movedX = abs(translation.x - dragStartTranslation.x)
                let movedY = abs(translation.y - dragStartTranslation.y)
                guard movedX > movedY * 1.2 else {
                    springBack()
                    return
                }
                let pw = pageWidth
                let dx = translation.x
                let vx = velocity.x
                let threshold = pw * 0.28
                let velocityThreshold: CGFloat = 320

                // Velocity alone never triggers: the drag itself
                // must already head the same way, or a flick back
                // toward centre at release (fast vx, dx still
                // positive / barely moved) skipped by mistake.
                let triggeredNext = (hasNext && (dx <= -threshold || (dx < -16 && vx <= -velocityThreshold)))
                    || (!hasNext && hasContinuation && (dx <= -36 || (dx < -16 && vx <= -360)))
                let triggeredPrev = hasPrev && (dx >= threshold || (dx > 16 && vx >= velocityThreshold))

                if (triggeredNext && hasNext) || (triggeredPrev && hasPrev) {
                    isCommitting = true
                    isStripAnimating = true
                    stripAnimationGeneration += 1
                    let generation = stripAnimationGeneration
                    haptic.impactOccurred()
                    let targetX: CGFloat = triggeredNext ? -pw : pw
                    committedNext = triggeredNext
                    committedIncoming = triggeredNext ? nextSnapshot : previousSnapshot
                    committedOutgoing = currentSnapshot
                    UIView.animate(
                        withDuration: 0.20,
                        delay: 0,
                        options: [.curveEaseOut, .beginFromCurrentState, .allowUserInteraction]
                    ) {
                        self.trackStrip.transform = CGAffineTransform(translationX: targetX, y: 0)
                    } completion: { _ in
                        // Interrupted by a new swipe: that gesture has
                        // already rotated the slots around the incoming
                        // song (the skip fired at commit time).
                        guard generation == self.stripAnimationGeneration else { return }
                        self.isStripAnimating = false
                        self.isCommitting = false
                        self.trackStrip.transform = .identity
                        self.landCommit()
                        self.currentSlot.resumeMarquee()
                    }
                    // Fire at once so the audio follows the gesture
                    // and no second touch can cancel the skip; the
                    // resulting SwiftUI update is held until landing.
                    if triggeredNext {
                        onNext?()
                    } else {
                        onPrevious?()
                    }
                } else if triggeredNext && hasContinuation {
                    haptic.impactOccurred()
                    onNext?()
                    springBack()
                } else {
                    springBack()
                }

            default:
                break
            }
        }

        private func springBack() {
            isStripAnimating = true
            stripAnimationGeneration += 1
            let generation = stripAnimationGeneration
            UIView.animate(
                withDuration: 0.30,
                delay: 0,
                usingSpringWithDamping: 0.84,
                initialSpringVelocity: 0.3,
                options: [.beginFromCurrentState, .allowUserInteraction]
            ) {
                self.trackStrip.transform = .identity
            } completion: { _ in
                guard generation == self.stripAnimationGeneration else { return }
                self.isStripAnimating = false
                if self.dragAxis == nil { self.currentSlot.resumeMarquee() }
            }
        }

        private func rubberBand(_ translation: CGFloat, limit: CGFloat) -> CGFloat {
            let sign: CGFloat = translation < 0 ? -1 : 1
            return sign * limit * (1 - exp(-abs(translation) / 56))
        }
    }

    private final class SlotView: UIView {
        private let allowsMarquee: Bool
        private let imageView = UIImageView()
        private let titleClip = UIView()
        private let titleLabel = UILabel()
        private let duplicateLabel = UILabel()
        private let marqueeStrip = UIView()
        private var imageTask: Task<Void, Never>?
        private var loadedURL: URL?
        private var currentArtworkSize: CGFloat = 24
        private var marqueeWorkItem: DispatchWorkItem?
        private var isMarqueePaused = false
        /// Frozen marquee offset while paused / resuming, so pausing
        /// never snaps the title back and resuming continues from
        /// where it stopped instead of leaving a residual offset.
        private var marqueePausedOffset: CGFloat = 0
        private var lastLaidOutClipWidth: CGFloat = 0
        private let marqueeGap: CGFloat = 32

        init(allowsMarquee: Bool) {
            self.allowsMarquee = allowsMarquee
            super.init(frame: .zero)
            backgroundColor = .clear

            imageView.contentMode = .scaleAspectFill
            imageView.clipsToBounds = true
            imageView.layer.cornerRadius = 5
            imageView.layer.cornerCurve = .continuous
            imageView.backgroundColor = UIColor.label.withAlphaComponent(0.08)
            addSubview(imageView)

            titleClip.backgroundColor = .clear
            titleClip.clipsToBounds = true
            addSubview(titleClip)

            marqueeStrip.backgroundColor = .clear
            titleClip.addSubview(marqueeStrip)

            let baseFont = UIFont.preferredFont(forTextStyle: .footnote)
            let semiboldFont = UIFont.systemFont(ofSize: baseFont.pointSize, weight: .semibold)
            for label in [titleLabel, duplicateLabel] {
                label.font = semiboldFont
                label.textColor = .label
                label.numberOfLines = 1
                label.lineBreakMode = .byClipping
                marqueeStrip.addSubview(label)
            }
            duplicateLabel.isHidden = true
        }

        required init?(coder: NSCoder) { fatalError() }

        override func layoutSubviews() {
            super.layoutSubviews()
            let size = currentArtworkSize
            imageView.frame = CGRect(x: 0, y: (bounds.height - size) / 2, width: size, height: size)
            let textX = size + 8
            let textW = max(0, bounds.width - textX)
            titleClip.frame = CGRect(x: textX, y: 0, width: textW, height: bounds.height)
            let clipWidthChanged = abs(textW - lastLaidOutClipWidth) > 0.5
            lastLaidOutClipWidth = textW
            layoutMarqueeContent()
            if clipWidthChanged {
                scheduleMarqueeIfNeeded()
            }
        }

        func configure(track: MiniPlayerTrackSnapshot, artworkSize: CGFloat) {
            currentArtworkSize = artworkSize
            resetMarquee()
            titleLabel.text = track.name
            duplicateLabel.text = track.name
            setNeedsLayout()
            layoutIfNeeded()
            scheduleMarqueeIfNeeded()

            let url = track.picUrl?.resizedImageURL(128)
            if url != loadedURL {
                loadedURL = url
                imageTask?.cancel()
                if let url {
                    imageTask = Task { @MainActor [weak self] in
                        let img = await ImageCache.shared.image(for: url)
                        guard !Task.isCancelled, let self, self.loadedURL == url else { return }
                        self.imageView.image = img
                    }
                } else {
                    imageView.image = nil
                }
            }
        }

        func adopt(from other: SlotView, track: MiniPlayerTrackSnapshot) {
            imageTask?.cancel()
            loadedURL = other.loadedURL
            imageView.image = other.imageView.image
            resetMarquee()
            titleLabel.text = track.name
            duplicateLabel.text = track.name
            isMarqueePaused = false
            setNeedsLayout()
            layoutIfNeeded()
            scheduleMarqueeIfNeeded()
        }

        private func resetMarquee() {
            marqueeWorkItem?.cancel()
            marqueeWorkItem = nil
            marqueeStrip.layer.removeAnimation(forKey: "marquee")
            marqueeStrip.transform = .identity
            marqueePausedOffset = 0
        }

        func pauseMarquee() {
            // Freeze at the presentation offset: removing the
            // animation alone snapped the title to zero mid-scroll.
            let visualX = marqueeStrip.layer.presentation()?.transform.m41
                ?? marqueeStrip.transform.tx
            isMarqueePaused = true
            marqueeWorkItem?.cancel()
            marqueeStrip.layer.removeAnimation(forKey: "marquee")
            marqueePausedOffset = visualX
            marqueeStrip.transform = CGAffineTransform(translationX: visualX, y: 0)
        }

        func resumeMarquee() {
            isMarqueePaused = false
            scheduleMarqueeIfNeeded()
        }

        private func layoutMarqueeContent() {
            let clipW = titleClip.bounds.width
            let h = titleClip.bounds.height
            let textSize = titleLabel.sizeThatFits(CGSize(width: CGFloat.greatestFiniteMagnitude, height: h))
            let textW = ceil(textSize.width)
            let overflows = allowsMarquee && clipW > 0 && textW > clipW + 1
            titleLabel.frame = CGRect(x: 0, y: 0, width: max(textW, clipW), height: h)
            duplicateLabel.isHidden = !overflows
            if overflows {
                duplicateLabel.frame = CGRect(x: textW + marqueeGap, y: 0, width: textW, height: h)
                marqueeStrip.frame = CGRect(x: 0, y: 0, width: textW * 2 + marqueeGap, height: h)
            } else {
                marqueeStrip.frame = CGRect(x: 0, y: 0, width: clipW, height: h)
                // No overflow: no residual offset may survive.
                marqueeWorkItem?.cancel()
                marqueeWorkItem = nil
                marqueeStrip.layer.removeAnimation(forKey: "marquee")
                marqueeStrip.transform = .identity
                marqueePausedOffset = 0
            }
        }

        private func scheduleMarqueeIfNeeded() {
            // Rescheduling mid-scroll (width change) continues from
            // the visual offset rather than restarting or stranding.
            if marqueeStrip.layer.animation(forKey: "marquee") != nil,
               let visualX = marqueeStrip.layer.presentation()?.transform.m41 {
                marqueePausedOffset = visualX
            }
            marqueeWorkItem?.cancel()
            marqueeWorkItem = nil
            marqueeStrip.layer.removeAnimation(forKey: "marquee")
            let clipW = titleClip.bounds.width
            guard allowsMarquee, !isMarqueePaused, clipW > 0 else { return }
            let textW = ceil(titleLabel.sizeThatFits(CGSize(width: CGFloat.greatestFiniteMagnitude, height: titleClip.bounds.height)).width)
            guard textW > clipW + 1 else {
                marqueeStrip.transform = .identity
                marqueePausedOffset = 0
                return
            }
            let distance = textW + marqueeGap
            let startOffset = min(max(marqueePausedOffset, -distance), 0)
            marqueeStrip.transform = CGAffineTransform(translationX: startOffset, y: 0)
            let pauseDuration = 3.0

            let work = DispatchWorkItem { [weak self] in
                guard let self, !self.isMarqueePaused else { return }
                let liveClipW = self.titleClip.bounds.width
                let liveTextW = ceil(self.titleLabel.sizeThatFits(CGSize(width: CGFloat.greatestFiniteMagnitude, height: self.titleClip.bounds.height)).width)
                guard liveClipW > 0, liveTextW > liveClipW + 1 else {
                    self.resetMarquee()
                    return
                }
                let liveDistance = liveTextW + self.marqueeGap
                let start = min(max(self.marqueePausedOffset, -liveDistance), 0)
                let anim = CAKeyframeAnimation(keyPath: "transform.translation.x")
                if start == 0 {
                    let scrollDuration = Double(liveDistance) / 28.0
                    let totalDuration = pauseDuration + scrollDuration
                    anim.values = [0, 0, -liveDistance]
                    anim.keyTimes = [0, NSNumber(value: pauseDuration / totalDuration), 1]
                    anim.duration = totalDuration
                } else {
                    // Resume mid-scroll: finish this pass, wrap,
                    // pause, scroll back to the resume point, and
                    // repeat seamlessly from there.
                    let remaining = Double(liveDistance + start) / 28.0
                    let partial = Double(-start) / 28.0
                    let totalDuration = remaining + pauseDuration + partial
                    let wrap = remaining / totalDuration
                    anim.values = [start, -liveDistance, 0, 0, start]
                    anim.keyTimes = [
                        0,
                        NSNumber(value: wrap),
                        NSNumber(value: min(0.999, wrap + 0.001)),
                        NSNumber(value: (remaining + pauseDuration) / totalDuration),
                        1
                    ]
                    anim.duration = totalDuration
                }
                anim.repeatCount = .infinity
                anim.isRemovedOnCompletion = false
                self.marqueeStrip.layer.add(anim, forKey: "marquee")
            }
            marqueeWorkItem = work
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.05, execute: work)
        }
    }
}
#endif

private struct MiniPlayerCurrentRow: View, Equatable {
    let track: MiniPlayerTrackSnapshot
    let isInline: Bool
    let artworkSize: CGFloat

    var body: some View {
        HStack(spacing: isInline ? 8 : 9) {
            CachedAsyncImage(url: track.picUrl?.resizedImageURL(128))
                .frame(width: artworkSize, height: artworkSize)
                .clipShape(RoundedRectangle(cornerRadius: isInline ? 5 : 6, style: .continuous))
                .shadow(color: isInline ? .clear : .black.opacity(0.15), radius: isInline ? 0 : 4, y: isInline ? 0 : 1)

            SyncedMarqueePair(
                resetKey: "\(track.identityKey)-\(track.name)-\(track.artistNames)-\(isInline)",
                spacing: 0,
                alignment: .leading,
                showsSecondary: !isInline
            ) {
                Text(track.name)
                    .font(isInline ? .footnote.weight(.semibold) : .system(size: 13.5, weight: .semibold))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
            } secondary: {
                // Use primary with alpha instead of `.secondary` so iOS 26 Liquid Glass
                // vibrancy does not delay rendering the artist name after dismissing Now Playing.
                Text(track.artistNames)
                    .font(.system(size: 12))
                    .foregroundStyle(.primary.opacity(0.62))
                    .lineLimit(1)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

private struct MiniPlayerAdjacentRow: View, Equatable {
    let track: MiniPlayerTrackSnapshot
    let artworkSize: CGFloat

    var body: some View {
        HStack(spacing: 8) {
            CachedAsyncImage(url: track.picUrl?.resizedImageURL(128), animated: false)
                .frame(width: artworkSize, height: artworkSize)
                .clipShape(RoundedRectangle(cornerRadius: 5, style: .continuous))

            Text(track.name)
                .font(.footnote.weight(.semibold))
                .foregroundStyle(.primary)
                .lineLimit(1)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .allowsHitTesting(false)
    }
}

/// Where the round buttons beside the mini player lead.
enum LandscapeShortcut: Hashable {
    case tab(IOSTab)
    case library(Destination)

    static let leading: [LandscapeShortcut] = [.tab(.home), .tab(.explore), .tab(.library), .tab(.search)]
    static let trailing: [LandscapeShortcut] = [.library(.cloud), .library(.recents), .library(.downloaded), .library(.collections)]

    var icon: String {
        switch self {
        case .tab(.home): return "house"
        case .tab(.explore): return "safari"
        case .tab(.library): return NavigationSymbol.library
        case .tab(.search): return "magnifyingglass"
        case .library(.cloud): return "icloud"
        case .library(.recents): return "clock"
        case .library(.downloaded): return "arrow.down"
        default: return "star"
        }
    }

    var iconSize: CGFloat {
        switch self {
        case .library(.downloaded): return 16
        default: return 19
        }
    }

    var title: String {
        switch self {
        case .tab(.home): return String(localized: "推荐")
        case .tab(.explore): return String(localized: "探索")
        case .tab(.library): return String(localized: "音乐库")
        case .tab(.search): return String(localized: "搜索")
        case .library(.cloud): return String(localized: "云盘")
        case .library(.recents): return String(localized: "最近")
        case .library(.downloaded): return String(localized: "下载")
        default: return String(localized: "收藏")
        }
    }
}


/// The iPhone's landscape chrome: the shortcuts gathered into two tab-bar capsules on
/// either side of the mini player, in place of the tab bar. Laid out against the whole
/// screen, so it sits the same over Cover Flow and over ordinary pages.
struct LandscapeChromeBar: View {
    static let height: CGFloat = 52
    static let bottomInset: CGFloat = 12
    /// Clears the notch and the rounded corners on either side; a square screen
    /// (iPhone SE, no home indicator) needs only an ordinary margin.
    @MainActor static var sideInset: CGFloat {
        #if os(iOS)
        let window = UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .flatMap(\.windows)
            .first { $0.isKeyWindow }
        return (window?.safeAreaInsets.bottom ?? 0) > 0 ? 52 : 16
        #else
        return 52
        #endif
    }
    private static let spacing: CGFloat = 10
    /// The share of the bar's width the two capsules take; the mini player has the rest.
    private static let shortcutShare: CGFloat = 0.58
    private static let shortcutCount = LandscapeShortcut.leading.count + LandscapeShortcut.trailing.count

    /// One shortcut's width, grown with the screen: about 48pt on an iPhone SE,
    /// 60pt on a 6.3" Pro and 67pt on a Pro Max. Adaptive wide mode keeps side
    /// capsules slightly slimmer so the center Apple Music player pill has room.
    static func cellWidth(forBarWidth width: CGFloat, adaptivePlayer: Bool = false) -> CGFloat {
        let available = width - spacing * 2
        let insets = LandscapeShortcutGroup.innerInset * 4
        let share: CGFloat = adaptivePlayer ? 0.46 : shortcutShare
        let maxCell: CGFloat = adaptivePlayer ? 56 : 68
        let cell = (available * share - insets) / CGFloat(shortcutCount)
        return min(max(cell.rounded(), 46), maxCell)
    }
    /// What pages keep clear above the screen's bottom edge.
    static let clearance: CGFloat = height + bottomInset

    /// The item shown as selected, in whichever capsule holds it.
    var current: LandscapeShortcut?
    var transitionNamespace: Namespace.ID? = nil
    /// Mac & iPad wide screens use the adaptive capsule player so desktop/iPad controls expand with width.
    var usesAdaptivePlayer = false
    /// Horizontal margin from the window edges; iPhone defaults to `Self.sideInset` to clear the notch.
    var horizontalInset: CGFloat? = nil
    /// Bottom margin from the window edge; defaults to `Self.bottomInset`.
    var verticalBottomInset: CGFloat = LandscapeChromeBar.bottomInset
    /// Optional width cap for very wide desktop/iPad screens, centered horizontally.
    var maxWidth: CGFloat? = nil
    let onSelect: (LandscapeShortcut) -> Void

    /// The item just chosen, marked at once. The page itself may follow later and
    /// without animation: a Cover Flow row (every shortcut on the right) changes the
    /// page in a still transaction once its picture is held, which left the right
    /// capsule's pill jumping late while the left one slid.
    @State private var chosen: LandscapeShortcut?
    @StateObject private var leadingEngine = LiquidGlassTabBarEngine()
    @StateObject private var trailingEngine = LiquidGlassTabBarEngine()
    /// The scheme each capsule's glass currently gives its content.
    @State private var leadingGlassScheme: ColorScheme?
    @State private var trailingGlassScheme: ColorScheme?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var shown: LandscapeShortcut? { chosen ?? current }
    private var resolvedSideInset: CGFloat { horizontalInset ?? Self.sideInset }

    var body: some View {
        GeometryReader { proxy in
            let effectiveWidth = maxWidth.map { min(proxy.size.width, $0) } ?? proxy.size.width
            let cell = Self.cellWidth(forBarWidth: effectiveWidth, adaptivePlayer: usesAdaptivePlayer)
            ZStack {
                // Layer 1: Liquid Glass surfaces & touch targets. Each capsule keeps its own glass:
                // a shared container would take it from the player, the Now Playing zoom source.
                HStack(spacing: Self.spacing) {
                    LandscapeShortcutCapsule(
                        items: LandscapeShortcut.leading,
                        selection: shown,
                        cellWidth: cell,
                        engine: leadingEngine,
                        glassScheme: $leadingGlassScheme,
                        onSelect: choose
                    )
                    if usesAdaptivePlayer {
                        AdaptiveCapsulePlayerBar(transitionNamespace: transitionNamespace)
                            .frame(maxWidth: .infinity)
                    } else {
                        IOSMiniPlayerBar(presentation: .legacyOverlay, transitionNamespace: transitionNamespace)
                            .frame(maxWidth: .infinity)
                    }
                    LandscapeShortcutCapsule(
                        items: LandscapeShortcut.trailing,
                        selection: shown,
                        cellWidth: cell,
                        engine: trailingEngine,
                        glassScheme: $trailingGlassScheme,
                        onSelect: choose
                    )
                }

                // Layer 2: Unclipped Metal icons & lifted refractive magnifier lenses, placed
                // strictly outside the glass so OS 26 never blurs or refracts the MTKView
                // layers beneath its backdrop pass.
                HStack(spacing: Self.spacing) {
                    LandscapeShortcutMetalOverlay(
                        items: LandscapeShortcut.leading,
                        cellWidth: cell,
                        engine: leadingEngine,
                        glassScheme: leadingGlassScheme
                    )
                    Spacer(minLength: 0)
                    LandscapeShortcutMetalOverlay(
                        items: LandscapeShortcut.trailing,
                        cellWidth: cell,
                        engine: trailingEngine,
                        glassScheme: trailingGlassScheme
                    )
                }
                .allowsHitTesting(false)
                .zIndex(1)
            }
            .frame(width: effectiveWidth)
            .frame(maxWidth: .infinity)
        }
        .frame(height: Self.height)
        .padding(.horizontal, resolvedSideInset)
        .padding(.bottom, verticalBottomInset)
        .onChange(of: current) { _ in chosen = nil }
    }

    private func choose(_ item: LandscapeShortcut) {
        chosen = item
        // A turn later, so the pill's first frames are committed before the page work.
        DispatchQueue.main.async { onSelect(item) }
        // A choice that opens nothing (云盘 asking for a login first) hands back to the page.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) {
            if chosen == item { chosen = nil }
        }
    }

}

private enum LandscapeShortcutGroup {
    static let innerInset: CGFloat = 4

    static func metrics(for cellWidth: CGFloat) -> TabBarItemLabel.Metrics {
        let icon = min(max((cellWidth * 0.37).rounded(), 19), 23)
        return .init(iconSize: icon, libraryIconSize: icon + 3, titleSize: 0, spacing: 0)
    }
}

/// Glass capsule backdrop + native touch/mouse target for one wide-screen shortcut group.
/// Its Metal icons & refractive magnifier lens render in `LandscapeShortcutMetalOverlay`
/// above the glass so OS 26 never blurs them.
private struct LandscapeShortcutCapsule: View {
    let items: [LandscapeShortcut]
    let selection: LandscapeShortcut?
    let cellWidth: CGFloat
    let engine: LiquidGlassTabBarEngine
    @Binding var glassScheme: ColorScheme?
    let onSelect: (LandscapeShortcut) -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var innerInset: CGFloat { LandscapeShortcutGroup.innerInset }
    private var selectedIndex: Int? {
        selection.flatMap { items.firstIndex(of: $0) }
    }

    var body: some View {
        let barWidth = cellWidth * CGFloat(items.count) + innerInset * 2
        let barHeight = LandscapeChromeBar.height

        LiquidGlassTabBarTouchSurface(
            engine: engine,
            itemTitles: items.map(\.title),
            selectedIndex: selectedIndex,
            innerInset: innerInset,
            cellWidth: cellWidth
        ) { index, didDrag in
            guard items.indices.contains(index) else { return }
            let item = items[index]
            if !didDrag || item != selection {
                onSelect(item)
            }
        }
        .frame(width: barWidth, height: barHeight)
        // Inside the glass, so it reads the scheme the glass hands its content.
        .background { GlassSchemeReader(scheme: $glassScheme) }
        .modifier(FloatingGlassSurface(shape: Capsule(), interactive: false))
        .accessibilityRepresentation {
            HStack(spacing: 0) {
                ForEach(items, id: \.self) { item in
                    Button(item.title) { onSelect(item) }
                        .accessibilityAddTraits(item == selection ? .isSelected : [])
                }
            }
        }
        .onAppear {
            engine.configure(itemCount: items.count, selectedIndex: selectedIndex, reduceMotion: reduceMotion)
        }
        .onChange(of: selectedIndex) { next in
            engine.syncSelection(next)
        }
        .onChange(of: reduceMotion) { next in
            engine.reduceMotion = next
            engine.wake()
        }
    }
}

/// Liquid Glass (OS 26) samples what lies beneath it and switches its content
/// between light and dark, as the system tab bar does. Artwork drawn outside the
/// glass misses that switch; this reports it from within. Older glass never
/// switches, so there it reports the app's own scheme.
private struct GlassSchemeReader: View {
    @Binding var scheme: ColorScheme?
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        Color.clear
            .onAppear { scheme = colorScheme }
            .onChange(of: colorScheme) { scheme = $0 }
            .allowsHitTesting(false)
            .accessibilityHidden(true)
    }
}

/// Unclipped Metal overlay rendering the capsule's resting pill, crisp icons, and lifted
/// refractive magnifier lens strictly in front of the glass.
private struct LandscapeShortcutMetalOverlay: View {
    let items: [LandscapeShortcut]
    let cellWidth: CGFloat
    let engine: LiquidGlassTabBarEngine
    /// From the capsule's glass; nil until it has reported.
    let glassScheme: ColorScheme?

    @Environment(\.colorScheme) private var colorScheme

    private var innerInset: CGFloat { LandscapeShortcutGroup.innerInset }

    var body: some View {
        let barWidth = cellWidth * CGFloat(items.count) + innerInset * 2
        let barHeight = LandscapeChromeBar.height
        let barSize = CGSize(width: barWidth, height: barHeight)
        let metrics = LandscapeShortcutGroup.metrics(for: cellWidth)

        Color.clear
            .frame(width: barWidth, height: barHeight)
            .overlay(alignment: .topLeading) {
                LiquidGlassTabBarOverlay(
                    engine: engine,
                    icons: items.map(\.icon),
                    barSize: barSize,
                    innerInset: innerInset,
                    cellWidth: cellWidth,
                    iconSize: metrics.iconSize,
                    libraryIconSize: metrics.libraryIconSize,
                    isDark: (glassScheme ?? colorScheme) == .dark
                )
                .frame(
                    width: barWidth + LiquidGlassTabBarOverlay.bleedX * 2,
                    height: barHeight + LiquidGlassTabBarOverlay.bleedTop + LiquidGlassTabBarOverlay.bleedBottom
                )
                .offset(x: -LiquidGlassTabBarOverlay.bleedX, y: -LiquidGlassTabBarOverlay.bleedTop)
                .allowsHitTesting(false)
            }
            .allowsHitTesting(false)
    }
}

/// Floating top chrome for Mac and iPad wide windows:
/// - Leading: back button on pushed pages, or the platform/account switcher pill on root pages.
/// - Trailing: Cover Flow ↔ standard style toggle (when the current page supports Cover Flow)
///   and the Settings button, grouped inside `CompatGlassGroup` for OS 26 Liquid Glass morphing.
/// The center remains empty and hit-test transparent so macOS titlebar dragging and double-click
/// zoom continue to work naturally, and Cover Flow's centered title sits cleanly in between.
struct WideTopChromeLeading: View {
    let canGoBack: Bool
    let onBack: () -> Void

    @Namespace private var glassNamespace
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        CompatGlassGroup(spacing: 8) {
            HStack(spacing: 8) {
                if canGoBack {
                    FloatingGlassCircleButton(
                        systemImage: "chevron.backward",
                        label: "返回",
                        accessibilityID: "wideTopBackButton",
                        action: onBack
                    )
                    .blocksTouchPassThrough(in: Circle())
                    .compatGlassEffectID("top-back", in: glassNamespace)
                    .transition(.opacity.combined(with: .scale(scale: 0.9)))
                } else {
                    AccountSwitcherGlassPill()
                        .compatGlassEffectID("top-account", in: glassNamespace)
                        .transition(.opacity.combined(with: .scale(scale: 0.95)))
                }
            }
        }
        .animation(reduceMotion ? nil : AppAnimation.snappy, value: canGoBack)
    }
}

struct WideTopChromeTrailing: View {
    let canToggleCoverFlow: Bool
    let isCoverFlowEnabled: Bool
    let isSongListPage: Bool
    let showsSettingsButton: Bool
    let onToggleCoverFlow: () -> Void
    let onOpenSettings: () -> Void

    @Namespace private var glassNamespace
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var standardStyleIcon: String {
        isSongListPage ? "list.bullet" : "square.grid.2x2"
    }

    var body: some View {
        CompatGlassGroup(spacing: 8) {
            HStack(spacing: 8) {
                if canToggleCoverFlow {
                    FloatingGlassCircleButton(
                        systemImage: isCoverFlowEnabled ? standardStyleIcon : "rectangle.stack",
                        label: isCoverFlowEnabled ? "切换到一般样式" : "切换到封面流",
                        accessibilityID: "wideCoverFlowToggle",
                        action: onToggleCoverFlow
                    )
                    .blocksTouchPassThrough(in: Circle())
                    .compatGlassEffectID("top-coverflow", in: glassNamespace)
                    .transition(.opacity.combined(with: .scale(scale: 0.9)))
                }

                if showsSettingsButton {
                    FloatingGlassCircleButton(
                        systemImage: "gearshape",
                        label: "设置",
                        accessibilityID: "wideSettingsButton",
                        action: onOpenSettings
                    )
                    .blocksTouchPassThrough(in: Circle())
                    .compatGlassEffectID("top-settings", in: glassNamespace)
                    .transition(.opacity.combined(with: .scale(scale: 0.9)))
                }
            }
        }
        .animation(reduceMotion ? nil : AppAnimation.snappy, value: canToggleCoverFlow)
        .animation(reduceMotion ? nil : AppAnimation.snappy, value: isCoverFlowEnabled)
        .animation(reduceMotion ? nil : AppAnimation.snappy, value: showsSettingsButton)
    }
}

struct WideTopChromeBar: View {
    let canGoBack: Bool
    let canToggleCoverFlow: Bool
    let isCoverFlowEnabled: Bool
    /// Whether the current Cover Flow page is a list of songs (vs playlist/album grid).
    let isSongListPage: Bool
    let showsSettingsButton: Bool
    let topInset: CGFloat
    let leadingInset: CGFloat
    let trailingInset: CGFloat
    let onBack: () -> Void
    let onToggleCoverFlow: () -> Void
    let onOpenSettings: () -> Void

    var body: some View {
        HStack(spacing: 10) {
            WideTopChromeLeading(canGoBack: canGoBack, onBack: onBack)
            Spacer(minLength: 0)
            WideTopChromeTrailing(
                canToggleCoverFlow: canToggleCoverFlow,
                isCoverFlowEnabled: isCoverFlowEnabled,
                isSongListPage: isSongListPage,
                showsSettingsButton: showsSettingsButton,
                onToggleCoverFlow: onToggleCoverFlow,
                onOpenSettings: onOpenSettings
            )
        }
        .padding(.leading, leadingInset)
        .padding(.trailing, trailingInset)
        .padding(.top, topInset)
    }
}

private struct MiniPlayerZoomSource: ViewModifier {
    let namespace: Namespace.ID?
    func body(content: Content) -> some View {
        #if os(iOS)
        if let namespace { content.nowPlayingTransitionSource(in: namespace) } else { content }
        #else
        content
        #endif
    }
}
