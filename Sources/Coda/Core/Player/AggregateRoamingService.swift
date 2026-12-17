// SPDX-License-Identifier: AGPL-3.0-only
// Ported from 91vrvd/Coda (AGPL-3.0) AggregateRoamingService, adapted to
// this build: preferences live in the service (same defaults keys), the
// user-facing name is 「聚合电台」 (the library's 「聚合漫游」 group is the
// aggregate liked playlist), and a failed start never touches playback.
import Combine
import Foundation

/// Per-platform roaming channel choice for the aggregate radio (「聚合电台」).
enum PlatformRoamingMode: String, CaseIterable, Identifiable, Codable, Sendable {
    case auto = "auto"
    case personalFM = "personalFM"
    case daily = "daily"
    case discovery = "discovery"

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .auto: return "智能漫游（推荐）"
        case .personalFM: return "私人 FM / 漫游电台"
        case .daily: return "每日推荐池"
        case .discovery: return "猜你喜欢 / 热门精选"
        }
    }

    var shortTitle: String {
        switch self {
        case .auto: return "智能"
        case .personalFM: return "私人FM"
        case .daily: return "日推"
        case .discovery: return "猜你喜欢"
        }
    }
}

/// Cross-platform aggregate radio (「聚合电台」): combines personalized
/// recommendation & roaming feeds across the user-selected signed-in
/// platforms, deduplicates identical songs across platforms, interleaves
/// platforms evenly, and plays them as an endless radio queue.
@MainActor
final class AggregateRoamingService: ObservableObject {
    static let shared = AggregateRoamingService()

    @Published private(set) var isLoading = false
    @Published private(set) var isActiveSession = false
    @Published private(set) var lastError: String?
    @Published private(set) var activeProviders: [MusicProvider] = []
    @Published private(set) var totalTracksQueued = 0

    /// Participating platforms / per-platform mode, persisted under the
    /// same keys the 91vrvd build used in its settings.
    @Published private var configuredProviders: [String] {
        didSet { UserDefaults.standard.set(configuredProviders, forKey: Self.providersKey) }
    }
    @Published private var configuredModes: [String: String] {
        didSet { UserDefaults.standard.set(configuredModes, forKey: Self.modesKey) }
    }
    private static let providersKey = "settings.aggregateRoamingProviders"
    private static let modesKey = "settings.aggregateRoamingModes"

    private var seenTrackSignatures: Set<String> = []
    /// Bumped by every `endSession()` and every fresh start, so a
    /// fetch that was in flight while the queue was replaced (or a
    /// newer start began) can tell it no longer owns the queue.
    private var sessionGeneration = 0
    /// The generation that owns `isLoading`. `endSession()` releases
    /// the placeholder at once, so a start tapped while the cancelled
    /// fetch is still unwinding is not swallowed by `guard
    /// !isLoading`; the cancelled fetch's defer then sees it no
    /// longer owns the flag and must not clear the new start's.
    private var loadingGeneration: Int?

    private func beginLoading(_ generation: Int) {
        loadingGeneration = generation
        isLoading = true
    }

    private func endLoading(_ generation: Int) {
        guard loadingGeneration == generation else { return }
        loadingGeneration = nil
        isLoading = false
    }

    private init() {
        configuredProviders = UserDefaults.standard.stringArray(forKey: Self.providersKey) ?? []
        configuredModes = UserDefaults.standard.dictionary(forKey: Self.modesKey) as? [String: String] ?? [:]
    }

    /// Pure cross-platform round-robin interleaver & deduplicator (unit-tested).
    nonisolated static func interleaveAndDeduplicate(
        buckets: [[Track]],
        excludingIdentityKeys: Set<String> = [],
        excludingSignatures: Set<String> = [],
        limit: Int = 60
    ) -> [Track] {
        guard !buckets.isEmpty, limit > 0 else { return [] }
        // Identity keys, not bare ids: the same numeric id on two
        // platforms is two different songs and must not dedupe away.
        var seenKeys = excludingIdentityKeys
        var seenSigs = excludingSignatures
        var result: [Track] = []
        let maxCount = buckets.map(\.count).max() ?? 0
        for row in 0..<maxCount {
            for bucket in buckets where row < bucket.count {
                let track = bucket[row]
                let sig = normalizedSignature(for: track)
                guard seenKeys.insert(track.identityKey).inserted, seenSigs.insert(sig).inserted else { continue }
                result.append(track)
                if result.count >= limit { return result }
            }
        }
        return result
    }

    nonisolated static func normalizedSignature(for track: Track) -> String {
        let name = track.name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let artist = track.artistNames.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return "\(name)|\(artist)"
    }

    /// Returns the platforms currently configured to participate.
    var selectedProviders: [MusicProvider] {
        let available = AggregateMode.shared.browsingProviders
        guard !configuredProviders.isEmpty else { return available }
        let wanted = Set(configuredProviders)
        let filtered = available.filter { wanted.contains($0.rawValue) }
        return filtered.isEmpty ? available : filtered
    }

    func isProviderSelected(_ provider: MusicProvider) -> Bool {
        if configuredProviders.isEmpty { return true }
        return configuredProviders.contains(provider.rawValue)
    }

    func setProvider(_ provider: MusicProvider, selected: Bool) {
        let available = AggregateMode.shared.browsingProviders.map(\.rawValue)
        var current = configuredProviders
        if current.isEmpty { current = available }
        if selected {
            if !current.contains(provider.rawValue) { current.append(provider.rawValue) }
        } else {
            current.removeAll { $0 == provider.rawValue }
        }
        // Never allow an empty selection; keep at least one platform.
        if current.isEmpty { current = [provider.rawValue] }
        configuredProviders = current
    }

    func roamingMode(for provider: MusicProvider) -> PlatformRoamingMode {
        let raw = configuredModes[provider.rawValue]
        return raw.flatMap(PlatformRoamingMode.init(rawValue:)) ?? .auto
    }

    func setRoamingMode(_ mode: PlatformRoamingMode, for provider: MusicProvider) {
        configuredModes[provider.rawValue] = mode.rawValue
    }

    var activeSourcesSummary: String {
        let names = selectedProviders.map(\.name)
        if names.isEmpty { return "请先登录任意音乐平台" }
        return names.joined(separator: " + ")
    }

    /// Starts a fresh aggregate radio session and plays immediately. The
    /// current queue is replaced only once a non-empty batch is in hand:
    /// a failed start leaves whatever is playing exactly as it was.
    func startRoaming(in player: PlayerService? = nil) async {
        let player = player ?? PlayerService.shared
        guard !isLoading else { return }
        let providers = selectedProviders
        guard !providers.isEmpty else {
            lastError = "请先登录至少一个音乐平台后再开启聚合电台"
            ToastCenter.shared.show("请先登录至少一个音乐平台")
            return
        }

        lastError = nil
        sessionGeneration += 1
        let generation = sessionGeneration
        beginLoading(generation)
        defer { endLoading(generation) }

        let tracks = await fetchBatch(from: providers, excludingIdentityKeys: [], excludingSignatures: [])
        // The queue was replaced while fetching (`endSession` ran,
        // even though no session was active yet): whatever the user
        // chose meanwhile wins; this batch must not take over.
        guard generation == sessionGeneration else { return }
        guard !tracks.isEmpty else {
            lastError = "暂时没有拉取到电台推荐歌曲，请稍后重试"
            ToastCenter.shared.show("暂时没有获取到聚合电台歌曲，请稍后重试")
            return
        }

        seenTrackSignatures = Set(tracks.map(Self.normalizedSignature(for:)))
        activeProviders = providers
        totalTracksQueued = tracks.count
        isActiveSession = true
        player.play(tracks: tracks, source: .daily, isAggregateRoaming: true)
        let summary = providers.map(\.name).joined(separator: " · ")
        ToastCenter.shared.show("已开启聚合电台（\(summary)，共 \(tracks.count) 首）")
        RunLog.info(.playback, "启动聚合电台：\(summary)，载入 \(tracks.count) 首")
    }

    /// The queue was replaced by something else (a playlist, FM, a
    /// reset): the radio session is over and must not keep claiming
    /// the queue. Called by `PlayerService` on every non-roaming
    /// queue replacement.
    func endSession() {
        // Always bump, even with no active session: a start still
        // fetching is a session in the making, and replacing the
        // queue during that window must cancel it too.
        sessionGeneration += 1
        // Release the loading placeholder now, not when the
        // cancelled fetch unwinds: reopening the radio in that
        // window must start a fresh generation, not be swallowed.
        loadingGeneration = nil
        isLoading = false
        guard isActiveSession else { return }
        isActiveSession = false
        activeProviders = []
        totalTracksQueued = 0
        seenTrackSignatures = []
    }

    /// Appends another batch of deduplicated songs into the active queue.
    func appendMore(to player: PlayerService? = nil) async {
        let player = player ?? PlayerService.shared
        guard isActiveSession, !isLoading else { return }
        let providers = selectedProviders
        guard !providers.isEmpty else { return }
        let generation = sessionGeneration
        beginLoading(generation)
        defer { endLoading(generation) }

        let existingKeys = Set(player.queue.map(\.identityKey) + player.playNextList.map(\.identityKey))
        let fresh = await fetchBatch(from: providers, excludingIdentityKeys: existingKeys,
                                     excludingSignatures: seenTrackSignatures)
        // The queue may have been replaced while fetching; appending
        // radio songs into someone else's queue is not a continuation.
        // The generation also catches end-then-restart, where
        // `isActiveSession` is true again but for a different queue.
        guard isActiveSession, generation == sessionGeneration else { return }
        guard !fresh.isEmpty else {
            ToastCenter.shared.show("已加载全部可用电台曲目")
            return
        }
        for track in fresh {
            seenTrackSignatures.insert(Self.normalizedSignature(for: track))
            player.addToPlayNext(track)
        }
        totalTracksQueued += fresh.count
        ToastCenter.shared.show("已为聚合电台续播 \(fresh.count) 首新歌")
    }

    private func fetchBatch(
        from providers: [MusicProvider],
        excludingIdentityKeys: Set<String>,
        excludingSignatures: Set<String>
    ) async -> [Track] {
        // Platforms answer side by side; a slow one never holds back the
        // rest, and bucket order stays the user's platform order.
        var buckets = [[Track]](repeating: [], count: providers.count)
        await withTaskGroup(of: (Int, [Track]).self) { group in
            for (index, provider) in providers.enumerated() {
                let mode = roamingMode(for: provider)
                group.addTask { @MainActor in (index, await self.fetchTracks(for: provider, mode: mode)) }
            }
            for await (index, tracks) in group where !tracks.isEmpty {
                buckets[index] = tracks.shuffled()
            }
        }
        return Self.interleaveAndDeduplicate(
            buckets: buckets,
            excludingIdentityKeys: excludingIdentityKeys,
            excludingSignatures: excludingSignatures,
            limit: 60
        )
    }

    private func fetchTracks(for provider: MusicProvider, mode: PlatformRoamingMode) async -> [Track] {
        // First pull any already-warm home snapshot songs for instant inclusion.
        let home = AggregateHomeModel.shared.home(of: provider)
        // Personal feeds need an account; a guest platform contributes
        // discovery only.
        let signedIn = AggregateMode.shared.userID(of: provider) != nil
        var collected: [Track] = []

        await MusicProviderContext.scope(provider) {
            switch mode {
            case .personalFM:
                if signedIn, provider.supports(.personalFM), let fm = try? await MusicLibrary.personalFM(), !fm.isEmpty {
                    collected.append(contentsOf: fm)
                }
                if signedIn, collected.count < 12, provider.supports(.dailySongs),
                   let daily = try? await MusicLibrary.dailyRecommendSongs() {
                    collected.append(contentsOf: daily.prefix(15))
                }
            case .daily:
                if signedIn, provider.supports(.dailySongs), let daily = try? await MusicLibrary.dailyRecommendSongs() {
                    collected.append(contentsOf: daily)
                }
            case .discovery:
                if let home {
                    for slot in home.songSlots {
                        if case .songs(let tracks) = home.discovery.contents[slot] {
                            collected.append(contentsOf: tracks.prefix(20))
                        }
                    }
                }
                if collected.isEmpty, let feed = try? await MusicLibrary.homeDiscovery(refresh: false) {
                    for (_, value) in feed {
                        if case .songs(let tracks) = value {
                            collected.append(contentsOf: tracks.prefix(20))
                        }
                    }
                }
            case .auto:
                if signedIn, provider.supports(.personalFM), let fm = try? await MusicLibrary.personalFM(), !fm.isEmpty {
                    collected.append(contentsOf: fm)
                }
                if signedIn, provider.supports(.dailySongs) {
                    if let home, !home.daily.isEmpty {
                        collected.append(contentsOf: home.daily.prefix(15))
                    } else if let daily = try? await MusicLibrary.dailyRecommendSongs() {
                        collected.append(contentsOf: daily.prefix(15))
                    }
                }
                if let home {
                    for slot in home.songSlots {
                        if case .songs(let tracks) = home.discovery.contents[slot] {
                            collected.append(contentsOf: tracks.prefix(15))
                        }
                    }
                }
                if collected.isEmpty, let top = try? await MusicLibrary.homeTopSongs(areaID: 0) {
                    collected.append(contentsOf: top.prefix(18))
                }
            }
        }

        // Fall back to cached daily/discovery if network partially missed.
        if collected.isEmpty, let home {
            collected.append(contentsOf: home.daily.prefix(15))
            for slot in home.songSlots {
                if case .songs(let tracks) = home.discovery.contents[slot] {
                    collected.append(contentsOf: tracks.prefix(15))
                }
            }
        }
        return collected
    }
}
