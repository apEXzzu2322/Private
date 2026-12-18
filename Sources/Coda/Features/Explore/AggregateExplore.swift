import Combine
import Foundation

extension Notification.Name {
    /// Posted when a page that may be previewed by the tab swipe
    /// gains content it did not have (an empty shelf filling in).
    /// The swipe coordinator listens generically — it never reads
    /// the posting page's model — and re-photographs the incoming
    /// page so a held swipe does not keep showing the blank
    /// snapshot it captured at the start. Harmless when no swipe
    /// is in flight: the coordinator guards on its own phase.
    static let incomingPageContentChanged =
        Notification.Name("Coda.incomingPageContentChanged")
}

/// One kind of playlist, gathered from every platform that offers it.
struct ExploreCategory: Identifiable, Equatable {
    struct Source: Hashable {
        let provider: MusicProvider
        let feed: ExploreFeed
    }

    let title: String
    var sources: [Source]
    /// The earliest tier any platform offered this kind under; the
    /// explore capsules group by it (see `ExploreSection`).
    var tier: ExploreTier = .styles
    var id: String { title }

    /// Platforms name the same kind differently; the shelf uses one name for all.
    private static let aliases = [
        "国语": "华语", "电音": "电子", "嘻哈": "说唱", "动漫": "ACG", "老歌": "怀旧", "官方歌单": "官方",
    ]

    /// Each platform's shelves (`PlatformExplore`), tier by tier; shelves with one name join.
    @MainActor
    static func all(of providers: [MusicProvider]) -> [ExploreCategory] {
        let shelves = providers.flatMap { provider in
            ((provider.platform as? any PlatformExplore)?.exploreShelves ?? []).map { (provider, $0) }
        }
        var result: [ExploreCategory] = []
        for tier in [ExploreTier.recommended, .popular, .curated, .styles] {
            for (provider, shelf) in shelves where shelf.tier == tier {
                let title = aliases[shelf.title] ?? shelf.title
                let source = Source(provider: provider, feed: shelf.feed)
                if let index = result.firstIndex(where: { $0.title == title }) {
                    // Two of one platform's kinds may share a name here; the first one stands.
                    if !result[index].sources.contains(where: { $0.provider == provider }) { result[index].sources.append(source) }
                } else {
                    result.append(.init(title: title, sources: [source], tier: tier))
                }
            }
        }
        return result
    }
}

/// The four capsules atop the explore page. Plugins only declare the
/// four `ExploreTier`s, so 场景 is split out of the curated/styles
/// kinds by title keywords and the rest of curated lands in 更多.
enum ExploreSection: String, CaseIterable, Identifiable {
    case featured, styles, scenes, more

    var id: String { rawValue }

    var title: String {
        switch self {
        case .featured: String(localized: "精选")
        case .styles: String(localized: "风格")
        case .scenes: String(localized: "场景")
        case .more: String(localized: "更多")
        }
    }
}

extension Array where Element == ExploreCategory {
    /// The shelves one capsule shows, in catalog order.
    ///
    /// 精选 is the recommended/popular kinds, capped at three so the
    /// page fills without turning into the whole catalog; when the
    /// platforms offer fewer, curated kinds (then styles) top it up
    /// to three. A topped-up kind also stays under its own capsule —
    /// 精选 is a highlight reel, not a move. Recommended/popular
    /// kinds past the third are not lost: they fall into 更多.
    func exploreCategories(in section: ExploreSection) -> [ExploreCategory] {
        let primary = filter { $0.tier == .recommended || $0.tier == .popular }
        switch section {
        case .featured:
            var featured = Array(primary.prefix(3))
            if featured.count < 3 {
                // Curated before styles, plain kinds before scene
                // kinds; catalog order breaks ties.
                let fill = enumerated()
                    .filter { !primary.contains($0.element) }
                    .sorted { lhs, rhs in
                        let left = Self.fillPriority(of: lhs.element)
                        let right = Self.fillPriority(of: rhs.element)
                        return left == right ? lhs.offset < rhs.offset : left < right
                    }
                    .map(\.element)
                featured += fill.prefix(3 - featured.count)
            }
            return featured
        case .styles:
            return filter { $0.tier == .styles && !Self.isScene($0) }
        case .scenes:
            return filter { ($0.tier == .curated || $0.tier == .styles) && Self.isScene($0) }
        case .more:
            let overflow = Set(primary.dropFirst(3).map(\.title))
            return filter {
                overflow.contains($0.title) || ($0.tier == .curated && !Self.isScene($0))
            }
        }
    }

    private static func fillPriority(of category: ExploreCategory) -> Int {
        switch (category.tier, isScene(category)) {
        case (.curated, false): 0
        case (.curated, true): 1
        case (.styles, false): 2
        default: 3
        }
    }

    /// Scene kinds are named for when or where they are heard, not
    /// for what they sound like. Keyword matching is approximate by
    /// nature — a miss lands in 风格/更多, never nowhere.
    private static func isScene(_ category: ExploreCategory) -> Bool {
        let title = category.title.lowercased()
        return sceneKeywords.contains { title.contains($0) }
    }

    private static let sceneKeywords = [
        "场景", "通勤", "学习", "工作", "办公", "专注", "阅读", "运动", "跑步", "健身",
        "睡眠", "睡前", "助眠", "放松", "治愈", "冥想", "瑜伽", "夜晚", "深夜", "清晨",
        "早晨", "午后", "下午茶", "咖啡", "旅行", "驾车", "开车", "聚会", "派对", "节日",
        "圣诞", "新年", "婚礼", "儿童", "宝宝", "胎教", "游戏", "雨天", "夏日", "冬日",
        "春日", "秋日", "海边", "露营", "酒吧", "餐厅",
        "workout", "study", "sleep", "focus", "party", "travel", "drive", "chill",
        "relax", "morning", "night", "coffee", "yoga", "meditation", "running", "gym",
    ]
}

/// The categories of the aggregated platforms. Some platforms list theirs on request.
@MainActor
final class ExploreCatalog: ObservableObject {
    static let shared = ExploreCatalog()
    /// Changes when a platform's categories arrive.
    @Published private var revision = 0
    private let gate = PanelRefreshGate()

    /// Guests browse the platform they chose.
    static var providers: [MusicProvider] {
        let mode = AggregateMode.shared
        if !mode.browsingProviders.isEmpty { return mode.browsingProviders }
        return AccountStore.shared.hasAuthCookie ? [] : [AccountStore.shared.provider]
    }

    var categories: [ExploreCategory] { ExploreCategory.all(of: Self.providers) }

    func category(titled title: String) -> ExploreCategory? { categories.first { $0.title == title } }

    /// Without the answer a platform still takes part in 「推荐歌单」; the next visit asks again.
    func load() async {
        for provider in Self.providers {
            guard let explore = provider.platform as? any PlatformExplore,
                  let ticket = gate.begin(key: provider.rawValue, lifetime: 3600) else { continue }
            await Task {
                let changed = await MusicProviderContext.scope(provider) { await explore.refreshExploreShelves() }
                if changed == true, gate.accepts(ticket) { revision += 1 }
                gate.finish(ticket, success: changed != nil)
            }.value
        }
    }
}

/// One category's playlists, page by page from all its platforms at once.
@MainActor
final class ExploreCategoryModel: ObservableObject {
    typealias Fetch = @MainActor (ExploreCategory.Source, ExploreCursor) async throws -> ExplorePage

    struct Item: Identifiable {
        let playlist: PlaylistSummary
        let provider: MusicProvider
        var id: Int { playlist.id }
    }

    @Published private(set) var items: [Item] = []
    @Published private(set) var isLoading = false
    /// Whether the category has answered once, successfully or not.
    @Published private(set) var isSettled = false
    /// A background prewarm failed outright and nobody has entered
    /// the page since: the error stays hidden behind the skeleton
    /// so the first frame on entry is not 「加载失败 + 重试」. The
    /// gate does not cache failures, so entering retries at once;
    /// that entry refresh clears this, and if it fails too the
    /// error shows for real.
    @Published private(set) var errorSuppressed = false
    @Published private var states: [Key: State] = [:]

    private struct Key: Hashable {
        let source: ExploreCategory.Source
        let userID: String?
    }
    private struct State {
        var next: ExploreCursor? = .init()
        var error: String?
    }

    private var keys: [Key] = []
    /// Each round holds one page of every platform that still has one, so later
    /// pages never move the cards already shown.
    private var rounds: [[Key: [PlaylistSummary]]] = []
    private let gate = PanelRefreshGate()
    private var generation = UUID()
    private let fetch: Fetch

    init(fetch: @escaping Fetch = ExploreCategoryModel.request) { self.fetch = fetch }

    /// A shelf and the page behind its header share what is already loaded.
    private static var models: [String: ExploreCategoryModel] = [:]
    static func shared(_ title: String) -> ExploreCategoryModel {
        if let model = models[title] { return model }
        let model = ExploreCategoryModel()
        models[title] = model
        return model
    }

    private var eligible: [Key] { keys.filter { states[$0]?.next != nil && states[$0]?.error == nil } }
    private var failed: [Key] { keys.filter { states[$0]?.error != nil } }
    var hasMore: Bool { !eligible.isEmpty }
    /// A failed platform only interrupts once the others have nothing left.
    var errorMessage: String? {
        !isLoading && !errorSuppressed && eligible.isEmpty
            ? failed.first.flatMap { states[$0]?.error } : nil
    }
    /// Not the shown count: a page of known playlists must still let the next one load.
    private(set) var revision = 0

    static func refreshKey(of category: ExploreCategory) -> String {
        category.sources.map { "\($0.provider.rawValue):\(AggregateMode.shared.userID(of: $0.provider) ?? "")" }
            .joined(separator: "|") + ":\(MusicProviderContext.shared.ticket)"
    }

    /// Not cancelled by the shelf that asked for it, which may scroll away.
    /// `prewarm` marks a background warm-up nobody is looking at yet:
    /// its outright failure is suppressed (see `errorSuppressed`)
    /// instead of greeting the first entry with an error.
    func refresh(_ category: ExploreCategory, force: Bool = false, prewarm: Bool = false) async {
        await Task {
            let key = Self.refreshKey(of: category)
            guard let ticket = gate.begin(key: key, lifetime: 900, force: force) else { return }
            // Cleared on every start (the loading skeleton covers
            // the round either way) so a prewarm failing again
            // re-raises it as a change: a shelf already alive
            // watches that edge to retry instead of sitting on
            // the skeleton for good.
            errorSuppressed = false
            keys = category.sources.map { Key(source: $0, userID: AggregateMode.shared.userID(of: $0.provider)) }
            generation = UUID()
            let request = generation
            states = Dictionary(uniqueKeysWithValues: keys.map { ($0, State()) })
            // The first cards stay until their platform answers again.
            rounds = [(rounds.first ?? [:]).filter { keys.contains($0.key) }]
            mix()
            await run(keys, round: 0)
            // Only the current account's round may set the flag: a
            // superseded prewarm must not suppress (or un-suppress)
            // the new account's error state.
            if generation == request {
                errorSuppressed = prewarm && items.isEmpty && !failed.isEmpty
            }
            gate.finish(ticket, success: failed.isEmpty)
        }.value
    }

    func loadMore() async {
        guard !isLoading else { return }
        let targets = eligible.isEmpty ? failed : eligible
        guard !targets.isEmpty else { return }
        rounds.append([:])
        await run(targets, round: rounds.count - 1)
    }

    private func run(_ targets: [Key], round: Int) async {
        let request = generation
        isLoading = true
        for key in targets { states[key]?.error = nil }
        await Task {
            await withTaskGroup(of: (Key, Result<ExplorePage, Error>).self) { group in
                for key in targets {
                    let cursor = states[key]?.next ?? .init()
                    let fetch = fetch
                    group.addTask { @MainActor in
                        do { return (key, .success(try await fetch(key.source, cursor))) }
                        catch { return (key, .failure(error)) }
                    }
                }
                for await (key, result) in group {
                    guard generation == request else { continue }
                    switch result {
                    case .success(let page):
                        rounds[round][key] = page.playlists
                        states[key]?.next = page.next
                        mix()
                    case .failure(let error):
                        states[key]?.error = error.localizedDescription
                    }
                }
            }
        }.value
        guard generation == request else { return }
        revision += 1
        isSettled = true
        isLoading = false
    }

    /// Platforms take turns, so each appears near the start.
    private func mix() {
        var seen = Set<Int>()
        items = rounds.flatMap { round -> [Item] in
            let groups = keys.map { key in (round[key] ?? []).map { Item(playlist: $0, provider: key.source.provider) } }
            return (0..<(groups.map(\.count).max() ?? 0)).flatMap { index in
                groups.compactMap { $0.indices.contains(index) ? $0[index] : nil }
            }
        }.filter { seen.insert($0.id).inserted }
    }

    static func request(_ source: ExploreCategory.Source, _ cursor: ExploreCursor) async throws -> ExplorePage {
        guard let explore = source.provider.platform as? any PlatformExplore else { throw MusicProviderError.unsupported }
        return try await MusicProviderContext.scope(source.provider) { try await explore.explorePage(source.feed, cursor: cursor) }
    }
}

/// Warms the explore page's first-screen categories in the
/// background, so the first swipe into 探索 shows playlists
/// instead of empty shelves waiting on the network. Deliberately
/// gentle: low priority, a head start for the home page, only the
/// first few categories, one category at a time (each already
/// fans out across platforms), data only — covers still fade in
/// per card on entry. The shelves' own gates dedupe against the
/// entry load, failures are not cached (entry retries), and an
/// outright prewarm failure stays hidden behind the skeleton
/// until entry (`ExploreCategoryModel.errorSuppressed`).
@MainActor
final class ExplorePrewarm {
    static let shared = ExplorePrewarm()

    private var started = false
    private var cancellables: Set<AnyCancellable> = []
    private var scheduledKey: String?
    private var task: Task<Void, Never>?

    /// Categories covering the first screen and a little below.
    private static let categoryLimit = 4

    func start() {
        guard !started else { return }
        started = true
        // Re-warm when the account or the browsing platforms
        // change. `objectWillChange` fires before the change, so
        // debounce and recompute the key afterwards; unrelated
        // account churn recomputes the same key and stops there.
        Publishers.Merge(
            AccountStore.shared.objectWillChange.map { _ in () },
            AggregateMode.shared.objectWillChange.map { _ in () }
        )
        .debounce(for: .milliseconds(800), scheduler: RunLoop.main)
        .sink { [weak self] _ in
            MainActor.assumeIsolated { self?.schedule() }
        }
        .store(in: &cancellables)
        schedule()
    }

    /// Nil while the account is not ready (signed in but the
    /// browsing platforms have not landed): never spin on an
    /// empty provider list — the change that readies them
    /// reschedules, and entering the page loads regardless.
    private var key: String? {
        let providers = ExploreCatalog.providers
        guard !providers.isEmpty else { return nil }
        return providers
            .map { "\($0.rawValue):\(AggregateMode.shared.userID(of: $0) ?? "")" }
            .joined(separator: "|")
            + ":\(AccountStore.shared.sessionRevision.uuidString)"
    }

    private func schedule() {
        guard let key else {
            task?.cancel()
            task = nil
            scheduledKey = nil
            return
        }
        guard key != scheduledKey else { return }
        scheduledKey = key
        task?.cancel()
        task = Task(priority: .utility) { [weak self] in
            // Let startup and the home page go first.
            try? await Task.sleep(for: .seconds(2))
            guard let self, !Task.isCancelled, self.key == key else { return }
            // Categories first (a platform may list its own on
            // request), then the first screen's shelves in order.
            await ExploreCatalog.shared.load()
            for category in ExploreCatalog.shared.categories.prefix(Self.categoryLimit) {
                guard !Task.isCancelled, self.key == key else { return }
                await ExploreCategoryModel.shared(category.title)
                    .refresh(category, prewarm: true)
            }
        }
    }
}
