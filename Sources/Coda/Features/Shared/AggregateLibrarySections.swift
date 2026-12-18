import SwiftUI

/// Local custom names for platform playlists, kept on this device only;
/// the platform data is never renamed. Keyed `provider:playlistID`, one
/// `key\tname` per line; an empty name clears the entry.
enum LibraryPlaylistCustomNames {
    static let storageKey = "libraryPlaylistCustomNames"

    static func key(provider: MusicProvider, playlistID: Int) -> String {
        "\(provider.rawValue):\(playlistID)"
    }

    static func decode(_ stored: String) -> [String: String] {
        var names: [String: String] = [:]
        for line in stored.split(separator: "\n") {
            guard let tab = line.firstIndex(of: "\t") else { continue }
            let name = String(line[line.index(after: tab)...])
            if !name.isEmpty { names[String(line[..<tab])] = name }
        }
        return names
    }

    static func encode(_ names: [String: String]) -> String {
        names.keys.sorted().map { "\($0)\t\(names[$0]!)" }.joined(separator: "\n")
    }

    static func name(in stored: String, provider: MusicProvider, playlistID: Int) -> String? {
        decode(stored)[key(provider: provider, playlistID: playlistID)]
    }

    /// Lookup in an already-decoded table: a grid of cards decodes the
    /// stored string once, not once per card.
    static func name(in names: [String: String], provider: MusicProvider, playlistID: Int) -> String? {
        names[key(provider: provider, playlistID: playlistID)]
    }

    /// Sets or (with an empty name) clears one custom name.
    static func setting(_ name: String, provider: MusicProvider, playlistID: Int, in stored: String) -> String {
        var names = decode(stored)
        let cleaned = name.trimmingCharacters(in: .whitespacesAndNewlines)
            .components(separatedBy: CharacterSet(charactersIn: "\n\t")).joined(separator: " ")
        let key = key(provider: provider, playlistID: playlistID)
        if cleaned.isEmpty { names[key] = nil } else { names[key] = cleaned }
        return encode(names)
    }
}

/// The aggregate 「我喜欢的音乐」 playlist's local preferences: its custom
/// name, the track pinned to the top by 「随机封面」, and the cover the
/// detail page last computed from the merged queue, so the library card
/// shows the same artwork without loading every liked list.
enum AggregateLikedPlaylist {
    static let nameKey = "aggregateLiked.customName"
    static let pinnedTrackKey = "aggregateLiked.pinnedTrackID"
    static let coverKey = "aggregateLiked.coverURL"

    static var defaultName: String { String(localized: "我喜欢的音乐") }

    /// The signed-in, enabled account set a stored cover belongs to,
    /// order-independent (an avatar swipe must not invalidate it). A cover
    /// remembered for any other set — a switched or disabled account — is
    /// never shown, so the card cannot wear a previous account's artwork.
    @MainActor static var coverScope: String {
        let mode = AggregateMode.shared
        return mode.providers
            .map { "\($0.rawValue):\(mode.userID(of: $0) ?? "")" }
            .sorted()
            .joined(separator: "|")
    }

    /// `scope\turl`; a bare URL from an older build has no scope and is
    /// treated as belonging to no account set.
    static func storedCover(_ stored: String, scope: String) -> String? {
        guard !scope.isEmpty, let tab = stored.firstIndex(of: "\t"),
              stored[..<tab] == scope[...] else { return nil }
        return strippedCover(String(stored[stored.index(after: tab)...]))
    }

    static func storingCover(_ cover: String, scope: String) -> String {
        "\(scope)\t\(cover)"
    }

    static func displayName(custom: String) -> String {
        let name = custom.trimmingCharacters(in: .whitespacesAndNewlines)
        return name.isEmpty ? defaultName : name
    }

    /// A cover URL without the liked-playlist heart marker, or nil when the
    /// candidate is empty or not a usable image URL.
    static func strippedCover(_ cover: String?) -> String? {
        guard let valid = PlaylistCoverSource.firstValid([cover]) else { return nil }
        return URL(string: valid)?.removingLikedPlaylistCoverMarker.absoluteString ?? valid
    }

    /// The first track in the merged queue that has a cover.
    static func firstCover(in tracks: [Track]) -> String? {
        for track in tracks {
            if let cover = strippedCover(track.album.picUrl) { return cover }
        }
        return nil
    }

    /// The pinned track leads the queue, wherever the reload put it.
    static func pinnedFirst(_ tracks: [Track], pinnedID: String) -> [Track] {
        guard let id = Int(pinnedID),
              let index = tracks.firstIndex(where: { $0.id == id }), index > 0 else { return tracks }
        var reordered = tracks
        reordered.insert(reordered.remove(at: index), at: 0)
        return reordered
    }
}

extension AggregateMode {
    /// 「我喜欢」 leads, then the lists the user made, then the saved ones.
    func orderedPlaylists(of provider: MusicProvider, likedID: Int?) -> [PlaylistSummary] {
        let all = playlists(of: provider)
        let isLiked = { (playlist: PlaylistSummary) in playlist.isLikedSongsList || playlist.id == likedID }
        let rest = all.filter { !isLiked($0) }
        return all.filter(isLiked) + rest.filter { isCreated($0, on: provider) } + rest.filter { !isCreated($0, on: provider) }
    }
}

/// The order the user dragged the library's playlists into, kept on this device.
enum LibraryPlaylistOrder {
    static let storageKey = "libraryPlaylistOrder"

    static func decode(_ stored: String) -> [String] {
        stored.split(separator: "\n").map(String.init)
    }

    static func encode(_ ids: [String]) -> String { ids.joined(separator: "\n") }

    /// Lists the user has not placed yet (new ones, or a platform signed in later)
    /// lead in the default order; the rest follow the saved order.
    static func apply(_ stored: [String], to entries: [LibraryPlaylistEntry]) -> [LibraryPlaylistEntry] {
        guard !stored.isEmpty else { return entries }
        let rank = Dictionary(stored.enumerated().map { ($1, $0) }, uniquingKeysWith: { first, _ in first })
        let unplaced = entries.filter { rank[$0.id] == nil }
        let placed = entries.filter { rank[$0.id] != nil }.sorted { rank[$0.id]! < rank[$1.id]! }
        return unplaced + placed
    }
}

/// Playlists the user hid from the library, kept on this device. Hidden lists
/// stay out of every layout (merged, by platform, reorder sheet); they can be
/// restored from the sort menu's 「管理隐藏歌单」.
enum LibraryHiddenPlaylists {
    static let storageKey = "libraryHiddenPlaylists"

    static func decode(_ stored: String) -> Set<String> {
        Set(stored.split(separator: "\n").map(String.init))
    }

    static func encode(_ ids: Set<String>) -> String { ids.sorted().joined(separator: "\n") }
}

/// How the library lays out its playlists; the user picks it on the page.
enum LibraryPlaylistLayout: String, CaseIterable, Identifiable {
    /// Every platform's lists in one grid.
    case merged
    /// One horizontally scrolling row per platform.
    case byPlatform

    static let storageKey = "libraryPlaylistLayout"

    var id: String { rawValue }

    var title: LocalizedStringKey {
        switch self {
        case .merged: "合并显示"
        case .byPlatform: "按平台分组"
        }
    }

    var systemImage: String {
        switch self {
        case .merged: "square.grid.2x2"
        case .byPlatform: "rectangle.grid.1x2"
        }
    }
}

/// Every playlist of one platform, as a grid.
struct PlatformPlaylistsView: View {
    let provider: MusicProvider
    @EnvironmentObject private var account: AccountStore
    @ObservedObject private var mode = AggregateMode.shared
    @AppStorage(LibraryPlaylistOrder.storageKey) private var storedOrder = ""
    @AppStorage(LibraryHiddenPlaylists.storageKey) private var storedHidden = ""
    @AppStorage(LibraryPlaylistCustomNames.storageKey) private var storedCustomNames = ""
    @State private var customRenaming: PlaylistSummary?
    @State private var customNameText = ""

    var body: some View {
        let likedID = provider == account.provider ? account.likedSongsPlaylist?.id : nil
        let hiddenIDs = LibraryHiddenPlaylists.decode(storedHidden)
        let entries = mode.orderedPlaylists(of: provider, likedID: likedID)
            .map { LibraryPlaylistEntry(playlist: $0, provider: provider) }
            .filter { !hiddenIDs.contains($0.id) }
        // The order the user set on the library page, within this platform.
        let playlists = LibraryPlaylistOrder.apply(LibraryPlaylistOrder.decode(storedOrder), to: entries).map(\.playlist)
        let customNames = LibraryPlaylistCustomNames.decode(storedCustomNames)
        ScenePreservingScrollView {
            VStack(spacing: Theme.Spacing.section) {
                if playlists.isEmpty && mode.loadingProviders.contains(provider) {
                    MusicLibraryCardLoadingView()
                } else if let error = mode.libraries[provider]?.error, playlists.isEmpty {
                    ErrorStateView(message: error) { Task { await mode.refresh(force: true) } }
                } else if playlists.isEmpty {
                    EmptyStateView(icon: "music.note.list", title: "暂无歌单")
                        .frame(maxWidth: .infinity, minHeight: 300)
                } else {
                    CardGrid {
                        ForEach(playlists) { playlist in
                            NavigationLink(value: Destination.playlist(playlist.id)) {
                                PlaylistCoverCard(playlist: playlist,
                                                  title: LibraryPlaylistCustomNames.name(in: customNames, provider: provider, playlistID: playlist.id),
                                                  badge: provider,
                                                  badgeLabel: String(localized: "\(playlist.trackCount) 首"))
                            }
                            .contextMenu {
                                Button {
                                    customNameText = LibraryPlaylistCustomNames.name(in: customNames, provider: provider, playlistID: playlist.id) ?? ""
                                    customRenaming = playlist
                                } label: { Label("自定义名称", systemImage: "pencil") }
                                Button {
                                    storedHidden = LibraryHiddenPlaylists.encode(
                                        hiddenIDs.union(["\(provider.rawValue):\(playlist.id)"]))
                                    ToastCenter.shared.show(String(localized: "歌单已隐藏，可在音乐库排序菜单中恢复"))
                                } label: { Label("隐藏歌单", systemImage: "eye.slash") }
                            }
                        }
                    }
                    .padding(.horizontal, Theme.Layout.contentInset)
                }
                PlayerClearanceSpacer()
            }
            .padding(.top, Theme.Spacing.component)
        }
        .loadingCrossfade(playlists.isEmpty && mode.loadingProviders.contains(provider))
        .alert("自定义名称", isPresented: Binding(get: { customRenaming != nil },
                                               set: { if !$0 { customRenaming = nil } })) {
            TextField("歌单名称", text: $customNameText)
            Button("保存") {
                if let playlist = customRenaming {
                    storedCustomNames = LibraryPlaylistCustomNames.setting(
                        customNameText, provider: provider, playlistID: playlist.id, in: storedCustomNames)
                }
            }
            Button("取消", role: .cancel) {}
        } message: {
            Text("仅在本机显示，不会修改平台上的歌单名称；留空清除自定义名称。")
        }
        .navigationTitle(provider.name)
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
    }
}

/// Expanded grid of recently played playlists and albums, with multi-select
/// batch removal of history records (never deletes the underlying playlists).
struct RecentCollectionsView: View {
    @ObservedObject private var recentCollections = RecentCollectionHistory.shared
    @State private var isSelecting = false
    @State private var selectedIDs: Set<String> = []
    @State private var confirmsRemove = false

    var body: some View {
        let items = recentCollections.items
        let allIDs = Set(items.map(\.id))
        ScenePreservingScrollView {
            VStack(spacing: Theme.Spacing.section) {
                if items.isEmpty {
                    EmptyStateView(icon: "clock", title: "暂无最近播放歌单")
                        .frame(maxWidth: .infinity, minHeight: 300)
                } else {
                    CardGrid {
                        ForEach(items) { item in
                            if isSelecting {
                                selectableCard(item)
                            } else {
                                NavigationLink(value: item.destination) {
                                    CoverCardBody(
                                        coverURL: item.coverURL?.resizedImageURL(384),
                                        playlistID: item.kind == .playlist ? item.itemID : nil,
                                        title: item.name,
                                        subtitle: item.kindLabel,
                                        size: Theme.Layout.cardSize,
                                        cornerRadius: Theme.Radius.cover,
                                        badge: item.provider
                                    )
                                }
                                .buttonStyle(.interactiveCard)
                                .contextMenu {
                                    Button(role: .destructive) {
                                        recentCollections.remove(item)
                                    } label: {
                                        Label("从最近移除", systemImage: "trash")
                                    }
                                }
                            }
                        }
                    }
                    .padding(.horizontal, Theme.Layout.contentInset)
                }
                PlayerClearanceSpacer()
            }
            .padding(.top, Theme.Spacing.component)
        }
        .navigationTitle("最近播放")
        .task { recentCollections.refreshCoversIfNeeded() }
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
        .toolbar {
            if !items.isEmpty {
                ToolbarItem(placement: .primaryAction) {
                    Button(isSelecting ? "取消" : "选择") {
                        withAnimation(AppAnimation.quick) {
                            isSelecting.toggle()
                            selectedIDs.removeAll()
                        }
                    }
                }
            }
        }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            if isSelecting {
                let allSelected = !allIDs.isEmpty && allIDs.isSubset(of: selectedIDs)
                SelectionBatchActionBar(
                    allSelected: allSelected,
                    selectedCount: selectedIDs.count,
                    destructiveTitle: String(localized: "移除记录"),
                    isBusy: false,
                    onToggleSelectAll: {
                        if allSelected {
                            selectedIDs.removeAll()
                        } else {
                            selectedIDs = allIDs
                        }
                    },
                    onDelete: { confirmsRemove = true }
                )
            }
        }
        .alert("移除选中的 \(selectedIDs.count) 条记录？", isPresented: $confirmsRemove) {
            Button("移除", role: .destructive) {
                let count = selectedIDs.count
                recentCollections.remove(ids: selectedIDs)
                withAnimation(AppAnimation.quick) {
                    isSelecting = false
                    selectedIDs.removeAll()
                }
                ToastCenter.shared.show(String(localized: "已移除 \(count) 条记录"))
            }
            Button("取消", role: .cancel) {}
        } message: {
            Text("仅从最近播放记录中移除，不会删除原歌单或专辑。")
        }
        .onChange(of: items.map(\.id)) { ids in
            selectedIDs.formIntersection(Set(ids))
            if ids.isEmpty, isSelecting { isSelecting = false }
        }
    }

    private func selectableCard(_ item: RecentCollectionItem) -> some View {
        let isSelected = selectedIDs.contains(item.id)
        return Button {
            if isSelected {
                selectedIDs.remove(item.id)
            } else {
                selectedIDs.insert(item.id)
            }
        } label: {
            ZStack(alignment: .topTrailing) {
                CoverCardBody(
                    coverURL: item.coverURL?.resizedImageURL(384),
                    playlistID: item.kind == .playlist ? item.itemID : nil,
                    title: item.name,
                    subtitle: item.kindLabel,
                    size: Theme.Layout.cardSize,
                    cornerRadius: Theme.Radius.cover,
                    badge: item.provider
                )
                ZStack {
                    Circle()
                        .fill(isSelected ? Color.white : Color.black.opacity(0.32))
                        .frame(width: 24, height: 24)
                    Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                        .font(.system(size: 22, weight: .semibold))
                        .foregroundStyle(isSelected ? Theme.accent : Color.white.opacity(0.92))
                }
                .padding(8)
            }
        }
        .buttonStyle(.interactiveCard)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }
}

/// Floating glass pill bar with a soft gradient backdrop fade so the bottom
/// batch-edit controls blend smoothly over scrolling covers without a hard edge.
private struct SelectionBatchActionBar: View {
    let allSelected: Bool
    let selectedCount: Int
    let destructiveTitle: String
    let isBusy: Bool
    let onToggleSelectAll: () -> Void
    let onDelete: () -> Void

    var body: some View {
        HStack(spacing: Theme.Spacing.control) {
            Button(allSelected ? "取消全选" : "全选", action: onToggleSelectAll)
                .font(Theme.Typography.body.weight(.medium))
                .foregroundStyle(.primary)
                .padding(.horizontal, 12)
                .frame(height: 36)
                .contentShape(Capsule())
                .disabled(isBusy)

            Spacer()

            Button(role: .destructive, action: onDelete) {
                HStack(spacing: 6) {
                    if isBusy {
                        ProgressView().controlSize(.small)
                    }
                    Text(selectedCount == 0 ? destructiveTitle : "\(destructiveTitle) (\(selectedCount))")
                        .font(Theme.Typography.body.weight(.semibold))
                }
                .padding(.horizontal, 16)
                .frame(height: 36)
                .background(selectedCount == 0 ? Color.secondary.opacity(0.14) : Color.red.opacity(0.16), in: Capsule())
            }
            .disabled(selectedCount == 0 || isBusy)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .compatGlass(in: Capsule())
        .shadow(color: .black.opacity(0.12), radius: 14, y: 4)
        .padding(.horizontal, Theme.Layout.contentInset)
        .padding(.top, 14)
        .padding(.bottom, 8)
        .background {
            LinearGradient(
                stops: [
                    .init(color: .clear, location: 0),
                    .init(color: .black.opacity(0.08), location: 0.45),
                    .init(color: .black.opacity(0.22), location: 1)
                ],
                startPoint: .top,
                endPoint: .bottom
            )
            .allowsHitTesting(false)
            .ignoresSafeArea(edges: .bottom)
        }
    }
}

/// One playlist of the merged library, with the platform it comes from.
struct LibraryPlaylistEntry: Identifiable {
    let playlist: PlaylistSummary
    let provider: MusicProvider
    var id: String { "\(provider.rawValue):\(playlist.id)" }
}

/// Every signed-in platform's playlists, in one grid or one shelf per platform as the
/// user chooses, under a row that reorders them and creates a new one on a chosen platform.
struct AggregateLibrarySections: View {
    @EnvironmentObject private var account: AccountStore
    @ObservedObject private var mode = AggregateMode.shared
    @ObservedObject private var collections = AggregateCollections.shared
    @Environment(\.openDestination) private var openDestination
    var sectionSpacing: CGFloat = Theme.Spacing.control
    /// The enclosing List already insets its section contents.
    var insetsHeaders = true
    @AppStorage(LibraryPlaylistOrder.storageKey) private var storedOrder = ""
    @AppStorage(LibraryPlaylistLayout.storageKey) private var layout = LibraryPlaylistLayout.merged
    @AppStorage(LibraryHiddenPlaylists.storageKey) private var storedHidden = ""
    @AppStorage(LibraryPlaylistCustomNames.storageKey) private var storedCustomNames = ""
    @AppStorage(AggregateLikedPlaylist.nameKey) private var aggregateCustomName = ""
    @AppStorage(AggregateLikedPlaylist.coverKey) private var aggregateStoredCover = ""
    @State private var showAggregateRename = false
    @State private var aggregateRenameText = ""
    @State private var customRenaming: LibraryPlaylistEntry?
    @State private var customNameText = ""
    @State private var isReordering = false
    @State private var isManagingHidden = false
    @State private var renaming: LibraryPlaylistEntry?
    @State private var renameText = ""
    @State private var removing: LibraryPlaylistEntry?
    @State private var creatingFor: MusicProvider?
    @State private var newPlaylistName = ""

    private var inset: CGFloat { insetsHeaders ? Theme.Layout.contentInset : 0 }

    var body: some View {
        playlistSection
    }

    // MARK: - Playlists

    private var hiddenIDs: Set<String> { LibraryHiddenPlaylists.decode(storedHidden) }

    /// The merged 「我喜欢的音乐」 across enabled, signed-in platforms, or nil
    /// when none has a liked list yet. The cover is the merged queue's first
    /// track cover, as last computed by the detail page and kept locally;
    /// before that, the first platform liked list's own cover stands in.
    /// Either way the heart marker is stripped: no big white heart.
    private var aggregateLiked: (coverURL: String?, trackCount: Int?)? {
        let lists = mode.providers.compactMap { mode.likedPlaylist(of: $0) }
        guard !lists.isEmpty else { return nil }
        let fallback = lists.lazy.compactMap { AggregateLikedPlaylist.strippedCover($0.coverURL) }.first
        let cover = AggregateLikedPlaylist.storedCover(aggregateStoredCover,
                                                       scope: AggregateLikedPlaylist.coverScope) ?? fallback
        // The count is shown only once every platform has answered: a
        // partial sum jumped upward as each library landed. Until then the
        // badge reads 加载中 instead of a wrong number.
        let complete = lists.count == mode.providers.count
            || mode.providers.allSatisfy { librarySettled($0) }
        return (cover, complete ? lists.reduce(0) { $0 + $1.trackCount } : nil)
    }

    /// Whether a platform's library has answered (loaded, failed, or
    /// legitimately empty), as opposed to still being on its way.
    private func librarySettled(_ provider: MusicProvider) -> Bool {
        if provider == account.provider {
            return !MusicAccountManager.shared.isSwitching
                && (!account.userPlaylists.isEmpty || account.isBootstrapped)
        }
        return mode.libraries[provider] != nil && !mode.loadingProviders.contains(provider)
    }

    private var aggregateTitle: String {
        AggregateLikedPlaylist.displayName(custom: aggregateCustomName)
    }

    /// Signed-in platforms exist but their libraries have not arrived yet:
    /// the aggregate card shows as a placeholder instead of vanishing until
    /// the first load lands. Once every library is in and none has a liked
    /// list, there is no placeholder.
    private func aggregatePlaceholder(liked: (coverURL: String?, trackCount: Int?)?) -> Bool {
        guard liked == nil, !mode.providers.isEmpty else { return false }
        // Only while a library is genuinely still loading. A platform that
        // answered with no liked list (or failed) must not keep the card —
        // and its +1 in the playlist count — in 加载中 forever.
        return mode.providers.contains { !librarySettled($0) }
    }

    private func customName(for entry: LibraryPlaylistEntry, in customNames: [String: String]) -> String? {
        LibraryPlaylistCustomNames.name(in: customNames, provider: entry.provider, playlistID: entry.playlist.id)
    }

    private var playlistSection: some View {
        // Hidden playlists are filtered before layout, so merged, by-platform
        // and the reorder sheet (which receives these entries) all omit them.
        // Decode/compute once per render, not once per card or sheet:
        // hidden set, custom names and the default entry list are all
        // reused below.
        let hidden = hiddenIDs
        let customNames = LibraryPlaylistCustomNames.decode(storedCustomNames)
        let defaults = defaultEntries
        let entries = LibraryPlaylistOrder.apply(LibraryPlaylistOrder.decode(storedOrder),
                                                 to: defaults.filter { !hidden.contains($0.id) })
        // The aggregate liked playlist shows in both layouts: leading the
        // merged grid, and as its own 「聚合漫游」 shelf when grouped.
        // Computed once: the card/shelf below reuse this instead of
        // rescanning every platform's liked list per access.
        let liked = aggregateLiked
        let showAggregate = liked != nil || aggregatePlaceholder(liked: liked)
        return VStack(alignment: .leading, spacing: sectionSpacing) {
            controls(count: entries.count + (showAggregate ? 1 : 0), hiddenEmpty: hidden.isEmpty)
                .padding(.horizontal, inset)
            Group {
                if layout == .byPlatform {
                    platformShelves(entries, showAggregate: showAggregate, liked: liked, customNames: customNames)
                } else if entries.isEmpty && !showAggregate {
                    emptyState
                } else {
                    CardGrid {
                        // The aggregate 「我喜欢的音乐」 leads the merged grid;
                        // grouped, it gets the 「聚合漫游」 shelf instead. The
                        // reorder sheet never shows it.
                        if showAggregate { aggregateCard(liked: liked) }
                        ForEach(entries) { entry in
                            Button { openDestination(.playlist(entry.playlist.id)) } label: {
                                // The platform icon and song count share the cover's corner mark.
                                PlaylistCoverCard(playlist: entry.playlist, title: customName(for: entry, in: customNames),
                                                  badge: entry.provider,
                                                  badgeLabel: String(localized: "\(entry.playlist.trackCount) 首"))
                            }
                            .buttonStyle(.interactiveCard)
                            .contextMenu { playlistMenu(entry, customNames: customNames) }
                        }
                    }
                    .padding(.horizontal, inset)
                }
            }
            .alert("重命名歌单", isPresented: Binding(get: { renaming != nil },
                                                 set: { if !$0 { renaming = nil } })) {
                TextField("歌单名称", text: $renameText)
                Button("保存") { if let entry = renaming { rename(entry) } }
                Button("取消", role: .cancel) {}
            }
            .alert("修改名称", isPresented: $showAggregateRename) {
                TextField("我喜欢的音乐", text: $aggregateRenameText)
                Button("保存") {
                    aggregateCustomName = aggregateRenameText.trimmingCharacters(in: .whitespacesAndNewlines)
                }
                Button("取消", role: .cancel) {}
            } message: {
                Text("留空恢复默认名称「\(AggregateLikedPlaylist.defaultName)」。")
            }
            .alert("自定义名称", isPresented: Binding(get: { customRenaming != nil },
                                                 set: { if !$0 { customRenaming = nil } })) {
                TextField("歌单名称", text: $customNameText)
                Button("保存") {
                    if let entry = customRenaming {
                        storedCustomNames = LibraryPlaylistCustomNames.setting(
                            customNameText, provider: entry.provider, playlistID: entry.playlist.id, in: storedCustomNames)
                    }
                }
                Button("取消", role: .cancel) {}
            } message: {
                Text("仅在本机显示，不会修改平台上的歌单名称；留空清除自定义名称。")
            }
            .confirmationDialog(removing.map { removalTitle($0) } ?? "",
                                isPresented: Binding(get: { removing != nil },
                                                     set: { if !$0 { removing = nil } }),
                                titleVisibility: .visible,
                                presenting: removing) { entry in
                Button(isOwn(entry) ? "删除歌单" : "取消收藏", role: .destructive) { remove(entry) }
                Button("取消", role: .cancel) {}
            } message: { entry in
                Text(isOwn(entry) ? "「\(entry.playlist.name)」将从\(entry.provider.name)账号中删除。"
                                  : "「\(entry.playlist.name)」将从\(entry.provider.name)的收藏中移除。")
            }
            // Each platform's shelf says its own failure.
            if layout == .merged { failures }
        }
        .accessibilityElement(children: .contain)
        .alert("新建歌单", isPresented: Binding(get: { creatingFor != nil },
                                             set: { if !$0 { creatingFor = nil } })) {
            TextField("歌单名称", text: $newPlaylistName)
            Button("创建") { if let provider = creatingFor { createPlaylist(on: provider) } }
            Button("取消", role: .cancel) { newPlaylistName = "" }
        } message: {
            Text(creatingFor?.name ?? "")
        }
        .sheet(isPresented: $isReordering) {
            LibraryPlaylistOrderSheet(entries: entries, showsPlatform: showsPlatformBadges) { ordered in
                storedOrder = ordered.map { LibraryPlaylistOrder.encode($0.map(\.id)) } ?? ""
            }
        }
        .sheet(isPresented: $isManagingHidden) {
            LibraryHiddenPlaylistsSheet(
                entries: defaults.filter { hidden.contains($0.id) },
                hiddenCount: hidden.count,
                showsPlatform: showsPlatformBadges
            ) { restored in
                storedHidden = restored.map { LibraryHiddenPlaylists.encode(hidden.subtracting($0)) } ?? ""
            }
        }
    }

    /// The aggregate card, or its placeholder while libraries load. The
    /// corner badge keeps the track count only, without a heart.
    private func aggregateCard(liked: (coverURL: String?, trackCount: Int?)?) -> some View {
        Button { openDestination(.aggregateLiked) } label: {
            CoverCardBody(coverURL: (liked?.coverURL
                                     ?? AggregateLikedPlaylist.storedCover(
                                        aggregateStoredCover, scope: AggregateLikedPlaylist.coverScope))?.resizedImageURL(384),
                          playlistID: nil,
                          title: aggregateTitle,
                          subtitle: nil,
                          size: Theme.Layout.cardSize,
                          cornerRadius: Theme.Radius.cover,
                          reservesTitleSpace: true,
                          badge: nil,
                          badgeLabel: liked?.trackCount.map { String(localized: "\($0) 首") }
                              ?? String(localized: "加载中"),
                          showsBadgeHeart: false)
        }
        .buttonStyle(.interactiveCard)
        .contextMenu {
            Button { openDestination(.aggregateLiked) } label: {
                Label("打开歌单", systemImage: "music.note.list")
            }
            Button {
                aggregateRenameText = aggregateCustomName
                showAggregateRename = true
            } label: { Label("修改名称", systemImage: "pencil") }
        }
    }

    // MARK: - By platform

    /// The 「聚合漫游」 shelf, then one shelf per signed-in platform in the
    /// user's order, so the first platform shelf always matches the first
    /// platform in settings (and the library header's front avatar).
    private func platformShelves(_ entries: [LibraryPlaylistEntry], showAggregate: Bool,
                                 liked: (coverURL: String?, trackCount: Int?)?,
                                 customNames: [String: String]) -> some View {
        // One grouping pass instead of a full filter per platform shelf.
        let byProvider = Dictionary(grouping: entries, by: \.provider)
        return VStack(alignment: .leading, spacing: Theme.Spacing.section) {
            // The aggregate group always leads and never moves in a reorder,
            // so it lives outside the animated subtree altogether (an
            // `.animation(nil)` inside was not enough: animating its card
            // with the siblings left a white frame around the cover).
            if showAggregate { aggregateShelf(liked: liked) }
            VStack(alignment: .leading, spacing: Theme.Spacing.section) {
                ForEach(mode.providers) { provider in
                    platformShelf(provider, entries: byProvider[provider] ?? [], customNames: customNames)
                }
            }
            // Keyed to the order, not the providers: reordering (settings
            // drag or an avatar swipe) slides the shelves into place, while
            // signing in or enabling a platform does not animate a shelf in
            // mid-load.
            .animation(.spring(response: 0.42, dampingFraction: 0.86), value: mode.order)
        }
    }

    /// The aggregate liked playlist as its own group, with the same card,
    /// menu and rename as in the merged grid.
    private func aggregateShelf(liked: (coverURL: String?, trackCount: Int?)?) -> some View {
        VStack(alignment: .leading, spacing: sectionSpacing) {
            AggregateRoamSectionHeader(count: 1) { openDestination(.aggregateLiked) }
                .padding(.horizontal, inset)
            aggregateCard(liked: liked)
                .frame(width: Theme.Layout.cardSize, alignment: .leading)
                .padding(.horizontal, inset)
        }
        .accessibilityElement(children: .contain)
    }

    private func platformShelf(_ provider: MusicProvider, entries: [LibraryPlaylistEntry],
                               customNames: [String: String]) -> some View {
        let error = mode.libraries[provider]?.error
        return VStack(alignment: .leading, spacing: sectionSpacing) {
            PlatformSectionHeader(provider: provider, count: entries.count) {
                openDestination(.platformPlaylists(provider))
            }
            .padding(.horizontal, inset)
            if entries.isEmpty {
                Group {
                    // The base platform loads through `AccountStore`, not
                    // `loadingProviders`: while a base switch is in flight
                    // its shelf is loading, not empty.
                    if mode.loadingProviders.contains(provider)
                        || (provider == account.provider && MusicAccountManager.shared.isSwitching) {
                        ProgressView()
                    } else if let error {
                        HStack(spacing: Theme.Spacing.small) {
                            Text(error).lineLimit(2)
                            Button("重试") { Task { await mode.refresh(force: true) } }
                        }
                    } else {
                        Text("暂无歌单")
                    }
                }
                .font(Theme.Typography.secondary)
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, minHeight: 120)
            } else {
                HomeCoverShelf(items: entries, cardWidth: Theme.Layout.cardSize, rows: 1) { entry in
                    Button { openDestination(.playlist(entry.playlist.id)) } label: {
                        PlaylistCoverCard(playlist: entry.playlist, title: customName(for: entry, in: customNames),
                                          badge: entry.provider,
                                          badgeLabel: String(localized: "\(entry.playlist.trackCount) 首"))
                    }
                    .buttonStyle(.interactiveCard)
                    .contextMenu { playlistMenu(entry, customNames: customNames) }
                }
                if let error {
                    HStack(spacing: Theme.Spacing.small) {
                        Text(error).lineLimit(2).foregroundStyle(.secondary)
                        Button("重试") { Task { await mode.refresh(force: true) } }
                    }
                    .font(Theme.Typography.secondary)
                    .padding(.horizontal, inset)
                }
            }
        }
        .accessibilityElement(children: .contain)
    }

    /// Marks tell the platforms apart only once there is more than one.
    private var showsPlatformBadges: Bool { mode.providers.count > 1 }

    /// Every platform's 「我喜欢」, then the lists the user made, then the saved ones.
    private var defaultEntries: [LibraryPlaylistEntry] {
        let all = mode.providers.flatMap { provider in
            mode.orderedPlaylists(of: provider, likedID: likedID(of: provider))
                .map { LibraryPlaylistEntry(playlist: $0, provider: provider) }
        }
        func rank(_ entry: LibraryPlaylistEntry) -> Int {
            if entry.playlist.isLikedSongsList || entry.playlist.id == likedID(of: entry.provider) { return 0 }
            return mode.isCreated(entry.playlist, on: entry.provider) ? 1 : 2
        }
        // Single bucketing pass, preserving the original stable order.
        var buckets: [[LibraryPlaylistEntry]] = [[], [], []]
        for entry in all { buckets[rank(entry)].append(entry) }
        return buckets.flatMap { $0 }
    }

    private func likedID(of provider: MusicProvider) -> Int? {
        provider == account.provider ? account.likedSongsPlaylist?.id : nil
    }

    // MARK: - Long press

    private func isLiked(_ entry: LibraryPlaylistEntry) -> Bool {
        entry.playlist.isLikedSongsList || entry.playlist.id == likedID(of: entry.provider)
    }

    private func isOwn(_ entry: LibraryPlaylistEntry) -> Bool {
        mode.isCreated(entry.playlist, on: entry.provider)
    }

    private func canRename(_ entry: LibraryPlaylistEntry) -> Bool {
        isOwn(entry) && !isLiked(entry) && entry.provider.supportsPlaylistRename
    }

    private func canDelete(_ entry: LibraryPlaylistEntry) -> Bool {
        isOwn(entry) && !isLiked(entry) && entry.provider.supports(.playlistDeletion)
    }

    private func canUnsubscribe(_ entry: LibraryPlaylistEntry) -> Bool {
        !isOwn(entry) && entry.provider.supports(.playlistSubscriptions)
    }

    private func removalTitle(_ entry: LibraryPlaylistEntry) -> String {
        isOwn(entry) ? String(localized: "删除歌单？") : String(localized: "取消收藏歌单？")
    }

    @ViewBuilder
    private func playlistMenu(_ entry: LibraryPlaylistEntry, customNames: [String: String]) -> some View {
        Button {
            CoverFlowPlayback.shared.play(.playlist(entry.playlist.id, name: customName(for: entry, in: customNames) ?? entry.playlist.name))
        } label: { Label("播放", systemImage: "play") }
        Button { openDestination(.playlist(entry.playlist.id)) } label: {
            Label("打开歌单", systemImage: "music.note.list")
        }
        Button {
            customNameText = customName(for: entry, in: customNames) ?? ""
            customRenaming = entry
        } label: { Label("自定义名称", systemImage: "pencil") }
        Button { hide(entry) } label: {
            Label("隐藏歌单", systemImage: "eye.slash")
        }
        if canRename(entry) || canDelete(entry) || canUnsubscribe(entry) { Divider() }
        if canRename(entry) {
            Button {
                renameText = entry.playlist.name
                renaming = entry
            } label: { Label("重命名", systemImage: "pencil") }
        }
        if canDelete(entry) {
            Button(role: .destructive) { removing = entry } label: {
                Label("删除歌单", systemImage: "trash")
            }
        } else if canUnsubscribe(entry) {
            Button(role: .destructive) { removing = entry } label: {
                Label("取消收藏", systemImage: "star.slash")
            }
        }
    }

    private func hide(_ entry: LibraryPlaylistEntry) {
        storedHidden = LibraryHiddenPlaylists.encode(hiddenIDs.union([entry.id]))
        ToastCenter.shared.show(String(localized: "歌单已隐藏，可在排序菜单中恢复"))
    }

    private func rename(_ entry: LibraryPlaylistEntry) {
        let name = renameText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, name != entry.playlist.name else { return }
        Task {
            do {
                // The platform API updates the library list itself.
                _ = try await MusicProviderContext.scope(entry.provider) {
                    try await PlatformCatalogStore.shared.renamePlaylist(id: entry.playlist.id, name: name)
                }
                ToastCenter.shared.show(String(localized: "歌单已重命名"))
            } catch is CancellationError {
            } catch {
                ToastCenter.shared.show(error.localizedDescription)
            }
        }
    }

    private func remove(_ entry: LibraryPlaylistEntry) {
        let deleting = isOwn(entry)
        Task {
            do {
                try await MusicProviderContext.scope(entry.provider) {
                    if deleting {
                        try await MusicLibrary.deletePlaylist(id: entry.playlist.id)
                    } else {
                        try await MusicLibrary.subscribePlaylist(id: entry.playlist.id, subscribe: false)
                    }
                }
                ToastCenter.shared.show(deleting ? String(localized: "歌单已删除") : String(localized: "已取消收藏"))
                await reloadLibrary(of: entry.provider)
            } catch is CancellationError {
            } catch {
                ToastCenter.shared.show(error.localizedDescription)
            }
        }
    }

    /// The current platform's lists live on the account; the others on the aggregate.
    private func reloadLibrary(of provider: MusicProvider) async {
        if provider == account.provider {
            await account.refreshLibrary(force: true)
        } else {
            await mode.refresh(force: true)
        }
    }

    // MARK: - Controls

    /// Signed-in platforms a playlist can be created on, in the user's order.
    private var creatableProviders: [MusicProvider] {
        mode.providers.filter { $0.supports(.playlistCreation) }
    }

    private func controls(count: Int, hiddenEmpty: Bool) -> some View {
        HStack(spacing: Theme.Spacing.small) {
            sortMenu(count: count, hiddenEmpty: hiddenEmpty)

            Text("\(count) 个歌单")
                .font(Theme.Typography.secondary)
                .foregroundStyle(.secondary)
                .monospacedDigit()
                .accessibilityHidden(true)

            Spacer(minLength: 0)

            if !creatableProviders.isEmpty {
                Menu {
                    Section("新建歌单") {
                        ForEach(creatableProviders) { provider in
                            Button(provider.name) {
                                newPlaylistName = ""
                                creatingFor = provider
                            }
                        }
                    }
                } label: {
                    Image(systemName: "plus")
                        .font(.system(size: 17, weight: .semibold))
                        .foregroundStyle(.primary)
                        .frame(width: 36, height: 36)
                        .libraryGlass(in: Circle(), interactive: true)
                }
                .modifier(BorderlessMenu())
                .help("新建歌单")
                .accessibilityLabel("新建歌单")
            }
        }
        .aboveHorizontalScroller()
    }

    /// The order of the playlists, and whether they show as one grid or one shelf per platform.
    private func sortMenu(count: Int, hiddenEmpty: Bool) -> some View {
        Menu {
            Picker("显示方式", selection: $layout) {
                ForEach(LibraryPlaylistLayout.allCases) { option in
                    Label(option.title, systemImage: option.systemImage).tag(option)
                }
            }
            .pickerStyle(.inline)
            Divider()
            Button { isReordering = true } label: {
                Label("调整歌单顺序…", systemImage: "arrow.up.arrow.down")
            }
            .disabled(count < 2)
            Button { isManagingHidden = true } label: {
                Label("管理隐藏歌单…", systemImage: "eye.slash")
            }
            .disabled(hiddenEmpty)
        } label: {
            HStack(spacing: 6) {
                Image(systemName: "arrow.up.arrow.down")
                    .font(.system(size: 14, weight: .semibold))
                Text("排序")
                    .font(Theme.Typography.secondary.weight(.semibold))
            }
            .foregroundStyle(.primary)
            .padding(.horizontal, 14)
            .frame(height: 36)
            .libraryGlass(in: Capsule())
        }
        .modifier(BorderlessMenu())
        .help("排序与显示方式")
        .accessibilityLabel("排序与显示方式")
        .accessibilityValue(Text(layout.title))
    }

    // MARK: - States

    @ViewBuilder
    private var emptyState: some View {
        Group {
            if !mode.loadingProviders.isEmpty {
                ProgressView()
            } else if mode.providers.contains(where: { mode.libraries[$0]?.error != nil }) {
                EmptyView()
            } else {
                Text("暂无歌单")
            }
        }
        .font(Theme.Typography.secondary)
        .foregroundStyle(.secondary)
        .frame(maxWidth: .infinity, minHeight: 120)
    }

    /// A platform that failed to load says so under the grid, keeping the others' lists.
    @ViewBuilder
    private var failures: some View {
        let failed = mode.providers.filter { mode.libraries[$0]?.error != nil }
        if !failed.isEmpty {
            VStack(alignment: .leading, spacing: Theme.Spacing.small) {
                ForEach(failed) { provider in
                    HStack(spacing: Theme.Spacing.small) {
                        PlatformMark(provider: provider, size: 16)
                        Text(mode.libraries[provider]?.error ?? "").lineLimit(2).foregroundStyle(.secondary)
                        Button("重试") { Task { await mode.refresh(force: true) } }
                    }
                }
            }
            .font(Theme.Typography.secondary)
            .padding(.horizontal, inset)
        }
    }

    // MARK: - Albums

    /// The latest saves; the header opens the whole wall.
    private var albumSection: some View {
        VStack(alignment: .leading, spacing: sectionSpacing) {
            SectionHeader(title: "收藏的专辑", subtitle: "\(collections.albums.count)") { openDestination(.collections) }
                .padding(.horizontal, inset)
            HomeCoverShelf(items: Array(collections.albums.prefix(24)), cardWidth: Theme.Layout.cardSize, rows: 1) { album in
                Button { openDestination(.album(album.shown.id)) } label: {
                    AlbumWallCard(album: album.shown, providers: album.providers)
                }
                .buttonStyle(.interactiveCard)
            }
        }
        .accessibilityElement(children: .contain)
    }

    // MARK: - Actions

    private func createPlaylist(on provider: MusicProvider) {
        let name = newPlaylistName.trimmingCharacters(in: .whitespacesAndNewlines)
        newPlaylistName = ""
        guard !name.isEmpty else { return }
        Task {
            do {
                _ = try await MusicProviderContext.scope(provider) {
                    try await MusicLibrary.createPlaylist(name: name, isPrivate: false)
                }
                ToastCenter.shared.show(String(localized: "歌单已创建"))
                await reloadLibrary(of: provider)
            } catch is CancellationError {
            } catch {
                ToastCenter.shared.show(error.localizedDescription)
            }
        }
    }
}

/// A platform's name opening its playlists, nudging its chevron on hover like `SectionHeader`.
private struct PlatformSectionHeader: View {
    let provider: MusicProvider
    let count: Int
    let action: () -> Void
    @State private var isHovering = false

    var body: some View {
        HStack(alignment: .center, spacing: Theme.Spacing.small) {
            Button(action: action) {
                HStack(alignment: .center, spacing: Theme.Spacing.small) {
                    PlatformMark(provider: provider, size: 20)
                    HStack(spacing: Theme.Spacing.tight) {
                        Text(provider.name)
                            .font(Theme.Typography.sectionTitle.weight(.semibold))
                            .foregroundStyle(.primary)
                        DisclosureChevron()
                            .offset(x: isHovering ? 2 : 0)
                    }
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.headerPress)
            .scrollAwareHover { hovering in
                withAnimation(AppAnimation.quick) { isHovering = hovering }
            }
            .accessibilityLabel(provider.name)
            .accessibilityValue(String(localized: "\(count) 个歌单"))
            Text("\(count)")
                .font(Theme.Typography.secondary)
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)
            Spacer()
        }
        // iOS 16: the shelf below widens its hit area over this row.
        .aboveHorizontalScroller()
    }
}

/// The 「聚合漫游」 group's header, drawn exactly like a platform's: the mark,
/// the name and a chevron opening the aggregate liked playlist. Named apart
/// from the home page's `AggregateSectionHeader` (provider/title) so the
/// two declarations never collide.
private struct AggregateRoamSectionHeader: View {
    let count: Int
    let action: () -> Void
    @State private var isHovering = false

    var body: some View {
        HStack(alignment: .center, spacing: Theme.Spacing.small) {
            Button(action: action) {
                HStack(alignment: .center, spacing: Theme.Spacing.small) {
                    AggregateMark(size: 20)
                    HStack(spacing: Theme.Spacing.tight) {
                        Text("聚合漫游")
                            .font(Theme.Typography.sectionTitle.weight(.semibold))
                            .foregroundStyle(.primary)
                        DisclosureChevron()
                            .offset(x: isHovering ? 2 : 0)
                    }
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.headerPress)
            .scrollAwareHover { hovering in
                withAnimation(AppAnimation.quick) { isHovering = hovering }
            }
            .accessibilityLabel("聚合漫游")
            .accessibilityValue(String(localized: "\(count) 个歌单"))
            Text("\(count)")
                .font(Theme.Typography.secondary)
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)
            Spacer()
        }
        // iOS 16: the shelf below widens its hit area over this row.
        .aboveHorizontalScroller()
    }
}

/// The aggregate mark: a heart in a ring, drawn like the platform marks —
/// one color, line work on the same 24-point grid (see `PlatformGlyph`).
private struct AggregateMark: View {
    var size: CGFloat = 20

    var body: some View {
        AggregateGlyph()
            .frame(width: size, height: size)
            .accessibilityHidden(true)
    }
}

private struct AggregateGlyph: Shape {
    func path(in rect: CGRect) -> Path {
        let scale = min(rect.width, rect.height) / 24
        var glyph = Path(ellipseIn: CGRect(x: 2.4, y: 2.4, width: 19.2, height: 19.2))
            .strokedPath(StrokeStyle(lineWidth: 1.8))
        var heart = Path()
        heart.move(to: CGPoint(x: 12, y: 17.9))
        heart.addCurve(to: CGPoint(x: 5.9, y: 9.4),
                       control1: CGPoint(x: 7.6, y: 14.3), control2: CGPoint(x: 5.9, y: 11.7))
        heart.addCurve(to: CGPoint(x: 9.1, y: 6.1),
                       control1: CGPoint(x: 5.9, y: 7.5), control2: CGPoint(x: 7.3, y: 6.1))
        heart.addCurve(to: CGPoint(x: 12, y: 7.8),
                       control1: CGPoint(x: 10.3, y: 6.1), control2: CGPoint(x: 11.4, y: 6.8))
        heart.addCurve(to: CGPoint(x: 14.9, y: 6.1),
                       control1: CGPoint(x: 12.6, y: 6.8), control2: CGPoint(x: 13.7, y: 6.1))
        heart.addCurve(to: CGPoint(x: 18.1, y: 9.4),
                       control1: CGPoint(x: 16.7, y: 6.1), control2: CGPoint(x: 18.1, y: 7.5))
        heart.addCurve(to: CGPoint(x: 12, y: 17.9),
                       control1: CGPoint(x: 18.1, y: 11.7), control2: CGPoint(x: 16.4, y: 14.3))
        heart.closeSubpath()
        glyph.addPath(heart.strokedPath(StrokeStyle(lineWidth: 1.8, lineCap: .round, lineJoin: .round)))
        return glyph.applying(
            CGAffineTransform(translationX: rect.midX - 12 * scale, y: rect.midY - 12 * scale)
                .scaledBy(x: scale, y: scale))
    }
}

/// A menu drawn as its own label, without the platform's button chrome.
private struct BorderlessMenu: ViewModifier {
    func body(content: Content) -> some View {
        content
            .buttonStyle(.plain)
            #if os(macOS)
            .menuStyle(.button)
            .menuIndicator(.hidden)
            .fixedSize()
            #endif
    }
}

/// Restore playlists hidden from the library; nil restores all of them.
private struct LibraryHiddenPlaylistsSheet: View {
    let entries: [LibraryPlaylistEntry]
    /// Includes hidden lists whose platform is signed out and cannot be shown.
    let hiddenCount: Int
    let showsPlatform: Bool
    /// IDs to unhide, or nil to unhide everything.
    let onRestore: (Set<String>?) -> Void
    @AppStorage(LibraryPlaylistCustomNames.storageKey) private var storedCustomNames = ""
    @State private var restoredIDs: Set<String> = []
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        let customNames = LibraryPlaylistCustomNames.decode(storedCustomNames)
        return NavigationStack {
            List {
                Section {
                    ForEach(entries.filter { !restoredIDs.contains($0.id) }) { entry in
                        HStack(spacing: Theme.Spacing.control) {
                            CachedAsyncImage(url: entry.playlist.coverURL?.resizedImageURL(128))
                                .frame(width: 44, height: 44)
                                .clipShape(RoundedRectangle(cornerRadius: Theme.Radius.standard, style: .continuous))
                            VStack(alignment: .leading, spacing: 2) {
                                Text(LibraryPlaylistCustomNames.name(in: customNames, provider: entry.provider, playlistID: entry.playlist.id) ?? entry.playlist.name)
                                    .font(Theme.Typography.cardTitle)
                                    .lineLimit(1)
                                Text(showsPlatform ? "\(entry.provider.name) · \(String(localized: "\(entry.playlist.trackCount) 首歌曲"))"
                                                   : String(localized: "\(entry.playlist.trackCount) 首歌曲"))
                                    .font(Theme.Typography.secondary)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                            }
                            Spacer(minLength: 0)
                            Button("恢复显示") {
                                restoredIDs.insert(entry.id)
                                onRestore([entry.id])
                            }
                            .font(Theme.Typography.secondary.weight(.semibold))
                        }
                    }
                } footer: {
                    Text(hiddenCount > entries.count
                         ? "隐藏的歌单不会出现在音乐库的任何显示方式中。另有 \(hiddenCount - entries.count) 个隐藏歌单所属平台未登录，恢复全部可一并取消隐藏。"
                         : "隐藏的歌单不会出现在音乐库的任何显示方式中。")
                }
                Section {
                    Button("恢复全部") {
                        onRestore(nil)
                        dismiss()
                    }
                }
            }
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .navigationTitle("隐藏的歌单")
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { dismiss() }
                }
            }
        }
        #if os(macOS)
        .frame(minWidth: 420, minHeight: 520)
        #endif
    }
}

/// Drag the library's playlists into the order the page shows them in.
private struct LibraryPlaylistOrderSheet: View {
    let showsPlatform: Bool
    /// The new order, or nil to go back to the default one.
    let onSave: ([LibraryPlaylistEntry]?) -> Void
    @AppStorage(LibraryPlaylistCustomNames.storageKey) private var storedCustomNames = ""
    @State private var entries: [LibraryPlaylistEntry]
    @Environment(\.dismiss) private var dismiss

    init(entries: [LibraryPlaylistEntry], showsPlatform: Bool, onSave: @escaping ([LibraryPlaylistEntry]?) -> Void) {
        _entries = State(initialValue: entries)
        self.showsPlatform = showsPlatform
        self.onSave = onSave
    }

    var body: some View {
        let customNames = LibraryPlaylistCustomNames.decode(storedCustomNames)
        return NavigationStack {
            List {
                Section {
                    ForEach(entries) { row($0, customNames: customNames) }
                        .onMove { entries.move(fromOffsets: $0, toOffset: $1) }
                } footer: {
                    Text("拖动歌单调整在音乐库中的顺序，新歌单会排在最前。")
                }
                Section {
                    Button("恢复默认顺序") {
                        onSave(nil)
                        dismiss()
                    }
                }
            }
            #if os(iOS)
            .environment(\.editMode, .constant(.active))
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .navigationTitle("调整歌单顺序")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") {
                        onSave(entries)
                        dismiss()
                    }
                }
            }
        }
        #if os(macOS)
        .frame(minWidth: 420, minHeight: 520)
        #endif
    }

    private func row(_ entry: LibraryPlaylistEntry, customNames: [String: String]) -> some View {
        HStack(spacing: Theme.Spacing.control) {
            CachedAsyncImage(url: entry.playlist.coverURL?.resizedImageURL(128))
                .frame(width: 44, height: 44)
                .clipShape(RoundedRectangle(cornerRadius: Theme.Radius.standard, style: .continuous))
            VStack(alignment: .leading, spacing: 2) {
                Text(LibraryPlaylistCustomNames.name(in: customNames, provider: entry.provider, playlistID: entry.playlist.id) ?? entry.playlist.name)
                    .font(Theme.Typography.cardTitle)
                    .lineLimit(1)
                Text(showsPlatform ? "\(entry.provider.name) · \(String(localized: "\(entry.playlist.trackCount) 首歌曲"))"
                                   : String(localized: "\(entry.playlist.trackCount) 首歌曲"))
                    .font(Theme.Typography.secondary)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Spacer(minLength: 0)
            #if os(macOS)
            Image(systemName: "line.3.horizontal")
                .foregroundStyle(.tertiary)
                .accessibilityHidden(true)
            #endif
        }
        .accessibilityElement(children: .combine)
    }
}
