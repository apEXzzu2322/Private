import SwiftUI

@MainActor
final class SearchViewModel: ObservableObject {
    enum Tab: String, CaseIterable, Identifiable {
        case all = "综合"
        case songs = "单曲"
        case artists = "歌手"
        case albums = "专辑"
        case playlists = "歌单"

        var id: String { rawValue }
    }

    static func supports(_ tab: Tab, provider: MusicProvider) -> Bool {
        switch tab {
        case .all: return true
        case .songs: return provider.supports(.searchSongs)
        case .artists: return provider.supports(.searchArtists)
        case .albums: return provider.supports(.searchAlbums)
        case .playlists: return provider.supports(.searchPlaylists)
        }
    }

    private func searchSupported(_ keyword: String, _ type: SearchKind, _ limit: Int, _ offset: Int) async throws -> SearchPage {
        let feature: MusicServiceFeature
        switch type { case .songs: feature = .searchSongs; case .artists: feature = .searchArtists; case .albums: feature = .searchAlbums; case .playlists: feature = .searchPlaylists }
        guard supports(feature) else {
            return .init(songs: nil, albums: nil, artists: nil, playlists: nil, songCount: nil, albumCount: nil, artistCount: nil, playlistCount: nil)
        }
        return try await search(keyword, type, limit, offset)
    }

    private struct CardPage {
        var offset: Int
        var hasMore: Bool
    }

    private struct Snapshot {
        let songs: [Track]
        let artists: [ArtistSummary]
        let albums: [AlbumSummary]
        let playlists: [PlaylistSummary]
        let songOffset: Int
        let hasMoreSongs: Bool
        let cardPages: [Tab: CardPage]
    }
    private var snapshots: [Tab: Snapshot] = [:]
    private var generation = UUID()
    @Published var errorMessage: String?
    var query: String
    @Published var tab: Tab = .all
    @Published var songs: [Track] = []
    @Published var artists: [ArtistSummary] = []
    @Published var albums: [AlbumSummary] = []
    @Published var playlists: [PlaylistSummary] = []
    @Published var isLoading = false
    @Published var loadedTabs: Set<Tab> = []

    typealias Loader = (String, SearchKind, Int, Int) async throws -> SearchPage
    @Published private(set) var isLoadingMoreSongs = false
    @Published private(set) var hasMoreSongs = false
    @Published private(set) var songPageError: String?
    private var songOffset = 0
    private var cardPages: [Tab: CardPage] = [:]
    @Published private var loadingCards: Set<Tab> = []
    @Published private var cardErrors: [Tab: String] = [:]
    private let search: Loader
    private let supports: @MainActor (MusicServiceFeature) -> Bool

    init(query: String, supports: @escaping @MainActor (MusicServiceFeature) -> Bool = { MusicProviderContext.shared.current.supports($0) },
         search: @escaping Loader = { try await MusicLibrary.search($0, type: $1, limit: $2, offset: $3) }) {
        self.query = query
        self.supports = supports
        self.search = search
    }

    func setQuery(_ newQuery: String) {
        guard newQuery != query else { return }
        query = newQuery
        reset()
    }

    /// Forgets every result of the current query.
    func reset() {
        generation = UUID()
        isLoading = false
        errorMessage = nil
        isLoadingMoreSongs = false
        hasMoreSongs = false
        songPageError = nil
        songOffset = 0
        cardPages = [:]
        loadingCards = []
        cardErrors = [:]
        loadedTabs.removeAll()
        snapshots = [:]
        songs = []
        artists = []
        albums = []
        playlists = []
    }

    func load(tab: Tab) async {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        isLoadingMoreSongs = false
        songPageError = nil
        loadingCards = []
        cardErrors = [:]
        if let saved = snapshots[tab] {
            generation = UUID(); isLoading = false; errorMessage = nil
            songs = saved.songs; artists = saved.artists
            albums = saved.albums; playlists = saved.playlists
            songOffset = saved.songOffset; hasMoreSongs = saved.hasMoreSongs
            cardPages = saved.cardPages
            return
        }
        let request = UUID()
        generation = request
        isLoading = true
        errorMessage = nil
        defer { if generation == request { isLoading = false } }
        do {
            switch tab {
            case .all:
                async let songsTask = searchSupported(trimmed, .songs, 28, 0)
                async let artistsTask = searchSupported(trimmed, .artists, 10, 0)
                async let albumsTask = searchSupported(trimmed, .albums, 10, 0)
                async let playlistsTask = searchSupported(trimmed, .playlists, 10, 0)
                let result = try await (songsTask, artistsTask, albumsTask, playlistsTask)
                guard !Task.isCancelled, generation == request, query.trimmingCharacters(in: .whitespacesAndNewlines) == trimmed else { return }
                updateSongPage(result.0, limit: 28)
                updateCardPage(.artists, count: result.1.artists?.count ?? 0, total: result.1.artistCount, limit: 10)
                updateCardPage(.albums, count: result.2.albums?.count ?? 0, total: result.2.albumCount, limit: 10)
                updateCardPage(.playlists, count: result.3.playlists?.count ?? 0, total: result.3.playlistCount, limit: 10)
                songs = result.0.songs ?? []; artists = result.1.artists ?? []
                albums = result.2.albums ?? []; playlists = result.3.playlists ?? []
            default:
                let type: SearchKind
                switch tab {
                case .songs: type = .songs
                case .artists: type = .artists
                case .albums: type = .albums
                default: type = .playlists
                }
                let result = try await search(trimmed, type, tab == .songs ? 100 : 50, 0)
                guard !Task.isCancelled, generation == request else { return }
                switch tab {
                case .songs:
                    songs = result.songs ?? []
                    updateSongPage(result, limit: 100)
                case .artists:
                    artists = result.artists ?? []
                    updateCardPage(tab, count: artists.count, total: result.artistCount, limit: 50)
                case .albums:
                    albums = result.albums ?? []
                    updateCardPage(tab, count: albums.count, total: result.albumCount, limit: 50)
                default:
                    playlists = result.playlists ?? []
                    updateCardPage(tab, count: playlists.count, total: result.playlistCount, limit: 50)
                }
            }
            snapshots[tab] = Snapshot(songs: songs, artists: artists, albums: albums, playlists: playlists, songOffset: songOffset, hasMoreSongs: hasMoreSongs, cardPages: cardPages)
            loadedTabs.insert(tab)
        } catch {
            guard !Task.isCancelled, generation == request else { return }
            errorMessage = error.localizedDescription
        }
    }

    private func updateSongPage(_ result: SearchPage, limit: Int) {
        let count = result.songs?.count ?? 0
        songOffset = count
        hasMoreSongs = count == limit && (result.songCount.map { count < $0 } ?? true)
    }

    func loadMoreSongs() async {
        let activeTab = tab
        guard activeTab == .all || activeTab == .songs,
              loadedTabs.contains(activeTab), hasMoreSongs, !isLoading, !isLoadingMoreSongs else { return }
        let request = generation
        let keyword = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let offset = songOffset
        let limit = activeTab == .all ? 28 : 100
        isLoadingMoreSongs = true
        songPageError = nil
        defer { if generation == request { isLoadingMoreSongs = false } }
        do {
            let result = try await search(keyword, .songs, limit, offset)
            guard !Task.isCancelled, generation == request, tab == activeTab else { return }
            let page = result.songs ?? []
            var seen = Set(songs.map(\.id))
            let additions = page.filter { seen.insert($0.id).inserted }
            songs.append(contentsOf: additions)
            songOffset += page.count
            hasMoreSongs = !additions.isEmpty && page.count == limit
                && (result.songCount.map { songOffset < $0 } ?? true)
            snapshots[activeTab] = Snapshot(songs: songs, artists: artists, albums: albums,
                playlists: playlists, songOffset: songOffset, hasMoreSongs: hasMoreSongs, cardPages: cardPages)
        } catch {
            guard !Task.isCancelled, generation == request, tab == activeTab else { return }
            songPageError = error.localizedDescription
        }
    }

    private func updateCardPage(_ kind: Tab, count: Int, total: Int?, limit: Int) {
        cardPages[kind] = CardPage(offset: count,
            hasMore: count == limit && (total.map { count < $0 } ?? true))
    }

    func horizontalLoading(for kind: Tab) -> HorizontalPageLoading {
        .init(hasMore: cardPages[kind]?.hasMore ?? false,
              isLoading: loadingCards.contains(kind), error: cardErrors[kind],
              loadMore: { [weak self] in await self?.loadMoreCards(kind) }, revision: cardPages[kind]?.offset ?? 0)
    }

    func loadMoreCards(_ kind: Tab) async {
        let activeTab = tab
        guard [.artists, .albums, .playlists].contains(kind),
              activeTab == .all || activeTab == kind,
              loadedTabs.contains(activeTab), !isLoading, !loadingCards.contains(kind),
              let page = cardPages[kind], page.hasMore else { return }
        let request = generation
        let limit = activeTab == .all ? 10 : 50
        let type: SearchKind = kind == .artists ? .artists : kind == .albums ? .albums : .playlists
        loadingCards.insert(kind)
        cardErrors[kind] = nil
        defer { if generation == request { loadingCards.remove(kind) } }
        do {
            let result = try await search(query.trimmingCharacters(in: .whitespacesAndNewlines), type, limit, page.offset)
            guard !Task.isCancelled, generation == request, tab == activeTab else { return }
            let count: Int
            let total: Int?
            let added: Int
            switch kind {
            case .artists:
                count = result.artists?.count ?? 0; total = result.artistCount
                added = Self.appendUnique(result.artists ?? [], to: &artists)
            case .albums:
                count = result.albums?.count ?? 0; total = result.albumCount
                added = Self.appendUnique(result.albums ?? [], to: &albums)
            default:
                count = result.playlists?.count ?? 0; total = result.playlistCount
                added = Self.appendUnique(result.playlists ?? [], to: &playlists)
            }
            let offset = page.offset + count
            cardPages[kind] = CardPage(offset: offset,
                hasMore: added > 0 && count == limit && (total.map { offset < $0 } ?? true))
            snapshots[activeTab] = Snapshot(songs: songs, artists: artists, albums: albums,
                playlists: playlists, songOffset: songOffset, hasMoreSongs: hasMoreSongs, cardPages: cardPages)
        } catch {
            guard !Task.isCancelled, generation == request, tab == activeTab else { return }
            cardErrors[kind] = error.localizedDescription
        }
    }

    private static func appendUnique<Item: Identifiable>(_ page: [Item], to items: inout [Item]) -> Int {
        var seen = Set(items.map(\.id))
        let additions = page.filter { seen.insert($0.id).inserted }
        items += additions
        return additions.count
    }

}

/// The models behind the search page: one for the active platform, or one for
/// the merged results and one per platform while aggregating.
@MainActor
final class SearchSession: ObservableObject {
    enum Scope: Hashable {
        case all
        case platform(MusicProvider)

        var title: String {
            switch self {
            case .all: return String(localized: "综合")
            case .platform(let provider): return provider.shortName
            }
        }
    }

    @Published var scope: Scope = .all
    let aggregate = AggregateSearch()
    private let single: SearchViewModel
    private let merged: SearchViewModel
    private var platforms: [MusicProvider: SearchViewModel] = [:]
    private var query: String

    init(query: String) {
        self.query = query
        single = SearchViewModel(query: query)
        let aggregate = aggregate
        merged = SearchViewModel(query: query, supports: { feature in
            AggregateMode.shared.searchProviders.contains { $0.supports(feature) }
        }, search: { try await aggregate.search($0, $1, $2, $3) })
    }

    func model(aggregating: Bool) -> SearchViewModel {
        guard aggregating else { return single }
        guard case .platform(let provider) = scope else { return merged }
        if let model = platforms[provider] { return model }
        let model = SearchViewModel(query: query, supports: { provider.supports($0) }, search: { keyword, type, limit, offset in
            try await AggregateSearch.request(provider, keyword, type, limit, offset)
        })
        platforms[provider] = model
        return model
    }

    func setQuery(_ newQuery: String) {
        query = newQuery
        for model in [single, merged] + platforms.values { model.setQuery(newQuery) }
    }

    /// The platform order changed: every merged result may be out of date.
    func platformsChanged(to providers: [MusicProvider]) {
        if case .platform(let provider) = scope, !providers.contains(provider) { scope = .all }
        platforms = platforms.filter { providers.contains($0.key) }
        retryMerged()
    }

    func retryMerged() {
        aggregate.reset()
        merged.reset()
    }

    /// Back to the page's initial state: no query, no results, default scope/tab.
    /// In-flight requests are invalidated by each model's `reset()`.
    func resetToInitial() {
        query = ""
        scope = .all
        aggregate.reset()
        for model in [single, merged] + platforms.values {
            model.tab = .all
            model.reset()
        }
    }
}

/// 听歌识曲胶囊入口标识（BottomCapsulePresentation 需要 Hashable item）。
enum RecognitionCapsuleItem: Hashable {
    case recognition
}

struct SearchView: View {
    private var phoneLayout = PhonePageLayout()
    @StateObject private var session: SearchSession
    @ObservedObject private var mode = AggregateMode.shared
    @EnvironmentObject private var account: AccountStore
    @State private var searchText: String = ""
    @State private var searchKeywords: [String] = []
    /// Last hot keywords loaded for an empty field, per provider.
    /// Re-entering the tab restores these at once instead of clearing
    /// the chips and reloading them (appear → hide → appear flicker).
    @State private var hotKeywords: [MusicProvider: [String]] = [:]
    /// Bumped when the platform registry changes or the page becomes
    /// visible with no keywords yet, so the loading task below reruns.
    /// The wide iPad shell mounts this page at launch, before plugins
    /// register: the first load then sees an unsupported platform and
    /// returns nothing, and without a rerun the chips stay empty for
    /// the whole session even after registration redraws the row.
    @State private var keywordReloadToken = 0
    /// A registry change arrived while this page was parked: reload on
    /// entry instead of invoking the (possibly just-updated) plugin
    /// from a hidden page on every re-registration.
    @State private var keywordReloadPending = false
    /// 听歌识曲胶囊是否打开（原生底部 sheet，与设置同款）。
    @State private var recognitionPresented: RecognitionCapsuleItem?
    /// 识曲胶囊目标高度，由内容实测回传（见
    /// SongRecognitionCapsuleView.sheetHeight）：高度按内容
    /// 自适应，聆听态不再固定 0.88 屏高留底部空白。
    @State private var recognitionSheetHeight = SongRecognitionCapsuleView.defaultSheetHeight
    @FocusState private var searchFocused: Bool
    @Binding private var focusRequested: Bool
    /// Bumped by the tab bar each time the search tab is entered from another
    /// tab; entering clears the previous search (see `resetToInitialState`).
    /// Zero and never bumped for pushed/sidebar search pages.
    private let tabEntryToken: Int
    private static let topAnchorID = "searchPageTop"
    #if os(iOS)
    @Environment(\.iPadChrome) private var iPadChrome
    @Environment(\.isMainTabVisible) private var isMainTabVisible
    #endif

    init(query: String, focusRequested: Binding<Bool> = .constant(false), tabEntryToken: Int = 0) {
        _focusRequested = focusRequested
        self.tabEntryToken = tabEntryToken
        _session = StateObject(wrappedValue: SearchSession(query: query))
        _searchText = State(initialValue: query)
    }

    var body: some View {
        ScrollViewReader { proxy in
            searchPage
            .onChange(of: tabEntryToken) { _ in
                resetToInitialState()
                // After the cleared content has shrunk, return to the top.
                DispatchQueue.main.async {
                    proxy.scrollTo(Self.topAnchorID, anchor: .top)
                }
            }
            #if os(iOS)
            // Keyboard dismissal is owned by the passive pan observer
            // below (any vertical drag, anywhere on the page); the
            // scroll views themselves must not also fight it with
            // the interactive half-drag animation.
            .scrollDismissesKeyboard(.never)
            .background {
                SearchKeyboardDismissObserver(isEnabled: searchFocused && isMainTabVisible) {
                    searchFocused = false
                }
            }
            // Leaving the search tab (or covering it with the player)
            // resigns the keyboard so it never lingers over another
            // tab; the query and results are kept — only re-entering
            // the tab clears them (see `resetToInitialState`).
            .onChange(of: isMainTabVisible) { visible in
                if !visible { searchFocused = false }
            }
            #endif
        }
        .onSubmit(of: .search) {
            session.setQuery(searchText)
            #if os(iOS)
            if UIDevice.current.userInterfaceIdiom == .pad, iPadChrome == .legacy {
                searchFocused = false
            }
            #endif
        }
        .onChange(of: searchText) { newValue in
            session.setQuery(newValue)
        }
        // Fixed title: appending the query made the large title overlap the
        // search field / chips while typing. The query is already in the field.
        .appTabRootNavigationTitle(String(localized: "搜索"))
        .modifier(BottomCapsulePresentation(
            item: $recognitionPresented,
            title: { _ in "听歌识曲" },
            // 比例只留地板，真实高度走内容实测的 minHeight：
            // 呈现层取两者大者换算 detent，单档不变，下滑
            // 直接关闭与原来一致；结果/历史展开时 minHeight
            // 随内容长高，呈现层动画切档。
            heightFraction: { _ in 0.25 },
            minHeight: { _ in recognitionSheetHeight },
            accessibilityID: { _ in "songRecognition" }
        ) { _ in
            SongRecognitionCapsuleView(sheetHeight: $recognitionSheetHeight)
        })
        .onChange(of: mode.searchProviders) { session.platformsChanged(to: $0) }
        .onReceive(NotificationCenter.default.publisher(for: PlatformRegistry.didChange)) { _ in
            // Plugin updates unregister/re-register every source; the
            // parked search page must not fire a plugin call per post.
            #if os(iOS)
            if isMainTabVisible { keywordReloadToken += 1 } else { keywordReloadPending = true }
            #else
            keywordReloadToken += 1
            #endif
        }
        .onPageVisibilityChange { visible in
            // Entering the tab with an empty field and no chips retries
            // the load (launch-time failure, offline, plugin just
            // registered); with chips shown this never fires a reload.
            if visible, keywordReloadPending
                || (searchKeywords.isEmpty
                    && searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty) {
                keywordReloadPending = false
                keywordReloadToken += 1
            }
        }
        .task(id: "\(MusicProviderContext.shared.current.rawValue):keywords:\(searchText):\(keywordReloadToken)") {
            let provider = MusicProviderContext.shared.current
            let keyword = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
            guard provider.supports(.searchSuggestions) else {
                searchKeywords = []
                return
            }
            // Never blank the row while loading: an empty field shows
            // the cached hot keywords immediately, and typing keeps
            // the previous suggestions until the new ones replace
            // them in one swap. Clearing first made the chips
            // appear, hide, then appear again on every tab entry
            // and every keystroke.
            if keyword.isEmpty {
                let cached = hotKeywords[provider] ?? []
                if searchKeywords != cached { searchKeywords = cached }
            }
            do {
                try await Task.sleep(for: .milliseconds(250))
                let loaded = try await SearchKeywords.load(provider: provider, keyword: keyword)
                guard !Task.isCancelled, keyword == searchText.trimmingCharacters(in: .whitespacesAndNewlines) else { return }
                let items = SearchKeywords.unique(loaded, excluding: keyword, limit: 8)
                if keyword.isEmpty, !items.isEmpty {
                    // An empty result may be a launch-time race (plugin
                    // not registered yet); caching it would keep the
                    // row empty on every later tab entry.
                    hotKeywords[provider] = items
                }
                if searchKeywords != items { searchKeywords = items }
            } catch {
                // A cancelled task is a newer keyword taking over;
                // only a real failure for the current keyword clears
                // stale suggestions. Hot keywords keep their cache.
                guard !Task.isCancelled, keyword == searchText.trimmingCharacters(in: .whitespacesAndNewlines),
                      !keyword.isEmpty else { return }
                searchKeywords = []
            }
        }
    }

    /// Entering the search tab from another tab starts over: query, results,
    /// suggestions, scope and keyboard all cleared. Re-tapping the search tab,
    /// returning from a pushed page, or closing the player does not bump the
    /// token, so those keep the current search.
    private func resetToInitialState() {
        searchFocused = false
        // Back to the cached hot keywords in one swap, not via an
        // empty row: clearing here and reloading in the task above
        // was the appear → hide → appear flicker on tab entry.
        searchKeywords = hotKeywords[MusicProviderContext.shared.current] ?? []
        if !searchText.isEmpty { searchText = "" }
        session.resetToInitial()
    }

    @ViewBuilder
    private var searchPage: some View {
        if phoneLayout.isEnabled {
            // The field scrolls with the page instead of living in the tab bar.
            searchContent
        } else {
            #if os(iOS)
            searchContent
            #else
            VStack(spacing: 0) {
                inlineSearchField
                    .padding(.horizontal, Theme.Layout.contentInset)
                    .pageHeaderTopPadding(8)
                    .padding(.bottom, Theme.Spacing.component)
                searchContent
            }
            #endif
        }
    }

    /// A liquid-glass capsule: native glass on new systems, the
    /// shared legacy glass (frosted material, face tint, rim
    /// highlight) below. Non-interactive glass — the capsule must
    /// not deform under the finger while it is a text field.
    private var inlineSearchField: some View {
        HStack(spacing: Theme.Spacing.small) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 18, weight: .medium))
                .foregroundStyle(.secondary)
            TextField("搜索歌曲、歌手、专辑、歌单", text: $searchText)
                .textFieldStyle(.plain)
                .focused($searchFocused)
                #if os(iOS)
                .submitLabel(.search)
                .textInputAutocapitalization(.never)
                #endif
                .autocorrectionDisabled()
                .onSubmit { searchFocused = false }
                .accessibilityLabel("搜索歌曲、歌手、专辑、歌单")
            if !searchText.isEmpty {
                Button {
                    searchText = ""
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundStyle(.secondary)
                        .frame(width: 44, height: 44)
                }
                .buttonStyle(.pressable)
                .accessibilityLabel("清除搜索")
            }
            // 听歌识曲：细线麦克风图标，点按动画与设置按钮同款
            // pressable；先收键盘再开胶囊，点按不被整胶囊的
            // 聚焦手势吞掉（按钮优先于 onTapGesture）。
            Button {
                searchFocused = false
                // 每次打开都是聆听态（关闭时 stop 回 idle）：
                // 高度先回聆听态估值，避免上次结果/历史展开的
                // 高胶囊先升起再缩回；实测随后微调。
                recognitionSheetHeight = SongRecognitionCapsuleView.defaultSheetHeight
                recognitionPresented = .recognition
            } label: {
                Image(systemName: "mic")
                    .font(.system(size: 19, weight: .light))
                    .foregroundStyle(.primary)
                    .frame(width: 44, height: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.pressable)
            .accessibilityLabel("听歌识曲")
            .accessibilityIdentifier("songRecognitionButton")
        }
        .padding(.leading, 20)
        .padding(.trailing, 8)
        .frame(minHeight: 54)
        .compatGlass(in: Capsule())
        .contentShape(Capsule())
        // The legacy glass background takes no hits, so taps on the
        // icon or the capsule's padding would not focus the field
        // on iOS 16–25. The clear button and the field itself keep
        // precedence over this tap.
        .onTapGesture { searchFocused = true }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("iPadSearchBar")
        .task(id: focusRequested) {
            guard focusRequested else { return }
            // Only a sidebar click requests focus. Consume it once the field is
            // visible so returning from a pushed destination cannot replay it.
            await Task.yield()
            guard !Task.isCancelled, focusRequested else { return }
            focusRequested = false
            #if os(macOS)
            // On iPad, opening Explore must not raise the keyboard; the field
            // focuses only when tapped.
            searchFocused = true
            #endif
        }
        .onDisappear { searchFocused = false }
    }

    @ViewBuilder
    private var searchContent: some View {
        mixedResults
    }

    private var mixedResults: some View {
        ScenePreservingScrollView {
            VStack(alignment: .leading, spacing: Theme.Spacing.section) {
                #if os(iOS)
                AppTabRootTitleHeader(pageGapBelow: Theme.Spacing.section + 8)
                if UIDevice.current.userInterfaceIdiom == .pad || phoneLayout.isEnabled {
                    // Original Coda-Public iPad search field is
                    // full width (content inset only); the 720 cap
                    // left an empty right side misaligned with the
                    // full-width shelves below. Glass capsule kept.
                    inlineSearchField
                        .padding(.horizontal, phoneLayout.contentInset)
                        .pageHeaderTopPadding(8)
                        .aboveHorizontalScroller()
                }
                #else
                if phoneLayout.isEnabled {
                    inlineSearchField
                        .padding(.horizontal, phoneLayout.contentInset)
                        .pageHeaderTopPadding(8)
                        .aboveHorizontalScroller()
                }
                #endif
                if MusicProviderContext.shared.current.supports(.searchSuggestions) {
                    keywordChips
                        .accessibilityElement(children: .contain)
                        .accessibilityIdentifier("searchKeywordChips")
                        .accessibilityLabel(searchText.isEmpty ? "热搜" : "搜索建议")
                        .accessibilityHidden(searchKeywords.isEmpty)
                }
                if !searchText.trimmingCharacters(in: .whitespaces).isEmpty {
                    let aggregating = !mode.searchProviders.isEmpty
                    let model = session.model(aggregating: aggregating)
                    if aggregating { scopePicker } else { SearchTabPicker(model: model) }
                    SearchResultsView(model: model, query: searchText,
                                      merged: aggregating && session.scope == .all ? session : nil,
                                      providers: mode.searchProviders,
                                      source: resultsSource(aggregating: aggregating))
                        .id(aggregating ? session.scope.title : "")
                        .contentCrossfade(on: session.scope)
                } else {
                    let chartProviders = mode.browsingProviders.isEmpty
                        ? [MusicProviderContext.shared.current]
                        : mode.browsingProviders
                    if chartProviders.contains(where: { $0.supports(.toplists) }) {
                        ExploreToplists(providers: chartProviders)
                    }
                }
                PlayerClearanceSpacer()
            }
            .appTabRootTitleLift()
            .frame(maxWidth: .infinity, alignment: .leading)
            .id(Self.topAnchorID)
        }
    }

    /// Shared scrolling gives the row room for a finger's contact radius on
    /// iPadOS 16; the minimum width and spacing keep one finger contact from
    /// also covering the neighbouring chip, which iOS 16 resolves as no tap.
    /// The row always keeps one chip's height, so loading or clearing the
    /// keywords never shifts the content below it.
    private var keywordChips: some View {
        ZStack(alignment: .leading) {
            // An invisible chip sizes the row while no keywords are shown.
            keywordChip("热搜") {}.hidden()
            ScenePreservingScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 12) {
                    ForEach(searchKeywords, id: \.self) { keyword in
                        keywordChip(keyword) { applyKeyword(keyword) }
                    }
                }
                .padding(.horizontal, Theme.Layout.contentInset)
            }
        }
        .fixedSize(horizontal: false, vertical: true)
        .animation(.easeOut(duration: 0.2), value: searchKeywords)
    }

    /// Black-and-white liquid-glass capsule, matching the search
    /// field above it. The system bordered style tinted these
    /// chips accent-red on a pink fill; the reference look is
    /// primary text on clear glass. `contentShape` keeps the
    /// whole capsule tappable where the legacy glass background
    /// takes no hits (iOS 16-25).
    private func keywordChip(_ keyword: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(keyword)
                .font(.subheadline.weight(.medium))
                .foregroundStyle(.primary)
                .lineLimit(1)
                .frame(minWidth: 28)
                .padding(.horizontal, 16)
                .padding(.vertical, 8)
                .background { Color.clear.compatGlass(in: Capsule()) }
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
    }

    private func resultsSource(aggregating: Bool) -> SearchKindRoute.Source {
        guard aggregating else { return .current }
        if case .platform(let provider) = session.scope { return .platform(provider) }
        return .merged
    }

    /// End text input before replacing the query: an active iPad input
    /// session can otherwise keep its own text and swallow the chip tap.
    private func applyKeyword(_ keyword: String) {
        searchFocused = false
        searchText = keyword
        session.setQuery(keyword)
    }

    private var scopePicker: some View {
        Picker("", selection: $session.scope) {
            Text("综合").tag(SearchSession.Scope.all)
            ForEach(mode.searchProviders) { provider in
                Text(provider.shortName).tag(SearchSession.Scope.platform(provider))
            }
        }
        .pickerStyle(.segmented)
        .labelsHidden()
        // iOS full width, aligned with the search field above it;
        // Mac keeps its previous capped width.
        #if os(macOS)
        .frame(maxWidth: phoneLayout.isEnabled ? nil : 720, alignment: .leading)
        #endif
        .padding(.horizontal, Theme.Layout.contentInset)
        .accessibilityIdentifier("searchScopePicker")
    }
}

private struct SearchTabPicker: View {
    @ObservedObject var model: SearchViewModel

    var body: some View {
        Picker("", selection: $model.tab) {
            ForEach(SearchViewModel.Tab.allCases.filter { SearchViewModel.supports($0, provider: MusicProviderContext.shared.current) }) { tab in
                Text(LocalizedStringKey(tab.rawValue)).tag(tab)
            }
        }
        .pickerStyle(.segmented)
        .labelsHidden()
        .padding(.horizontal, Theme.Layout.contentInset)
    }
}

/// One kind of search result in full, pushed from a section title of the
/// mixed results so the back button returns to them.
struct SearchKindRoute: Hashable {
    enum Source: Hashable {
        /// The active platform outside aggregate mode.
        case current
        /// Every searched platform merged.
        case merged
        case platform(MusicProvider)
    }

    let query: String
    let kind: SearchViewModel.Tab
    let source: Source
}

struct SearchKindView: View {
    let route: SearchKindRoute
    @StateObject private var session: SearchSession
    @ObservedObject private var mode = AggregateMode.shared

    init(route: SearchKindRoute) {
        self.route = route
        _session = StateObject(wrappedValue: Self.makeSession(route))
    }

    private static func makeSession(_ route: SearchKindRoute) -> SearchSession {
        let session = SearchSession(query: route.query)
        if case .platform(let provider) = route.source { session.scope = .platform(provider) }
        session.model(aggregating: route.source != .current).tab = route.kind
        return session
    }

    var body: some View {
        ScenePreservingScrollView {
            VStack(alignment: .leading, spacing: 0) {
                SearchResultsView(model: session.model(aggregating: route.source != .current),
                                  query: route.query,
                                  merged: route.source == .merged ? session : nil,
                                  providers: mode.searchProviders,
                                  source: route.source)
                PlayerClearanceSpacer()
            }
            .padding(.top, Theme.Layout.contentInset)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .navigationTitle(LocalizedStringKey(route.kind.rawValue))
    }
}

/// One scope's results: every kind side by side, or one kind in full.
private struct SearchResultsView: View {
    @ObservedObject var model: SearchViewModel
    let query: String
    /// Set for the merged results of every platform.
    let merged: SearchSession?
    let providers: [MusicProvider]
    /// Where a section title's full list loads its results from.
    let source: SearchKindRoute.Source
    private var phoneLayout = PhonePageLayout()
    @ObservedObject private var aggregate: AggregateSearch
    @Environment(\.openDestination) private var openDestination

    init(model: SearchViewModel, query: String, merged: SearchSession?, providers: [MusicProvider],
         source: SearchKindRoute.Source) {
        self.model = model
        self.query = query
        self.merged = merged
        self.providers = providers
        self.source = source
        _aggregate = ObservedObject(wrappedValue: merged?.aggregate ?? Self.unused)
    }

    private static let unused = AggregateSearch()

    private struct LoadKey: Hashable {
        let tab: SearchViewModel.Tab
        let query: String
        let providers: [MusicProvider]
    }

    /// Nothing is known yet: typing and the request itself both show the skeleton.
    private var isPending: Bool {
        currentEmpty && model.errorMessage == nil && (model.isLoading || !model.loadedTabs.contains(model.tab))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: model.tab == .all ? HomeLayout.sectionSpacing : 0) {
            if merged != nil, !aggregate.failedProviders.isEmpty, model.errorMessage == nil { failureNotice }
            if let error = model.errorMessage {
                ErrorStateView(message: error) { Task { await model.load(tab: model.tab) } }
                    .frame(minHeight: 300)
            } else if isPending {
                if model.tab == .all || model.tab == .songs {
                    VStack(alignment: .leading, spacing: HomeLayout.songHeaderSpacing) {
                        if model.tab == .all { songsHeader }
                        MusicLibraryLoadingView(rowsPerColumn: model.tab == .all ? SearchLayout.songRows : 7,
                                                scrollsHorizontally: model.tab == .all, showsHorizontalPanel: false)
                    }
                } else {
                    ProgressView().frame(maxWidth: .infinity, minHeight: 300)
                }
            } else {
                tabContent
            }
        }
        .environment(\.denseTrackRows, model.tab == .all)
        .environment(\.trackVersions, merged == nil ? [:] : aggregate.versions.songs)
        .environment(\.showsTrackPlatformMarks, false)
        .contentCrossfade(on: model.tab)
        .loadingCrossfade(isPending)
        .task(id: LoadKey(tab: model.tab, query: query, providers: merged == nil ? [] : providers)) {
            if !model.loadedTabs.contains(model.tab) {
                do { try await Task.sleep(nanoseconds: 400_000_000) } catch { return }
            }
            await model.load(tab: model.tab)
        }
    }

    private var failureNotice: some View {
        let names = providers.filter(aggregate.failedProviders.contains).map(\.shortName).joined(separator: "、")
        return HStack(spacing: Theme.Spacing.control) {
            Text("\(names)搜索失败").foregroundStyle(.secondary)
            Button("重试") {
                merged?.retryMerged()
                Task { await model.load(tab: model.tab) }
            }
        }
        .font(Theme.Typography.secondary)
        .padding(.horizontal, Theme.Layout.contentInset)
    }

    private var songsHeader: some View {
        SectionHeader(title: "单曲") { showAll(.songs) }
            .frame(minHeight: HomeLayout.songHeaderHeight)
            .padding(.horizontal, Theme.Layout.contentInset)
    }

    /// A section title opens that kind's full list as its own page.
    private func showAll(_ kind: SearchViewModel.Tab) {
        let keyword = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !keyword.isEmpty else { return }
        openDestination(.searchKind(SearchKindRoute(query: keyword, kind: kind, source: source)))
    }

    private var currentEmpty: Bool {
        switch model.tab {
        case .all: return model.songs.isEmpty && model.artists.isEmpty && model.albums.isEmpty && model.playlists.isEmpty
        case .songs: return model.songs.isEmpty
        case .artists: return model.artists.isEmpty
        case .albums: return model.albums.isEmpty
        case .playlists: return model.playlists.isEmpty
        }
    }

    @ViewBuilder
    private func songResults(_ tracks: [Track]) -> some View {
        MusicTrackPanel(tracks: tracks, onLastTrackAppear: requestMoreSongs)
    }

    private func requestMoreSongs() {
        guard model.songPageError == nil else { return }
        Task { await model.loadMoreSongs() }
    }

    @ViewBuilder
    private var songPageFooter: some View {
        if model.isLoadingMoreSongs, model.tab == .songs {
            MusicLibraryLoadingView(rowsPerColumn: 2)
        } else if model.songPageError != nil {
            Button("加载更多失败，点击重试") {
                Task { await model.loadMoreSongs() }
            }
            .frame(maxWidth: .infinity)
        }
    }

    @ViewBuilder
    private var tabContent: some View {
        switch model.tab {
        case .all:
            if !model.songs.isEmpty {
                VStack(alignment: .leading, spacing: HomeLayout.songHeaderSpacing) {
                    songsHeader
                    MusicTrackPanel(tracks: model.songs, scrollsHorizontally: true,
                                    horizontalRowLimit: SearchLayout.songRows,
                                    showsHorizontalPanel: false,
                                    horizontalLoading: .init(hasMore: model.hasMoreSongs,
                                        isLoading: model.isLoadingMoreSongs, error: model.songPageError,
                                        loadMore: { await model.loadMoreSongs() }),
                                    showsRowSeparators: false)
                }
            }
            if !model.artists.isEmpty {
                Shelf(title: "歌手", seeAll: { showAll(.artists) },
                      itemCount: model.artists.count, resetKey: model.artists.first?.id,
                      loading: model.horizontalLoading(for: .artists), cornerRadius: SearchLayout.artistSize / 2, cardWidth: SearchLayout.artistSize) { visibleCount in
                    artistCards(model.artists.prefix(visibleCount))
                }
            }
            if !model.albums.isEmpty {
                Shelf(title: "专辑", seeAll: { showAll(.albums) },
                      itemCount: model.albums.count, resetKey: model.albums.first?.id,
                      loading: model.horizontalLoading(for: .albums)) { visibleCount in
                    albumCards(model.albums.prefix(visibleCount))
                }
            }
            if !model.playlists.isEmpty {
                Shelf(title: "歌单", seeAll: { showAll(.playlists) },
                      itemCount: model.playlists.count, resetKey: model.playlists.first?.id,
                      loading: model.horizontalLoading(for: .playlists)) { visibleCount in
                    playlistCards(model.playlists.prefix(visibleCount))
                }
            }
            if currentEmpty, !model.isLoading {
                EmptyStateView(icon: "magnifyingglass", title: "没有找到相关结果")
                    .frame(minHeight: 300)
            }
        case .songs:
            songResults(model.songs)
            songPageFooter
        case .artists:
            CardGrid(minWidth: 140, fixedColumnWidth: false) {
                artistCards(model.artists)
            }
            .padding(.horizontal, Theme.Layout.contentInset)
        case .albums:
            CardGrid {
                albumCards(model.albums)
            }
            .padding(.horizontal, Theme.Layout.contentInset)
        case .playlists:
            CardGrid {
                playlistCards(model.playlists)
            }
            .padding(.horizontal, Theme.Layout.contentInset)
        }
    }

    private func artistCards(_ items: some RandomAccessCollection<ArtistSummary>) -> some View {
        ForEach(items) { artist in
            // Use the shared route so pushed pages receive iPad clearance,
            // the back row, and navigation-path lifecycle handling.
            NavigationLink(value: Destination.artist(artist.id)) {
                VStack(spacing: Theme.Spacing.small) {
                    CachedAsyncImage(url: artist.picUrl?.resizedImageURL(256))
                        .frame(width: SearchLayout.artistSize, height: SearchLayout.artistSize)
                        .clipShape(Circle())
                    Text(artist.name)
                        .font(Theme.Typography.body.weight(.medium))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                }
                .frame(width: SearchLayout.artistSize)
            }
            .buttonStyle(.cardPress)
            .contextMenu { versionMenu(aggregate.versions.artists[artist.id]) { .artist($0.id) } }
        }
    }

    private func albumCards(_ items: some RandomAccessCollection<AlbumSummary>) -> some View {
        ForEach(items) { album in
            NavigationLink(value: Destination.album(album.id)) {
                CoverCardBody(
                    coverURL: album.picUrl?.resizedImageURL(384),
                    title: album.name,
                    subtitle: album.artistName
                )
            }
            .buttonStyle(.cardPress)
            .contextMenu { versionMenu(aggregate.versions.albums[album.id]) { .album($0.id) } }
        }
    }

    private func playlistCards(_ items: some RandomAccessCollection<PlaylistSummary>) -> some View {
        ForEach(items) { playlist in
            NavigationLink(value: Destination.playlist(playlist.id)) {
                PlaylistCoverCard(playlist: playlist, badge: merged == nil ? nil : PlatformCatalogStore.shared.provider(ofID: playlist.id))
            }
            .buttonStyle(.cardPress)
        }
    }

    @ViewBuilder
    private func versionMenu<Item>(_ hits: [AggregateSearch.Hit<Item>]?,
                                   destination: @escaping (Item) -> Destination) -> some View {
        if merged != nil, let hits, hits.count > 1 {
            ForEach(hits, id: \.provider) { hit in
                Button("在\(hit.provider.name)中查看") { openDestination(destination(hit.item)) }
            }
        }
    }
}

private enum SearchLayout {
    static let songRows = 5
    static let artistSize: CGFloat = 128
}

#if os(iOS)
import UIKit

/// Dismisses the search keyboard on any vertical drag anywhere on
/// the search page — blank areas, short content that cannot scroll,
/// keyword chips, shelves and controls included. `.scrollDismissesKeyboard`
/// could not do this: `.interactively` only follows a downward drag,
/// and both modes need a scroll gesture to actually begin.
///
/// A passive pan recognizer on the window, modeled on the tab-swipe
/// observer: it never cancels or delays touches, so scrolling, taps,
/// long presses, horizontal shelf swipes and blank-area tab swipes
/// behave exactly as before. It only reports once a touch has
/// travelled clearly vertically (the tab swipe requires the opposite
/// ratio, so the two can never both fire on one touch).
private struct SearchKeyboardDismissObserver: UIViewRepresentable {
    var isEnabled: Bool
    var onDismiss: () -> Void

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeUIView(context: Context) -> HostView {
        let view = HostView()
        view.isUserInteractionEnabled = false
        view.backgroundColor = .clear
        let coordinator = context.coordinator
        view.onWindowChange = { [weak view] window in
            coordinator.attach(to: window, container: view?.superview?.superview ?? view?.superview)
        }
        return view
    }

    func updateUIView(_ view: HostView, context: Context) {
        context.coordinator.isEnabled = isEnabled
        context.coordinator.onDismiss = onDismiss
        if let window = view.window {
            context.coordinator.attach(to: window, container: view.superview?.superview ?? view.superview)
        }
    }

    static func dismantleUIView(_ view: HostView, coordinator: Coordinator) {
        coordinator.detach()
    }

    final class HostView: UIView {
        var onWindowChange: ((UIWindow?) -> Void)?
        override func didMoveToWindow() {
            super.didMoveToWindow()
            onWindowChange?(window)
        }
    }

    final class Coordinator: NSObject, UIGestureRecognizerDelegate {
        var isEnabled = false
        var onDismiss: (() -> Void)?
        private weak var container: UIView?
        private var recognizer: UIPanGestureRecognizer?
        /// One-shot axis lock for the current touch: a touch that
        /// locks horizontal (shelf swipe, blank-area tab swipe) can
        /// never dismiss the keyboard later in the same touch, and
        /// a vertical lock dismisses exactly once.
        private enum AxisLock { case undecided, vertical, horizontal }
        private var axisLock: AxisLock = .horizontal

        func attach(to window: UIWindow?, container: UIView?) {
            self.container = container
            guard let window else { return }
            if let recognizer {
                if recognizer.view === window { return }
                recognizer.view?.removeGestureRecognizer(recognizer)
            }
            let pan = UIPanGestureRecognizer(target: self, action: #selector(handlePan(_:)))
            pan.delegate = self
            pan.maximumNumberOfTouches = 1
            pan.cancelsTouchesInView = false
            pan.delaysTouchesBegan = false
            pan.delaysTouchesEnded = false
            recognizer = pan
            window.addGestureRecognizer(pan)
        }

        func detach() {
            if let recognizer { recognizer.view?.removeGestureRecognizer(recognizer) }
            recognizer = nil
            axisLock = .horizontal
        }

        func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer,
                               shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool {
            true
        }

        func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer,
                               shouldReceive touch: UITouch) -> Bool {
            // Only while the keyboard is up, only touches landing on
            // the search page, and never over a presented sheet.
            // Shelves and controls are deliberately not rejected:
            // dragging from them is exactly what must dismiss.
            guard isEnabled, let container, let hit = touch.view,
                  hit.isDescendant(of: container), let window = hit.window,
                  window.rootViewController?.presentedViewController == nil else { return false }
            return true
        }

        @objc private func handlePan(_ pan: UIPanGestureRecognizer) {
            switch pan.state {
            case .began:
                axisLock = .undecided
            case .changed:
                guard isEnabled, axisLock == .undecided,
                      pan.numberOfTouches == 1,
                      let view = pan.view else { return }
                let translation = pan.translation(in: view)
                let ax = abs(translation.x), ay = abs(translation.y)
                // Direction lock from the first clear travel, with
                // vertical priority (a shallower ratio than the
                // horizontal lock): any up/down drag anywhere on
                // the page dismisses, while a drag that starts
                // horizontal keeps its shelf/tab swipe and is never
                // reconsidered. A sustained diagonal is decided by
                // dominance at 36pt instead of being judged dead.
                if ay >= 14, ay >= ax * 1.2 {
                    axisLock = .vertical
                    DispatchQueue.main.async { [weak self] in self?.onDismiss?() }
                } else if ax >= 14, ax >= ay * 1.4 {
                    axisLock = .horizontal
                } else if hypot(ax, ay) >= 36 {
                    if ay > ax {
                        axisLock = .vertical
                        DispatchQueue.main.async { [weak self] in self?.onDismiss?() }
                    } else {
                        axisLock = .horizontal
                    }
                }
            case .ended, .cancelled, .failed:
                axisLock = .horizontal
            default:
                break
            }
        }
    }
}
#endif
