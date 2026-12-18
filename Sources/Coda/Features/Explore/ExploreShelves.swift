import SwiftUI

/// Explore-only rhythm, split by presentation so the phone tuning
/// never leaks onto iPad (or Mac) wide windows. The phone values are
/// the reference layout exactly as shipped: 155pt covers with
/// two-line titles, compact capsules and tight section spacing.
/// Wide windows keep the home shelves' 178pt cards and wider rhythm,
/// with capsules sized for the larger canvas. Compact iPad windows
/// (Split View / Slide Over below the phone-layout threshold) take
/// the phone values through `PhonePageLayout`, like every other page.
private struct ExploreLayout {
    let sectionSpacing: CGFloat
    let headerSpacing: CGFloat
    let headerHeight: CGFloat
    let coverSize: CGFloat
    let capsuleSpacing: CGFloat
    let capsuleHorizontalPadding: CGFloat
    let capsuleVerticalPadding: CGFloat
    let capsuleEstimatedHeight: CGFloat
    let categoryEstimatedHeight: CGFloat
    let skeletonCardCount: Int

    static let phone = ExploreLayout(
        sectionSpacing: 20, headerSpacing: 12, headerHeight: 32,
        coverSize: 155, capsuleSpacing: 10,
        capsuleHorizontalPadding: 15, capsuleVerticalPadding: 8,
        capsuleEstimatedHeight: 34, categoryEstimatedHeight: 260,
        skeletonCardCount: 4)
    static let wide = ExploreLayout(
        sectionSpacing: HomeLayout.sectionSpacing,
        headerSpacing: HomeLayout.headerSpacing,
        headerHeight: HomeLayout.headerHeight,
        coverSize: HomeLayout.coverSize, capsuleSpacing: 12,
        capsuleHorizontalPadding: 18, capsuleVerticalPadding: 10,
        capsuleEstimatedHeight: 42, categoryEstimatedHeight: 310,
        skeletonCardCount: 8)
}

/// Dedicated Explore tab root: every enabled platform's charts and curated playlist shelves.
struct ExploreView: View {
    private var phoneLayout = PhonePageLayout()
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        ScenePreservingScrollView {
            VStack(alignment: .leading, spacing: HomeLayout.sectionSpacing) {
                AppTabRootTitleHeader(pageGapBelow: HomeLayout.sectionSpacing + 8)
                ExploreShelves()
                    .pageHeaderTopPadding(8)
                PlayerClearanceSpacer()
            }
            .pageHeaderTopPadding(phoneLayout.contentInset - 8)
            .appTabRootTitleLift(pageTopPadding: phoneLayout.contentInset - 8)
            .padding(.bottom, phoneLayout.contentInset - 8)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .background(Theme.LikedMusic.background(colorScheme))
        .appTabRootNavigationTitle(String(localized: "探索"))
    }
}

/// The explore page's browse content: four capsules （精选/风格/场景/更多）
/// over one single-row cover shelf per playlist category in the
/// selected capsule, with all platforms' playlists. Radios close
/// out 精选. The capsule row is a fixed `HStack` of plain buttons —
/// never a horizontal scroller or drag gesture — so the blank gaps
/// around and between the capsules still classify as blank and
/// drive the tab switch exactly as before.
struct ExploreShelves: View {
    @EnvironmentObject private var account: AccountStore
    @ObservedObject private var aggregate = AggregateMode.shared
    @ObservedObject private var catalog = ExploreCatalog.shared
    @State private var section: ExploreSection = .featured
    @Namespace private var capsuleSelection
    @Environment(\.colorScheme) private var colorScheme
    private var phoneLayout = PhonePageLayout()
    private var layout: ExploreLayout { phoneLayout.isEnabled ? .phone : .wide }

    var body: some View {
        let categories = catalog.categories.exploreCategories(in: section)
        PageSectionStack(spacing: layout.sectionSpacing) {
            capsuleRow
                .pageSection(kind: "explore-capsules", estimatedHeight: layout.capsuleEstimatedHeight)
            ForEach(categories) { category in
                ExploreCategoryShelf(category: category)
                    .pageSection(kind: "explore-category", estimatedHeight: layout.categoryEstimatedHeight)
                    .transition(.opacity)
            }
            if categories.isEmpty, section != .featured {
                Text("暂无内容")
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, minHeight: 160)
                    .transition(.opacity)
            }
            if section == .featured {
                ExploreRadiosSection()
                    .pageSection(kind: "explore-radios", estimatedHeight: 420)
                    .transition(.opacity)
            }
        }
        // Capsule switches fade the shelves in place; no horizontal
        // displacement, so the tab-swipe push animation is untouched.
        .animation(AppAnimation.standard, value: section)
        .task(id: ExploreCatalog.providers) { await catalog.load() }
        // Categories arriving mid-swipe change the incoming page
        // just like a shelf filling in (see the shelf's own posts).
        .onChange(of: catalog.categories.count) { _ in
            NotificationCenter.default.post(name: .incomingPageContentChanged, object: nil)
        }
        .onChange(of: section) { _ in
            NotificationCenter.default.post(name: .incomingPageContentChanged, object: nil)
        }
    }

    private var capsuleRow: some View {
        HStack(spacing: layout.capsuleSpacing) {
            ForEach(ExploreSection.allCases) { capsule in
                capsuleButton(capsule)
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, phoneLayout.contentInset)
        // The row sits directly above the first horizontal shelf;
        // keep its taps clear of the shelf's iOS 16 hit expansion.
        .aboveHorizontalScroller()
    }

    private func capsuleButton(_ capsule: ExploreSection) -> some View {
        let selected = capsule == section
        return Button {
            section = capsule
        } label: {
            Text(capsule.title)
                .font(phoneLayout.isEnabled
                    ? .footnote.weight(selected ? .semibold : .medium)
                    : .subheadline.weight(selected ? .semibold : .medium))
                .lineLimit(1)
                .minimumScaleFactor(0.8)
                .foregroundStyle(selected
                    ? (colorScheme == .dark ? Color.black : Color.white)
                    : Color.primary)
                .padding(.horizontal, layout.capsuleHorizontalPadding)
                .padding(.vertical, layout.capsuleVerticalPadding)
                .background {
                    ZStack {
                        Color.clear.compatGlass(in: Capsule())
                        if selected {
                            Capsule()
                                .fill(Color.primary)
                                .matchedGeometryEffect(id: "exploreCapsuleSelection",
                                                       in: capsuleSelection)
                        }
                    }
                }
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("exploreCapsule-\(capsule.rawValue)")
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

/// Radio shelves moved from Home to the bottom of Explore.
private struct ExploreRadiosSection: View {
    private var phoneLayout = PhonePageLayout()
    private var layout: ExploreLayout { phoneLayout.isEnabled ? .phone : .wide }
    @ObservedObject private var homeModel = AggregateHomeModel.shared
    @Environment(\.openDestination) private var openDestination

    var body: some View {
        VStack(alignment: .leading, spacing: layout.sectionSpacing) {
            ForEach(homeModel.homes) { home in
                ExploreProviderRadioShelf(home: home)
            }
        }
        .task(id: homeModel.homes.map(\.id)) {
            await homeModel.load(force: false)
        }
    }
}

private struct ExploreProviderRadioShelf: View {
    @ObservedObject var home: AggregateProviderHome
    @ObservedObject var discovery: HomeDiscoveryModel
    @Environment(\.openDestination) private var openDestination
    private var phoneLayout = PhonePageLayout()
    private var layout: ExploreLayout { phoneLayout.isEnabled ? .phone : .wide }

    init(home: AggregateProviderHome) {
        self.home = home
        self.discovery = home.discovery
    }

    var body: some View {
        let radios = home.playlists(in: .radios)
        if !radios.isEmpty {
            VStack(alignment: .leading, spacing: layout.headerSpacing) {
                AggregateSectionHeader(provider: home.provider, title: home.provider.homeTitle(for: .radios)) {
                    openDestination(.aggregate(.discovery(home.provider, .radios)))
                }
                HomeCoverShelf(items: radios, cardWidth: layout.coverSize, rows: 1) { playlist in
                    NavigationLink(value: Destination.playlist(playlist.id)) {
                        PlaylistCoverCard(playlist: playlist,
                                          subtitle: playlist.copywriter ?? playlist.creator?.nickname,
                                          size: layout.coverSize,
                                          cornerRadius: HomeLayout.coverCornerRadius,
                                          badge: home.provider, titleLineLimit: 2) {
                            Task { await ExplorePlayback.play(playlist) }
                        }
                    }
                    .buttonStyle(.interactiveCard)
                }
            }
            .accessibilityIdentifier("exploreRadios-\(home.provider.rawValue)")
        }
    }
}

/// The charts of every aggregated platform in one shelf.
struct ExploreToplists: View {
    let providers: [MusicProvider]
    private var phoneLayout = PhonePageLayout()
    @ObservedObject private var model = HomeViewModel.aggregateToplists

    init(providers: [MusicProvider]) { self.providers = providers }

    var body: some View {
        // The container keeps the shelf exactly one row of the lazy stack.
        VStack(alignment: .leading, spacing: 0) {
            HomeToplistsSection(model: model, contentInset: phoneLayout.contentInset)
            if model.toplists.isEmpty, !model.loadingModules.contains(.toplists) {
                HStack(spacing: Theme.Spacing.control) {
                    Text("暂无内容").foregroundStyle(.secondary)
                    Button("重试") { Task { await model.loadToplists(of: providers, force: true) } }
                }
                .font(Theme.Typography.secondary)
                .frame(maxWidth: .infinity, minHeight: 64)
            }
        }
        .environment(\.denseTrackRows, true)
        .accessibilityIdentifier("exploreToplists")
        .task(id: providers) { await model.loadToplists(of: providers) }
    }
}

private struct ExploreCategoryShelf: View {
    let category: ExploreCategory
    private var phoneLayout = PhonePageLayout()
    @Environment(\.openDestination) private var openDestination
    @ObservedObject private var model: ExploreCategoryModel

    init(category: ExploreCategory) {
        self.category = category
        model = .shared(category.title)
    }

    private var layout: ExploreLayout { phoneLayout.isEnabled ? .phone : .wide }
    private var cardWidth: CGFloat { layout.coverSize }

    /// Empty and not yet answered — including the first frame
    /// before the entry task runs (`isLoading` still false) and a
    /// suppressed prewarm failure awaiting its entry retry. The
    /// skeleton, never a blank shelf or a flashed error, is what
    /// shows meanwhile; a hung request just keeps it up.
    private var showsSkeleton: Bool {
        model.items.isEmpty && (model.isLoading || !model.isSettled || model.errorSuppressed)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: layout.headerSpacing) {
            SectionHeader(title: LocalizedStringKey(category.title), action: {
                openDestination(.exploreCategory(category.title))
            })
                .frame(maxWidth: .infinity, minHeight: layout.headerHeight, alignment: .leading)
                .padding(.horizontal, phoneLayout.contentInset)

            if showsSkeleton {
                ExploreShelfSkeleton(cardWidth: cardWidth, cardCount: layout.skeletonCardCount,
                                     showsSubtitle: category.title == "电台",
                                     horizontalInset: phoneLayout.contentInset)
            } else if model.items.isEmpty, let error = model.errorMessage {
                HStack(spacing: Theme.Spacing.control) {
                    Text(error).foregroundStyle(.secondary).lineLimit(2)
                    Button("重试") { Task { await model.refresh(category, force: true) } }
                }
                .font(Theme.Typography.secondary)
                .frame(maxWidth: .infinity, minHeight: 64)
                .padding(.horizontal, phoneLayout.contentInset)
            } else if model.items.isEmpty, !model.isLoading, model.isSettled {
                Text("暂无歌单")
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, minHeight: 120)
            } else {
                HomeCoverShelf(items: model.items, loading: pageLoading, cardWidth: cardWidth, rows: 1) { item in
                    NavigationLink(value: Destination.playlist(item.playlist.id)) {
                        PlaylistCoverCard(playlist: item.playlist,
                                          subtitle: category.title == "电台" ? item.playlist.copywriter ?? item.playlist.creator?.nickname : nil,
                                          size: cardWidth,
                                          cornerRadius: HomeLayout.coverCornerRadius, badge: item.provider,
                                          titleLineLimit: 2) {
                            Task { await ExplorePlayback.play(item.playlist) }
                        }
                    }
                    .buttonStyle(.interactiveCard)
                }
            }
        }
        .accessibilityIdentifier("exploreShelf-\(category.title)")
        // Bound to the skeleton condition only, so the shelf fades
        // in once when its first data lands; platforms arriving
        // afterwards interleave into `items` without re-animating
        // (and shifting) the cards already shown. Categories that
        // finish together fade together — no forced stagger.
        .loadingCrossfade(showsSkeleton)
        .task(id: ExploreCategoryModel.refreshKey(of: category)) { await model.refresh(category) }
        // A prewarm that failed while this shelf was already alive
        // (adjacent page, or entered mid-prewarm) retries here at
        // once instead of leaving the skeleton up for good; the
        // entry task covers the not-yet-mounted case.
        .onChange(of: model.errorSuppressed) { suppressed in
            if suppressed { Task { await model.refresh(category) } }
        }
        // Content landing mid-swipe: let the tab-swipe coordinator
        // re-photograph the incoming page instead of holding the
        // blank snapshot from the swipe's start.
        .onChange(of: model.items.isEmpty) { empty in
            if !empty {
                NotificationCenter.default.post(name: .incomingPageContentChanged, object: nil)
            }
        }
        .onChange(of: model.isSettled) { _ in
            NotificationCenter.default.post(name: .incomingPageContentChanged, object: nil)
        }
    }

    private var pageLoading: HorizontalPageLoading {
        .init(hasMore: model.hasMore, isLoading: model.isLoading, error: model.errorMessage,
              loadMore: { await model.loadMore() }, revision: model.revision)
    }
}

/// The explore shelf's loading placeholder: several columns of
/// card-shaped blocks at the real cards' exact height, so the
/// shelf neither reads as blank nor jumps when data lands.
/// Stronger than the shared `SkeletonView` (nearly invisible in
/// light mode at one column) — strengthened locally here rather
/// than darkening every skeleton in the app. Static shapes, no
/// shimmer: a screen of shelves would otherwise run dozens of
/// repeating animations. The lazy section stack only builds the
/// shelves near the screen.
private struct ExploreShelfSkeleton: View {
    let cardWidth: CGFloat
    var cardCount: Int = 4
    let showsSubtitle: Bool
    let horizontalInset: CGFloat

    var body: some View {
        HStack(alignment: .top, spacing: Theme.Spacing.component) {
            ForEach(0..<cardCount, id: \.self) { _ in card }
        }
        .padding(.horizontal, horizontalInset)
        .frame(maxWidth: .infinity, alignment: .leading)
        .clipped()
        .accessibilityHidden(true)
    }

    /// Cover plus the reserved two-line title (and the 电台
    /// subtitle line), mirroring `CoverCardBody`'s spacing.
    private var card: some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.small) {
            block(width: cardWidth, height: cardWidth,
                  cornerRadius: HomeLayout.coverCornerRadius)
            VStack(alignment: .leading, spacing: Theme.Spacing.micro) {
                block(width: cardWidth * 0.8, height: 14, cornerRadius: 4)
                    .frame(height: 40, alignment: .topLeading)
                if showsSubtitle {
                    block(width: cardWidth * 0.55, height: 11, cornerRadius: 4)
                        .frame(height: 18, alignment: .leading)
                }
            }
        }
        .frame(width: cardWidth, alignment: .leading)
    }

    private func block(width: CGFloat, height: CGFloat, cornerRadius: CGFloat) -> some View {
        RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
            .fill(Color.primary.opacity(0.12))
            .frame(width: width, height: height)
    }
}

/// The full playlist list of one 精选 category, opened from its shelf header.
struct ExploreCategoryView: View {
    let title: String
    private var phoneLayout = PhonePageLayout()
    @EnvironmentObject private var account: AccountStore
    @ObservedObject private var aggregate = AggregateMode.shared
    @ObservedObject private var catalog = ExploreCatalog.shared
    @ObservedObject private var model: ExploreCategoryModel

    init(category: String) {
        title = category
        model = .shared(category)
    }

    var body: some View {
        let category = catalog.category(titled: title) ?? ExploreCategory(title: title, sources: [])
        ScenePreservingScrollView {
            LazyVStack(alignment: .leading, spacing: Theme.Spacing.section) {
                CardGrid {
                    ForEach(Array(model.items.enumerated()), id: \.element.id) { index, item in
                        NavigationLink(value: Destination.playlist(item.playlist.id)) {
                            PlaylistCoverCard(playlist: item.playlist,
                                              subtitle: title == "电台" ? item.playlist.copywriter ?? item.playlist.creator?.nickname : nil,
                                              size: phoneLayout.isEnabled ? Theme.Layout.cardSize : ExploreLayout.wide.coverSize,
                                              badge: item.provider,
                                              titleLineLimit: phoneLayout.isEnabled ? 1 : 2) {
                                Task { await ExplorePlayback.play(item.playlist) }
                            }
                        }
                        .buttonStyle(.cardPress)
                        .staggeredAppearance(index: index % 10, id: "explore-category-\(item.id)")
                    }
                }
                .padding(.horizontal, phoneLayout.contentInset)
                .pageHeaderTopPadding(8)

                if model.isLoading || model.errorSuppressed {
                    ProgressView().controlSize(.small)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, Theme.Spacing.phonePage)
                } else if let error = model.errorMessage {
                    ErrorStateView(message: error) { Task { await model.loadMore() } }
                } else if model.hasMore {
                    Color.clear.frame(height: 1)
                        .onAppear { Task { await model.loadMore() } }
                } else if model.items.isEmpty, model.isSettled, !model.errorSuppressed {
                    EmptyStateView(icon: "music.note.list", title: "暂无歌单")
                        .padding(.vertical, Theme.Spacing.section)
                }

                PlayerClearanceSpacer()
            }
        }
        .navigationTitle(LocalizedStringKey(title))
        .task { await catalog.load() }
        .task(id: ExploreCategoryModel.refreshKey(of: category)) { await model.refresh(category) }
    }
}

private enum ExplorePlayback {
    @MainActor
    static func play(_ playlist: PlaylistSummary) async {
        do {
            let detail = try await MusicLibrary.playlistDetail(id: playlist.id)
            var tracks = detail.playlist.tracks
            if tracks.isEmpty {
                tracks = try await MusicLibrary.songDetails(ids: Array(detail.playlist.trackIds.prefix(500).map(\.id))).songs
            }
            guard !Task.isCancelled else { return }
            PlayerService.shared.play(tracks: tracks, source: .playlist(playlist.id),
                                      context: .playlist(id: playlist.id, name: playlist.name))
        } catch {
            ToastCenter.shared.show(error.localizedDescription)
        }
    }
}
