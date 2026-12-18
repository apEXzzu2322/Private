// SPDX-License-Identifier: AGPL-3.0-only
// AI 分轨胶囊的控制器：状态机 + 管线编排。严格隔离原则：
// - 进页暂停主播放、退出恢复（仅当歌曲没换、用户没在别处改意图）；
// - 分离/播放/导出全走自己的文件与引擎，失败只改本页状态；
// - 不碰主 deck、Studio、AutoMix，不改音频会话类别。
// 异常全覆盖：模型未就绪/下载失败/校验失败、流式未下载、歌曲下载
// 失败/等网络、分离取消/切歌/后台/发热/内存警告、导出失败、磁盘
// 不足、连点（代次 token + busy 守卫）。动画不在这里，界面降级即可。
#if os(iOS)
import AVFoundation
import Combine
import Darwin
import Foundation
import UIKit

@MainActor
final class AIStemController: ObservableObject {
    enum Phase: Equatable {
        case idle
        case checking
        case noTrack
        case notLocal
        case downloadingTrack(String)
        case separating(Double)
        case ready
        case failed(String)

        var isBusy: Bool {
            switch self {
            case .checking, .downloadingTrack, .separating: return true
            case .idle, .noTrack, .notLocal, .ready, .failed: return false
            }
        }
    }

    // MARK: - 界面状态

    @Published private(set) var phase: Phase = .idle
    @Published var enabled: Bool {
        didSet {
            UserDefaults.standard.set(enabled, forKey: Self.enabledKey)
            if enabled {
                prepare()
            } else {
                cancelWork()
                stopStemPlayback()
                if phase != .noTrack { phase = .idle }
            }
        }
    }
    @Published var vocalVolume: Double {
        didSet {
            UserDefaults.standard.set(vocalVolume, forKey: Self.vocalVolumeKey)
            engine.setGains(vocal: AIStemMath.gain(percent: vocalVolume),
                            accompaniment: AIStemMath.gain(percent: accompanimentVolume))
        }
    }
    @Published var accompanimentVolume: Double {
        didSet {
            UserDefaults.standard.set(accompanimentVolume, forKey: Self.accompanimentVolumeKey)
            engine.setGains(vocal: AIStemMath.gain(percent: vocalVolume),
                            accompaniment: AIStemMath.gain(percent: accompanimentVolume))
        }
    }
    @Published private(set) var isStemPlaying = false
    @Published private(set) var stemPosition: TimeInterval = 0
    @Published private(set) var stemDuration: TimeInterval = 0
    @Published private(set) var isExporting = false
    @Published private(set) var statusMessage: String?
    /// 当前胶囊绑定的歌曲名（切歌后旧分轨不冒充新歌）。
    @Published private(set) var boundTrackTitle: String?

    private static let enabledKey = "aiStems.enabled"
    private static let vocalVolumeKey = "aiStems.vocalVolume"
    private static let accompanimentVolumeKey = "aiStems.accompanimentVolume"

    // MARK: - 内部状态

    private let player = PlayerService.shared
    private let modelStore = AIStemModelStore.shared
    private let engine = AIStemPlaybackEngine()
    private var entered = false
    /// 进页时主播放是否在播/有播放意图，退出时据此恢复。
    private var wasPlayingOnEnter = false
    private var boundTrack: Track?
    private var readyTrackKey: String?
    private var vocalURL: URL?
    private var accompanimentURL: URL?
    private var stemStarted = false
    private var stemFinished = false
    /// 工作代次：每次新管线/取消都递增，旧任务迟到结果一律丢弃，
    /// 连点、切歌、关开关都不会让旧结果覆盖新状态。
    private var generation = 0
    private var workTask: Task<Void, Never>?
    private var positionTask: Task<Void, Never>?
    private var exportDirectory: URL?
    private var observers: [NSObjectProtocol] = []

    init() {
        let defaults = UserDefaults.standard
        enabled = defaults.bool(forKey: Self.enabledKey)
        vocalVolume = Self.clampedVolume(
            defaults.object(forKey: Self.vocalVolumeKey) as? Double ?? 100)
        accompanimentVolume = Self.clampedVolume(
            defaults.object(forKey: Self.accompanimentVolumeKey) as? Double ?? 100)
        engine.onFinished = { [weak self] _ in
            guard let self else { return }
            self.isStemPlaying = false
            self.stemFinished = true
            self.stemPosition = self.stemDuration
            self.positionTask?.cancel()
            self.positionTask = nil
        }
        registerObservers()
    }

    deinit {
        observers.forEach { NotificationCenter.default.removeObserver($0) }
    }

    private static func clampedVolume(_ value: Double) -> Double {
        value.isFinite ? min(max(value, 0), 100) : 100
    }

    var engineAvailable: Bool { AIStemSeparatorRegistry.isEngineAvailable }
    var canRetry: Bool {
        switch phase {
        case .failed, .notLocal, .idle: return enabled
        case .checking, .noTrack, .downloadingTrack, .separating, .ready: return false
        }
    }

    // MARK: - 进出胶囊

    /// 进页：绑定当前歌曲，暂停主播放。重复调用（视图重建）无副作用。
    func enter() {
        guard !entered else { return }
        entered = true
        boundTrack = player.currentTrack
        boundTrackTitle = boundTrack.map { "\($0.name) · \($0.artistNames)" }
        wasPlayingOnEnter = player.displayIsPlaying || player.isPlaying
            || player.playbackIntent
        if wasPlayingOnEnter {
            player.pause()
        }
        modelStore.refresh()
        if boundTrack == nil {
            phase = .noTrack
        } else if enabled {
            prepare()
        } else {
            phase = .idle
        }
    }

    /// 退出：取消分离/轮询、停分轨引擎、按条件恢复主播放。
    /// 模型下载与歌曲下载不取消（共享任务，回来能看进度）。
    func exit() {
        guard entered else { return }
        entered = false
        cancelWork()
        stopStemPlayback()
        engine.stop()
        stemStarted = false
        // 只在歌曲没换、且主播放仍是被我们暂停的状态时恢复；
        // 用户在锁屏/耳机上改过意图或已切歌，就不擅自开播。
        if wasPlayingOnEnter,
           let boundTrack,
           player.currentTrack?.identityKey == boundTrack.identityKey,
           !player.playbackIntent, !player.displayIsPlaying {
            player.togglePlayPause()
        }
        wasPlayingOnEnter = false
    }

    /// 切歌（远程控制、队列自动推进等）：取消旧管线，明确报错，
    /// 不把旧分轨安到新歌上，也不擅自恢复主播放。
    func handleTrackChange() {
        guard entered else { return }
        let currentKey = player.currentTrack?.identityKey
        guard currentKey != boundTrack?.identityKey else { return }
        cancelWork()
        stopStemPlayback()
        engine.stop()
        stemStarted = false
        readyTrackKey = nil
        vocalURL = nil
        accompanimentURL = nil
        wasPlayingOnEnter = false
        boundTrack = player.currentTrack
        boundTrackTitle = boundTrack.map { "\($0.name) · \($0.artistNames)" }
        phase = boundTrack == nil ? .noTrack
            : .failed(AIStemError.trackChanged.errorDescription ?? "歌曲已切换")
    }

    /// 切后台：分离是 GPU 重活，后台必须停；分轨播放也暂停。
    /// 模型/歌曲下载交给系统与下载管理器，回来刷新状态。
    func handleBackground() {
        guard entered else { return }
        if case .separating = phase {
            cancelWork()
            phase = .failed(AIStemError.backgrounded.errorDescription ?? "已切到后台")
        }
        if isStemPlaying {
            engine.pause()
            isStemPlaying = false
            positionTask?.cancel()
            positionTask = nil
        }
    }

    func handleForeground() {
        guard entered else { return }
        modelStore.refresh()
    }

    // MARK: - 准备管线

    func retry() {
        guard enabled, !phase.isBusy else { return }
        boundTrack = player.currentTrack
        boundTrackTitle = boundTrack.map { "\($0.name) · \($0.artistNames)" }
        guard boundTrack != nil else {
            phase = .noTrack
            return
        }
        prepare()
    }

    /// 模型刚下载完成时由界面调用：开关开着就自动续上管线。
    func modelDidBecomeReady() {
        guard entered, enabled, !phase.isBusy, phase != .ready else { return }
        prepare()
    }

    private func prepare() {
        guard entered, enabled else { return }
        guard let track = boundTrack ?? player.currentTrack else {
            phase = .noTrack
            return
        }
        boundTrack = track
        // 同一首已分好且引擎已载入：直接 ready，不重跑。
        if readyTrackKey == track.identityKey, engine.isLoaded {
            phase = .ready
            return
        }
        cancelWork()
        generation += 1
        let generation = generation
        phase = .checking
        statusMessage = nil
        workTask = Task { [weak self] in
            await self?.runPipeline(track: track, generation: generation)
        }
    }

    private func runPipeline(track: Track, generation: Int) async {
        do {
            // 1) 本地文件前提：已下载或已完整缓存；流式先下载。
            guard let source = await resolveLocalSource(track: track) else {
                guard isCurrent(generation) else { return }
                phase = .notLocal
                return
            }
            // lease 持有到转换完成，防缓存清理把源文件删掉。
            defer { source.release() }
            guard isCurrent(generation) else { return }

            let directory = AIStemAudioIO.trackDirectory(identityKey: track.identityKey)
            let vocal = directory.appendingPathComponent("vocals.wav")
            let accompaniment = directory.appendingPathComponent("accompaniment.wav")
            let metaURL = directory.appendingPathComponent("meta.json")
            let fingerprint = Self.fingerprint(of: source.url)

            // 2) 缓存命中：同一源文件分过就直接用，不需要引擎/模型。
            if let meta = AIStemCacheMeta.load(from: metaURL),
               meta.sourceByteCount == fingerprint.byteCount,
               meta.sourceModifiedAt == fingerprint.modifiedAt,
               meta.modelFileName == AIStemModelSpec.fileName,
               meta.frames > 0,
               Self.fileSize(at: vocal) >= Int64(meta.frames) * AIStemAudioIO.bytesPerFrame,
               Self.fileSize(at: accompaniment)
                   >= Int64(meta.frames) * AIStemAudioIO.bytesPerFrame {
                try finishReady(track: track, vocal: vocal,
                                accompaniment: accompaniment, generation: generation)
                return
            }

            // 3) 引擎与模型就绪检查：未就绪明确状态，不假装能分。
            guard let provider = AIStemSeparatorRegistry.current,
                  provider.isAvailable
            else { throw AIStemError.engineUnavailable }
            modelStore.refresh()
            guard modelStore.state.isInstalled else {
                guard isCurrent(generation) else { return }
                phase = .idle
                statusMessage = AIStemError.modelNotReady.errorDescription
                return
            }
            guard await modelStore.verifyInstalled() else {
                throw AIStemError.verifyFailed
            }
            guard isCurrent(generation) else { return }

            // 4) 磁盘 / 发热 / 内存预检：不行就明确停，不硬闯。
            try Self.checkEnvironment()
            let estimatedFrames = Int64(max(track.duration, 1) * AIStemAudioIO.sampleRate)
            let needed = estimatedFrames * AIStemAudioIO.bytesPerFrame * 3 + 32_000_000
            if let free = AIStemModelStore.freeBytes(at: AIStemAudioIO.cacheRoot),
               free < needed {
                throw AIStemError.diskFull
            }

            // 5) 分块分离：重活在 detached 任务里跑，绝不占主线程；
            // 外层取消（关开关/切歌/退出/后台）经 handler 传给它。
            phase = .separating(0)
            let sourceURL = source.url
            let frames = try await Self.runSeparationDetached(
                source: sourceURL, directory: directory,
                vocal: vocal, accompaniment: accompaniment,
                provider: provider
            ) { [weak self] fraction in
                Task { @MainActor in
                    guard let self, self.isCurrent(generation),
                          case .separating = self.phase
                    else { return }
                    self.phase = .separating(min(max(fraction, 0), 1))
                }
            }
            guard isCurrent(generation) else { return }
            let meta = AIStemCacheMeta(
                sourceByteCount: fingerprint.byteCount,
                sourceModifiedAt: fingerprint.modifiedAt,
                modelFileName: AIStemModelSpec.fileName,
                frames: frames, sampleRate: AIStemAudioIO.sampleRate)
            try? meta.save(to: metaURL)
            try finishReady(track: track, vocal: vocal,
                            accompaniment: accompaniment, generation: generation)
        } catch is CancellationError {
            guard isCurrent(generation) else { return }
            phase = .failed(AIStemError.cancelled.errorDescription ?? "已取消")
        } catch let error as AIStemError {
            guard isCurrent(generation) else { return }
            phase = .failed(error.errorDescription ?? "分离失败")
        } catch {
            guard isCurrent(generation) else { return }
            phase = .failed(AIStemError.separationFailed(
                error.localizedDescription).errorDescription ?? "分离失败")
        }
    }

    private func finishReady(track: Track, vocal: URL, accompaniment: URL,
                             generation: Int) throws {
        guard isCurrent(generation) else { return }
        try engine.load(vocals: vocal, accompaniment: accompaniment)
        engine.setGains(vocal: AIStemMath.gain(percent: vocalVolume),
                        accompaniment: AIStemMath.gain(percent: accompanimentVolume))
        vocalURL = vocal
        accompanimentURL = accompaniment
        readyTrackKey = track.identityKey
        stemDuration = engine.duration
        stemPosition = 0
        stemStarted = false
        stemFinished = false
        isStemPlaying = false
        phase = .ready
        statusMessage = nil
    }

    private func isCurrent(_ generation: Int) -> Bool {
        entered && enabled && generation == self.generation
    }

    private func cancelWork() {
        generation += 1
        workTask?.cancel()
        workTask = nil
    }

    /// 用户主动取消分离：状态明确，可重试；半成品由管线清理。
    func cancelSeparation() {
        guard case .separating = phase else { return }
        cancelWork()
        phase = .failed(AIStemError.cancelled.errorDescription ?? "已取消")
    }

    // MARK: - 本地文件解析与歌曲下载

    private struct LocalSource {
        let url: URL
        let release: () -> Void
    }

    /// 已下载副本优先（lease 防删），其次完整缓存（retain 防清理）。
    /// 都没有返回 nil——流式歌曲必须先下载，这是明确前提。
    private func resolveLocalSource(track: Track) async -> LocalSource? {
        if let copy = try? await OfflineStore.shared.playableCopies(
            accountScope: DownloadManager.scope, trackID: track.id).first,
           let lease = try? await OfflineStore.shared.acquire(
            id: copy.descriptor.identity.id) {
            return LocalSource(url: lease.url) {
                Task { try? await OfflineStore.shared.release(lease) }
            }
        }
        if SettingsManager.shared.enableAudioCache,
           let entry = try? await AudioCache.shared.fallbackEntry(for: track.id) {
            let leaseID = await AudioCache.shared.retain(entry)
            return LocalSource(url: entry.fileURL) {
                Task { try? await AudioCache.shared.release(leaseID) }
            }
        }
        return nil
    }

    /// 轻量探测本地是否已有（轮询用，不拿 lease、不改播放记录）。
    private func hasLocalSource(track: Track) async -> Bool {
        if let copies = try? await OfflineStore.shared.playableCopies(
            accountScope: DownloadManager.scope, trackID: track.id),
           !copies.isEmpty {
            return true
        }
        if SettingsManager.shared.enableAudioCache,
           let entry = try? await AudioCache.shared.storedEntry(for: track.id),
           FileManager.default.fileExists(atPath: entry.fileURL.path) {
            return true
        }
        return false
    }

    /// 下载当前歌曲到本地（走既有下载管理器与计量网络确认，
    /// 与歌曲行下载同一口径），然后轮询到本地可用自动续管线。
    func downloadTrack() {
        guard let track = boundTrack, phase == .notLocal else { return }
        phase = .downloadingTrack(String(localized: "等待确认下载…"))
        MeteredDownloadCenter.shared.request(
            bulk: false, count: 1, network: DownloadManager.shared.network
        ) { [weak self] metered in
            Task { @MainActor in
                await DownloadManager.shared.enqueue(
                    track: track,
                    quality: SettingsManager.shared.preferredDownloadQuality.rawValue,
                    allowsMetered: metered)
                self?.startTrackDownloadPolling(track: track)
            }
        }
        // 计量确认弹窗被取消时 request 的回调不触发，状态会停在
        // downloadingTrack；轮询任务同时负责发现「没有任务在跑」
        // 并退回 notLocal，不让界面假装在下载。
        startTrackDownloadPolling(track: track)
    }

    /// 等待网络时用户明确同意用当前网络：恢复该歌曲的下载任务。
    func allowMeteredTrackDownload() {
        guard let track = boundTrack,
              let job = DownloadManager.shared.jobs.first(where: {
                  $0.track.id == track.id && $0.status == .waitingNetwork
              })
        else { return }
        Task { await DownloadManager.shared.resume(job.id, allowsMetered: true) }
    }

    var trackDownloadWaitingNetwork: Bool {
        guard let track = boundTrack else { return false }
        return DownloadManager.shared.jobs.contains {
            $0.track.id == track.id && $0.status == .waitingNetwork
        }
    }

    private func startTrackDownloadPolling(track: Track) {
        cancelWork()
        generation += 1
        let generation = generation
        workTask = Task { [weak self] in
            // 给计量确认弹窗留时间：30 秒内没有任务出现视为用户取消。
            var waitedForJob: TimeInterval = 0
            while !Task.isCancelled {
                guard let self, self.isCurrent(generation) else { return }
                if await self.hasLocalSource(track: track) {
                    self.prepare()
                    return
                }
                let job = DownloadManager.shared.jobs.first {
                    $0.track.id == track.id
                        && ![.complete, .cancelled].contains($0.status)
                }
                if let job {
                    waitedForJob = 0
                    switch job.status {
                    case .failed, .unavailable:
                        self.phase = .failed(AIStemError.downloadFailed(
                            job.errorMessage ?? job.status.label).errorDescription
                            ?? "下载失败")
                        return
                    default:
                        self.phase = .downloadingTrack(job.status.label)
                    }
                } else {
                    waitedForJob += 1
                    if waitedForJob > 30 {
                        self.phase = .notLocal
                        self.statusMessage = String(localized: "下载未开始，可重新点下载")
                        return
                    }
                }
                try? await Task.sleep(nanoseconds: 1_000_000_000)
            }
        }
    }

    // MARK: - 分轨播放

    func toggleStemPlayback() {
        guard phase == .ready else { return }
        do {
            if isStemPlaying {
                engine.pause()
                isStemPlaying = false
                positionTask?.cancel()
                positionTask = nil
            } else if !stemStarted || stemFinished {
                try engine.playFromStart()
                stemStarted = true
                stemFinished = false
                stemPosition = 0
                isStemPlaying = true
                startPositionUpdates()
            } else {
                try engine.resume()
                isStemPlaying = true
                startPositionUpdates()
            }
        } catch let error as AIStemError {
            isStemPlaying = false
            statusMessage = error.errorDescription
        } catch {
            isStemPlaying = false
            statusMessage = AIStemError.playbackFailed(
                error.localizedDescription).errorDescription
        }
    }

    func restartStemPlayback() {
        guard phase == .ready else { return }
        do {
            try engine.playFromStart()
            stemStarted = true
            stemFinished = false
            stemPosition = 0
            isStemPlaying = true
            startPositionUpdates()
        } catch let error as AIStemError {
            statusMessage = error.errorDescription
        } catch {
            statusMessage = AIStemError.playbackFailed(
                error.localizedDescription).errorDescription
        }
    }

    private func stopStemPlayback() {
        if isStemPlaying { engine.pause() }
        isStemPlaying = false
        positionTask?.cancel()
        positionTask = nil
    }

    private func startPositionUpdates() {
        positionTask?.cancel()
        positionTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 250_000_000)
                guard let self, self.isStemPlaying else { return }
                self.stemPosition = self.engine.position
            }
        }
    }

    // MARK: - 导出

    /// 导出混音（按当前滑杆增益渲染 WAV）并打开系统分享。
    func exportMix() {
        guard phase == .ready, !isExporting,
              let vocalURL, let accompanimentURL, let track = boundTrack
        else { return }
        isExporting = true
        statusMessage = nil
        let vocalGain = AIStemMath.gain(percent: vocalVolume)
        let accompanimentGain = AIStemMath.gain(percent: accompanimentVolume)
        let name = AIStemAudioIO.safeFileName(
            "\(track.name) - \(track.artistNames)", fallback: "AI分轨混音")
        Task { [weak self] in
            guard let self else { return }
            do {
                let directory = try self.freshExportDirectory()
                let destination = directory.appendingPathComponent("\(name)（混音）.wav")
                try Self.checkExportSpace(frames: Int64(self.stemDuration
                    * AIStemAudioIO.sampleRate), fileCount: 1)
                try await Task.detached(priority: .userInitiated) {
                    try AIStemAudioIO.exportMix(
                        vocals: vocalURL, accompaniment: accompanimentURL,
                        destination: destination,
                        vocalGain: vocalGain, accompanimentGain: accompanimentGain)
                }.value
                self.isExporting = false
                if self.entered { Self.share([destination]) }
            } catch let error as AIStemError {
                self.isExporting = false
                self.statusMessage = error.errorDescription
            } catch is CancellationError {
                self.isExporting = false
            } catch {
                self.isExporting = false
                self.statusMessage = AIStemError.exportFailed(
                    error.localizedDescription).errorDescription
            }
        }
    }

    /// 导出人声 + 伴奏两个 WAV 并打开系统分享。
    func exportStems() {
        guard phase == .ready, !isExporting,
              let vocalURL, let accompanimentURL, let track = boundTrack
        else { return }
        isExporting = true
        statusMessage = nil
        let name = AIStemAudioIO.safeFileName(
            "\(track.name) - \(track.artistNames)", fallback: "AI分轨")
        Task { [weak self] in
            guard let self else { return }
            do {
                let directory = try self.freshExportDirectory()
                let vocalDestination = directory.appendingPathComponent("\(name)（人声）.wav")
                let accompanimentDestination = directory
                    .appendingPathComponent("\(name)（伴奏）.wav")
                try Self.checkExportSpace(frames: Int64(self.stemDuration
                    * AIStemAudioIO.sampleRate), fileCount: 2)
                try await Task.detached(priority: .userInitiated) {
                    try FileManager.default.copyItem(at: vocalURL, to: vocalDestination)
                    do {
                        try FileManager.default.copyItem(
                            at: accompanimentURL, to: accompanimentDestination)
                    } catch {
                        try? FileManager.default.removeItem(at: vocalDestination)
                        throw error
                    }
                }.value
                self.isExporting = false
                if self.entered {
                    Self.share([vocalDestination, accompanimentDestination])
                }
            } catch let error as AIStemError {
                self.isExporting = false
                self.statusMessage = error.errorDescription
            } catch {
                self.isExporting = false
                self.statusMessage = AIStemError.exportFailed(
                    error.localizedDescription).errorDescription
            }
        }
    }

    private func freshExportDirectory() throws -> URL {
        if let exportDirectory {
            try? FileManager.default.removeItem(at: exportDirectory)
        }
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("AIStemExports-\(UUID().uuidString)", isDirectory: true)
        do {
            try FileManager.default.createDirectory(
                at: directory, withIntermediateDirectories: true)
        } catch {
            throw AIStemError.exportFailed(error.localizedDescription)
        }
        exportDirectory = directory
        return directory
    }

    private static func checkExportSpace(frames: Int64, fileCount: Int64) throws {
        let needed = frames * AIStemAudioIO.bytesPerFrame * fileCount + 16_000_000
        if let free = AIStemModelStore.freeBytes(
            at: FileManager.default.temporaryDirectory), free < needed {
            throw AIStemError.diskFull
        }
    }

    /// 系统分享（存到文件/发给其他应用）。iPad 需要 popover 锚点。
    private static func share(_ urls: [URL]) {
        guard let scene = UIApplication.shared.connectedScenes
            .first(where: { $0.activationState == .foregroundActive }) as? UIWindowScene,
              let root = scene.keyWindow?.rootViewController
        else { return }
        var presenter = root
        while let next = presenter.presentedViewController { presenter = next }
        let activity = UIActivityViewController(activityItems: urls,
                                                applicationActivities: nil)
        if let pop = activity.popoverPresentationController {
            pop.sourceView = presenter.view
            pop.sourceRect = CGRect(x: presenter.view.bounds.midX,
                                    y: presenter.view.bounds.midY, width: 0, height: 0)
            pop.permittedArrowDirections = []
        }
        presenter.present(activity, animated: true)
    }

    /// 把分离管线放到 detached 任务，并把外层取消传进去。
    /// 直接 await detached 的 value 不传播取消，所以用 handler 桥接；
    /// 取消可能先于任务创建到达，用锁盒记住并在创建后立即取消。
    private static func runSeparationDetached(
        source: URL, directory: URL, vocal: URL, accompaniment: URL,
        provider: any AIStemSeparating,
        progress: @escaping @Sendable (Double) -> Void
    ) async throws -> Int {
        final class Box: @unchecked Sendable {
            let lock = NSLock()
            var task: Task<Int, Error>?
            var cancelled = false
        }
        let box = Box()
        return try await withTaskCancellationHandler {
            let task = Task.detached(priority: .userInitiated) {
                try await separate(source: source, directory: directory,
                                   vocal: vocal, accompaniment: accompaniment,
                                   provider: provider, progress: progress)
            }
            box.lock.lock()
            box.task = task
            let alreadyCancelled = box.cancelled
            box.lock.unlock()
            if alreadyCancelled { task.cancel() }
            return try await task.value
        } onCancel: {
            box.lock.lock()
            box.cancelled = true
            let task = box.task
            box.lock.unlock()
            task?.cancel()
        }
    }

    // MARK: - 分离管线（后台）

    /// 解码 → 分块分离 → 重叠相加写人声、残差写伴奏。全部在后台
    /// 任务里串行 IO；任一步失败/取消都清掉半成品，不留假 ready。
    private static func separate(
        source: URL, directory: URL, vocal: URL, accompaniment: URL,
        provider: any AIStemSeparating,
        progress: @escaping @Sendable (Double) -> Void
    ) async throws -> Int {
        let working = directory.appendingPathComponent("original.wav")
        let vocalPartial = directory.appendingPathComponent("vocals.partial.wav")
        let accompanimentPartial = directory
            .appendingPathComponent("accompaniment.partial.wav")
        do {
            try FileManager.default.createDirectory(
                at: directory, withIntermediateDirectories: true)
            let totalFrames = try AIStemAudioIO.convertToWorkingWAV(
                source: source, destination: working)
            let planner = AIStemChunkPlanner(totalFrames: totalFrames)
            let windows = planner.windows
            guard !windows.isEmpty else {
                throw AIStemError.decodeFailed(String(localized: "音频为空"))
            }
            let originalFile = try AIStemAudioIO.openForReading(working)
            let vocalWriter = try AIStemAudioIO.makeWriter(vocalPartial)
            let accompanimentWriter = try AIStemAudioIO.makeWriter(accompanimentPartial)
            var accumulator = AIStemOverlapAdd(
                channels: AIStemAudioIO.channels, overlapFrames: planner.overlapFrames)

            for (index, window) in windows.enumerated() {
                try Task.checkCancellation()
                try checkEnvironment()
                let samples = try AIStemAudioIO.readWindow(
                    file: originalFile, start: window.start, length: window.length)
                guard samples.first?.count == window.length else {
                    throw AIStemError.decodeFailed(String(localized: "音频读取不完整"))
                }
                let vocals: [[Float]]
                do {
                    vocals = try await provider.separateVocals(
                        samples: samples, sampleRate: AIStemAudioIO.sampleRate)
                } catch is CancellationError {
                    throw CancellationError()
                } catch {
                    throw AIStemError.separationFailed(error.localizedDescription)
                }
                guard vocals.count == AIStemAudioIO.channels,
                      vocals.allSatisfy({ $0.count == window.length })
                else {
                    throw AIStemError.separationFailed(
                        String(localized: "分离引擎返回的数据不一致"))
                }
                guard let flushed = accumulator.add(
                    window: vocals, windowStart: window.start,
                    isFirst: index == 0, isLast: index == windows.count - 1)
                else {
                    throw AIStemError.separationFailed(
                        String(localized: "分块拼接失败"))
                }
                if let flushedFrames = flushed.first?.count, flushedFrames > 0 {
                    let flushStart = accumulator.flushedFrames - flushedFrames
                    let original = try AIStemAudioIO.readWindow(
                        file: originalFile, start: flushStart, length: flushedFrames)
                    let accompanimentSamples = AIStemMath.accompaniment(
                        original: original, vocals: flushed)
                    try AIStemAudioIO.append(samples: flushed, to: vocalWriter)
                    try AIStemAudioIO.append(
                        samples: accompanimentSamples, to: accompanimentWriter)
                }
                progress(Double(accumulator.flushedFrames) / Double(totalFrames))
            }
            guard accumulator.flushedFrames == totalFrames else {
                throw AIStemError.separationFailed(String(localized: "分离结果不完整"))
            }
            // 写完才把 partial 转正：中途失败/取消不会留下假成品。
            for (partial, final) in [(vocalPartial, vocal),
                                     (accompanimentPartial, accompaniment)] {
                if FileManager.default.fileExists(atPath: final.path) {
                    _ = try FileManager.default.replaceItemAt(final, withItemAt: partial)
                } else {
                    try FileManager.default.moveItem(at: partial, to: final)
                }
            }
            try? FileManager.default.removeItem(at: working)
            return totalFrames
        } catch {
            try? FileManager.default.removeItem(at: working)
            try? FileManager.default.removeItem(at: vocalPartial)
            try? FileManager.default.removeItem(at: accompanimentPartial)
            throw error
        }
    }

    /// 发热/内存预检与逐窗检查。serious 以上停；可用内存过低停。
    /// 只停分轨，不影响主播放。
    private static func checkEnvironment() throws {
        let thermal = ProcessInfo.processInfo.thermalState
        if thermal == .serious || thermal == .critical {
            throw AIStemError.thermalThrottled
        }
        let available = os_proc_available_memory()
        if available > 0, available < 350_000_000 {
            throw AIStemError.memoryPressure
        }
    }

    private static func fingerprint(of url: URL) -> (byteCount: Int64, modifiedAt: TimeInterval) {
        let attributes = try? FileManager.default.attributesOfItem(atPath: url.path)
        let size = (attributes?[.size] as? Int64) ?? -1
        // 秒级取整：JSON 往返不丢精度，缓存命中判断稳定。
        let modified = ((attributes?[.modificationDate] as? Date)?
            .timeIntervalSince1970 ?? 0).rounded(.down)
        return (size, modified)
    }

    private static func fileSize(at url: URL) -> Int64 {
        let attributes = try? FileManager.default.attributesOfItem(atPath: url.path)
        return (attributes?[.size] as? Int64) ?? -1
    }

    // MARK: - 系统通知

    private func registerObservers() {
        let center = NotificationCenter.default
        observers.append(center.addObserver(
            forName: UIApplication.didReceiveMemoryWarningNotification,
            object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                guard let self, self.entered else { return }
                if case .separating = self.phase {
                    self.cancelWork()
                    self.phase = .failed(AIStemError.memoryPressure.errorDescription
                        ?? "内存不足")
                }
            }
        })
        observers.append(center.addObserver(
            forName: ProcessInfo.thermalStateDidChangeNotification,
            object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                guard let self, self.entered else { return }
                let thermal = ProcessInfo.processInfo.thermalState
                if thermal == .serious || thermal == .critical,
                   case .separating = self.phase {
                    self.cancelWork()
                    self.phase = .failed(AIStemError.thermalThrottled.errorDescription
                        ?? "设备发热")
                }
            }
        })
        observers.append(center.addObserver(
            forName: AVAudioSession.interruptionNotification,
            object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                guard let self, self.isStemPlaying else { return }
                self.engine.pause()
                self.isStemPlaying = false
                self.positionTask?.cancel()
                self.positionTask = nil
            }
        })
    }
}
#endif
