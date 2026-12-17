import Combine
import SwiftUI

extension AggregateMode {
    /// A platform's 「我喜欢」 list, if it has loaded.
    func likedPlaylist(of provider: MusicProvider) -> PlaylistSummary? {
        let account = AccountStore.shared
        if provider == account.provider, let liked = account.likedSongsPlaylist { return liked }
        // Falls through to the same-account cache while a base switch
        // reloads, so the aggregate card/count do not blank meanwhile.
        let playlists = self.playlists(of: provider)
        if let flagged = playlists.first(where: \.isLikedSongsList) { return flagged }
        // Favorites fallback: some platforms' favorites list carries no
        // specialType flag away from the main platform. Mirror the main
        // platform's rule (always-available lists lead) and the favorites
        // names `PlatformCatalogStore.isFavoritesPlaylist` recognises.
        if provider.descriptor.likedSongsAlwaysAvailable { return playlists.first }
        return playlists.first {
            ["我喜欢", "我的喜欢", "我喜欢的音乐", "喜欢的音乐"].contains($0.name)
        }
    }
}

/// Keeps one loader per 「我喜欢」 list, so switching platforms keeps what loaded.
@MainActor
private final class LikedSongsSources: ObservableObject {
    private var contents: [Int: PlaylistContent] = [:]
    private var subscriptions: [Int: AnyCancellable] = [:]

    func content(for id: Int) -> PlaylistContent {
        if let content = contents[id] { return content }
        let content = PlaylistContent(playlistID: id)
        contents[id] = content
        subscriptions[id] = content.objectWillChange.sink { [weak self] _ in self?.objectWillChange.send() }
        return content
    }
}

/// Every platform's liked songs together, or one platform's. As the library's
/// aggregate playlist (`aggregatePlaylist`) it always merges every enabled,
/// signed-in platform, with a manual sync in the more menu.
struct LikedSongsView: View {
    var aggregatePlaylist = false
    @State private var isSyncing = false
    @EnvironmentObject private var account: AccountStore
    @ObservedObject private var mode = AggregateMode.shared
    @StateObject private var sources = LikedSongsSources()
    /// Nil lists every platform.
    @State private var selection: MusicProvider?
    @State private var filter = ""
    @State private var showSearch = false
    @AppStorage("sort.likedSongs") private var sort: MusicLibrarySort = .original
    @AppStorage(AggregateLikedPlaylist.nameKey) private var aggregateCustomName = ""
    @AppStorage(AggregateLikedPlaylist.pinnedTrackKey) private var pinnedTrackID = ""
    @AppStorage(AggregateLikedPlaylist.coverKey) private var aggregateStoredCover = ""
    @State private var showRename = false
    @State private var renameText = ""
    private var trackLayout = MusicLibraryTrackLayout()
    private let player = PlayerService.shared

    init(aggregatePlaylist: Bool = false) {
        self.aggregatePlaylist = aggregatePlaylist
    }

    private struct Source {
        let provider: MusicProvider
        let summary: PlaylistSummary
        let content: PlaylistContent
    }

    private var lists: [(provider: MusicProvider, summary: PlaylistSummary)] {
        mode.providers.compactMap { provider in mode.likedPlaylist(of: provider).map { (provider, $0) } }
    }

    var body: some View {
        let lists = lists
        // A platform switched off meanwhile falls back to every platform.
        let provider = aggregatePlaylist ? nil
            : selection.flatMap { selected in lists.contains { $0.provider == selected } ? selected : nil }
        let shown = lists.filter { provider == nil || $0.provider == provider }
            .map { Source(provider: $0.provider, summary: $0.summary, content: sources.content(for: $0.summary.id)) }
        let tracks = Self.merge(shown.map(\.content.orderedTracks))
        // Search narrows the rows; playback still queues the whole sorted list.
        // The aggregate playlist's pinned track (「随机封面」) always leads,
        // so a reload keeps it — and its cover — on top.
        let queue = aggregatePlaylist
            ? AggregateLikedPlaylist.pinnedFirst(sort.tracks(tracks, matching: ""), pinnedID: pinnedTrackID)
            : sort.tracks(tracks, matching: "")
        // Cover follows the merged queue: first track that has one, no heart.
        let cover = AggregateLikedPlaylist.firstCover(in: queue)
        let title = aggregatePlaylist
            ? AggregateLikedPlaylist.displayName(custom: aggregateCustomName)
            : String(localized: "我喜欢的音乐")
        let displayed = MusicLibrarySort.filter(queue, matching: filter)
        let isLoading = shown.contains { $0.content.isLoading } && tracks.isEmpty
        let error = shown.compactMap { source in
            source.content.errorMessage.map { shown.count > 1 ? "\(source.provider.name)：\($0)" : $0 }
        }.joined(separator: "\n")
        let single = provider.flatMap { _ in shown.first }

        SongCollectionSplitPage {
            if isLoading && provider == nil {
                MusicLibraryHeaderSkeleton(showsSaveButton: false)
            } else {
                MusicLibraryHeader(title: title, icon: "heart.fill",
                                   tracks: queue, subtitle: provider?.name ?? String(localized: "全部平台"),
                                   filter: $filter, sort: $sort,
                                   historySource: aggregatePlaylist ? nil : $selection,
                                   historyProviders: aggregatePlaylist ? [] : lists.map(\.provider),
                                   historyAll: (String(localized: "全部平台"), "heart.fill",
                                                String(localized: "红心来源"), "likedSourceMenu"),
                                   sync: aggregatePlaylist ? { sync(shown) } : nil,
                                   isSyncing: isSyncing,
                                   coverURL: aggregatePlaylist ? cover : nil,
                                   rename: aggregatePlaylist ? { beginRename() } : nil,
                                   randomCover: aggregatePlaylist ? { randomizeCover(from: queue) } : nil,
                                   showSearch: $showSearch) {
                    if let single {
                        player.play(tracks: queue, source: .playlist(single.summary.id),
                                    context: .playlist(id: single.summary.id, name: single.summary.name))
                    } else {
                        player.play(tracks: queue, source: .none)
                    }
                }
            }
        } content: {
            if lists.isEmpty {
                EmptyStateView(icon: "heart", title: "暂无喜欢的音乐", subtitle: "登录音乐平台后，可在这里查看各平台的红心歌曲")
                    .frame(minHeight: 300)
            } else if isLoading {
                MusicLibraryLoadingView()
            } else if !error.isEmpty, tracks.isEmpty {
                ErrorStateView(message: error) { Task { await load(shown) } }
            } else if tracks.isEmpty {
                EmptyStateView(icon: "heart", title: "还没有喜欢的歌曲")
                    .frame(minHeight: 300)
            } else if displayed.isEmpty {
                EmptyStateView(icon: "magnifyingglass", title: "没有匹配的歌曲",
                               subtitle: "试试其他歌名、歌手或专辑")
                    .frame(minHeight: 180)
            } else {
                MusicTrackPanel(
                    tracks: displayed,
                    source: single.map { .playlist($0.summary.id) } ?? .none,
                    context: single.map { .playlist(id: $0.summary.id, name: $0.summary.name) },
                    playbackQueue: queue,
                    showsLikeButton: false,
                    showsAlbumSubtitle: trackLayout.usesPanel && !trackLayout.phoneLayout.isEnabled,
                    showsMoreMenu: true
                )
            }
        }
        #if os(iOS)
        .environment(\.hidesTopScrollEdgeGlass, trackLayout.phoneLayout.isEnabled)
        .ignoresSafeArea(edges: trackLayout.phoneLayout.isEnabled ? .top : [])
        #endif
        .environment(\.trackVersions, provider == nil && shown.count > 1 ? Self.platforms(tracks) : [:])
        .loadingCrossfade(isLoading)
        .phoneCoverFlow(title: title, tracks: queue, isLoading: isLoading, cover: aggregatePlaylist ? cover : nil,
                        source: single.map { .playlist($0.summary.id) } ?? .none,
                        context: single.map { .playlist(id: $0.summary.id, name: $0.summary.name) })
        .musicLibraryArtworkBackground(aggregatePlaylist ? cover : tracks.first?.album.picUrl)
        .musicLibraryNavigationTitle(title, enabled: trackLayout.usesPanel)
        // Keep the library card's cover in step with the merged queue.
        .onAppear { rememberAggregateCover(cover) }
        .onChange(of: cover) { rememberAggregateCover($0) }
        .alert("修改名称", isPresented: $showRename) {
            TextField("我喜欢的音乐", text: $renameText)
            Button("保存") {
                aggregateCustomName = renameText.trimmingCharacters(in: .whitespacesAndNewlines)
            }
            Button("取消", role: .cancel) {}
        } message: {
            Text("留空恢复默认名称「\(AggregateLikedPlaylist.defaultName)」。")
        }
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        .scrollDismissesKeyboard(.interactively)
        .modifier(DetailSearchOverlayModifier(enabled: trackLayout.phoneLayout.isEnabled, isPresented: $showSearch, text: $filter, prompt: String(localized: "搜索歌曲")))
        #endif
        // Like taps bump these revisions, so the aggregate list follows live.
        .panelRefresh(key: "liked:\(account.libraryRevision):\(mode.likedRevision):" + shown.map { "\($0.provider.rawValue):\($0.summary.id)" }.joined(separator: ",")) { _ in
            await load(shown)
        }
        .safeAreaInset(edge: .top) {
            PanelRefreshFailure(message: tracks.isEmpty || error.isEmpty ? nil : error) { Task { await load(shown) } }
        }
    }

    private func beginRename() {
        renameText = aggregateCustomName
        showRename = true
    }

    private func rememberAggregateCover(_ cover: String?) {
        guard aggregatePlaylist, let cover else { return }
        // Scoped to the current account set, so switching accounts never
        // shows this cover on another set's aggregate card.
        let stored = AggregateLikedPlaylist.storingCover(cover, scope: AggregateLikedPlaylist.coverScope)
        guard stored != aggregateStoredCover else { return }
        aggregateStoredCover = stored
    }

    /// 「随机封面」: a random track with a cover is pinned to the top of the
    /// merged queue (persisted by track id), so its cover leads here and on
    /// the library card until the next random pick.
    private func randomizeCover(from queue: [Track]) {
        let withCover = queue.filter { AggregateLikedPlaylist.firstCover(in: [$0]) != nil }
        let candidates = withCover.filter { String($0.id) != pinnedTrackID }
        guard let pick = (candidates.isEmpty ? withCover : candidates).randomElement() else { return }
        pinnedTrackID = String(pick.id)
        rememberAggregateCover(AggregateLikedPlaylist.firstCover(in: [pick]))
        ToastCenter.shared.show(String(localized: "已随机更换封面"))
    }

    /// Manual sync from the more menu: refetch every platform's liked list.
    private func sync(_ shown: [Source]) {
        guard !isSyncing else { return }
        isSyncing = true
        Task {
            await mode.refresh(force: true)
            await load(shown)
            isSyncing = false
            ToastCenter.shared.show(String(localized: "已同步喜欢的音乐"))
        }
    }

    private func load(_ shown: [Source]) async {
        await withTaskGroup(of: Void.self) { group in
            for source in shown {
                group.addTask { @MainActor in await source.content.load(summary: source.summary) }
            }
        }
    }

    /// Each platform lists its latest likes first, so the lists are taken side by side.
    private static func merge(_ lists: [[Track]]) -> [Track] {
        var seen = Set<Int>()
        var merged: [Track] = []
        for rank in 0..<(lists.map(\.count).max() ?? 0) {
            for list in lists where rank < list.count {
                if seen.insert(list[rank].id).inserted { merged.append(list[rank]) }
            }
        }
        return merged
    }

    /// Marks each song with its platform where several are listed together.
    private static func platforms(_ tracks: [Track]) -> [Int: [AggregateSearch.Hit<Track>]] {
        Dictionary(tracks.map { ($0.id, [.init(provider: $0.provider, item: $0)]) }, uniquingKeysWith: { first, _ in first })
    }
}
