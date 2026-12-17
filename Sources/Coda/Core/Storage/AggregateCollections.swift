import Combine
import Foundation

/// One saved album or artist, with every platform it is saved on.
struct CollectedItem<Item: Identifiable>: Identifiable where Item.ID == Int {
    /// The version that stands for the group leads.
    let hits: [AggregateSearch.Hit<Item>]
    let id: String

    init(hits: [AggregateSearch.Hit<Item>]) {
        self.hits = hits
        id = "\(hits[0].provider.rawValue):\(hits[0].item.id)"
    }

    var shown: Item { hits[0].item }
    var providers: [MusicProvider] { hits.map(\.provider) }

    /// Merges by the rules of the search page. Each platform lists its latest
    /// save first, so the platforms' lists are taken side by side.
    static func merge(_ sources: [(provider: MusicProvider, items: [Item])],
                      identity: (Item) -> SearchIdentity?,
                      prefers: (Item) -> Bool) -> [CollectedItem] {
        typealias Hit = AggregateSearch.Hit<Item>
        var groups: [(hits: [Hit], identity: SearchIdentity?)] = []
        var buckets: [String: [Int]] = [:]
        var seen: [MusicProvider: Set<Int>] = [:]
        for rank in 0..<(sources.map(\.items.count).max() ?? 0) {
            for source in sources where rank < source.items.count {
                let item = source.items[rank]
                guard seen[source.provider, default: []].insert(item.id).inserted else { continue }
                let hit = Hit(provider: source.provider, item: item)
                let own = identity(item)
                let keys = own?.buckets ?? []
                // Compared with the first version only, so small differences cannot chain.
                let match = own.flatMap { own in
                    Set(keys.flatMap { buckets[$0] ?? [] }).sorted().first { groups[$0].identity?.matches(own) == true }
                }
                // A platform's second namesake is another release.
                if let match, !groups[match].hits.contains(where: { $0.provider == source.provider }) {
                    groups[match].hits.append(hit)
                } else {
                    for key in keys { buckets[key, default: []].append(groups.count) }
                    groups.append(([hit], own))
                }
            }
        }
        let order = sources.map(\.provider)
        return groups.map { group in
            let shown = group.hits.firstIndex { prefers($0.item) } ?? 0
            var others = group.hits
            let lead = others.remove(at: shown)
            others.sort { (order.firstIndex(of: $0.provider) ?? 0) < (order.firstIndex(of: $1.provider) ?? 0) }
            return CollectedItem(hits: [lead] + others)
        }
    }
}

extension CollectedItem where Item == AlbumSummary {
    static func merge(albums sources: [(provider: MusicProvider, items: [AlbumSummary])]) -> [CollectedItem] {
        merge(sources, identity: SearchIdentity.album, prefers: { $0.picUrl?.isEmpty == false })
    }
}

extension CollectedItem where Item == ArtistSummary {
    static func merge(artists sources: [(provider: MusicProvider, items: [ArtistSummary])]) -> [CollectedItem] {
        merge(sources, identity: SearchIdentity.artist, prefers: { $0.picUrl?.isEmpty == false })
    }
}

/// The saved albums and followed artists of every aggregated platform.
@MainActor
final class AggregateCollections: ObservableObject {
    static let shared = AggregateCollections()

    struct Library {
        let userID: String
        var albums: [AlbumSummary] = []
        var artists: [ArtistSummary] = []
        var error: String?
    }

    @Published private(set) var albums: [CollectedItem<AlbumSummary>] = []
    @Published private(set) var artists: [CollectedItem<ArtistSummary>] = []
    @Published private(set) var libraries: [MusicProvider: Library] = [:]
    @Published private(set) var loadingProviders: Set<MusicProvider> = []
    private var gates: [MusicProvider: PanelRefreshGate] = [:]
    private var mergeRevision = 0
    private var mode: AggregateMode { .shared }

    private init() {}

    var failures: [(provider: MusicProvider, message: String)] {
        mode.providers.compactMap { provider in libraries[provider]?.error.map { (provider, $0) } }
    }

    func isCollected(album id: Int) -> Bool {
        libraries.values.contains { $0.albums.contains { $0.id == id } }
    }

    func invalidate() { gates.values.forEach { $0.invalidate() } }

    /// Loads the platforms side by side; a slow one never holds back the rest.
    func refresh(force: Bool = false) async {
        MusicAccountManager.shared.restoreInactiveSessions()
        let active = mode.providers
        let stale = libraries.filter { !active.contains($0.key) || mode.userID(of: $0.key) != $0.value.userID }
        if !stale.isEmpty {
            for provider in stale.keys { libraries[provider] = nil; gates[provider]?.invalidate() }
            await rebuild()
        }
        await withTaskGroup(of: Void.self) { group in
            for provider in active { group.addTask { await self.load(provider, force: force) } }
        }
    }

    func load(_ provider: MusicProvider, force: Bool = false) async {
        guard provider.supports(.collectionAlbums) || provider.supports(.collectionArtists),
              mode.providers.contains(provider), let userID = mode.userID(of: provider) else { return }
        let gate = gates[provider] ?? PanelRefreshGate()
        gates[provider] = gate
        guard let ticket = gate.begin(key: "\(userID):\(MusicProviderContext.shared.ticket)", lifetime: 300, force: force) else { return }
        loadingProviders.insert(provider)
        var success = false
        defer {
            if gate.isCurrent(ticket) || !gate.isBusy { loadingProviders.remove(provider) }
            gate.finish(ticket, success: success)
        }
        func fetch(albums: Bool, artists: Bool) async
            -> (Result<[AlbumSummary], Error>?, Result<[ArtistSummary], Error>?) {
            await MusicProviderContext.scope(provider) { () -> (Result<[AlbumSummary], Error>?, Result<[ArtistSummary], Error>?) in
                if provider != AccountStore.shared.provider {
                    let before = provider.platform.sessionCredentials
                    await provider.platform.prepareSession()
                    if provider.platform.sessionCredentials != before {
                        MusicAccountManager.shared.syncLiveSession(of: provider)
                    }
                }
                async let fetchedAlbums = Self.attempt(albums && provider.supports(.collectionAlbums)) { try await MusicLibrary.likedAlbums() }
                async let fetchedArtists = Self.attempt(artists && provider.supports(.collectionArtists)) { try await MusicLibrary.likedArtists() }
                return await (fetchedAlbums, fetchedArtists)
            }
        }
        func failure(of result: Result<[AlbumSummary], Error>?) -> Error? {
            if case .failure(let error) = result { return error }
            return nil
        }
        func artistFailure(of result: Result<[ArtistSummary], Error>?) -> Error? {
            if case .failure(let error) = result { return error }
            return nil
        }
        // A transient plugin/network failure used to land straight on
        // 「收藏加载失败」 with the real error swallowed. Log it (as
        // AccountStore.refreshSublists does) and retry the failed
        // side once; an expired login and a cancellation (account
        // switch) are not retried.
        func isRetryable(_ error: Error?) -> Bool {
            guard let error, !(error is CancellationError) else { return false }
            return (error as? PluginError)?.code != "auth-required"
        }
        var results = await fetch(albums: true, artists: true)
        let retryAlbums = isRetryable(failure(of: results.0))
        let retryArtists = isRetryable(artistFailure(of: results.1))
        if retryAlbums || retryArtists {
            let reasons = [failure(of: results.0), artistFailure(of: results.1)]
                .compactMap { $0.map(RunLog.describe) }.joined(separator: "；")
            RunLog.warning(.library, "\(provider.name) 收藏加载失败，自动重试一次：\(reasons)")
            try? await Task.sleep(for: .seconds(1))
            if gate.accepts(ticket), mode.userID(of: provider) == userID {
                let retry = await fetch(albums: retryAlbums, artists: retryArtists)
                if retry.0 != nil { results.0 = retry.0 }
                if retry.1 != nil { results.1 = retry.1 }
            }
        }
        guard gate.accepts(ticket), mode.userID(of: provider) == userID else { return }
        var library = libraries[provider].flatMap { $0.userID == userID ? $0 : nil } ?? Library(userID: userID)
        var failure: Error?
        var gotSuccess = false
        switch results.0 {
        case .success(let items): library.albums = items; gotSuccess = true
        case .failure(let error): failure = error
        case nil: break
        }
        switch results.1 {
        case .success(let items): library.artists = items; gotSuccess = true
        case .failure(let error): failure = failure ?? error
        case nil: break
        }
        if failure is CancellationError {
            // An account switch cancelled one side; keep the side
            // that did land instead of discarding both, and leave
            // the gate unmarked so the next refresh completes it.
            guard gotSuccess else { return }
            library.error = nil
            libraries[provider] = library
            await rebuild()
            return
        }
        if let failure {
            RunLog.warning(.library, "\(provider.name) 收藏加载失败：\(RunLog.describe(failure))")
        }
        // An expired login says so; other failures keep the generic retry hint.
        library.error = failure.map {
            ($0 as? PluginError)?.code == "auth-required" ? $0.localizedDescription : String(localized: "收藏加载失败，请重试")
        }
        libraries[provider] = library
        success = failure == nil
        await rebuild()
    }

    private nonisolated static func attempt<T>(_ supported: Bool, _ body: () async throws -> T) async -> Result<T, Error>? {
        guard supported else { return nil }
        do { return .success(try await body()) } catch { return .failure(error) }
    }

    /// Reading hundreds of titles is kept off the main thread.
    private func rebuild() async {
        mergeRevision += 1
        let revision = mergeRevision
        let sources = AggregateMode.shared.order.compactMap { provider in
            libraries[provider].map { (provider: provider, albums: $0.albums, artists: $0.artists) }
        }
        let merged = await Task.detached(priority: .userInitiated) {
            (CollectedItem.merge(albums: sources.map { ($0.provider, $0.albums) }),
             CollectedItem.merge(artists: sources.map { ($0.provider, $0.artists) }))
        }.value
        guard revision == mergeRevision else { return }
        albums = merged.0
        artists = merged.1
    }
}
