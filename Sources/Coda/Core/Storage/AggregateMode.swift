import Combine
import Foundation

/// Uses every enabled account at once, in the user's platform order. The first
/// enabled account backs the app's default request context; every page shows
/// all platforms, so no account is singled out to the user.
@MainActor
final class AggregateMode: ObservableObject {
    static let shared = AggregateMode()

    struct Library {
        let userID: String
        var playlists: [PlaylistSummary] = []
        var likedIDs: Set<Int> = []
        /// Whether each list has actually loaded at least once. An empty
        /// loaded list is authoritative (the user deleted/unliked
        /// everything); an empty unloaded one is still loading and the
        /// cache may stand in. Without the distinction, emptying a list
        /// resurrected the cached copy.
        var playlistsLoaded = false
        var likedLoaded = false
        var error: String?
    }

    /// Platforms whose accounts are signed in but switched off.
    @Published private(set) var disabledProviders: Set<MusicProvider>
    /// Platforms switched on without an account: browsed as a guest.
    @Published private(set) var guestProviders: Set<MusicProvider>
    /// Libraries of the platforms other than the active one, which `AccountStore` owns.
    @Published private(set) var libraries: [MusicProvider: Library] = [:]
    @Published private(set) var loadingProviders: Set<MusicProvider> = []
    /// Bumped whenever a like changes on a non-active platform, so the
    /// aggregate 「我喜欢的音乐」 playlist reloads in step with the tap.
    @Published private(set) var likedRevision = 0
    /// Every platform, in the order chosen in account management. It ranks the
    /// platforms for playback, home shelves, the library and search results.
    @Published private(set) var order: [MusicProvider]
    private var gates: [MusicProvider: PanelRefreshGate] = [:]
    /// Providers with an edit-triggered reload claimed or running
    /// (see `reloadAfterEdit`), and those edited again while one
    /// was pending, owing exactly one coalesced extra pass.
    private var editedReloads: Set<MusicProvider> = []
    private var editedReloadAgain: Set<MusicProvider> = []
    /// The claimed reloads' tasks, so a force `refresh` that arrives
    /// while one is pending can wait for its extra pass (see there)
    /// instead of returning as if it had refreshed.
    private var editedReloadTasks: [MusicProvider: Task<Void, Never>] = [:]
    private var pendingLikes: Set<Int> = []
    private var account: AccountStore { .shared }
    private var manager: MusicAccountManager { .shared }

    private static let disabledKey = "music.aggregate.disabledProviders"
    private static let orderKey = "music.aggregate.providerOrder"
    private static let guestKey = "music.aggregate.guestProviders"
    private let defaults = UserDefaults.standard

    private init() {
        disabledProviders = Set((defaults.stringArray(forKey: Self.disabledKey) ?? []).compactMap(MusicProvider.init(rawValue:)))
        guestProviders = Set((defaults.stringArray(forKey: Self.guestKey) ?? []).compactMap(MusicProvider.init(rawValue:)))
        order = Self.normalized(defaults.stringArray(forKey: Self.orderKey) ?? [])
        registryObserver = NotificationCenter.default.addObserver(forName: PlatformRegistry.didChange, object: nil, queue: .main) { _ in
            MainActor.assumeIsolated {
                let shared = AggregateMode.shared
                let next = Self.normalized(shared.defaults.stringArray(forKey: Self.orderKey) ?? shared.order.map(\.rawValue))
                // Assigning an equal array still fires @Published and
                // re-evaluates every observing page per registration.
                if next != shared.order { shared.order = next }
            }
        }
    }

    private var registryObserver: NSObjectProtocol?

    /// Saved order first; platforms added later go to the end. Platforms no
    /// plugin serves now are left out (their place is kept in the saved order).
    nonisolated static func normalized(_ saved: [String]) -> [MusicProvider] {
        var result: [MusicProvider] = []
        for provider in saved.compactMap(MusicProvider.init(rawValue:)) where !result.contains(provider) && provider.isAvailable {
            result.append(provider)
        }
        return result + MusicProvider.allCases.filter { !result.contains($0) }
    }

    /// Moves platforms in the order, as List's onMove reports it.
    func move(fromOffsets source: IndexSet, toOffset destination: Int) {
        var next = order
        let moving = source.sorted().map { next[$0] }
        for index in source.sorted(by: >) { next.remove(at: index) }
        let target = destination - source.filter { $0 < destination }.count
        next.insert(contentsOf: moving, at: min(max(target, 0), next.count))
        setOrder(next)
        Task { await adoptBase() }
    }

    /// Saves a new order. The default request context follows it on the next
    /// `adoptBase()`, so a drag does not switch sessions at every step.
    func setOrder(_ providers: [MusicProvider]) {
        let next = Self.normalized(providers.map(\.rawValue))
        guard next != order else { return }
        order = next
        // Platforms not served now keep their saved place at the end.
        let absent = (defaults.stringArray(forKey: Self.orderKey) ?? []).filter { raw in !next.contains { $0.rawValue == raw } }
        defaults.set(next.map(\.rawValue) + absent, forKey: Self.orderKey)
        account.objectWillChange.send()
    }

    /// Sorts platforms by the user's order.
    func sorted(_ providers: some Sequence<MusicProvider>) -> [MusicProvider] {
        let set = Set(providers)
        return order.filter(set.contains)
    }

    /// Signed-in and enabled platforms, in the user's order.
    var providers: [MusicProvider] {
        order.filter { isEnabled($0) && userID(of: $0) != nil }
    }

    /// Enabled platforms whose recommendations and charts are aggregated:
    /// the signed-in ones plus those switched on as a guest.
    var browsingProviders: [MusicProvider] {
        order.filter { isEnabled($0) && (userID(of: $0) != nil || guestProviders.contains($0)) }
    }

    /// Search needs no account: every platform, in the user's order.
    var searchProviders: [MusicProvider] { order }

    /// Whether a platform is browsed without signing in.
    func isGuest(_ provider: MusicProvider) -> Bool { userID(of: provider) == nil }

    /// Whether any signed-in, enabled platform has a music cloud drive.
    var hasCloud: Bool { providers.contains { $0.supports(.cloud) } }

    /// The account each platform is used with.
    func account(of provider: MusicProvider) -> MusicAccount? {
        guard let userID = userID(of: provider) else { return nil }
        return manager.accounts.first { $0.provider == provider && $0.userID == userID }
    }

    func userID(of provider: MusicProvider) -> String? {
        if provider == account.provider {
            if account.isLoggedIn { return account.displayUserID }
            // A base switch clears the profile until bootstrap reloads it,
            // but the session is already the new platform's: the platform is
            // still signed in, so it must not drop out of `providers` (its
            // shelf and avatar vanished, then flickered back) meanwhile.
            guard account.hasAuthCookie else { return nil }
            // Only the live session's own account: falling back to the
            // last saved account could name a different person than the
            // cookie in use, mixing their library into this platform.
            return manager.liveUserID(of: provider)
        }
        guard let live = manager.liveUserID(of: provider),
              manager.accounts.contains(where: { $0.provider == provider && $0.userID == live }) else { return nil }
        return live
    }

    // MARK: - Enabling

    func isEnabled(_ provider: MusicProvider) -> Bool { !disabledProviders.contains(provider) }

    /// Whether any account is signed in and enabled.
    var hasLibrary: Bool { !providers.isEmpty }

    /// Whether this account's playlists and recommendations are shown.
    func isUsing(_ item: MusicAccount) -> Bool {
        isEnabled(item.provider) && (manager.currentID == item.id || manager.liveUserID(of: item.provider) == item.userID)
    }

    /// A platform uses one account at a time: enabling a second one replaces the first.
    func toggle(_ item: MusicAccount) async throws {
        if isUsing(item) {
            setEnabled(false, provider: item.provider)
            await adoptBase()
        } else {
            if item.provider == account.provider {
                try await manager.makeBase(item)
            } else {
                try manager.useSession(of: item)
            }
            setEnabled(true, provider: item.provider)
            await adoptBase()
            await refresh(force: true)
        }
        account.objectWillChange.send()
    }

    /// Whether a platform without an account is switched on.
    func isUsingGuest(_ provider: MusicProvider) -> Bool { isEnabled(provider) && guestProviders.contains(provider) }

    /// Switches a platform without an account on or off; its content is browsed as a guest.
    func toggleGuest(_ provider: MusicProvider) {
        let enable = !isUsingGuest(provider)
        if enable { guestProviders.insert(provider) } else { guestProviders.remove(provider) }
        defaults.set(guestProviders.map(\.rawValue).sorted(), forKey: Self.guestKey)
        if enable { setEnabled(true, provider: provider) }
        account.objectWillChange.send()
    }

    func setEnabled(_ enabled: Bool, provider: MusicProvider) {
        guard enabled != isEnabled(provider) else { return }
        if enabled { disabledProviders.remove(provider) } else { disabledProviders.insert(provider) }
        defaults.set(disabledProviders.map(\.rawValue).sorted(), forKey: Self.disabledKey)
        invalidateGate(provider)
        if !enabled {
            libraries[provider] = nil
            loadingProviders.remove(provider)
        }
        account.objectWillChange.send()
    }

    // MARK: - Default request context

    /// Keeps the app's default request context on the first enabled account in
    /// the user's order. True when another account was adopted.
    @discardableResult
    func adoptBase() async -> Bool {
        guard !manager.isSwitching else { return false }
        let saved = Set(manager.accounts.map(\.provider))
        let candidates = order.filter {
            isEnabled($0) && (saved.contains($0) || ($0 == account.provider && account.hasAuthCookie))
        }
        // In the user's order; a candidate that cannot be adopted
        // (below) must not block the ones after it.
        for target in candidates {
            guard target != account.provider || !account.hasAuthCookie else { return false }
            let owned = manager.accounts.filter { $0.provider == target }
            let live = manager.liveUserID(of: target)
            // A live session belonging to no saved account is left
            // alone: adopting the last saved one would silently
            // switch accounts. Skip to the next candidate instead of
            // giving up — the preferred platform being unadoptable
            // must not strand the default context on a platform the
            // user ranked below an adoptable one. With no live
            // session, the last saved account is the candidate.
            guard let item = live == nil ? owned.last
                : owned.first(where: { $0.userID == live }) else { continue }
            // A candidate whose switch throws (keychain, session
            // restore) must not strand the context either: fall
            // through to the next candidate in the user's order.
            do { try await manager.makeBase(item) } catch { continue }
            return true
        }
        return false
    }

    nonisolated static func base(order: [MusicProvider], candidates: [MusicProvider]) -> MusicProvider? {
        order.first(where: candidates.contains)
    }

    // MARK: - Library

    func invalidate() {
        // Claimed providers included even before their load created
        // a gate, so each owes its extra pass (see `invalidateGate`).
        for provider in Set(gates.keys).union(editedReloads) { invalidateGate(provider) }
    }

    /// Invalidating a claimed edit reload discards the pass in
    /// flight, so it owes one coalesced extra pass: without this,
    /// whoever invalidated (a like, a disable, `invalidateLibrary`)
    /// left nobody to refetch and the discarded snapshot's library
    /// stood. Set before the pass starts it is cleared at that
    /// pass's start, which already fetches post-invalidation data.
    private func invalidateGate(_ provider: MusicProvider) {
        gates[provider]?.invalidate()
        if editedReloads.contains(provider) { editedReloadAgain.insert(provider) }
    }

    /// Loads the other platforms side by side; a slow one never holds back the rest.
    func refresh(force: Bool = false) async {
        manager.restoreInactiveSessions()
        // The base platform's cached library is kept, not dropped: when the
        // order rotates away and back, `changeProvider` seeds from it, so
        // its shelf (汽水 especially, whose list is slow to refetch) shows
        // its covers at once instead of reloading from blank. Only a
        // platform that left the signed-in, enabled set loses its cache.
        for provider in libraries.keys where !providers.contains(provider) { libraries[provider] = nil }
        // A library left by another account of the platform (switched
        // while its edit reload was claimed, so the load that would
        // reset it was skipped) must neither show nor be committed
        // over: drop it and discard that reload's pass, which then
        // owes an extra one for the account now in use.
        for provider in providers where libraries[provider]?.userID != userID(of: provider) {
            libraries[provider] = nil
            if editedReloads.contains(provider) { invalidateGate(provider) }
        }
        // A provider whose edit reload is already claimed is fetching
        // with force, so it is not loaded here too. But a force
        // refresh arriving after the claim (account switch, re-enable,
        // retry) must not be swallowed by that earlier pass, which
        // may predate it or fetch the old account: it owes one extra
        // pass, and this refresh waits for it, so returning means
        // the post-refresh library is in. Claim, extra pass and task
        // are all read/set synchronously here, before any await, so
        // the claimed loop cannot slip past the extra-pass flag.
        let claimed = providers.filter { $0 != account.provider && editedReloads.contains($0) }
        let active = providers.filter { $0 != account.provider && !editedReloads.contains($0) }
        let claimedTasks = force ? claimed.compactMap { editedReloadTasks[$0] } : []
        if force { editedReloadAgain.formUnion(claimed) }
        await withTaskGroup(of: Void.self) { group in
            for provider in active { group.addTask { await self.load(provider, force: force) } }
            for task in claimedTasks { group.addTask { await task.value } }
        }
    }

    private func load(_ provider: MusicProvider, force: Bool) async {
        // Checked here as well as by callers: a platform disabled
        // after a reload was claimed must not be fetched, nor its
        // library resurrected below.
        guard isEnabled(provider), let userID = userID(of: provider) else { return }
        if libraries[provider]?.userID != userID { libraries[provider] = Library(userID: userID) }
        let gate = gates[provider] ?? PanelRefreshGate()
        gates[provider] = gate
        guard let ticket = gate.begin(key: "\(userID):\(MusicProviderContext.shared.ticket)", lifetime: 300, force: force) else { return }
        loadingProviders.insert(provider)
        var success = false
        defer {
            // Also clear when this load was invalidated and no
            // successor took over (`!gate.isBusy`): otherwise the
            // provider stays "loading" forever. A successor keeps
            // the flag and clears it in its own defer.
            if gate.isCurrent(ticket) || !gate.isBusy { loadingProviders.remove(provider) }
            gate.finish(ticket, success: success)
        }
        do {
            try await MusicProviderContext.scope(provider) {
                let before = provider.platform.sessionCredentials
                await provider.platform.prepareSession()
                if provider.platform.sessionCredentials != before {
                    manager.syncLiveSession(of: provider)
                }
                let uid = Int(userID) ?? 0
                let playlists = try await MusicLibrary.userPlaylists(uid: uid)
                guard accepts(ticket, gate, provider, userID) else { return }
                libraries[provider]?.playlists = playlists.map(PlatformCatalogStore.shared.applyingLikedCover)
                libraries[provider]?.playlistsLoaded = true
                account.objectWillChange.send()
                let liked: [Int]
                if provider == .netease || provider == .qq {
                    liked = try await MusicLibrary.likedTrackIDs(uid: uid)
                } else if let list = playlists.first(where: \.isLikedSongsList) {
                    liked = try await MusicLibrary.playlistDetail(id: list.id).playlist.tracks.map(\.id)
                } else { liked = [] }
                guard accepts(ticket, gate, provider, userID) else { return }
                if pendingLikes.isEmpty {
                    libraries[provider]?.likedIDs = Set(liked)
                    libraries[provider]?.likedLoaded = true
                }
                if provider != .netease, let current = libraries[provider]?.playlists {
                    let covered = current.map(PlatformCatalogStore.shared.applyingLikedCover)
                    if covered != current { libraries[provider]?.playlists = covered }
                }
                libraries[provider]?.error = nil
                success = true
            }
        } catch is CancellationError { return }
        catch {
            guard accepts(ticket, gate, provider, userID) else { return }
            libraries[provider]?.error = error.localizedDescription
        }
        account.objectWillChange.send()
    }

    private func accepts(_ ticket: PanelRefreshGate.Ticket, _ gate: PanelRefreshGate,
                         _ provider: MusicProvider, _ userID: String) -> Bool {
        isEnabled(provider) && gate.accepts(ticket) && libraries[provider]?.userID == userID
    }

    /// Mirrors the base platform's freshly loaded library into the cache, so
    /// rotating the order away and back seeds from it (see `refresh`).
    func rememberBaseLibrary() {
        guard let userID = userID(of: account.provider) else { return }
        // Only lists that have loaded mirror over, empty included:
        // deleting the last playlist / unliking the last song must
        // clear the cache, while a still-loading empty list must not.
        guard account.playlistsLoaded || account.likedLoaded else { return }
        var library = libraries[account.provider]?.userID == userID
            ? libraries[account.provider]! : Library(userID: userID)
        if account.playlistsLoaded {
            library.playlists = account.userPlaylists
            library.playlistsLoaded = true
        }
        if account.likedLoaded {
            library.likedIDs = account.likedTrackIDs
            library.likedLoaded = true
        }
        libraries[account.provider] = library
    }

    /// A platform's whole library: 「我喜欢」 first, then created, then saved playlists.
    func playlists(of provider: MusicProvider) -> [PlaylistSummary] {
        // While a base switch reloads, the same account's cached library
        // stands in so covers never blank; a different account's cache
        // (userID mismatch) never does.
        let cached = libraries[provider].flatMap { $0.userID == userID(of: provider) ? $0.playlists : nil } ?? []
        let all = provider == account.provider
            ? (account.playlistsLoaded || !account.userPlaylists.isEmpty
                ? account.userPlaylists : cached)
            : libraries[provider]?.playlists ?? []
        let liked = provider == account.provider ? account.likedSongsPlaylist?.id : all.first(where: \.isLikedSongsList)?.id
        return all.filter { $0.id == liked }
            + all.filter { $0.id != liked && isCreated($0, on: provider) }
            + all.filter { $0.id != liked && !isCreated($0, on: provider) }
    }

    func isCreated(_ playlist: PlaylistSummary, on provider: MusicProvider) -> Bool {
        if provider == account.provider {
            if playlist.id == account.likedSongsPlaylist?.id || playlist.isLikedSongsList { return true }
            if account.provider == .qishui { return !playlist.subscribed }
            guard let uid = account.profile?.userId else { return false }
            return playlist.creator?.userId == uid
        }
        if playlist.isLikedSongsList { return true }
        if playlist.subscribed { return false }
        return provider == .qishui || owns(creatorID: playlist.creator?.userId, on: provider)
    }

    /// NetEase reports its own user IDs; the other platforms' lists carry their account in use.
    func owns(creatorID: Int?, on provider: MusicProvider) -> Bool {
        guard let creatorID else { return false }
        if provider == .netease, provider != account.provider { return String(creatorID) == libraries[.netease]?.userID }
        return creatorID == PlatformCatalogStore.account(on: provider)?.userId
    }

    // MARK: - Favorites

    func isLiked(_ trackID: Int) -> Bool { libraries.values.contains { $0.likedIDs.contains(trackID) } }

    func likedIDs(of provider: MusicProvider) -> Set<Int> {
        guard provider == account.provider else { return libraries[provider]?.likedIDs ?? [] }
        if account.likedLoaded || !account.likedTrackIDs.isEmpty { return account.likedTrackIDs }
        let cached = libraries[provider]
        return cached?.userID == userID(of: provider) ? cached?.likedIDs ?? [] : []
    }

    func toggleLike(trackID: Int, on provider: MusicProvider) async {
        guard provider.supportsFavoriteChanges else { return }
        guard libraries[provider] != nil else {
            ToastCenter.shared.show(String(localized: "启用\(provider.name)账号后即可收藏歌曲"))
            return
        }
        guard pendingLikes.insert(trackID).inserted else { return }
        defer {
            pendingLikes.remove(trackID)
            invalidateGate(provider)
        }
        invalidateGate(provider)
        let like = !isLiked(trackID)
        let userID = libraries[provider]?.userID
        set(trackID, liked: like, on: provider)
        do {
            try await MusicProviderContext.scope(provider) { try await MusicLibrary.likeTrack(id: trackID, like: like) }
        } catch {
            guard libraries[provider]?.userID == userID else { return }
            set(trackID, liked: !like, on: provider)
            ToastCenter.shared.show(error.localizedDescription)
        }
        NowPlayingManager.shared.refreshLikeState()
    }

    private func set(_ trackID: Int, liked: Bool, on provider: MusicProvider) {
        if liked { libraries[provider]?.likedIDs.insert(trackID) } else { libraries[provider]?.likedIDs.remove(trackID) }
        // Not `likedLoaded`: before the first load this set holds only
        // the toggled song, and marking it loaded would make that
        // partial list authoritative over the cache / a later load.
        likedRevision += 1
        account.objectWillChange.send()
    }

    // MARK: - Playlist edits

    func insert(_ playlist: PlaylistSummary, on provider: MusicProvider) {
        guard libraries[provider] != nil else { return }
        libraries[provider]?.playlists.removeAll { $0.id == playlist.id }
        libraries[provider]?.playlists.insert(playlist, at: 0)
        // Not `playlistsLoaded`: an edit to a still-loading list must
        // not promote the partial list to the complete one.
        edited(provider)
    }

    func rename(playlistID: Int, name: String, on provider: MusicProvider) {
        guard let index = libraries[provider]?.playlists.firstIndex(where: { $0.id == playlistID }) else { return }
        libraries[provider]?.playlists[index].name = name
        edited(provider)
    }

    func remove(playlistID: Int, on provider: MusicProvider) {
        libraries[provider]?.playlists.removeAll { $0.id == playlistID }
        edited(provider)
    }

    /// An edit invalidates any load in flight (its snapshot predates
    /// the edit), so that load's result is discarded. When the
    /// library has never finished loading — or a load was just
    /// discarded — nothing else would ever refetch it and the
    /// partial list would stand until some unrelated refresh:
    /// reload now. The edit is already confirmed server-side, and
    /// a just-created playlist is merged back in by the catalog's
    /// pending-created reconciliation, so the refetch cannot lose
    /// it. A settled library with no load in flight needs no
    /// refetch; the next scheduled refresh picks the edit up.
    private func edited(_ provider: MusicProvider) {
        let wasLoading = loadingProviders.contains(provider)
        invalidateGate(provider)
        guard isEnabled(provider), provider != account.provider, let library = libraries[provider],
              wasLoading || !library.playlistsLoaded || !library.likedLoaded else { return }
        reloadAfterEdit(provider)
    }

    /// Claims the provider synchronously, before spawning, so the
    /// several edit paths that can fire for one edit (`edited`,
    /// `reloadDiscardedFirstLoads`, `refreshLibrary(force:)`)
    /// share a single force load instead of each starting one —
    /// a spawned `Task` alone would not be visible to the next
    /// path until it happened to run. Anything that invalidates
    /// the pending reload (`edited`, a like, a disable,
    /// `invalidateLibrary`) or force-refreshes past it marks one
    /// coalesced extra pass, not one per cause. The claim, task
    /// handle and final unclaim are all synchronous on the main
    /// actor, so a marker either lands before the loop's check
    /// (extra pass runs) or after the claim is gone (the marker's
    /// own path loads) — never in between.
    private func reloadAfterEdit(_ provider: MusicProvider) {
        guard isEnabled(provider), provider != account.provider else { return }
        guard editedReloads.insert(provider).inserted else {
            editedReloadAgain.insert(provider)
            return
        }
        editedReloadTasks[provider] = Task {
            repeat {
                editedReloadAgain.remove(provider)
                await load(provider, force: true)
            } while editedReloadAgain.contains(provider)
                && isEnabled(provider) && provider != account.provider
            editedReloadAgain.remove(provider)
            editedReloads.remove(provider)
            editedReloadTasks[provider] = nil
        }
    }

    /// Same rescue for every platform at once, for edits that
    /// invalidate all gates (`AccountStore.invalidateLibrary`):
    /// a platform whose first load was discarded — still flagged
    /// loading with no successor running, or never finished —
    /// refetches instead of standing partial. Platforms already
    /// reloading (gate busy) or fully loaded are left alone.
    func reloadDiscardedFirstLoads() {
        for (provider, library) in libraries where provider != account.provider {
            // Not a new edit, so a provider whose edit reload is
            // already claimed is left to that reload alone: the
            // invalidation that discarded its pass already marked
            // the extra one. Disabled platforms are not refetched.
            guard isEnabled(provider), !editedReloads.contains(provider),
                  gates[provider]?.isBusy != true,
                  loadingProviders.contains(provider)
                    || !library.playlistsLoaded || !library.likedLoaded else { continue }
            reloadAfterEdit(provider)
        }
    }
}
