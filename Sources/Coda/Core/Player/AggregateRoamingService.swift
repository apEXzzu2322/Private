// SPDX-License-Identifier: AGPL-3.0-only
// Ported from 91vrvd/Coda (AGPL-3.0) AggregateRoamingService, adapted to
// this build: preferences live in the service (same defaults keys), the
// user-facing name is 「聚合电台」 (the library's 「聚合漫游」 group is the
// aggregate liked playlist), and a failed start never touches playback.
//
// Phase-1 aggregate roaming upgrade (scheme inspired by myMusic's
// aggregate roaming, AGPL-3.0; no code copied): each selected
// platform × mode is a lane with a 1–3 frequency weight, lanes are
// fetched concurrently and the first usable batch starts playback
// (later lanes append to the queue tail), cross-platform duplicates
// are judged as the same recording, the queue refills itself at the
// tail when ≤3 tracks remain, the session persists across relaunch,
// and changing the configuration replaces only the unplayed tail.
import Combine
import Foundation

/// Per-platform roaming channel choice for the aggregate radio (「聚合电台」).
/// `.auto` is the legacy single-choice value; lane selection uses the
/// three concrete modes below it.
enum PlatformRoamingMode: String, CaseIterable, Identifiable, Codable, Sendable {
    case auto = "auto"
    case personalFM = "personalFM"
    case daily = "daily"
    case discovery = "discovery"

    var id: String { rawValue }

    /// Modes that can be selected as lanes (multi-select per platform).
    static let laneModes: [PlatformRoamingMode] = [.personalFM, .daily, .discovery]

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

/// One roaming lane: a platform in one mode, with its frequency weight.
struct AggregateRoamingLane: Hashable, Sendable {
    let provider: MusicProvider
    let mode: PlatformRoamingMode
    let weight: Int

    var key: String { "\(provider.rawValue)|\(mode.rawValue)" }
}

/// Cross-platform aggregate radio (「聚合电台」): combines personalized
/// recommendation & roaming feeds across the user-selected signed-in
/// platforms, deduplicates identical recordings across platforms,
/// interleaves lanes by weight, and plays them as an endless radio queue.
@MainActor
final class AggregateRoamingService: ObservableObject {
    static let shared = AggregateRoamingService()

    @Published private(set) var isLoading = false
    @Published private(set) var isActiveSession = false
    @Published private(set) var lastError: String?
    @Published private(set) var activeProviders: [MusicProvider] = []
    @Published private(set) var totalTracksQueued = 0

    /// Participating platforms, persisted under the same key the
    /// 91vrvd build used in its settings.
    @Published private var configuredProviders: [String] {
        didSet { UserDefaults.standard.set(configuredProviders, forKey: Self.providersKey) }
    }
    /// Legacy per-platform single mode, kept in sync for downgrade.
    @Published private var configuredModes: [String: String] {
        didSet { UserDefaults.standard.set(configuredModes, forKey: Self.modesKey) }
    }
    /// Lane multi-selection: provider raw value → selected mode raw values.
    @Published private var configuredLanes: [String: [String]] {
        didSet { UserDefaults.standard.set(configuredLanes, forKey: Self.lanesKey) }
    }
    /// Lane weights 1–3, keyed by `AggregateRoamingLane.key`.
    @Published private var configuredWeights: [String: Int] {
        didSet { UserDefaults.standard.set(configuredWeights, forKey: Self.weightsKey) }
    }
    private static let providersKey = "settings.aggregateRoamingProviders"
    private static let modesKey = "settings.aggregateRoamingModes"
    private static let lanesKey = "settings.aggregateRoamingLanes"
    private static let weightsKey = "settings.aggregateRoamingWeights"
    private static let sessionKey = "settings.aggregateRoamingSession.v1"

    /// Refill when this many tracks (or fewer) remain after the current one.
    static let refillThreshold = 3
    /// Per-lane fetch timeout; a hung lane never blocks the others.
    private static let laneTimeoutSeconds: UInt64 = 12
    /// After the first lane answers, briefly collect near-simultaneous
    /// lanes so the opening queue is already mixed; then start anyway.
    private static let firstBatchGraceSeconds: Double = 1.2
    private static let initialQueueLimit = 60

    private var seenTrackSignatures: Set<String> = []
    private var seenIdentityKeys: Set<String> = []
    /// Tracks already queued this session, for same-recording checks.
    private var seenTracks: [Track] = []
    /// Identity keys this session put into the queue. Manual additions
    /// are never in here, so tail replacement cannot remove them.
    private var ownedIdentityKeys: Set<String> = []
    private var sessionID: String?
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
    private var queueObservation: AnyCancellable?
    private var tailReplacementTask: Task<Void, Never>?
    /// Automatic refill backs off after an empty batch instead of
    /// refetching on every queue change.
    private var refillCooldownUntil: Date = .distantPast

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
        configuredWeights = UserDefaults.standard.dictionary(forKey: Self.weightsKey) as? [String: Int] ?? [:]
        if let lanes = UserDefaults.standard.dictionary(forKey: Self.lanesKey) as? [String: [String]],
           !lanes.isEmpty {
            configuredLanes = lanes
        } else {
            // Migrate the legacy single mode: `.auto` meant FM + daily +
            // discovery combined, so it becomes all three lanes.
            var migrated: [String: [String]] = [:]
            for (provider, raw) in configuredModes {
                let mode = PlatformRoamingMode(rawValue: raw) ?? .auto
                migrated[provider] = (mode == .auto
                    ? PlatformRoamingMode.laneModes : [mode]).map(\.rawValue)
            }
            configuredLanes = migrated
        }
    }

    // MARK: - Interleaving & same-recording deduplication

    /// Pure weighted round-robin interleaver & deduplicator (unit-tested).
    /// Each round a lane contributes up to `weight` tracks (1–3);
    /// duplicates are skipped without consuming the lane's quota, and
    /// lane-internal order is preserved.
    nonisolated static func interleaveAndDeduplicate(
        buckets: [[Track]],
        weights: [Int] = [],
        excludingIdentityKeys: Set<String> = [],
        excludingSignatures: Set<String> = [],
        excludingTracks: [Track] = [],
        limit: Int = 60
    ) -> [Track] {
        guard !buckets.isEmpty, limit > 0 else { return [] }
        // Identity keys, not bare ids: the same numeric id on two
        // platforms is two different songs and must not dedupe away.
        var seenKeys = excludingIdentityKeys
        var seenSigs = excludingSignatures
        var acceptedByBase: [String: [Track]] = [:]
        for track in excludingTracks {
            acceptedByBase[RecordingTitle(track.name).base, default: []].append(track)
        }
        var result: [Track] = []
        var indices = [Int](repeating: 0, count: buckets.count)
        var remaining = buckets.reduce(0) { $0 + $1.count }
        while remaining > 0, result.count < limit {
            for bucketIndex in buckets.indices {
                let quota = min(max(bucketIndex < weights.count ? weights[bucketIndex] : 1, 1), 3)
                var taken = 0
                while taken < quota, indices[bucketIndex] < buckets[bucketIndex].count,
                      result.count < limit {
                    let track = buckets[bucketIndex][indices[bucketIndex]]
                    indices[bucketIndex] += 1
                    remaining -= 1
                    guard seenKeys.insert(track.identityKey).inserted else { continue }
                    let sig = normalizedSignature(for: track)
                    let base = RecordingTitle(track.name).base
                    let sameTitle = acceptedByBase[base] ?? []
                    if sameTitle.contains(where: { isSameRecording(track, $0) }) { continue }
                    // Without a known length on either side the recording
                    // matcher cannot judge; fall back to the signature.
                    if track.duration <= 0 || sameTitle.contains(where: { $0.duration <= 0 }),
                       seenSigs.contains(sig) { continue }
                    seenSigs.insert(sig)
                    acceptedByBase[base, default: []].append(track)
                    result.append(track)
                    taken += 1
                }
                if result.count >= limit { break }
            }
        }
        return result
    }

    /// Whether two catalog entries are the same recording: same base
    /// title, same version tags (Live / 伴奏 / Remix …), main artist
    /// credited, length within the playback policy's bound. Reuses the
    /// cross-catalog matcher the playback source resolver already trusts,
    /// so a Live version never dedupes against the studio version.
    nonisolated static func isSameRecording(_ a: Track, _ b: Track) -> Bool {
        guard a.identityKey != b.identityKey else { return true }
        return RecordingMatcher.score(
            title: b.name, artists: b.artists.map(\.name), album: b.album.name,
            duration: b.duration > 0 ? b.duration : nil,
            target: RecordingTarget(track: a), policy: .playback
        ) != nil
    }

    nonisolated static func normalizedSignature(for track: Track) -> String {
        let title = RecordingTitle(track.name).base
        let artist = RecordingMatcher.normalized(track.artists.first?.name ?? track.artistNames)
        return "\(title)|\(artist)"
    }

    // MARK: - Configuration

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
        scheduleTailReplacement()
    }

    /// Selected lane modes for a platform, in fixed lane order.
    func roamingModes(for provider: MusicProvider) -> [PlatformRoamingMode] {
        let raw = configuredLanes[provider.rawValue]
        guard let raw, !raw.isEmpty else { return PlatformRoamingMode.laneModes }
        let selected = PlatformRoamingMode.laneModes.filter { raw.contains($0.rawValue) }
        return selected.isEmpty ? PlatformRoamingMode.laneModes : selected
    }

    func isModeSelected(_ mode: PlatformRoamingMode, for provider: MusicProvider) -> Bool {
        roamingModes(for: provider).contains(mode)
    }

    func setMode(_ mode: PlatformRoamingMode, selected: Bool, for provider: MusicProvider) {
        guard mode != .auto else { return }
        var modes = roamingModes(for: provider)
        if selected {
            if !modes.contains(mode) { modes.append(mode) }
        } else {
            // A participating platform keeps at least one lane.
            guard modes.count > 1 else { return }
            modes.removeAll { $0 == mode }
        }
        modes.sort {
            (PlatformRoamingMode.laneModes.firstIndex(of: $0) ?? 0)
                < (PlatformRoamingMode.laneModes.firstIndex(of: $1) ?? 0)
        }
        configuredLanes[provider.rawValue] = modes.map(\.rawValue)
        syncLegacyMode(for: provider)
        scheduleTailReplacement()
    }

    func laneWeight(_ mode: PlatformRoamingMode, for provider: MusicProvider) -> Int {
        let lane = AggregateRoamingLane(provider: provider, mode: mode, weight: 1)
        return min(max(configuredWeights[lane.key] ?? 1, 1), 3)
    }

    func setLaneWeight(_ weight: Int, mode: PlatformRoamingMode, for provider: MusicProvider) {
        let lane = AggregateRoamingLane(provider: provider, mode: mode, weight: 1)
        configuredWeights[lane.key] = min(max(weight, 1), 3)
        scheduleTailReplacement()
    }

    /// All lanes that would fetch right now, platform order preserved.
    func selectedLanes(for providers: [MusicProvider]? = nil) -> [AggregateRoamingLane] {
        (providers ?? selectedProviders).flatMap { provider in
            roamingModes(for: provider).map { mode in
                AggregateRoamingLane(provider: provider, mode: mode,
                                     weight: laneWeight(mode, for: provider))
            }
        }
    }

    /// Legacy single-mode accessors, kept for existing callers.
    func roamingMode(for provider: MusicProvider) -> PlatformRoamingMode {
        let modes = roamingModes(for: provider)
        return modes.count == PlatformRoamingMode.laneModes.count ? .auto : (modes.first ?? .auto)
    }

    func setRoamingMode(_ mode: PlatformRoamingMode, for provider: MusicProvider) {
        configuredLanes[provider.rawValue] = (mode == .auto
            ? PlatformRoamingMode.laneModes : [mode]).map(\.rawValue)
        syncLegacyMode(for: provider)
        scheduleTailReplacement()
    }

    private func syncLegacyMode(for provider: MusicProvider) {
        configuredModes[provider.rawValue] = roamingMode(for: provider).rawValue
    }

    var activeSourcesSummary: String {
        let names = selectedProviders.map(\.name)
        if names.isEmpty { return "请先登录任意音乐平台" }
        return names.joined(separator: " + ")
    }

    // MARK: - Session lifecycle

    /// Starts a fresh aggregate radio session. Lanes fetch concurrently;
    /// the first usable batch starts playback (after a short grace for
    /// near-simultaneous lanes so the opening queue is mixed), later
    /// lanes append to the queue tail. A failed start never touches
    /// whatever is playing.
    func startRoaming(in player: PlayerService? = nil) async {
        let player = player ?? PlayerService.shared
        guard !isLoading else { return }
        let providers = selectedProviders
        let lanes = selectedLanes(for: providers)
        guard !providers.isEmpty, !lanes.isEmpty else {
            lastError = "请先登录至少一个音乐平台后再开启聚合电台"
            ToastCenter.shared.show("请先登录至少一个音乐平台")
            return
        }

        lastError = nil
        sessionGeneration += 1
        let generation = sessionGeneration
        beginLoading(generation)
        defer { endLoading(generation) }

        var buckets = [[Track]](repeating: [], count: lanes.count)
        var started = false
        var graceElapsed = false
        var cancelled = false
        var arrivedLanes: Set<Int> = []

        await withTaskGroup(of: (Int, [Track]).self) { group in
            for (index, lane) in lanes.enumerated() {
                group.addTask { @MainActor in (index, await self.fetchLane(lane)) }
            }
            group.addTask {
                try? await Task.sleep(nanoseconds: UInt64(Self.firstBatchGraceSeconds * 1_000_000_000))
                return (-1, [])
            }
            for await (index, tracks) in group {
                // The queue was replaced while fetching: whatever the
                // user chose meanwhile wins.
                guard generation == sessionGeneration else {
                    cancelled = true
                    group.cancelAll()
                    break
                }
                if index == -1 {
                    graceElapsed = true
                } else {
                    arrivedLanes.insert(index)
                    if !tracks.isEmpty { buckets[index] = tracks.shuffled() }
                }
                if !started {
                    guard graceElapsed || index != -1 && lanes.count == 1 else { continue }
                    // Leave room for lanes still in flight so a fast
                    // platform cannot fill the whole opening queue.
                    let pending = lanes.count - arrivedLanes.count
                    let batch = Self.interleaveAndDeduplicate(
                        buckets: buckets, weights: lanes.map(\.weight),
                        limit: pending > 0 ? 45 : Self.initialQueueLimit)
                    guard !batch.isEmpty else { continue }
                    started = true
                    beginSession(with: batch, providers: providers, player: player)
                } else if index >= 0, !tracks.isEmpty {
                    appendToTail(tracks, weight: lanes[index].weight, player: player)
                }
            }
        }
        guard !cancelled, generation == sessionGeneration else { return }
        guard started else {
            lastError = "暂时没有拉取到电台推荐歌曲，请稍后重试"
            ToastCenter.shared.show("暂时没有获取到聚合电台歌曲，请稍后重试")
            return
        }
        let summary = providers.map(\.name).joined(separator: " · ")
        ToastCenter.shared.show("已开启聚合电台（\(summary)，共 \(totalTracksQueued) 首）")
        RunLog.info(.playback, "启动聚合电台：\(summary)，载入 \(totalTracksQueued) 首")
    }

    private func beginSession(with batch: [Track], providers: [MusicProvider], player: PlayerService) {
        sessionID = UUID().uuidString
        seenTracks = batch
        seenIdentityKeys = Set(batch.map(\.identityKey))
        seenTrackSignatures = Set(batch.map(Self.normalizedSignature(for:)))
        ownedIdentityKeys = seenIdentityKeys
        activeProviders = providers
        totalTracksQueued = batch.count
        isActiveSession = true
        refillCooldownUntil = .distantPast
        player.play(tracks: batch, source: .daily, isAggregateRoaming: true)
        observeQueue(of: player)
        persistSession()
    }

    /// Later lanes (and refills) join at the queue tail, never as
    /// play-next insertions that would jump ahead of the radio order.
    private func appendToTail(_ tracks: [Track], weight: Int, player: PlayerService) {
        let room = max(0, Self.initialQueueLimit - totalTracksQueued)
        guard room > 0 else { return }
        let fresh = Self.interleaveAndDeduplicate(
            buckets: [tracks.shuffled()], weights: [weight],
            excludingIdentityKeys: seenIdentityKeys,
            excludingSignatures: seenTrackSignatures,
            excludingTracks: seenTracks,
            limit: room)
        guard !fresh.isEmpty else { return }
        register(fresh)
        player.appendToQueueTail(fresh)
        persistSession()
    }

    private func register(_ fresh: [Track]) {
        for track in fresh {
            seenIdentityKeys.insert(track.identityKey)
            seenTrackSignatures.insert(Self.normalizedSignature(for: track))
            ownedIdentityKeys.insert(track.identityKey)
        }
        seenTracks.append(contentsOf: fresh)
        if seenTracks.count > 600 { seenTracks.removeFirst(seenTracks.count - 600) }
        totalTracksQueued += fresh.count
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
        tailReplacementTask?.cancel()
        tailReplacementTask = nil
        queueObservation?.cancel()
        queueObservation = nil
        guard isActiveSession else { return }
        isActiveSession = false
        activeProviders = []
        totalTracksQueued = 0
        seenTrackSignatures = []
        seenIdentityKeys = []
        seenTracks = []
        ownedIdentityKeys = []
        sessionID = nil
        UserDefaults.standard.removeObject(forKey: Self.sessionKey)
    }

    // MARK: - Tail refill

    /// Appends another batch of deduplicated songs at the queue tail.
    /// Automatic refills stay silent; manual ones report like before.
    func appendMore(to player: PlayerService? = nil, automatic: Bool = false) async {
        let player = player ?? PlayerService.shared
        guard isActiveSession, !isLoading else { return }
        let lanes = selectedLanes()
        guard !lanes.isEmpty else { return }
        let generation = sessionGeneration
        beginLoading(generation)
        defer { endLoading(generation) }

        let existing = player.queue + player.shuffledQueue + player.playNextList
        let fresh = await fetchBatch(
            lanes: lanes,
            excludingIdentityKeys: seenIdentityKeys.union(existing.map(\.identityKey)),
            excludingSignatures: seenTrackSignatures,
            excludingTracks: seenTracks + existing)
        guard isActiveSession, generation == sessionGeneration else { return }
        guard !fresh.isEmpty else {
            if automatic {
                refillCooldownUntil = Date().addingTimeInterval(60)
            } else {
                ToastCenter.shared.show("已加载全部可用电台曲目")
            }
            return
        }
        register(fresh)
        player.appendToQueueTail(fresh)
        persistSession()
        if !automatic {
            ToastCenter.shared.show("已为聚合电台续播 \(fresh.count) 首新歌")
        }
    }

    /// Watches the queue so the radio refills itself before it runs
    /// dry. Remaining counts the real play order (shuffled included)
    /// plus manual play-next insertions.
    private func observeQueue(of player: PlayerService) {
        queueObservation?.cancel()
        queueObservation = Publishers.CombineLatest4(
            player.$currentIndex, player.$queue, player.$shuffledQueue, player.$playNextList
        )
        .sink { [weak self, weak player] _, _, _, _ in
            guard let self, let player, self.isActiveSession, !self.isLoading,
                  Date() >= self.refillCooldownUntil,
                  player.currentIndex >= 0 else { return }
            let remaining = max(0, player.activeQueue.count - player.currentIndex - 1)
                + player.playNextList.count
            guard remaining <= Self.refillThreshold else { return }
            Task { @MainActor in await self.appendMore(to: player, automatic: true) }
        }
    }

    // MARK: - Configuration change: replace the unplayed tail

    /// Debounced: dragging through toggles/steppers replaces the tail
    /// once, with the final configuration.
    private func scheduleTailReplacement() {
        guard isActiveSession else { return }
        tailReplacementTask?.cancel()
        tailReplacementTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 1_000_000_000)
            guard !Task.isCancelled, let self else { return }
            await self.replaceUnplayedTail()
        }
    }

    /// Fetches with the new configuration first; only on success are
    /// the session's unplayed tracks swapped out. The current track,
    /// already-played tracks and manual additions are untouched, and
    /// a failed fetch leaves the old tail exactly as it was.
    private func replaceUnplayedTail() async {
        let player = PlayerService.shared
        guard isActiveSession, !isLoading else {
            if isActiveSession { scheduleTailReplacement() }
            return
        }
        let lanes = selectedLanes()
        guard !lanes.isEmpty else { return }
        let generation = sessionGeneration
        beginLoading(generation)
        defer { endLoading(generation) }

        let active = player.activeQueue
        let current = player.currentIndex
        let upcoming = current >= 0 && current + 1 < active.count
            ? Array(active[(current + 1)...]) : []
        let ownedUpcoming = upcoming.filter { ownedIdentityKeys.contains($0.identityKey) }
        let kept = Array(active.prefix(max(0, current + 1)))
            + upcoming.filter { !ownedIdentityKeys.contains($0.identityKey) }
            + player.playNextList
        // Removed-but-unplayed songs may come back if the new
        // configuration still selects them; played ones may not.
        let reusableKeys = Set(ownedUpcoming.map(\.identityKey))
        let reusableSigs = Set(ownedUpcoming.map(Self.normalizedSignature(for:)))
        let fresh = await fetchBatch(
            lanes: lanes,
            excludingIdentityKeys: seenIdentityKeys.subtracting(reusableKeys)
                .union(kept.map(\.identityKey)),
            excludingSignatures: seenTrackSignatures.subtracting(reusableSigs),
            excludingTracks: kept + seenTracks.filter { !reusableKeys.contains($0.identityKey) })
        guard isActiveSession, generation == sessionGeneration, !fresh.isEmpty else { return }

        let removed = player.removeUnplayedTracks(identityKeys: reusableKeys)
        ownedIdentityKeys.subtract(removed.map(\.identityKey))
        totalTracksQueued = max(0, totalTracksQueued - removed.count)
        register(fresh)
        player.appendToQueueTail(fresh)
        activeProviders = selectedProviders
        persistSession()
        ToastCenter.shared.show("已按新配置更新聚合电台队列（\(fresh.count) 首）")
        RunLog.info(.playback, "聚合电台配置变更：替换尾部 \(removed.count) 首 → \(fresh.count) 首")
    }

    // MARK: - Session persistence

    private struct PersistedSession: Codable {
        var sessionID: String
        var providers: [String]
        var ownedIdentityKeys: [String]
        var seenIdentityKeys: [String]
        var seenSignatures: [String]
        var totalTracksQueued: Int
    }

    private func persistSession() {
        guard isActiveSession, let sessionID else { return }
        let session = PersistedSession(
            sessionID: sessionID,
            providers: activeProviders.map(\.rawValue),
            ownedIdentityKeys: Array(ownedIdentityKeys),
            seenIdentityKeys: Array(seenIdentityKeys),
            seenSignatures: Array(seenTrackSignatures),
            totalTracksQueued: totalTracksQueued)
        if let data = try? JSONEncoder().encode(session) {
            UserDefaults.standard.set(data, forKey: Self.sessionKey)
        }
    }

    /// After a relaunch the player restores its queue from disk; if
    /// that queue is the persisted radio session's, revive the
    /// session so tail refill and tail replacement keep working.
    /// Anything else leaves the session dormant (and cleared).
    func restoreSessionIfMatches(player: PlayerService) {
        guard !isActiveSession,
              let data = UserDefaults.standard.data(forKey: Self.sessionKey),
              let session = try? JSONDecoder().decode(PersistedSession.self, from: data)
        else { return }
        let owned = Set(session.ownedIdentityKeys)
        let queueKeys = Set(player.queue.map(\.identityKey) + player.playNextList.map(\.identityKey))
        let currentKey = player.currentTrack?.identityKey
        guard let currentKey, owned.contains(currentKey),
              !owned.intersection(queueKeys).isEmpty else {
            UserDefaults.standard.removeObject(forKey: Self.sessionKey)
            return
        }
        sessionID = session.sessionID
        ownedIdentityKeys = owned.intersection(queueKeys)
        seenIdentityKeys = Set(session.seenIdentityKeys)
        seenTrackSignatures = Set(session.seenSignatures)
        seenTracks = (player.queue + player.playNextList)
            .filter { seenIdentityKeys.contains($0.identityKey) }
        let available = AggregateMode.shared.browsingProviders
        activeProviders = available.filter { session.providers.contains($0.rawValue) }
        if activeProviders.isEmpty { activeProviders = selectedProviders }
        totalTracksQueued = session.totalTracksQueued
        isActiveSession = true
        observeQueue(of: player)
        RunLog.info(.playback, "恢复聚合电台会话：队列 \(queueKeys.count) 首")
    }

    // MARK: - Fetching

    private func fetchBatch(
        lanes: [AggregateRoamingLane],
        excludingIdentityKeys: Set<String>,
        excludingSignatures: Set<String>,
        excludingTracks: [Track]
    ) async -> [Track] {
        var buckets = [[Track]](repeating: [], count: lanes.count)
        await withTaskGroup(of: (Int, [Track]).self) { group in
            for (index, lane) in lanes.enumerated() {
                group.addTask { @MainActor in (index, await self.fetchLane(lane)) }
            }
            for await (index, tracks) in group where !tracks.isEmpty {
                buckets[index] = tracks.shuffled()
            }
        }
        return Self.interleaveAndDeduplicate(
            buckets: buckets, weights: lanes.map(\.weight),
            excludingIdentityKeys: excludingIdentityKeys,
            excludingSignatures: excludingSignatures,
            excludingTracks: excludingTracks,
            limit: Self.initialQueueLimit)
    }

    /// One lane with a hard timeout: a hung platform contributes
    /// nothing instead of holding back the whole radio.
    private func fetchLane(_ lane: AggregateRoamingLane) async -> [Track] {
        await withTaskGroup(of: [Track]?.self) { group in
            group.addTask { @MainActor in
                await self.fetchTracks(for: lane.provider, mode: lane.mode)
            }
            group.addTask {
                try? await Task.sleep(nanoseconds: Self.laneTimeoutSeconds * 1_000_000_000)
                return nil
            }
            let first = await group.next() ?? nil
            group.cancelAll()
            return first ?? []
        }
    }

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
