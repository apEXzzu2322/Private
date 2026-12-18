import SwiftUI
import TVCore

struct FavoritesView: View {
    @Environment(Store.self) private var store
    /// The kind the chips show alone, e.g. only live channels (#480), or one of the viewer's folders as
    /// `folder:<id>` (#1540); empty shows every kind. An older build reads a folder's value as no kind: everything.
    @AppStorage("favoritesFilter") private var filterKind = ""
    /// What the page's search looks for (#7271).
    @State private var query = ""
    /// How each kind is ordered (#7190); pinned favorites come first in every order.
    @StoredSetting(FavoriteSort.key) private var sort = FavoriteSort.added
    #if !os(tvOS)
    /// Two posters to a row on a phone, or the usual three (#4469).
    @StoredSetting(FavoritePosterSize.key) private var posterSize = FavoritePosterSize.medium
    @State private var naming: FavoriteFolderNaming?
    #endif
    /// The chosen folder while it exists.
    private var folder: FavoriteFolder? {
        guard filterKind.hasPrefix(Self.folderPrefix) else { return nil }
        return store.favorites.folder(id: String(filterKind.dropFirst(Self.folderPrefix.count)))
    }
    private static let folderPrefix = "folder:"
    /// The chosen kind while there are favorites of it; else everything, so the page is never empty.
    private var filter: FavoriteKind? {
        FavoriteKind(rawValue: filterKind).flatMap { store.visibleKinds.contains($0) ? $0 : nil }
    }
    /// The visible favorites the page shows: in the chosen folder, found by the search, pinned ones first, then in the
    /// chosen order.
    private func shelf() -> [FavoriteItem] {
        var items = store.visibleFavorites
        if let folder {
            let keys = Set(folder.keys)
            items = items.filter { keys.contains($0.key) }
        }
        items = Favorites.matching(items, query)
        return Favorites.arranged(items, sort: sort, pins: store.favorites.pins, watched: sort == .watched ? lastWatched : [:])
    }
    /// When each title was last played, by its place in Continue Watching.
    private var lastWatched: [String: Date] {
        var dates: [String: Date] = [:]
        for entry in store.playbackHistory.entries {
            let scope = EpisodeSkipSettings.scope(origin: entry.context.origin, source: entry.context.sourceKey, video: entry.context.videoID)
            if entry.updatedAt > dates[scope] ?? .distantPast { dates[scope] = entry.updatedAt }
        }
        return dates
    }
    private func shows(_ kind: FavoriteKind, in shelf: [FavoriteItem]) -> Bool {
        (filter == nil || filter == kind) && shelf.contains { $0.kind == kind }
    }
    /// Whether the movies starred on Discover show here too (#6854). Off by default: then this page is as it was.
    @StoredSetting("favorites.discoverMovies") private var showsDiscoverMovies = false
    /// The movies favorited from Discover (#2782) live in their own store, not among the hearted kinds above;
    /// when the viewer asks for them they show with everything, and with Films, which is what they are (#6854). They
    /// are in no folder.
    private var movies: [FollowedTitle] {
        guard showsDiscoverMovies, folder == nil, filter == nil || filter == .video else { return [] }
        let titles = store.followedTitles.titles
        let typed = SourceNameMatch.Query(query)
        guard !typed.isEmpty else { return titles }
        return titles.filter { SourceNameMatch.matches(typed, $0.name) }
    }
    var body: some View {
        Group {
            if store.visibleFavorites.isEmpty && (!showsDiscoverMovies || store.followedTitles.titles.isEmpty) {
                EmptyPage(symbol: AppSection.favorites.icon, title: L10n.text("No Favorites Yet"),
                          message: L10n.text("Save a video, an episode, or a cloud file with the heart."),
                          action: AppSection.discover.title, actionSymbol: AppSection.discover.icon, perform: { store.section = .discover })
            } else {
                let shelf = shelf()
                let movies = movies
                ScrollView {
                    VStack(alignment: .leading, spacing: Layout.sectionSpacing) {
                        if let error = store.favorites.persistenceError {
                            StatusNotice(text: L10n.text("Unable to save favorites: %@", error))
                        }
                        filterBar
                        if shelf.isEmpty && movies.isEmpty {
                            if !query.isEmpty {
                                EmptyResults.search(query)
                            } else if folder != nil {
                                EmptyResults(symbol: "folder", title: L10n.text("No Favorites in This Folder"),
                                             message: L10n.text("Add favorites to this folder from their menus."))
                            }
                        }
                        if shows(.video, in: shelf) { filmSection(shelf) }
                        if !movies.isEmpty { movieSection(movies) }
                        if shows(.episode, in: shelf) { episodeSection(shelf) }
                        if shows(.cloud, in: shelf) { cloudSection(shelf) }
                    }
                    .pageContainer()
                }
                .catalogSearchable(text: $query, prompt: L10n.text("Search Favorites"))
            }
        }
        .screenBackdrop()
        .tabTitle(L10n.text("Favorites"))
        #if !os(tvOS)
        .toolbar {
            if !store.visibleFavorites.isEmpty {
                ToolbarItem(placement: .primaryAction) { optionsMenu }
            }
        }
        .favoriteFolderNaming($naming) { filterKind = Self.folderPrefix + $0 }
        #if DEBUG
        // `-qaFavoritesQuery <text>` opens the page with that search typed.
        .onAppear { if let typed = UserDefaults.standard.string(forKey: "qaFavoritesQuery") { query = typed } }
        #endif
        .environment(\.favoritesShelf, FavoriteShelfActions(newFolder: { naming = .new($0) }))
        #else
        .environment(\.favoritesShelf, FavoriteShelfActions(newFolder: nil))
        #endif
    }

    #if !os(tvOS)
    /// Order, poster size and the viewer's folders, in the bar.
    private var optionsMenu: some View {
        Menu {
            sortPicker
            Picker(L10n.text("Poster Size"), menuIcon: "square.grid.2x2", selection: $posterSize) {
                Label(L10n.text("Large"), menuIcon: "square.grid.2x2").tag(FavoritePosterSize.large)
                Label(L10n.text("Medium"), menuIcon: "square.grid.3x3").tag(FavoritePosterSize.medium)
            }
            .pickerStyle(.inline)
            Divider()
            Button(L10n.text("New Folder…"), menuIcon: "folder.badge.plus") { naming = .new(nil) }
                .accessibilityIdentifier("favorites.newFolder")
            if let folder {
                Button(L10n.text("Rename Folder…"), menuIcon: "pencil") { naming = .rename(folder) }
                Button(L10n.text("Delete Folder"), menuIcon: "trash", role: .destructive) {
                    withAnimation(.smooth) { filterKind = ""; store.favorites.deleteFolder(folder.id) }
                }
            }
        } label: {
            Label(L10n.text("View Options"), systemImage: "line.3.horizontal.decrease")
        }
        .accessibilityIdentifier("favorites.options")
        .help(L10n.text("View Options"))
    }
    #endif

    private var sortPicker: some View {
        Picker(L10n.text("Sort By"), menuIcon: "arrow.up.arrow.down", selection: $sort) {
            Label(L10n.text("Date Added"), menuIcon: "calendar").tag(FavoriteSort.added)
            Label(L10n.text("Name"), menuIcon: "textformat").tag(FavoriteSort.name)
            Label(L10n.text("Recently Watched"), menuIcon: "clock").tag(FavoriteSort.watched)
            Label(L10n.text("By Source"), menuIcon: "square.stack").tag(FavoriteSort.source)
        }
        .pickerStyle(.inline)
    }

    /// One chip per kind that has favorites, with the sections' own names, then one per folder (#1540). Apple TV leads
    /// with the order, which its page has no bar for.
    @ViewBuilder private var filterBar: some View {
        let folders = store.favorites.folders
        #if os(tvOS)
        let shown = true
        #else
        let shown = store.visibleKinds.count > 1 || !folders.isEmpty
        #endif
        if shown {
            ChipRow {
                GlassGroup(spacing: 8) {
                    HStack(spacing: 8) {
                        #if os(tvOS)
                        Menu { sortPicker } label: {
                            Label(L10n.text("Sort By"), systemImage: "arrow.up.arrow.down").lineLimit(1).fixedSize()
                        }
                        .controlButton()
                        #endif
                        Chip(title: L10n.text("All"), selected: filter == nil && folder == nil) { filterKind = "" }
                        if store.visibleKinds.count > 1 {
                            ForEach(store.visibleKinds, id: \.self) { kind in
                                Chip(title: title(kind), selected: filter == kind) { filterKind = kind.rawValue }
                                    .accessibilityIdentifier("favorites.filter.\(kind.rawValue)")
                            }
                        }
                        ForEach(folders) { item in
                            Chip(title: item.name, selected: folder?.id == item.id, symbol: "folder") {
                                filterKind = Self.folderPrefix + item.id
                            }
                            .accessibilityIdentifier("favorites.folder.\(item.name)")
                            #if !os(tvOS)
                            .contextMenu {
                                Button(L10n.text("Rename Folder…"), menuIcon: "pencil") { naming = .rename(item) }
                                Button(L10n.text("Delete Folder"), menuIcon: "trash", role: .destructive) {
                                    withAnimation(.smooth) {
                                        if folder?.id == item.id { filterKind = "" }
                                        store.favorites.deleteFolder(item.id)
                                    }
                                }
                            }
                            #endif
                        }
                    }
                }.padding(.vertical, 4)
            }
            .tvFocusSection()
        }
    }

    private func title(_ kind: FavoriteKind) -> String {
        switch kind {
        case .video: L10n.text("Films")
        case .episode: L10n.text("Saved Episodes")
        case .cloud: L10n.text("Cloud Files")
        }
    }

    private var posterColumns: [GridItem] {
        #if os(tvOS)
        Layout.posterColumns
        #else
        posterSize.columns
        #endif
    }

    /// A kind's favorites as poster cards; ordered by source, each source's under its own name (#4657).
    @ViewBuilder private func posterGrid<Card: View>(_ items: [FavoriteItem], @ViewBuilder card: @escaping (FavoriteItem) -> Card) -> some View {
        if sort == .source {
            let pinned = items.filter { store.favorites.isPinned($0) }
            let groups = FavoriteSourceGroup.make(items.filter { !store.favorites.isPinned($0) })
            VStack(alignment: .leading, spacing: Layout.headerSpacing) {
                if !pinned.isEmpty { sourceGrid(L10n.text("Pinned"), pinned, card: card) }
                ForEach(groups) { group in sourceGrid(group.name, group.items, card: card) }
            }
        } else {
            LazyVGrid(columns: posterColumns, spacing: Layout.gridRowSpacing) {
                ForEach(items) { card($0) }
            }
            .levelsPosterTitles()
        }
    }

    private func sourceGrid<Card: View>(_ name: String, _ items: [FavoriteItem], @ViewBuilder card: @escaping (FavoriteItem) -> Card) -> some View {
        VStack(alignment: .leading, spacing: Layout.headerSpacing) {
            Text(name).font(.headline).foregroundStyle(.secondary).lineLimit(1)
            LazyVGrid(columns: posterColumns, spacing: Layout.gridRowSpacing) {
                ForEach(items) { card($0) }
            }
            .levelsPosterTitles()
        }
    }

    /// Whether a channel's card has the menu with its preview (iPhone and iPad), which shows Pin to Top and the folders.


    private func filmSection(_ shelf: [FavoriteItem]) -> some View {
        VStack(alignment: .leading, spacing: Layout.headerSpacing) {
            SectionHeader(title: L10n.text("Films"))
            posterGrid(shelf.filter { $0.kind == .video }) { item in
                if case .video(let video) = item { FavoriteFilmCard(video: video) }
            }
        }
        .tvFocusSection()
    }

    /// The movies starred on Discover (#2782), as its own shelf draws them; the star promised Favorites, so
    /// they are here too, not only on Discover (#6854).
    private func movieSection(_ titles: [FollowedTitle]) -> some View {
        VStack(alignment: .leading, spacing: Layout.headerSpacing) {
            SectionHeader(title: L10n.text("Favorite Movies"))
            LazyVGrid(columns: Layout.posterColumns, spacing: Layout.gridRowSpacing) {
                ForEach(titles) { title in
                    DiscoverFavoriteLink(title: title) {
                        DiscoverFavoriteTile(title: title, width: Layout.posterMin)
                    }
                }
            }
        }
        .tvFocusSection()
        // The tiles' scores, as on Discover's shelf: kept without scores, the Worker has them.
        .task(id: titles.map(\.id)) { await LibraryRatings.shared.load(titles.map(\.ratingTitle)) }
    }

    private func episodeSection(_ shelf: [FavoriteItem]) -> some View {
        VStack(alignment: .leading, spacing: Layout.headerSpacing) {
            SectionHeader(title: L10n.text("Saved Episodes"))
            posterGrid(shelf.filter { $0.kind == .episode }) { item in
                if case .episode(let episode) = item { FavoriteEpisodeCard(episode: episode) }
            }
        }
        .tvFocusSection()
    }


    private func cloudSection(_ shelf: [FavoriteItem]) -> some View {
        VStack(alignment: .leading, spacing: Layout.headerSpacing) {
            SectionHeader(title: L10n.text("Cloud Files"))
            LazyVStack(alignment: .leading, spacing: Layout.cardSpacing) {
                ForEach(shelf.filter { $0.kind == .cloud }) { item in
                    if case .cloud(let file) = item { FavoriteCloudRow(file: file) }
                }
            }
        }
        .tvFocusSection()
    }
}

/// Opens a saved film on its detail page, or reports that the source is gone.
struct FavoriteVideoOpener<Label: View>: View {
    @Environment(Store.self) private var store
    @Environment(\.stripDrag) private var drag
    private let video: FavoriteVideo
    private let label: Label

    init(video: FavoriteVideo, @ViewBuilder label: () -> Label) {
        self.video = video
        self.label = label()
    }

    var body: some View {
        if let listing = video.listingVideo(), let client = store.catalogClient(for: video) {
            RouteLink { VideoDetailView(video: listing, client: client) } label: { label }
                .buttonStyle(IgnoreStripDragCardStyle(drag: drag))
        } else {
            Button {
                if drag?.active != true { store.reportMissingFavoriteSource() }
            } label: { label }
            .cardButton()
        }
    }
}

/// NavigationLink activates on mouse-up; ignore that click while the home strip is dragging.
private struct IgnoreStripDragCardStyle: PrimitiveButtonStyle {
    var drag: StripDrag?
    func makeBody(configuration: Configuration) -> some View {
        Button {
            if drag?.active != true { configuration.trigger() }
        } label: {
            configuration.label
        }
        .cardButton()
    }
}

/// A saved film. The heart is a sibling of the poster button, so it does not open the title.
private struct FavoriteFilmCard: View {
    let video: FavoriteVideo
    @State private var hovering = false
    private var heartRevealed: Bool {
        #if os(macOS)
        hovering
        #else
        true
        #endif
    }

    var body: some View {
        ZStack(alignment: .topLeading) {
            FavoriteVideoOpener(video: video) {
                if let listing = video.listingVideo() {
                    PosterCard(video: listing)
                } else {
                    Text(video.videoName).font(.subheadline.weight(.semibold)).foregroundStyle(.primary).lineLimit(1)
                }
            }
            .favoriteMenu(.video(video), name: video.videoName)
            #if !os(tvOS)
            FavoriteHeartButton(item: .video(video), name: video.videoName, onArtwork: true, revealed: heartRevealed)
                .fixedSize()
                .padding(8)
            #endif
        }
        #if os(macOS)
        .onHover { hovering = $0 }
        .animation(.smooth(duration: 0.15), value: hovering)
        #endif
    }
}

/// A saved episode. Playing it does not remove the film favorite, and the heart removes only this episode.
private struct FavoriteEpisodeCard: View {
    @Environment(Store.self) private var store
    let episode: FavoriteEpisode
    @State private var hovering = false
    private var heartRevealed: Bool {
        #if os(macOS)
        hovering
        #else
        true
        #endif
    }

    var body: some View {
        ZStack(alignment: .topLeading) {
            Button { store.play(episode) } label: {
                VStack(alignment: .leading, spacing: 4) {
                    if let listing = episode.video.listingVideo() {
                        PosterCard(video: listing)
                    } else {
                        Text(episode.video.videoName).font(.subheadline.weight(.semibold)).foregroundStyle(.primary).lineLimit(1)
                    }
                    Text(episode.episodeName).font(.caption).foregroundStyle(.secondary).lineLimit(1).cardCaption()
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .cardButton()
            .favoriteMenu(.episode(episode), name: episode.video.videoName)
            #if !os(tvOS)
            FavoriteHeartButton(item: .episode(episode), name: episode.video.videoName, onArtwork: true, revealed: heartRevealed)
                .fixedSize()
                .padding(8)
            #endif
        }
        .overlay(alignment: .topTrailing) { if hovering { detailsLink.padding(8).transition(.opacity) } }
        #if !os(tvOS)
        .onHover { hovering = $0 }
        .animation(.smooth(duration: 0.15), value: hovering)
        #endif
    }

    /// The title's page, where a click on the card only plays the episode. A pointer shows it, as on history cards.
    @ViewBuilder private var detailsLink: some View {
        if let listing = episode.video.listingVideo(), let client = store.catalogClient(for: episode.video) {
            RouteLink { VideoDetailView(video: listing, client: client) } label: {
                Image(systemName: "info").font(.system(size: 11, weight: .bold)).foregroundStyle(.white).artworkBadge()
            }
            .buttonStyle(.plain)
            .accessibilityLabel(L10n.text("Show Details")).help(L10n.text("Show Details"))
        }
    }
}

/// A saved cloud file, using the same panel as a channel card and the file row's label.
private struct FavoriteCloudRow: View {
    @Environment(Store.self) private var store
    let file: FavoriteCloudFile

    var body: some View {
        let cloud = CloudFile(id: file.fileID, name: file.fileName, isFolder: false, size: file.size)
        let driveName = CloudFiles.drive(key: file.driveKey)?.name ?? file.driveKey
        HStack(spacing: 10) {
            Button { store.play(file) } label: {
                FileRowLabel(symbol: cloud.symbol, tint: cloud.tint, title: file.fileName, subtitle: driveName)
            }
            .glassRow()
            .favoriteMenu(.cloud(file), name: file.fileName)
            #if !os(tvOS)
            FavoriteHeartButton(item: .cloud(file), name: file.fileName)
                .fixedSize()
            #endif
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentPanel()
    }
}

