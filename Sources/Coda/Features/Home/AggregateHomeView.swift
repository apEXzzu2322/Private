import SwiftUI

/// Recommendations of every enabled platform on one page.
struct AggregateHomeView: View {
    private var phoneLayout = PhonePageLayout()
    @Environment(\.colorScheme) private var colorScheme
    @ObservedObject private var mode = AggregateMode.shared
    @StateObject private var model = AggregateHomeModel.shared
    @ObservedObject private var accounts = MusicAccountManager.shared
    /// User order/hidden state of the theme sections below the featured row.
    /// The featured （每日推荐大卡） row itself is never reordered or hidden.
    @AppStorage(HomeSectionLayout.orderKey) private var sectionOrder = ""
    @AppStorage(HomeSectionLayout.hiddenKey) private var hiddenSections = ""
    @AppStorage(AggregateLikedPlaylist.coverKey) private var aggregateStoredCover = ""
    @State private var showsSectionEditor = false

    /// The aggregate radio card for the featured row: the aggregate liked
    /// playlist's cover (account-scoped, heart stripped), or nil before any
    /// platform is signed in. It leads the row and is never part of the
    /// theme sections' reorder/hide; the daily cards are unchanged.
    private var radioCoverURL: URL?? {
        guard !mode.providers.isEmpty else { return nil }
        let fallback = mode.providers.lazy
            .compactMap { mode.likedPlaylist(of: $0) }
            .compactMap { AggregateLikedPlaylist.strippedCover($0.coverURL) }
            .first
        let cover = AggregateLikedPlaylist.storedCover(aggregateStoredCover,
                                                       scope: AggregateLikedPlaylist.coverScope) ?? fallback
        return cover?.resizedImageURL(512)
    }

    private var providerKey: String {
        mode.browsingProviders.map { "\($0.rawValue):\(mode.userID(of: $0) ?? "")" }.joined(separator: "|")
    }

    /// The liked library arrives after the page; similar songs wait for it.
    private var likedKey: String {
        mode.browsingProviders.map { "\($0.rawValue):\(mode.likedIDs(of: $0).isEmpty)" }.joined(separator: "|")
    }

    var body: some View {
        let slots = model.featureSlots
        let featured = Set(slots.compactMap { $0.feature?.playlistID })
        let allSections = AggregateSection.all(in: model.homes, featured: featured)
        let visibleSections = HomeSectionLayout.visible(allSections, order: sectionOrder, hidden: hiddenSections)
        ScenePreservingScrollView {
            // The title stays outside the lazy stack: once unloaded it could no
            // longer report that it has scrolled away.
            VStack(alignment: .leading, spacing: HomeLayout.sectionSpacing) {
                AppTabRootTitleHeader(pageGapBelow: HomeLayout.sectionSpacing + 8)
                PageSectionStack(spacing: HomeLayout.sectionSpacing) {
                    if mode.browsingProviders.isEmpty {
                        emptyPage
                    } else {
                        AggregateFeaturedRow(slots: slots, resetKey: providerKey,
                                             radioCover: radioCoverURL,
                                             background: Theme.LikedMusic.background(colorScheme))
                            .equatable()
                            .pageSection(kind: "home-featured", estimatedHeight: 380)
                            .pageHeaderTopPadding(8)
                        // One flat list, one view per section: platforms that expand into a
                        // changing number of rows make the lazy stack lose track of its rows.
                        ForEach(visibleSections) { section in
                            AggregateSectionView(section: section, layout: layoutContext(for: section))
                                .equatable()
                                .pageSection(kind: section.kind, estimatedHeight: 260)
                        }
                        if allSections.contains(where: \.isEditable) {
                            Button { showsSectionEditor = true } label: {
                                Label("调整区块顺序", systemImage: "arrow.up.arrow.down")
                                    .font(Theme.Typography.secondary)
                                    .foregroundStyle(.secondary)
                                    .frame(maxWidth: .infinity, minHeight: 44)
                                    .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .accessibilityHint("调整推荐页区块的顺序或隐藏区块")
                            .pageSection(kind: "home-layout-footer", estimatedHeight: 44)
                        }
                    }
                    PlayerClearanceSpacer()
                }
            }
            .pageHeaderTopPadding(phoneLayout.contentInset - 8)
            .appTabRootTitleLift(pageTopPadding: phoneLayout.contentInset - 8)
            .padding(.bottom, phoneLayout.contentInset - 8)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .environment(\.denseTrackRows, true)
        .background(Theme.LikedMusic.background(colorScheme))
        .appTabRootNavigationTitle(String(localized: "推荐"))
        .task(id: likedKey) {
            for home in model.homes { await home.loadSuggestions(force: false) }
        }
        .onChange(of: mode.browsingProviders) { _ in model.sync() }
        .panelRefresh(key: "aggregate-home:\(providerKey)") { force in
            async let library: Void = mode.refresh(force: force)
            await model.load(force: force)
            await library
        }
        .sheet(isPresented: $showsSectionEditor) {
            HomeSectionLayoutEditor(
                items: HomeSectionLayout.editable(allSections, order: sectionOrder),
                defaultItems: allSections.filter(\.isEditable),
                order: $sectionOrder, hidden: $hiddenSections)
        }
    }

    private func layoutContext(for section: AggregateSection) -> HomeSectionLayoutContext? {
        guard section.isEditable else { return nil }
        return HomeSectionLayoutContext(key: section.layoutKey, hidden: $hiddenSections,
                                        onEdit: { showsSectionEditor = true })
    }

    private var emptyPage: some View {
        Text("无内容")
            .foregroundStyle(.secondary)
            .frame(maxWidth: .infinity, minHeight: 360)
    }
}

/// 「专属精选推荐」: one row of tall cards across all platforms.
private struct AggregateFeaturedRow: View, Equatable {
    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.slots == rhs.slots && lhs.resetKey == rhs.resetKey
            && lhs.radioCover == rhs.radioCover && lhs.background == rhs.background
    }

    private let slots: [AggregateFeatureSlot]
    private let resetKey: String
    /// Outer nil: no radio card (nobody signed in). Inner nil: no cover yet.
    private let radioCover: URL??
    private let background: Color
    private var phoneLayout = PhonePageLayout()

    /// Before the first platform's page exists, the row is all placeholders.
    init(slots: [AggregateFeatureSlot], resetKey: String, radioCover: URL??, background: Color) {
        self.slots = slots.isEmpty ? (0..<5).map { .placeholder(id: "initial\($0)") } : slots
        self.resetKey = resetKey
        self.radioCover = radioCover
        self.background = background
    }

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.control) {
            HorizontalPagingScrollView(itemCount: slots.count + (radioCover == nil ? 0 : 1),
                                       resetKey: resetKey,
                                       pageSize: 10, horizontalInset: phoneLayout.contentInset,
                                       spacing: Theme.Spacing.control,
                                       paginatesLocally: false) { visibleCount in
                LazyHStack(spacing: Theme.Spacing.control) {
                    // The aggregate radio leads the daily row; it is not a
                    // theme section and never joins reorder/hide.
                    if let radioCover {
                        AggregateRadioCard(coverURL: radioCover)
                    }
                    ForEach(slots.prefix(max(0, visibleCount - (radioCover == nil ? 0 : 1)))) { slot in
                        if let feature = slot.feature {
                            AggregateFeatureCard(feature: feature)
                                .equatable()
                        } else {
                            SkeletonView(cornerRadius: Theme.Radius.featured)
                                .frame(width: FeaturedCard.width, height: FeaturedCard.height)
                                .accessibilityElement(children: .ignore)
                                .accessibilityLabel("正在加载推荐卡片")
                        }
                    }
                }
                .frame(height: FeaturedCard.height)
            } placeholder: {
                EmptyView()
            }
            .compatScrollClipDisabled()
        }
        // Opaque backing in the page background color: the pull-to-
        // refresh spinner sits under the transparent page content,
        // and without this it showed through the 12pt gaps between
        // cards while the row was swiped sideways. The spinner
        // above the cards stays visible, as it should.
        .background(background)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("aggregateFeaturedRow")
    }
}

/// Tap suppression for the featured-row cards (daily cards and the
/// aggregate radio): a horizontal shelf swipe starting on a 250pt
/// card routinely releases still inside the card, and nothing in
/// the shelf/button stack reliably cancelled that press — the
/// swipe ended as a tap and opened the card, near-always. The
/// window tab-swipe recognizer never receives card touches (so
/// it cannot freeze the shelf), which leaves this guard as the
/// only tap suppression on the featured row:
/// a shelf drag suppresses the tap for the whole touch —
/// including a finger that stops moving on the card for a while
/// and then releases inside it, which a last-movement window
/// alone let through as a tap — plus a short window after the
/// drag ends, in case the button action lands late. A genuine
/// tap (no drag) is untouched; context-menu and play actions do
/// not pass through the guard. Reference type so drag notes
/// never re-evaluate the card.
///
/// How the drag is observed matters, and is the root cause of
/// the featured row not swiping while every shelf below it did.
/// The shelves below share this row's exact container
/// (`HorizontalPagingScrollView`, `LazyHStack`, clip disabled)
/// and their cards are a plain button/link plus hover, or a tap
/// plus `contextMenu` (the song rows) — no card below carries a
/// SwiftUI drag or long-press gesture. The featured cards alone
/// stacked two `simultaneousGesture` observers (drag for this
/// guard, long press for the lift zIndex) on top of the button
/// and its context menu, and that stack is what arbitrated
/// against the shelf's own pan: the row froze, the shelves
/// below — same container, no such gestures — scrolled. So on
/// iOS the guard is now fed passively by the shelf scroll
/// view's own pan recognizer (`FeaturedShelfDragObserver` adds
/// a target, never a recognizer, and takes no touches), and
/// the long-press lift observer is gone: the context menu's
/// system preview is its own layer and the menu is modal while
/// up, so the card underneath needs no raised zIndex and can
/// never be left raised. The context menu itself stays — the
/// song shelf below proves tap + context menu scrolls fine.
/// macOS keeps the drag observer: there is no shelf pan to
/// observe, and a mouse drag-release inside the card must
/// still not fire it.
final class CardTapDragGuard {
    private var lastDragAt: Date?
    /// True from the shelf drag crossing the threshold until
    /// the pan ends/cancels, however long the finger rests.
    private(set) var isDragActive = false

    func noteDrag() { lastDragAt = Date() }

    func setDragActive(_ active: Bool) {
        isDragActive = active
        noteDrag()
    }

    func suppressesTap() -> Bool {
        if isDragActive { return true }
        guard let lastDragAt else { return false }
        return Date().timeIntervalSince(lastDragAt) < 0.25
    }
}

/// Feeds `CardTapDragGuard` for one featured card without
/// adding any gesture the shelf must arbitrate against (see
/// the guard's comment).
struct FeaturedTapDragGuardModifier: ViewModifier {
    let guardBox: CardTapDragGuard

    func body(content: Content) -> some View {
        #if os(iOS)
        content.background(FeaturedShelfDragObserver(guardBox: guardBox))
        #else
        content.simultaneousGesture(
            DragGesture(minimumDistance: 8)
                .onChanged { _ in guardBox.setDragActive(true) }
                .onEnded { _ in guardBox.setDragActive(false) }
        )
        // A cancelled drag may never deliver `onEnded`; never
        // leave the guard stuck suppressing genuine taps.
        .onDisappear { guardBox.setDragActive(false) }
        #endif
    }
}

#if os(iOS)
/// Passive probe behind a featured card: finds the shelf scroll
/// view above it and observes that scroll view's own pan
/// recognizer. It installs no recognizer and takes no touches
/// (`isUserInteractionEnabled = false`), so the shelf, the
/// button and the context menu arbitrate exactly as they do on
/// the shelves below the featured row.
private struct FeaturedShelfDragObserver: UIViewRepresentable {
    let guardBox: CardTapDragGuard

    func makeUIView(context: Context) -> Probe {
        let probe = Probe()
        probe.guardBox = guardBox
        return probe
    }

    func updateUIView(_ probe: Probe, context: Context) {
        probe.guardBox = guardBox
        probe.connect()
    }

    static func dismantleUIView(_ probe: Probe, coordinator: Void) {
        probe.disconnect()
    }

    final class Probe: UIView {
        var guardBox: CardTapDragGuard?
        private weak var shelf: UIScrollView?
        private var notifiedDrag = false

        override init(frame: CGRect) {
            super.init(frame: frame)
            isUserInteractionEnabled = false
            backgroundColor = .clear
        }

        required init?(coder: NSCoder) { fatalError() }

        override func didMoveToWindow() {
            super.didMoveToWindow()
            if window == nil { disconnect() } else { connect() }
        }

        override func layoutSubviews() {
            super.layoutSubviews()
            connect()
        }

        /// The nearest scroll view above the card is the shelf;
        /// the page's vertical scroller sits further up and is
        /// never reached. Reconnects if the card is remounted
        /// into a different shelf (lazy stack recycling).
        func connect() {
            guard window != nil else { return }
            var ancestor = superview
            while let view = ancestor {
                if let scroll = view as? UIScrollView {
                    guard scroll !== shelf else { return }
                    disconnect()
                    shelf = scroll
                    scroll.panGestureRecognizer.addTarget(self, action: #selector(shelfPanChanged(_:)))
                    return
                }
                ancestor = view.superview
            }
        }

        func disconnect() {
            shelf?.panGestureRecognizer.removeTarget(self, action: #selector(shelfPanChanged(_:)))
            shelf = nil
            // A card torn down mid-drag must not leave the guard
            // stuck suppressing its next genuine tap; the short
            // post-drag window still covers a late button action.
            if notifiedDrag {
                notifiedDrag = false
                guardBox?.setDragActive(false)
            }
        }

        @objc private func shelfPanChanged(_ pan: UIPanGestureRecognizer) {
            guard let shelf else { return }
            switch pan.state {
            case .began, .changed:
                // Same 8pt threshold the old drag observer used,
                // measured on the shelf pan itself. Vertical page
                // scrolls starting on the card move this pan
                // mostly in y and never cross it in x.
                guard !notifiedDrag, abs(pan.translation(in: shelf).x) >= 8 else { return }
                notifiedDrag = true
                guardBox?.setDragActive(true)
            case .ended, .cancelled, .failed:
                guard notifiedDrag else { return }
                notifiedDrag = false
                guardBox?.setDragActive(false)
            default:
                break
            }
        }
    }
}
#endif

private struct AggregateFeatureCard: View, Equatable {
    static func == (lhs: Self, rhs: Self) -> Bool { lhs.feature == rhs.feature }

    let feature: AggregateFeature
    @Environment(\.openDestination) private var openDestination
    @State private var isHovering = false
    @State private var hoverExit: Task<Void, Never>?
    /// Tap suppression after a shelf swipe (see
    /// `CardTapDragGuard`). A box, not `@State` value: writing it
    /// during a drag must not re-evaluate the card mid-scroll.
    @State private var tapDragGuard = CardTapDragGuard()
    private let player = PlayerService.shared

    init(feature: AggregateFeature) { self.feature = feature }

    var body: some View {
        Button(action: open) {
            FeaturedCard(provider: feature.provider, coverURL: feature.coverURL, headline: feature.headline,
                         caption: feature.caption, detail: feature.detail, hidesMark: isHovering)
                #if os(macOS)
                // Inside the label, so the button scales with its card.
                .overlay(alignment: .topTrailing) { playButton }
                #endif
        }
        // FeaturedCard already carries its own shared cached shadow.
        .buttonStyle(InteractiveCardStyle(showShadow: false))
        #if os(iOS)
        // On iOS a button inside another's label may lose its taps.
        .overlay(alignment: .topTrailing) { playButton }
        #endif
        .scrollAwareHover(perform: hover)
        .onDisappear {
            hoverExit?.cancel()
            isHovering = false
        }
        .contextMenu { Button("播放", systemImage: "play.fill", action: play) }
        .accessibilityAction(named: "播放", play)
        // No SwiftUI drag/long-press observer on this card: that
        // stack froze the shelf (see `CardTapDragGuard`). Tap
        // suppression is fed passively by the shelf's own pan.
        // The button, its press-pulse style and the hover play
        // button above are untouched, so tap animation is the
        // same as before.
        .modifier(FeaturedTapDragGuardModifier(guardBox: tapDragGuard))
    }

    @ViewBuilder
    private var playButton: some View {
        ZStack {
            if isHovering {
                FeaturedCardPlayButton(provider: feature.provider, visible: true, action: play)
                    .transition(.opacity.combined(with: .scale(scale: 0.7)))
            }
        }
        .animation(AppAnimation.spring, value: isHovering)
    }

    private func hover(_ hovering: Bool) {
        hoverExit?.cancel()
        #if os(iOS)
        // Pencil hovering ends as the tip touches down; the button must outlive
        // that tap instead of letting it fall through to the card.
        if !hovering {
            hoverExit = Task {
                try? await Task.sleep(nanoseconds: 400_000_000)
                if !Task.isCancelled { isHovering = false }
            }
            return
        }
        #endif
        isHovering = hovering
    }

    private func open() {
        // A swipe that started on this card must never end as its
        // tap (see `CardTapDragGuard`).
        guard !tapDragGuard.suppressesTap() else { return }
        if case .open(let destination) = feature.action { openDestination(destination) } else { play() }
    }

    private func play() {
        switch feature.action {
        case .fm(let provider): player.startFM(provider: provider)
        case .qqScene: player.startFM(provider: .qq, qqScene: .guessYouLike)
        case .qishuiScene: player.playQishuiScene(.defaultRecommendation)
        case .open:
            if !feature.tracks.isEmpty {
                player.play(tracks: feature.tracks, source: .none)
            } else if let id = feature.playlistID {
                player.play(context: .playlist(id: id, name: feature.headline))
            }
        }
    }
}

/// One section of one platform, as data.
private struct AggregateSection: Identifiable, Equatable {
    enum Content: Equatable {
        case failure(title: String, message: String)
        case loading(title: String)
        case songs([Track], title: String, page: AggregatePage)
        case scenes([QishuiListeningScene], isLoading: Bool)
        case playlists([PlaylistSummary], slot: HomeDiscoverySlot)
        case albums([AlbumSummary])
        case artists([ArtistSummary])
    }

    let id: String
    let home: AggregateProviderHome
    let content: Content
    /// Stable across accounts/sessions (`provider|module`), unlike `id` which
    /// carries the user ID: the key the user's section order/hidden state uses.
    let layoutKey: String

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.id == rhs.id && lhs.home === rhs.home && lhs.content == rhs.content
    }

    /// Theme sections can be reordered/hidden; transient failure rows cannot.
    var isEditable: Bool {
        if case .failure = content { return false }
        return true
    }

    var title: String {
        switch content {
        case .failure(let title, _), .loading(let title): return title
        case .songs(_, let title, _): return title
        case .scenes: return String(localized: "听歌模式")
        case .playlists(_, let slot): return home.provider.homeTitle(for: slot)
        case .albums: return String(localized: "新碟上架")
        case .artists: return String(localized: "推荐歌手")
        }
    }

    /// Qishui's listening modes, every platform's songs, then playlists, then albums and artists.
    /// `featured` playlists already have a card in the first row.
    @MainActor
    static func all(in homes: [AggregateProviderHome], featured: Set<Int>) -> [AggregateSection] {
        let sections = homes.flatMap { modules(of: $0, featured: featured) }
        return (0...4).flatMap { group in sections.filter { $0.group == group } }
    }

    /// Sections of one kind are equally tall.
    var kind: String {
        switch content {
        case .failure: return "home-failure"
        case .loading, .songs: return "home-songs"
        case .scenes: return "home-scenes"
        case .playlists: return "home-playlists"
        case .albums: return "home-albums"
        case .artists: return "home-artists"
        }
    }

    private var group: Int {
        switch content {
        case .scenes: return 0
        case .failure, .loading, .songs: return 1
        case .playlists: return 2
        case .albums: return 3
        case .artists: return 4
        }
    }

    nonisolated static func isRecommendedPlaylistsTitle(_ title: String) -> Bool {
        let normalized = title.components(separatedBy: .whitespacesAndNewlines).joined()
        return normalized == "推荐歌单" || normalized == String(localized: "推荐歌单")
    }

    @MainActor
    private static func modules(of home: AggregateProviderHome, featured: Set<Int>) -> [AggregateSection] {
        let discovery = home.discovery
        let songSlots = Set(home.songSlots)
        let shelves = Dictionary(home.playlistShelves(excluding: featured).map { ($0.slot, $0.playlists) },
                                 uniquingKeysWith: { first, _ in first })
        var result: [AggregateSection] = []
        // Daily songs live in their featured card; only a failure needs a row here.
        if home.daily.isEmpty, !home.isLoadingDaily, let error = home.dailyError {
            result.append(.init(id: "daily:\(home.id)", home: home,
                                content: .failure(title: home.dailyTitle, message: error),
                                layoutKey: "\(home.provider.rawValue)|daily"))
        }
        for module in home.provider.homeModules {
            let content: Content?
            // 「推荐歌单」no longer appears on the recommendation page. The
            // plugin declares no stable slot for it, so the title is the
            // only signal; match it normalized (spacing/localization) and
            // only on a playlist shelf, never a song row of the same name.
            if case .discovery(let slot) = module,
               home.provider.homeFeedBlock(slot)?.layout == .playlists,
               Self.isRecommendedPlaylistsTitle(home.provider.homeTitle(for: slot)) {
                continue
            }
            switch module {
            case .similar:
                let tracks = home.suggestions.likedTracks
                content = tracks.isEmpty ? nil : .songs(tracks, title: String(localized: "根据你喜爱的歌曲推荐"),
                                                        page: .liked(home.provider))
            case .scenes:
                content = .scenes(home.scenes, isLoading: home.isLoadingScenes)
            case .albums:
                // 「新碟上架」no longer appears on the recommendation page.
                content = nil
            case .artists:
                content = home.artists.isEmpty ? nil : .artists(home.artists)
            case .discovery(let slot) where home.provider.showsSongRows(slot):
                if !songSlots.contains(slot) {
                    content = nil
                } else if case .songs(let tracks) = discovery.contents[slot], !tracks.isEmpty {
                    content = .songs(tracks, title: home.provider.homeTitle(for: slot), page: .discovery(home.provider, slot))
                } else {
                    content = discovery.loadingSlots.contains(slot) && discovery.isLoading ? .loading(title: home.provider.homeTitle(for: slot)) : nil
                }
            case .discovery(.radios):
                content = nil
            case .discovery(let slot):
                content = shelves[slot].map { .playlists($0, slot: slot) }
            }
            if let content {
                result.append(.init(id: "\(module.id):\(home.id)", home: home, content: content,
                                    layoutKey: "\(home.provider.rawValue)|\(module.id)"))
            }
        }
        if !discovery.failedSlots.isEmpty, !discovery.isLoading, discovery.contents.isEmpty {
            result.append(.init(id: "failed:\(home.id)", home: home,
                                content: .failure(title: String(localized: "推荐"),
                                                  message: String(localized: "推荐加载失败，请重试")),
                                layoutKey: "\(home.provider.rawValue)|failed"))
        }
        return result
    }
}

private struct AggregateSectionView: View, Equatable {
    static func == (lhs: Self, rhs: Self) -> Bool { lhs.section == rhs.section }

    let section: AggregateSection
    /// Long-press layout actions for this section's header; nil in Explore etc.
    var layout: HomeSectionLayoutContext?
    @Environment(\.openDestination) private var openDestination

    private var home: AggregateProviderHome { section.home }
    private var provider: MusicProvider { home.provider }

    var body: some View {
        // The container keeps every section exactly one row of the lazy stack.
        VStack(alignment: .leading, spacing: 0) {
            switch section.content {
            case .scenes(let scenes, let isLoading): sceneShelf(scenes, isLoading: isLoading)
            case .failure(let title, let message): failure(title, message: message)
            case .loading(let title): loading(title)
            case .songs(let tracks, let title, let page): songs(tracks, title: title, page: page)
            case .playlists(let playlists, let slot): playlistShelf(playlists, slot: slot)
            case .albums(let albums): albumShelf(albums)
            case .artists(let artists): artistShelf(artists)
            }
        }
        .frame(maxWidth: .infinity, alignment: .topLeading)
    }

    private func sceneShelf(_ scenes: [QishuiListeningScene], isLoading: Bool) -> some View {
        VStack(alignment: .leading, spacing: HomeLayout.headerSpacing) {
            AggregateSectionHeader(provider: provider, title: String(localized: "听歌模式"), layout: layout)
            QishuiScenesModule(scenes: scenes, isLoading: isLoading)
        }
    }

    private func playlistShelf(_ playlists: [PlaylistSummary], slot: HomeDiscoverySlot) -> some View {
        VStack(alignment: .leading, spacing: HomeLayout.headerSpacing) {
            AggregateSectionHeader(provider: provider, title: provider.homeTitle(for: slot), layout: layout) {
                openDestination(.aggregate(.discovery(provider, slot)))
            }
            HomeCoverShelf(items: playlists, cardWidth: HomeLayout.coverSize) { playlist in
                NavigationLink(value: Destination.playlist(playlist.id)) {
                    PlaylistCoverCard(playlist: playlist,
                                      subtitle: slot == .radios ? playlist.copywriter ?? playlist.creator?.nickname : nil,
                                      size: HomeLayout.coverSize, cornerRadius: HomeLayout.coverCornerRadius)
                }
                .buttonStyle(.interactiveCard)
            }
        }
    }

    private func albumShelf(_ albums: [AlbumSummary]) -> some View {
        VStack(alignment: .leading, spacing: HomeLayout.headerSpacing) {
            AggregateSectionHeader(provider: provider, title: String(localized: "新碟上架"), layout: layout) {
                openDestination(.aggregate(.albums(provider)))
            }
            HomeCoverShelf(items: albums, cardWidth: HomeLayout.coverSize) { album in
                NavigationLink(value: Destination.album(album.id)) {
                    CoverCardBody(coverURL: album.picUrl?.resizedImageURL(384), title: album.name,
                                  subtitle: album.artistName, size: HomeLayout.coverSize,
                                  cornerRadius: HomeLayout.coverCornerRadius)
                }
                .buttonStyle(.interactiveCard)
            }
        }
    }

    private func artistShelf(_ artists: [ArtistSummary]) -> some View {
        VStack(alignment: .leading, spacing: HomeLayout.headerSpacing) {
            AggregateSectionHeader(provider: provider, title: String(localized: "推荐歌手"), layout: layout) {
                openDestination(.aggregate(.artists(provider)))
            }
            ProfileDetailCoverShelf(itemCount: artists.count, resetKey: artists.first?.id,
                                    artistCards: true) { visibleCount in
                ForEach(artists.prefix(visibleCount)) { artist in
                    NavigationLink(value: Destination.artist(artist.id)) {
                        ProfileDetailArtistCardBody(artist: artist)
                    }
                    .buttonStyle(.interactiveCard)
                }
            }
            .compatScrollClipDisabled()
        }
    }

    private func songs(_ tracks: [Track], title: String, page: AggregatePage) -> some View {
        VStack(alignment: .leading, spacing: HomeLayout.songHeaderSpacing) {
            AggregateSectionHeader(provider: provider, title: title, layout: layout) { openDestination(.aggregate(page)) }
            MusicTrackPanel(tracks: tracks, scrollsHorizontally: true,
                            horizontalRowLimit: 3, horizontalInset: Theme.Layout.trackListInset,
                            showsHorizontalPanel: false, showsRowSeparators: false)
        }
        .frame(maxWidth: .infinity, alignment: .topLeading)
    }

    private func loading(_ title: String) -> some View {
        VStack(alignment: .leading, spacing: HomeLayout.songHeaderSpacing) {
            AggregateSectionHeader(provider: provider, title: title, layout: layout)
            MusicLibraryLoadingView(rowsPerColumn: 3, scrollsHorizontally: true, showsHorizontalPanel: false,
                                    horizontalInset: Theme.Layout.trackListInset)
        }
    }

    private func failure(_ title: String, message: String) -> some View {
        VStack(alignment: .leading, spacing: HomeLayout.songHeaderSpacing) {
            AggregateSectionHeader(provider: provider, title: title)
            HStack(spacing: Theme.Spacing.control) {
                Text(message).foregroundStyle(.secondary).lineLimit(2)
                Button("重试") { Task { await home.load(force: true) } }
            }
            .font(Theme.Typography.secondary)
            .frame(maxWidth: .infinity, minHeight: 64)
            .padding(.horizontal, Theme.Layout.contentInset)
        }
    }
}

/// The platform's mark before the usual section header.
struct AggregateSectionHeader: View {
    let provider: MusicProvider
    let title: String
    /// Set on the recommendation page: long-pressing the header (never the
    /// cards below it) offers hiding this section or editing the layout.
    var layout: HomeSectionLayoutContext?
    var action: (() -> Void)?

    var body: some View {
        if let layout {
            header.contextMenu {
                Button("隐藏此区块", systemImage: "eye.slash") { layout.hide() }
                Button("调整顺序与隐藏…", systemImage: "arrow.up.arrow.down") { layout.onEdit() }
            }
        } else {
            header
        }
    }

    private var header: some View {
        HStack(spacing: Theme.Spacing.small) {
            PlatformMark(provider: provider, size: 24)
            SectionHeader(title: LocalizedStringKey(title), action: action)
        }
        .frame(maxWidth: .infinity, minHeight: HomeLayout.songHeaderHeight, alignment: .leading)
        .padding(.horizontal, Theme.Layout.contentInset)
        // The whole header row is the long-press target, not just the
        // title's glyphs: without a shape, the mark and the empty stretch
        // beside the title swallowed the layout context menu.
        .contentShape(Rectangle())
        .aboveHorizontalScroller()
    }
}

/// Long-press layout actions bound to one recommendation-page section.
/// The hidden-state binding reads/writes current storage at tap time, so a
/// section view kept alive by `Equatable` never acts on a stale list.
struct HomeSectionLayoutContext {
    let key: String
    let hidden: Binding<String>
    let onEdit: () -> Void

    func hide() {
        let encoded = HomeSectionLayout.encoded(key)
        var keys = HomeSectionLayout.keys(in: hidden.wrappedValue)
        if !keys.contains(encoded) { keys.append(encoded) }
        hidden.wrappedValue = keys.joined(separator: ",")
    }
}

/// Persisted order/hidden state of the recommendation page's theme sections
/// （听歌模式 and the like). The featured row above them is not part of this.
private enum HomeSectionLayout {
    static let orderKey = "home.sectionOrder.v1"
    static let hiddenKey = "home.hiddenSections.v1"

    static func keys(in stored: String) -> [String] {
        stored.split(separator: ",").map(String.init).filter { !$0.isEmpty }
    }

    /// A layout key as stored. A plugin's slot name may itself contain a
    /// comma, which used to split one key into fragments that matched
    /// nothing; `%` and `,` are escaped. Keys without either (every key
    /// stored so far) pass through unchanged.
    static func encoded(_ key: String) -> String {
        key.replacingOccurrences(of: "%", with: "%25")
            .replacingOccurrences(of: ",", with: "%2C")
    }

    /// Editable sections in the user's order (hidden ones included, for the
    /// editor). Sections the stored order does not know yet — one that
    /// finished loading after the user sorted, a newly enabled platform —
    /// keep their default place relative to their neighbours instead of
    /// being pressed to the end.
    static func editable(_ sections: [AggregateSection], order: String) -> [AggregateSection] {
        sorted(sections.filter(\.isEditable), order: order)
    }

    /// What the page shows: hidden theme sections removed, the rest in the
    /// user's order. Failure rows are not editable and stay first so an error
    /// is never buried by a custom order.
    static func visible(_ sections: [AggregateSection], order: String, hidden: String) -> [AggregateSection] {
        let hiddenKeys = Set(keys(in: hidden))
        let failures = sections.filter { !$0.isEditable }
        let shown = sections.filter { $0.isEditable && !hiddenKeys.contains(encoded($0.layoutKey)) }
        return failures + sorted(shown, order: order)
    }

    private static func sorted(_ sections: [AggregateSection], order: String) -> [AggregateSection] {
        let stored = keys(in: order)
        guard !stored.isEmpty else { return sections }
        let known = Dictionary(stored.enumerated().map { ($0.element, Double($0.offset)) },
                               uniquingKeysWith: { first, _ in first })
        // Unknown sections interpolate between the stored ranks of their
        // nearest known neighbours in default order; beyond either end
        // they step just past that neighbour, in default order.
        func rank(at index: Int) -> Double {
            if let rank = known[encoded(sections[index].layoutKey)] { return rank }
            var previous: (index: Int, rank: Double)?
            for i in stride(from: index - 1, through: 0, by: -1) {
                if let rank = known[encoded(sections[i].layoutKey)] { previous = (i, rank); break }
            }
            var next: (index: Int, rank: Double)?
            for i in (index + 1)..<sections.count {
                if let rank = known[encoded(sections[i].layoutKey)] { next = (i, rank); break }
            }
            switch (previous, next) {
            case let (.some(prev), .some(next)):
                let span = Double(next.index - prev.index)
                return prev.rank + (next.rank - prev.rank) * Double(index - prev.index) / span
            case let (.some(prev), .none):
                return prev.rank + Double(index - prev.index) * 0.1
            case let (.none, .some(next)):
                return next.rank - Double(next.index - index) * 0.1
            case (.none, .none):
                return Double(index)
            }
        }
        typealias Ranked = (element: AggregateSection, offset: Int, rank: Double)
        let ranked: [Ranked] = sections.enumerated().map { pair in
            (element: pair.element, offset: pair.offset, rank: rank(at: pair.offset))
        }
        let ordered: [Ranked] = ranked.sorted { lhs, rhs in
            if lhs.rank != rhs.rank { return lhs.rank < rhs.rank }
            return lhs.offset < rhs.offset
        }
        return ordered.map { $0.element }
    }
}

/// Drag to reorder, eye to hide/show. Works on a snapshot taken when opened,
/// so sections finishing loading underneath never reshuffle the list mid-edit;
/// sections not currently present are left out of the stored order, so a
/// late arrival is seated by its default neighbours, not pressed last.
private struct HomeSectionLayoutEditor: View {
    @Environment(\.dismiss) private var dismiss
    @State private var items: [AggregateSection]
    private let defaultItems: [AggregateSection]
    @Binding private var order: String
    @Binding private var hidden: String

    init(items: [AggregateSection], defaultItems: [AggregateSection],
         order: Binding<String>, hidden: Binding<String>) {
        _items = State(initialValue: items)
        self.defaultItems = defaultItems
        _order = order
        _hidden = hidden
    }

    private var hiddenKeys: Set<String> { Set(HomeSectionLayout.keys(in: hidden)) }

    var body: some View {
        NavigationStack {
            List {
                ForEach(items) { section in
                    row(section)
                }
                .onMove(perform: move)
            }
            .environment(\.editMode, .constant(.active))
            .navigationTitle("调整区块")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("恢复默认") {
                        order = ""
                        hidden = ""
                        items = defaultItems
                    }
                    .disabled(order.isEmpty && hidden.isEmpty)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { dismiss() }
                }
            }
        }
        #if os(iOS)
        .presentationDetents([.medium, .large])
        #endif
    }

    private func row(_ section: AggregateSection) -> some View {
        let isHidden = hiddenKeys.contains(HomeSectionLayout.encoded(section.layoutKey))
        return HStack(spacing: Theme.Spacing.control) {
            PlatformMark(provider: section.home.provider, size: 24)
            VStack(alignment: .leading, spacing: 2) {
                Text(section.title)
                    .foregroundStyle(isHidden ? .secondary : .primary)
                    .lineLimit(1)
                Text(section.home.provider.name)
                    .font(Theme.Typography.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Spacer(minLength: 8)
            Button {
                toggleHidden(section.layoutKey)
            } label: {
                Image(systemName: isHidden ? "eye.slash" : "eye")
                    .foregroundStyle(isHidden ? .secondary : .primary)
                    .frame(width: 44, height: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(isHidden ? "显示\(section.title)" : "隐藏\(section.title)")
        }
        .opacity(isHidden ? 0.55 : 1)
    }

    private func move(fromOffsets: IndexSet, toOffset: Int) {
        items.move(fromOffsets: fromOffsets, toOffset: toOffset)
        // Only present sections are stored. Appending absent keys after
        // them pressed every late-arriving section to the end when it
        // returned; left out, `sorted` seats it by its default neighbours.
        order = items.map { HomeSectionLayout.encoded($0.layoutKey) }.joined(separator: ",")
    }

    private func toggleHidden(_ key: String) {
        let encoded = HomeSectionLayout.encoded(key)
        var keys = HomeSectionLayout.keys(in: hidden)
        if let index = keys.firstIndex(of: encoded) {
            keys.remove(at: index)
        } else {
            keys.append(encoded)
        }
        hidden = keys.joined(separator: ",")
    }
}

enum AggregatePage: Hashable {
    case daily(MusicProvider), liked(MusicProvider)
    case discovery(MusicProvider, HomeDiscoverySlot)
    case albums(MusicProvider), artists(MusicProvider)

    var provider: MusicProvider {
        switch self {
        case .daily(let provider), .liked(let provider), .discovery(let provider, _),
             .albums(let provider), .artists(let provider): return provider
        }
    }

    var title: String {
        switch self {
        case .daily(let provider): return AggregateProviderHome.dailyTitle(of: provider)
        case .liked: return String(localized: "根据你喜爱的歌曲推荐")
        case .discovery(let provider, let slot): return provider.homeTitle(for: slot)
        case .albums: return String(localized: "新碟上架")
        case .artists: return String(localized: "推荐歌手")
        }
    }
}

/// The full content of one section of the aggregated home page: songs as a
/// playlist page, anything else as a grid.
struct AggregatePageView: View {
    let page: AggregatePage
    @ObservedObject private var model = AggregateHomeModel.shared

    private var home: AggregateProviderHome? { model.home(of: page.provider) }

    private var songs: [Track]? {
        switch page {
        case .daily: return home?.daily ?? []
        case .liked: return home?.suggestions.likedTracks ?? []
        case .discovery(let provider, let slot):
            guard provider.showsSongRows(slot) else { return nil }
            if case .songs(let tracks) = home?.discovery.contents[slot] { return tracks }
            return []
        case .albums, .artists: return nil
        }
    }

    var body: some View {
        Group {
            if let songs {
                AggregateSongsPage(page: page, home: home, tracks: songs)
            } else {
                grid
            }
        }
        .panelRefresh(key: "aggregate-page:\(page):\(home?.id ?? "")") { force in
            model.sync()
            await home?.load(force: force)
        }
    }

    private var isArtistsPage: Bool {
        if case .artists = page { return true }
        return false
    }

    private var grid: some View {
        ScenePreservingScrollView {
            VStack(alignment: .leading, spacing: Theme.Spacing.component) {
                HStack(spacing: Theme.Spacing.control) {
                    PlatformMark(provider: page.provider, size: 32)
                    Text(page.title).font(Theme.Typography.detailTitle).lineLimit(1)
                }
                CardGrid(compactColumns: isArtistsPage ? 3 : 2) { cards }
                PlayerClearanceSpacer()
            }
            .padding(.horizontal, Theme.Layout.contentInset)
            .padding(.top, Theme.Layout.contentInset)
        }
        .navigationTitle(page.title)
    }

    @ViewBuilder
    private var cards: some View {
        switch page {
        case .albums:
            ForEach(home?.albums ?? []) { album in
                NavigationLink(value: Destination.album(album.id)) {
                    CoverCardBody(coverURL: album.picUrl?.resizedImageURL(384), title: album.name, subtitle: album.artistName)
                }
                .buttonStyle(.cardPress)
            }
        case .artists:
            ForEach(home?.artists ?? []) { artist in
                NavigationLink(value: Destination.artist(artist.id)) { ProfileDetailArtistCardBody(artist: artist) }
                    .buttonStyle(.cardPress)
            }
        case .discovery(_, let slot):
            ForEach(home?.playlists(in: slot) ?? []) { playlist in
                NavigationLink(value: Destination.playlist(playlist.id)) {
                    PlaylistCoverCard(playlist: playlist, subtitle: playlist.copywriter ?? playlist.creator?.nickname)
                }
                .buttonStyle(.cardPress)
            }
        case .daily, .liked:
            EmptyView()
        }
    }
}

/// A recommended song list, laid out exactly like a playlist.
private struct AggregateSongsPage: View {
    let page: AggregatePage
    let home: AggregateProviderHome?
    let tracks: [Track]
    @State private var filter = ""
    @AppStorage("sort.aggregateSongs") private var sort: MusicLibrarySort = .original
    @State private var searchFocused = false
    @State private var showSearch = false
    private var phoneLayout = PhonePageLayout()
    private var usesPhoneHeader: Bool { phoneLayout.isEnabled }
    private let player = PlayerService.shared

    init(page: AggregatePage, home: AggregateProviderHome?, tracks: [Track]) {
        self.page = page
        self.home = home
        self.tracks = tracks
    }

    private var isDaily: Bool { if case .daily = page { return true } else { return false } }

    private var isLoading: Bool {
        guard tracks.isEmpty, let home else { return false }
        switch page {
        case .daily: return home.isLoadingDaily
        case .liked: return home.suggestions.isLoading
        default: return home.discovery.isLoading
        }
    }

    private var error: String? {
        switch page {
        case .daily: return home?.dailyError
        case .liked: return home?.suggestions.likedError
        case .discovery(_, let slot):
            return home?.discovery.failedSlots.contains(slot) == true ? String(localized: "推荐加载失败，请重试") : nil
        case .albums, .artists: return nil
        }
    }

    var body: some View {
        let displayed = sort.tracks(tracks, matching: filter)
        SongCollectionSplitPage {
            if isLoading {
                MusicLibraryHeaderSkeleton(showsSaveButton: false)
            } else {
                header(displayed)
            }
        } content: {
            if isLoading {
                MusicLibraryLoadingView()
            } else if tracks.isEmpty, let error {
                ErrorStateView(message: error) { Task { await home?.load(force: true) } }
                    .frame(minHeight: 300)
            } else if tracks.isEmpty {
                EmptyStateView(icon: "music.note.list", title: "暂无推荐歌曲").frame(minHeight: 300)
            } else if displayed.isEmpty {
                EmptyStateView(icon: "magnifyingglass", title: "没有匹配的歌曲",
                               subtitle: "试试其他歌名、歌手或专辑")
                    .frame(minHeight: 180)
            } else {
                MusicTrackPanel(
                    tracks: displayed,
                    showsLikeButton: true,
                    showsAlbumSubtitle: !usesPhoneHeader,
                    showsMoreMenu: true,
                    recommendationContext: isDaily && page.provider.supports(.recommendationFeedback) ? .daily : nil,
                    onRecommendationReduced: { home?.replaceDaily($0, with: $1) }
                )
            }
        }
        #if os(iOS)
        .environment(\.hidesTopScrollEdgeGlass, usesPhoneHeader)
        .ignoresSafeArea(edges: usesPhoneHeader ? .top : [])
        #endif
        .loadingCrossfade(isLoading)
        .phoneCoverFlow(title: page.title, tracks: tracks, isLoading: isLoading && error == nil, cover: nil, source: .none, context: nil)
        .modifier(DetailArtworkBackground(artworkURL: tracks.first?.album.picUrl))
        .musicLibraryNavigationTitle(page.title, enabled: true)
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        .scrollDismissesKeyboard(.interactively)
        .modifier(DetailSearchOverlayModifier(enabled: usesPhoneHeader, isPresented: $showSearch, text: $filter, prompt: String(localized: "在推荐中搜索")))
        #endif
    }

    private func header(_ displayed: [Track]) -> some View {
        PlaylistHeader(
            artworkURL: tracks.first?.album.picUrl,
            title: page.title,
            subtitle: page.provider.name,
            avatarURL: nil,
            metadataText: [String(localized: "\(tracks.count) 首歌曲"), isDaily ? page.provider.descriptor.dailySongsRefreshNote : nil]
                .compactMap { $0 }.joined(separator: " · "),
            filter: $filter, searchFocused: $searchFocused,
            searchPlaceholder: String(localized: "在推荐中搜索"),
            fullBleedArtwork: true,
            showsInlineSearch: false
        ) {
            PlaylistPrimaryActions(
                isSaved: false, canSave: false, canPlay: !displayed.isEmpty, isSaving: false,
                onToggleSaved: {},
                onPlayAll: { player.play(tracks: displayed, source: .none) },
                onShufflePlay: { player.playShuffled(tracks: displayed, source: .none) },
                showsSaveButton: false
            ) {
                Menu {
                    #if os(iOS)
                    if usesPhoneHeader {
                        Button {
                            withAnimation(.spring(response: 0.28, dampingFraction: 0.88)) {
                                showSearch = true
                            }
                        } label: {
                            Label("在推荐中搜索", systemImage: "magnifyingglass")
                        }
                    }
                    #endif
                    aggregateMoreMenuItems
                } label: { PlaylistMoreLabel() }
                .tint(.primary)
                .accessibilityLabel("更多操作")
            }
        }
    }

    @ViewBuilder
    private var aggregateMoreMenuItems: some View {
        Menu {
            Picker("排序方式", selection: $sort) {
                ForEach(MusicLibrarySort.allCases, id: \.self) { order in
                    Text(LocalizedStringKey(order.rawValue)).tag(order)
                }
            }
            .pickerStyle(.inline)
            .labelsHidden()
        } label: { Label("排序方式", systemImage: "arrow.up.arrow.down") }
        DownloadCollectionButton(tracks: tracks, owner: "aggregate:\(page):\(SidebarResources.dailyPeriod())",
                                 name: page.title, enabled: !tracks.isEmpty, menuPresentation: true)
    }
}
