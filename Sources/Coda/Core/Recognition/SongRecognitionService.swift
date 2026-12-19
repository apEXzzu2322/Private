import Accelerate
import AVFoundation
import Foundation
import os
import ShazamKit

enum RecognitionEngineSource: String, Codable, Equatable, Sendable {
    case netease = "网易云曲库"
    case shazam = "Shazam 曲库"
    case lyricSearch = "歌词检索"
}

struct RecognizedSong: Codable, Identifiable, Equatable, Sendable {
    let id: String
    let title: String
    let artist: String
    let album: String?
    let coverURL: String?
    let releaseYear: String?
    var sourceEngine: RecognitionEngineSource
    let recognizedAt: Date

    init(
        id: String,
        title: String,
        artist: String,
        album: String?,
        coverURL: String?,
        releaseYear: String?,
        sourceEngine: RecognitionEngineSource = .shazam,
        recognizedAt: Date
    ) {
        self.id = id
        self.title = title
        self.artist = artist
        self.album = album
        self.coverURL = coverURL
        self.releaseYear = releaseYear
        self.sourceEngine = sourceEngine
        self.recognizedAt = recognizedAt
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        title = try c.decode(String.self, forKey: .title)
        artist = try c.decode(String.self, forKey: .artist)
        album = try c.decodeIfPresent(String.self, forKey: .album)
        coverURL = try c.decodeIfPresent(String.self, forKey: .coverURL)
        releaseYear = try c.decodeIfPresent(String.self, forKey: .releaseYear)
        sourceEngine = (try? c.decode(RecognitionEngineSource.self, forKey: .sourceEngine)) ?? .shazam
        recognizedAt = try c.decode(Date.self, forKey: .recognizedAt)
    }

    var searchQuery: String {
        artist.isEmpty ? title : "\(title) \(artist)"
    }
}

struct PlatformTrackHit: Identifiable, Equatable, Sendable {
    let id: String
    let provider: MusicProvider
    let track: Track
}

/// Persistent local history of recognized songs (deduplicated, newest first, max 30).
@MainActor
final class SongRecognitionHistoryStore: ObservableObject {
    static let shared = SongRecognitionHistoryStore()

    @Published private(set) var items: [RecognizedSong] = []

    private let fileURL: URL
    private let maxItems = 30

    init(fileURL: URL = CodaDirectories.applicationSupport("Recognition").appendingPathComponent("history.json")) {
        self.fileURL = fileURL
        load()
    }

    func record(_ song: RecognizedSong) {
        let keyTitle = song.title.lowercased()
        let keyArtist = song.artist.lowercased()
        items.removeAll { $0.title.lowercased() == keyTitle && $0.artist.lowercased() == keyArtist }
        items.insert(song, at: 0)
        if items.count > maxItems {
            items = Array(items.prefix(maxItems))
        }
        persist()
    }

    func remove(_ id: String) {
        items.removeAll { $0.id == id }
        persist()
    }

    func clearAll() {
        items = []
        persist()
    }

    private func load() {
        guard let data = try? Data(contentsOf: fileURL),
              let saved = try? JSONDecoder().decode([RecognizedSong].self, from: data) else { return }
        items = saved
    }

    private func persist() {
        do {
            try FileManager.default.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            let data = try JSONEncoder().encode(items)
            try data.write(to: fileURL, options: .atomic)
        } catch {
            // Non-fatal history write failure
        }
    }
}

/// Cross-platform (macOS + iOS, including free personal signing / LiveContainer)
/// dual-engine real-time song recognition + 4-platform aggregated search service.
///
/// Acoustic Fingerprint Engines (run in parallel):
/// 1. **NetEase Cloud Music AFP (`NeteaseAudioFingerprint`)**: Pure Swift + vDSP,
///    zero WASM, covers massive Chinese catalog (Mandopop, Douyin hits, DJ, Guofeng, indie, covers).
/// 2. **Shazam Global/CN (`SHSignatureGenerator` + `0xCAFE2580`)**: Apple hardware-accelerated
///    on-device fingerprint without requiring paid ShazamKit entitlement.
///
/// Platform Playback Aggregation (all 4 major platforms searched concurrently):
/// - 网易云音乐 / QQ 音乐 / 酷狗音乐 / 汽水音乐 (active platform shown first).
///
/// Zero idle resource usage: `AVAudioEngine` & buffers exist only while actively listening.
@MainActor
final class SongRecognitionService: ObservableObject {
    static let shared = SongRecognitionService()

    enum InputMode: String, CaseIterable, Identifiable {
        #if os(macOS)
        case systemAudio = "本机声音（内录）"
        #endif
        case microphone = "麦克风收音"

        var id: String { rawValue }
    }

    enum Phase: Equatable {
        case idle
        case listening(elapsed: Double, level: Float, status: String)
        case matched(primary: RecognizedSong, alternates: [RecognizedSong], hits: [PlatformTrackHit])
        case notFound(String)
        case failed(String)
    }

    static var searchProviders: [MusicProvider] {
        let active = AggregateMode.shared.searchProviders.filter { $0.supports(.searchSongs) }
        if !active.isEmpty { return active }
        let supported = MusicProvider.allCases.filter { $0.supports(.searchSongs) && $0.rawValue != "spotify" }
        return supported.isEmpty ? [.netease] : supported
    }

    private nonisolated static let log = Logger(subsystem: "wow.caicai.coda", category: "song-recognition")
    private nonisolated static let signatureMagic = Data([0x80, 0x25, 0xFE, 0xCA])

    private static let session: URLSession = {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.httpCookieStorage = nil
        cfg.httpShouldSetCookies = false
        cfg.httpCookieAcceptPolicy = .never
        cfg.urlCache = nil
        cfg.timeoutIntervalForRequest = 10
        cfg.timeoutIntervalForResource = 12
        return URLSession(configuration: cfg)
    }()

    @Published private(set) var phase: Phase = .idle
    @Published private(set) var isSearchingPlatforms = false
    #if os(macOS)
    @Published var preferredInputMode: InputMode = .systemAudio
    #else
    @Published var preferredInputMode: InputMode = .microphone
    #endif

    private var audioEngine: AVAudioEngine?
    #if os(macOS)
    private var systemAudioCapture: AnyObject?
    #endif
    private var monitorTask: Task<Void, Never>?
    private var fileTask: Task<Void, Never>?
    private var sessionToken = UUID()
    /// True only while this service switched the iOS session to record;
    /// teardown restores playback category only then, so file/history
    /// flows never touch the playing session.
    private var didSwitchToRecordSession = false
    private let signatureQueue = DispatchQueue(label: "wow.caicai.coda.shazam-sig", qos: .userInitiated)

    private init() {}

    /// Extracts the `0xCAFE2580` acoustic fingerprint payload from Apple's `SHSignature.dataRepresentation`
    /// (which wraps it in a 12-byte `80 25 80 25` v2 header).
    nonisolated static func extractShazamPayload(from dataRepresentation: Data) -> Data {
        if let range = dataRepresentation.range(of: signatureMagic) {
            return dataRepresentation.subdata(in: range.lowerBound..<dataRepresentation.count)
        }
        return dataRepresentation
    }

    func startListening(mode: InputMode? = nil) {
        stop()
        let activeMode = mode ?? preferredInputMode
        preferredInputMode = activeMode
        let token = UUID()
        sessionToken = token

        #if os(macOS)
        let isSystemTap = (activeMode == .systemAudio)
        #else
        let isSystemTap = false
        #endif

        phase = .listening(
            elapsed: 0,
            level: 0,
            status: isSystemTap ? "正在连接本机系统音频内录…" : "正在请求麦克风权限…"
        )

        monitorTask = Task { @MainActor [weak self] in
            guard let self else { return }

            final class DualCaptureState: @unchecked Sendable {
                let shazamGen = SHSignatureGenerator()
                var shazamAppendedSeconds: Double = 0
                // Compact 8 kHz mono ring for NetEase AFP (max 16s = 128,000 floats ≈ 500 KB)
                var pcm8k: [Float] = []
                var resamplePhase: Double = 0
                var lpX1: Float = 0, lpX2: Float = 0, lpY1: Float = 0, lpY2: Float = 0
                var lpSampleRate: Double = 0
                var lpB0: Float = 1, lpB1: Float = 0, lpB2: Float = 0, lpA1: Float = 0, lpA2: Float = 0
                var latestLevel: Float = 0
                var hasAudio = false
                let max8kSamples = 16 * 8_000

                private func ensureLowPass(sampleRate: Double) {
                    guard abs(sampleRate - lpSampleRate) > 1.0 else { return }
                    lpSampleRate = sampleRate
                    lpX1 = 0; lpX2 = 0; lpY1 = 0; lpY2 = 0
                    guard sampleRate > NeteaseAudioFingerprint.sampleRate * 1.15 else {
                        lpB0 = 1; lpB1 = 0; lpB2 = 0; lpA1 = 0; lpA2 = 0
                        return
                    }
                    let w0 = 2.0 * Double.pi * 3_600.0 / sampleRate
                    let cosW0 = cos(w0)
                    let alpha = sin(w0) / sqrt(2.0)
                    let a0 = 1.0 + alpha
                    lpB0 = Float(((1.0 - cosW0) * 0.5) / a0)
                    lpB1 = Float((1.0 - cosW0) / a0)
                    lpB2 = lpB0
                    lpA1 = Float((-2.0 * cosW0) / a0)
                    lpA2 = Float((1.0 - alpha) / a0)
                }

                func appendMonoForNetease(_ samples: [Float], sampleRate: Double) {
                    let count = samples.count
                    guard count > 0, sampleRate > 0, pcm8k.count < max8kSamples else { return }
                    ensureLowPass(sampleRate: sampleRate)
                    var filtered = [Float](repeating: 0, count: count)
                    if sampleRate > NeteaseAudioFingerprint.sampleRate * 1.15 {
                        for i in 0..<count {
                            let x0 = samples[i]
                            let y0 = lpB0 * x0 + lpB1 * lpX1 + lpB2 * lpX2 - lpA1 * lpY1 - lpA2 * lpY2
                            lpX2 = lpX1; lpX1 = x0
                            lpY2 = lpY1; lpY1 = y0
                            filtered[i] = y0
                        }
                    } else {
                        filtered = samples
                    }
                    let step = sampleRate / NeteaseAudioFingerprint.sampleRate
                    var pos = resamplePhase
                    while pos < Double(count) && pcm8k.count < max8kSamples {
                        let k = Int(pos)
                        let frac = Float(pos - Double(k))
                        let s: Float = (frac == 0 || k + 1 >= count) ? filtered[k] : (filtered[k] * (1 - frac) + filtered[k + 1] * frac)
                        pcm8k.append(s)
                        pos += step
                    }
                    resamplePhase = pos - Double(count)
                }
            }
            let capState = DualCaptureState()
            capState.pcm8k.reserveCapacity(8_000 * 14)
            let sigQueue = self.signatureQueue
            let neteaseSessionID = UUID().uuidString.lowercased()

            let ingestPCM: @Sendable (AVAudioPCMBuffer) -> Void = { buffer in
                guard buffer.frameLength > 0,
                      let monoSamples = Self.extractCanonicalMonoSamples(from: buffer) else { return }
                let frames = monoSamples.count
                var rms: Float = 0
                vDSP_rmsqv(monoSamples, 1, &rms, vDSP_Length(frames))
                let db = 20.0 * log10f(max(rms, 1e-6))
                let normLevel = max(0.0, min(1.0, (db + 58.0) / 46.0))
                let sampleRate = buffer.format.sampleRate

                sigQueue.async {
                    capState.latestLevel = normLevel
                    if rms > 0.0008 { capState.hasAudio = true }
                    // Always build a canonical 1-channel Float32 buffer at a Shazam-compatible rate
                    // inside the serial queue so multi-channel Mac mic arrays (3/4/8 ch) never silently fail.
                    if capState.shazamAppendedSeconds < 11.5,
                       let shazamBuffer = Self.makeCanonicalShazamBuffer(fromMono: monoSamples, sampleRate: sampleRate) {
                        do {
                            try capState.shazamGen.append(shazamBuffer, at: nil)
                            capState.shazamAppendedSeconds += Double(shazamBuffer.frameLength) / shazamBuffer.format.sampleRate
                        } catch {
                            Self.log.warning("Shazam append failed: \(error.localizedDescription, privacy: .public)")
                        }
                    }
                    capState.appendMonoForNetease(monoSamples, sampleRate: sampleRate)
                }
            }

            if isSystemTap {
                #if os(macOS)
                if #available(macOS 14.2, *) {
                    let capture = MacSystemAudioCapture()
                    do {
                        try capture.start(onBuffer: ingestPCM)
                        self.systemAudioCapture = capture
                    } catch {
                        self.phase = .failed(error.localizedDescription)
                        return
                    }
                } else {
                    self.phase = .failed("系统音频内录需要 macOS 14.2 及以上版本，请切换为「麦克风收音」")
                    return
                }
                #endif
            } else {
                let granted = await Self.requestMicrophonePermission()
                guard !Task.isCancelled, self.sessionToken == token else { return }
                guard granted else {
                    self.phase = .failed("未获得麦克风权限，请在系统设置中允许 Coda 使用麦克风后再试")
                    return
                }

                PlayerService.shared.pause()

                #if os(iOS)
                do {
                    let audioSession = AVAudioSession.sharedInstance()
                    if (try? audioSession.setCategory(.playAndRecord, mode: .default, options: [.defaultToSpeaker, .allowBluetooth])) == nil {
                        try audioSession.setCategory(.record, mode: .default, options: [])
                    }
                    try audioSession.setActive(true)
                    self.didSwitchToRecordSession = true
                } catch {
                    self.teardownAudioOnly()
                    self.phase = .failed("无法开启录音会话：\(error.localizedDescription)")
                    return
                }
                #endif

                let engine = AVAudioEngine()
                let inputNode = engine.inputNode
                let hwFormat = inputNode.outputFormat(forBus: 0)
                guard hwFormat.sampleRate > 0, hwFormat.channelCount > 0 else {
                    self.teardownAudioOnly()
                    self.phase = .failed("未检测到可用的麦克风设备")
                    return
                }

                inputNode.installTap(onBus: 0, bufferSize: 2048, format: nil) { buffer, _ in
                    ingestPCM(buffer)
                }

                do {
                    engine.prepare()
                    try engine.start()
                } catch {
                    inputNode.removeTap(onBus: 0)
                    self.teardownAudioOnly()
                    self.phase = .failed("启动麦克风失败：\(error.localizedDescription)")
                    return
                }
                self.audioEngine = engine
            }

            let startedAt = Date()
            // Progressive checkpoints matching NetEase adaptive buckets (3, 6, 9, 12, 15s) + Shazam
            let probeCheckpoints: [Double] = [3.5, 6.2, 9.2, 12.2, 15.0]
            var nextProbeIndex = 0
            var probeInFlight = false
            var lastNetworkError: String?

            while !Task.isCancelled && self.sessionToken == token {
                try? await Task.sleep(for: .milliseconds(100))
                guard !Task.isCancelled, self.sessionToken == token else { return }

                let elapsed = Date().timeIntervalSince(startedAt)
                let (level, hasAudio) = await withCheckedContinuation { cont in
                    sigQueue.async { cont.resume(returning: (capState.latestLevel, capState.hasAudio)) }
                }

                let status: String
                if elapsed < 3.2 {
                    if isSystemTap {
                        status = hasAudio ? "正在内录本机音频并提取双引擎声纹…" : "等待本机声音输出（请确认音乐或视频正在播放）…"
                    } else {
                        status = hasAudio ? "正在聆听并提取双引擎声纹…" : "请靠近音源或调大外放音量…"
                    }
                } else {
                    status = "正在并行检索网易云 + Shazam 曲库…"
                }
                // Quantised + equality-guarded: the 100ms loop must not
                // republish (and redraw the capsule) when nothing visible
                // changed. Waveform still tracks level at 0.02 steps.
                let nextPhase = Phase.listening(
                    elapsed: (elapsed * 10).rounded() / 10,
                    level: (level * 50).rounded() / 50,
                    status: status)
                if nextPhase != self.phase { self.phase = nextPhase }

                if nextProbeIndex < probeCheckpoints.count,
                   elapsed >= probeCheckpoints[nextProbeIndex],
                   !probeInFlight {
                    nextProbeIndex += 1
                    probeInFlight = true

                    let snapshot: (SHSignature, [Float]) = await withCheckedContinuation { cont in
                        sigQueue.async {
                            cont.resume(returning: (capState.shazamGen.signature(), capState.pcm8k))
                        }
                    }

                    let (matches, errMsg) = await Self.queryBothEngines(
                        shazamSignature: snapshot.0,
                        mono8kPCM: snapshot.1,
                        neteaseSessionID: neteaseSessionID,
                        attempt: nextProbeIndex
                    )
                    if let errMsg { lastNetworkError = errMsg }

                    if let primary = matches.first {
                        guard !Task.isCancelled, self.sessionToken == token else { return }
                        self.teardownAudioOnly()
                        let alternates = Array(matches.dropFirst().prefix(4))
                        await self.finishWithMatch(primary: primary, alternates: alternates, token: token)
                        return
                    }
                    probeInFlight = false
                }

                if elapsed >= 16.2 {
                    self.teardownAudioOnly()
                    if let err = lastNetworkError {
                        self.phase = .failed("识曲请求失败：\(err)")
                    } else if isSystemTap && !hasAudio {
                        self.phase = .notFound("未采集到本机音频输出：请确认电脑正在播放音乐/视频，并在「系统设置 → 隐私与安全性 → 屏幕与系统音频录制」中允许 Coda")
                    } else {
                        self.phase = .notFound("网易云与 Shazam 曲库均未匹配到此片段；可重试或在下方输入 1 句听到的歌词跨四平台搜索")
                    }
                    return
                }
            }
        }
    }

    /// Directly recognizes the audio of the track currently playing inside Coda.
    func recognizeCurrentPlayingTrack() {
        guard let track = PlayerService.shared.currentTrack else {
            phase = .failed("当前没有正在播放的歌曲")
            return
        }
        stop()
        let token = UUID()
        sessionToken = token
        phase = .listening(elapsed: 0, level: 0.4, status: "正在读取当前播放歌曲音频…")
        fileTask = Task { @MainActor [weak self] in
            guard let self else { return }
            // Our build has no accompaniment coordinator: the current
            // track is recognisable only when a complete cached/downloaded
            // file is already on disk. Streaming-only playback degrades
            // to the message below instead of pretending to record it.
            let localURL = await DownloadManager.shared.cachedAudioInfos(for: track).last?.fileURL
            guard !Task.isCancelled, self.sessionToken == token else { return }
            guard let localURL else {
                self.phase = .failed("当前歌曲尚未完整缓存，无法识别当前播放；请先缓冲/下载，或改用音频文件识别")
                return
            }
            self.recognizeAudioFile(at: localURL)
        }
    }

    /// Identifies a song directly from a local audio file across BOTH NetEase & Shazam,
    /// trying 25% offset first and automatically retrying 50% (chorus) if needed.
    func recognizeAudioFile(at url: URL) {
        stop()
        let token = UUID()
        sessionToken = token
        phase = .listening(elapsed: 0, level: 0.45, status: "正在提取本地音频双引擎声纹…")

        fileTask = Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                let offsets: [Double] = [0.25, 0.52, 0.08]
                var lastErr: String?
                for (idx, ratio) in offsets.enumerated() {
                    guard !Task.isCancelled, self.sessionToken == token else { return }
                    self.phase = .listening(
                        elapsed: Double(idx + 1),
                        level: idx == 0 ? 0.55 : 0.72,
                        status: idx == 0 ? "正在并行检索网易云 + Shazam 曲库…" : "主歌未命中，自动尝试副歌片段（第 \(idx + 1) 段）…"
                    )
                    let sample = try await Task.detached(priority: .userInitiated) {
                        try Self.sampleFile(url: url, offsetRatio: ratio)
                    }.value
                    let (matches, err) = await Self.queryBothEngines(
                        shazamSignature: sample.shazamSignature,
                        mono8kPCM: sample.mono8kPCM
                    )
                    if let err { lastErr = err }
                    if let primary = matches.first {
                        guard !Task.isCancelled, self.sessionToken == token else { return }
                        await self.finishWithMatch(primary: primary, alternates: Array(matches.dropFirst().prefix(4)), token: token)
                        return
                    }
                    if sample.totalDurationSec <= 12 { break }
                }
                guard !Task.isCancelled, self.sessionToken == token else { return }
                if let lastErr {
                    self.phase = .failed("识别失败：\(lastErr)")
                } else {
                    self.phase = .notFound("已采样多个片段，暂未在网易云与 Shazam 曲库中匹配到该歌曲")
                }
            } catch is CancellationError {
                return
            } catch {
                guard !Task.isCancelled, self.sessionToken == token else { return }
                self.phase = .failed("读取或识别音频失败：\(error.localizedDescription)")
            }
        }
    }

    /// Searches all 4 music platforms directly using a remembered lyric line or phrase.
    func searchByLyricPhrase(_ phrase: String) {
        let trimmed = phrase.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        stop()
        let token = UUID()
        sessionToken = token
        let pseudo = RecognizedSong(
            id: "lyric-\(Int(Date().timeIntervalSince1970))",
            title: trimmed,
            artist: "歌词跨平台检索",
            album: nil,
            coverURL: nil,
            releaseYear: nil,
            sourceEngine: .lyricSearch,
            recognizedAt: Date()
        )
        phase = .matched(primary: pseudo, alternates: [], hits: [])
        isSearchingPlatforms = true
        fileTask = Task { @MainActor [weak self] in
            guard let self else { return }
            let hits = await Self.searchAllFourPlatforms(query: trimmed, fallbackTitle: trimmed)
            guard !Task.isCancelled, self.sessionToken == token else { return }
            self.isSearchingPlatforms = false
            self.phase = .matched(primary: pseudo, alternates: [], hits: hits)
        }
    }

    /// Switches the active matched candidate (e.g., from a cover hit to the studio original)
    /// and re-runs the 4-platform playable track search.
    func selectAlternateCandidate(_ candidate: RecognizedSong, allCandidates: [RecognizedSong]) {
        let token = sessionToken
        let remaining = allCandidates.filter { $0.id != candidate.id }
        SongRecognitionHistoryStore.shared.record(candidate)
        phase = .matched(primary: candidate, alternates: remaining, hits: [])
        isSearchingPlatforms = true
        fileTask?.cancel()
        fileTask = Task { @MainActor [weak self] in
            guard let self else { return }
            let hits = await Self.searchAllFourPlatforms(query: candidate.searchQuery, fallbackTitle: candidate.title)
            guard !Task.isCancelled, self.sessionToken == token else { return }
            self.isSearchingPlatforms = false
            self.phase = .matched(primary: candidate, alternates: remaining, hits: hits)
        }
    }

    /// Plays a cross-platform hit in-place using v0.1.7's track-scoped provider routing
    /// without mutating or disrupting Aggregate Mode / sidebar context.
    func playHit(_ hit: PlatformTrackHit, in allHits: [PlatformTrackHit]) {
        let sameProviderTracks = allHits.filter { $0.provider == hit.provider }.map(\.track)
        let queue = sameProviderTracks.isEmpty ? [hit.track] : sameProviderTracks
        queue.forEach { PlatformCatalogStore.shared.restore($0) }
        PlatformCatalogStore.shared.restore(hit.track)
        ToastCenter.shared.show("正在通过 \(hit.provider.name) 播放")
        PlayerService.shared.play(tracks: queue, source: .none, startAt: hit.track)
    }

    /// Inlined microphone permission (our build has no karaoke engine).
    private static func requestMicrophonePermission() async -> Bool {
        #if os(iOS)
        if #available(iOS 17.0, *) {
            return await AVAudioApplication.requestRecordPermission()
        }
        return await withCheckedContinuation { continuation in
            AVAudioSession.sharedInstance().requestRecordPermission { granted in
                continuation.resume(returning: granted)
            }
        }
        #else
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized:
            return true
        case .notDetermined:
            return await AVCaptureDevice.requestAccess(for: .audio)
        default:
            return false
        }
        #endif
    }

    func stop() {
        sessionToken = UUID()
        monitorTask?.cancel()
        monitorTask = nil
        fileTask?.cancel()
        fileTask = nil
        teardownAudioOnly()
        isSearchingPlatforms = false
        phase = .idle
    }

    private func teardownAudioOnly() {
        audioEngine?.inputNode.removeTap(onBus: 0)
        audioEngine?.stop()
        audioEngine = nil
        #if os(macOS)
        if #available(macOS 14.2, *), let capture = systemAudioCapture as? MacSystemAudioCapture {
            capture.stop()
        }
        systemAudioCapture = nil
        #endif
        #if os(iOS)
        if didSwitchToRecordSession {
            didSwitchToRecordSession = false
            // Restore through PlayerService so the user's
            // 与其他应用同播 setting (mixWithOthers vs longFormAudio)
            // is honoured instead of being overwritten here.
            PlayerService.shared.restorePlaybackAudioSession()
        }
        #endif
    }

    private func finishWithMatch(primary: RecognizedSong, alternates: [RecognizedSong], token: UUID) async {
        SongRecognitionHistoryStore.shared.record(primary)
        phase = .matched(primary: primary, alternates: alternates, hits: [])
        isSearchingPlatforms = true
        defer { if sessionToken == token { isSearchingPlatforms = false } }

        let hits = await Self.searchAllFourPlatforms(query: primary.searchQuery, fallbackTitle: primary.title)
        guard !Task.isCancelled, sessionToken == token else { return }
        phase = .matched(primary: primary, alternates: alternates, hits: hits)
    }

    /// Concurrently searches all 4 built-in music platforms (网易云 / QQ / 酷狗 / 汽水)
    /// without mutating the user's active tab, ordering current platform first.
    static func searchAllFourPlatforms(query: String, fallbackTitle: String, limitPerProvider: Int = 4) async -> [PlatformTrackHit] {
        let active = MusicProviderContext.shared.current
        var providers = searchProviders
        if let idx = providers.firstIndex(of: active) {
            providers.remove(at: idx)
            providers.insert(active, at: 0)
        } else {
            providers.insert(active, at: 0)
        }

        struct ProviderTracks: Sendable {
            let provider: MusicProvider
            let tracks: [Track]
        }
        let resultsByProvider = await withTaskGroup(of: ProviderTracks.self) { group in
            for provider in providers {
                group.addTask {
                    let tracks = await searchSingleProvider(provider, query: query, fallbackTitle: fallbackTitle, limit: limitPerProvider)
                    return ProviderTracks(provider: provider, tracks: tracks)
                }
            }
            var dict: [MusicProvider: [Track]] = [:]
            for await item in group {
                dict[item.provider] = item.tracks
            }
            return dict
        }

        var merged: [PlatformTrackHit] = []
        for provider in providers {
            for track in resultsByProvider[provider] ?? [] {
                merged.append(PlatformTrackHit(id: "\(provider.rawValue):\(track.id)", provider: provider, track: track))
            }
        }
        return merged
    }

    nonisolated private static func searchSingleProvider(_ provider: MusicProvider, query: String, fallbackTitle: String, limit: Int) async -> [Track] {
        let queries = query == fallbackTitle ? [query] : [query, fallbackTitle]
        for q in queries where !q.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            do {
                let page = try await MusicProviderContext.scope(provider) {
                    try await MusicLibrary.search(q, type: .songs, limit: limit, offset: 0)
                }
                let tracks = page.songs ?? []
                if !tracks.isEmpty {
                    await MainActor.run {
                        tracks.forEach { PlatformCatalogStore.shared.restore($0) }
                    }
                    return Array(tracks.prefix(limit))
                }
            } catch {
                continue
            }
        }
        return []
    }

    // MARK: - Dual-Engine Parallel Query

    nonisolated private static func queryBothEngines(
        shazamSignature: SHSignature,
        mono8kPCM: [Float],
        neteaseSessionID: String = UUID().uuidString.lowercased(),
        attempt: Int = 1
    ) async -> ([RecognizedSong], String?) {
        async let shazamOutcome: (RecognizedSong?, String?) = {
            guard shazamSignature.duration >= 2.0 else { return (nil, nil) }
            do {
                return (try await queryShazam(signature: shazamSignature), nil)
            } catch {
                return (nil, error.localizedDescription)
            }
        }()

        async let neteaseOutcome: ([RecognizedSong], String?) = {
            let sec = Double(mono8kPCM.count) / NeteaseAudioFingerprint.sampleRate
            guard let (used, formDur) = NeteaseAudioFingerprint.chooseAdaptiveLength(sec) else {
                return ([], nil)
            }
            let targetCount = Int((used * NeteaseAudioFingerprint.sampleRate).rounded())
            var slice: [Float]
            if mono8kPCM.count >= targetCount {
                // Take the latest window (cleaner than initial tap startup transient)
                slice = Array(mono8kPCM.suffix(targetCount))
            } else {
                slice = mono8kPCM + [Float](repeating: 0, count: targetCount - mono8kPCM.count)
            }
            guard let fp = NeteaseAudioFingerprint.generateFrom8k(slice, formDuration: formDur) else {
                return ([], nil)
            }
            do {
                return (try await NeteaseAudioFingerprint.recognizeCandidates(
                    fingerprint: fp,
                    sessionID: neteaseSessionID,
                    attempt: attempt
                ), nil)
            } catch {
                return ([], error.localizedDescription)
            }
        }()

        let (shazamHit, shazamErr) = await shazamOutcome
        let (ncmHits, ncmErr) = await neteaseOutcome

        let merged = mergeMatches(shazamHit: shazamHit, neteaseHits: ncmHits)
        let err = merged.isEmpty ? (ncmErr ?? shazamErr) : nil
        return (merged, err)
    }

    /// Merges Shazam + NetEase hits cleanly, deduplicating by title and preferring official studio releases over fan covers.
    nonisolated static func mergeMatches(shazamHit: RecognizedSong?, neteaseHits: [RecognizedSong]) -> [RecognizedSong] {
        var combined: [RecognizedSong] = []
        let ncmTop = neteaseHits.first
        let ncmTopIsCover: Bool = {
            guard let t = ncmTop?.title.lowercased() else { return false }
            return t.contains("翻自") || t.contains("cover") || t.contains("伴奏")
        }()

        if let shazamHit, let ncmTop {
            // If NetEase returned a clean studio version, put it alongside Shazam;
            // if NetEase's top hit is a fan cover/instrumental while Shazam gave the original, put Shazam first.
            if ncmTopIsCover {
                combined.append(shazamHit)
                combined.append(contentsOf: neteaseHits)
            } else {
                combined.append(ncmTop)
                combined.append(shazamHit)
                combined.append(contentsOf: neteaseHits.dropFirst())
            }
        } else if let ncmTop {
            combined.append(ncmTop)
            combined.append(contentsOf: neteaseHits.dropFirst())
        } else if let shazamHit {
            combined.append(shazamHit)
        }

        var seen = Set<String>()
        return combined.filter { item in
            let k = "\(item.title.lowercased())::\(item.artist.lowercased())"
            return seen.insert(k).inserted
        }
    }

    // MARK: - Local File Dual Sampling

    struct FileSample {
        let shazamSignature: SHSignature
        let mono8kPCM: [Float]
        let totalDurationSec: Double
    }

    nonisolated static func sampleFile(url: URL, offsetRatio: Double) throws -> FileSample {
        let accessed = url.startAccessingSecurityScopedResource()
        defer { if accessed { url.stopAccessingSecurityScopedResource() } }

        // Fast path: direct audio files supported by AVAudioFile.
        if let file = try? AVAudioFile(forReading: url),
           file.processingFormat.sampleRate > 0,
           file.length > 0 {
            let format = file.processingFormat
            let durationSec = Double(file.length) / format.sampleRate
            let sampleSeconds = min(9.0, durationSec)
            let startSec = durationSec > sampleSeconds + 2.0 ? min(durationSec - sampleSeconds, durationSec * offsetRatio) : 0
            file.framePosition = AVAudioFramePosition(startSec * format.sampleRate)

            let totalFrames = AVAudioFrameCount(min(Double(file.length - file.framePosition), sampleSeconds * format.sampleRate))
            guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: totalFrames) else {
                throw NSError(domain: "SongRecognitionService", code: 2, userInfo: [NSLocalizedDescriptionKey: "无法分配音频缓冲区"])
            }
            try file.read(into: buffer, frameCount: totalFrames)
            return try buildFileSample(from: buffer, totalDurationSec: durationSec, sampleSeconds: sampleSeconds)
        }

        // General path: extract audio track from screen recordings / videos (.mov, .mp4, .m4v)
        // or compressed containers via AVAssetReader.
        return try sampleMediaAssetWithReader(url: url, offsetRatio: offsetRatio)
    }

    nonisolated private static func buildFileSample(
        from buffer: AVAudioPCMBuffer,
        totalDurationSec: Double,
        sampleSeconds: Double
    ) throws -> FileSample {
        let generator = SHSignatureGenerator()
        try generator.append(buffer, at: nil)
        let shazamSig = generator.signature()

        let readCount = Int(buffer.frameLength)
        var mono8k: [Float] = []
        if let ch0 = buffer.floatChannelData?[0], readCount > 0 {
            let mono = Array(UnsafeBufferPointer(start: ch0, count: readCount))
            let targetSamples = Int((min(sampleSeconds, 9.0) * NeteaseAudioFingerprint.sampleRate).rounded())
            mono8k = NeteaseAudioFingerprint.resampleTo8k(mono, inputSampleRate: buffer.format.sampleRate, count: targetSamples)
        }
        return FileSample(shazamSignature: shazamSig, mono8kPCM: mono8k, totalDurationSec: totalDurationSec)
    }

    nonisolated static func sampleMediaAssetWithReader(url: URL, offsetRatio: Double) throws -> FileSample {
        let asset = AVURLAsset(url: url)
        guard let audioTrack = asset.tracks(withMediaType: .audio).first else {
            throw NSError(domain: "SongRecognitionService", code: 3, userInfo: [NSLocalizedDescriptionKey: "该文件不包含可识别的音轨（如为录屏请确认已开启声音）"])
        }
        let durationSec = max(CMTimeGetSeconds(asset.duration), 0)
        guard durationSec.isFinite, durationSec > 0.5 else {
            throw NSError(domain: "SongRecognitionService", code: 4, userInfo: [NSLocalizedDescriptionKey: "媒体时长过短，无法提取声纹"])
        }

        let targetSampleRate: Double = 44_100
        let sampleSeconds = min(9.0, durationSec)
        let startSec = durationSec > sampleSeconds + 2.0 ? min(durationSec - sampleSeconds, durationSec * offsetRatio) : 0

        let reader = try AVAssetReader(asset: asset)
        reader.timeRange = CMTimeRange(
            start: CMTime(seconds: startSec, preferredTimescale: 600),
            duration: CMTime(seconds: sampleSeconds, preferredTimescale: 600)
        )
        let outputSettings: [String: Any] = [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVSampleRateKey: targetSampleRate,
            AVNumberOfChannelsKey: 1,
            AVLinearPCMBitDepthKey: 32,
            AVLinearPCMIsFloatKey: true,
            AVLinearPCMIsBigEndianKey: false,
            AVLinearPCMIsNonInterleaved: false
        ]
        let trackOutput = AVAssetReaderTrackOutput(track: audioTrack, outputSettings: outputSettings)
        trackOutput.alwaysCopiesSampleData = false
        guard reader.canAdd(trackOutput) else {
            throw NSError(domain: "SongRecognitionService", code: 5, userInfo: [NSLocalizedDescriptionKey: "无法解码该媒体文件的音轨"])
        }
        reader.add(trackOutput)
        guard reader.startReading() else {
            throw reader.error ?? NSError(domain: "SongRecognitionService", code: 6, userInfo: [NSLocalizedDescriptionKey: "读取音轨失败"])
        }

        let maxFrames = Int((sampleSeconds * targetSampleRate).rounded()) + 4096
        var samples: [Float] = []
        samples.reserveCapacity(maxFrames)

        while let sampleBuffer = trackOutput.copyNextSampleBuffer() {
            guard let blockBuffer = CMSampleBufferGetDataBuffer(sampleBuffer) else { continue }
            var length = 0
            var dataPtr: UnsafeMutablePointer<Int8>?
            let status = CMBlockBufferGetDataPointer(blockBuffer, atOffset: 0, lengthAtOffsetOut: nil, totalLengthOut: &length, dataPointerOut: &dataPtr)
            guard status == kCMBlockBufferNoErr, let dataPtr, length > 0 else { continue }
            let count = length / MemoryLayout<Float>.size
            let floatPtr = UnsafeRawPointer(dataPtr).assumingMemoryBound(to: Float.self)
            let remaining = maxFrames - samples.count
            if remaining <= 0 { break }
            let toCopy = min(count, remaining)
            samples.append(contentsOf: UnsafeBufferPointer(start: floatPtr, count: toCopy))
        }
        reader.cancelReading()

        guard samples.count >= Int(targetSampleRate * 1.5),
              let pcmFormat = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: targetSampleRate, channels: 1, interleaved: false),
              let pcmBuffer = AVAudioPCMBuffer(pcmFormat: pcmFormat, frameCapacity: AVAudioFrameCount(samples.count)),
              let dst = pcmBuffer.floatChannelData?[0] else {
            throw NSError(domain: "SongRecognitionService", code: 7, userInfo: [NSLocalizedDescriptionKey: "未能从该视频/音频文件中提取足够的有效音频片段"])
        }
        pcmBuffer.frameLength = AVAudioFrameCount(samples.count)
        samples.withUnsafeBufferPointer { src in
            if let base = src.baseAddress {
                memcpy(dst, base, samples.count * MemoryLayout<Float>.size)
            }
        }
        return try buildFileSample(from: pcmBuffer, totalDurationSec: durationSec, sampleSeconds: sampleSeconds)
    }

    // MARK: - Shazam Public Discovery Query

    nonisolated private static func queryShazam(signature: SHSignature) async throws -> RecognizedSong? {
        let payloadSig = extractShazamPayload(from: signature.dataRepresentation)
        guard !payloadSig.isEmpty else { return nil }

        let u1 = UUID().uuidString.uppercased()
        let u2 = UUID().uuidString.uppercased()
        let endpointString = "https://amp.shazam.com/discovery/v5/zh/CN/iphone/-/tag/\(u1)/\(u2)?sync=true&webv3=true&sampling=true&connected=&shazamapiversion=v3&sharehub=true&hubv5minorversion=v5.1&hidelb=true&video=v3"
        guard let url = URL(string: endpointString) else { return nil }

        let nowMS = Int(Date().timeIntervalSince1970 * 1000)
        let sampleMS = max(1000, Int((signature.duration * 1000).rounded()))
        let body: [String: Any] = [
            "geolocation": ["altitude": 300, "latitude": 39.9, "longitude": 116.4],
            "signature": [
                "samplems": sampleMS,
                "timestamp": nowMS,
                "uri": "data:audio/vnd.shazam.sig;base64,\(payloadSig.base64EncodedString())"
            ],
            "timestamp": nowMS,
            "timezone": TimeZone.current.identifier
        ]

        var request = URLRequest(url: url, timeoutInterval: 10)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("zh-CN", forHTTPHeaderField: "Content-Language")
        request.setValue("Shazam/5141 CFNetwork/1496.0.7 Darwin/23.5.0", forHTTPHeaderField: "User-Agent")
        request.httpBody = try JSONSerialization.data(withJSONObject: body)

        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else { return nil }
        guard (200...299).contains(http.statusCode) else {
            throw NSError(domain: "SongRecognitionService", code: http.statusCode,
                          userInfo: [NSLocalizedDescriptionKey: "Shazam 返回状态码 \(http.statusCode)"])
        }
        return parseRecognitionResponse(data)
    }

    // MARK: - Canonical Mono PCM & Shazam Format Helpers

    /// Downmixes any channel layout / PCM sample format (Float32 / Int16 / Int32, interleaved or planar)
    /// into a clean mono Float32 array so multi-channel Mac mic arrays & system taps never fail recognition.
    nonisolated static func extractCanonicalMonoSamples(from buffer: AVAudioPCMBuffer) -> [Float]? {
        let frames = Int(buffer.frameLength)
        let channels = max(1, Int(buffer.format.channelCount))
        guard frames > 0 else { return nil }
        var mono = [Float](repeating: 0, count: frames)
        let invCh = 1.0 / Float(channels)

        if let floatData = buffer.floatChannelData {
            if buffer.format.isInterleaved {
                let src = floatData[0]
                for i in 0..<frames {
                    var sum: Float = 0
                    let base = i * channels
                    for c in 0..<channels { sum += src[base + c] }
                    mono[i] = sum * invCh
                }
            } else {
                for c in 0..<channels {
                    let src = floatData[c]
                    for i in 0..<frames { mono[i] += src[i] * invCh }
                }
            }
            return mono
        }

        if let int16Data = buffer.int16ChannelData {
            let scale: Float = invCh / 32768.0
            if buffer.format.isInterleaved {
                let src = int16Data[0]
                for i in 0..<frames {
                    var sum: Float = 0
                    let base = i * channels
                    for c in 0..<channels { sum += Float(src[base + c]) }
                    mono[i] = sum * scale
                }
            } else {
                for c in 0..<channels {
                    let src = int16Data[c]
                    for i in 0..<frames { mono[i] += Float(src[i]) * scale }
                }
            }
            return mono
        }

        if let int32Data = buffer.int32ChannelData {
            let scale: Float = invCh / 2_147_483_648.0
            if buffer.format.isInterleaved {
                let src = int32Data[0]
                for i in 0..<frames {
                    var sum: Float = 0
                    let base = i * channels
                    for c in 0..<channels { sum += Float(src[base + c]) }
                    mono[i] = sum * scale
                }
            } else {
                for c in 0..<channels {
                    let src = int32Data[c]
                    for i in 0..<frames { mono[i] += Float(src[i]) * scale }
                }
            }
            return mono
        }
        return nil
    }

    /// Builds a guaranteed ShazamKit-compatible mono Float32 buffer (48k / 44.1k / 32k / 16k),
    /// resampling exotic hardware rates (e.g. 96k/24k) to 44.1 kHz with gentle gain lift for quiet room mics.
    nonisolated static func makeCanonicalShazamBuffer(fromMono samples: [Float], sampleRate: Double) -> AVAudioPCMBuffer? {
        guard !samples.isEmpty, sampleRate > 0 else { return nil }
        let supportedRates: [Double] = [48_000, 44_100, 32_000, 16_000]
        let targetRate: Double = supportedRates.contains(where: { abs($0 - sampleRate) < 10 }) ? sampleRate : 44_100
        let outputSamples: [Float]
        if abs(targetRate - sampleRate) < 10 {
            outputSamples = samples
        } else {
            let outCount = max(1, Int((Double(samples.count) * targetRate / sampleRate).rounded()))
            let step = sampleRate / targetRate
            var resampled = [Float](repeating: 0, count: outCount)
            for i in 0..<outCount {
                let pos = Double(i) * step
                let k = min(samples.count - 1, Int(pos))
                let frac = Float(pos - Double(k))
                resampled[i] = (k + 1 < samples.count) ? (samples[k] * (1 - frac) + samples[k + 1] * frac) : samples[k]
            }
            outputSamples = resampled
        }
        guard let fmt = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: targetRate, channels: 1, interleaved: false),
              let buf = AVAudioPCMBuffer(pcmFormat: fmt, frameCapacity: AVAudioFrameCount(outputSamples.count)),
              let dst = buf.floatChannelData?[0] else {
            return nil
        }
        buf.frameLength = AVAudioFrameCount(outputSamples.count)
        outputSamples.withUnsafeBufferPointer { src in
            if let base = src.baseAddress {
                memcpy(dst, base, outputSamples.count * MemoryLayout<Float>.size)
            }
        }
        return buf
    }

    nonisolated static func parseRecognitionResponse(_ data: Data) -> RecognizedSong? {
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let track = obj["track"] as? [String: Any],
              let title = track["title"] as? String, !title.isEmpty else {
            return nil
        }
        let artist = (track["subtitle"] as? String) ?? ""
        let images = track["images"] as? [String: Any]
        let cover = (images?["coverarthq"] as? String) ?? (images?["coverart"] as? String)
        var album: String?
        var year: String?
        if let sections = track["sections"] as? [[String: Any]] {
            for sec in sections where (sec["type"] as? String) == "SONG" {
                if let metadata = sec["metadata"] as? [[String: Any]] {
                    for entry in metadata {
                        let label = (entry["title"] as? String) ?? ""
                        let text = (entry["text"] as? String) ?? ""
                        if label == "专辑" || label.lowercased() == "album" { album = text }
                        if label == "发行时间" || label.lowercased() == "released" { year = text }
                    }
                }
            }
        }
        let key = (track["key"] as? String) ?? UUID().uuidString
        return RecognizedSong(
            id: "shz-\(key)-\(Int(Date().timeIntervalSince1970))",
            title: title,
            artist: artist,
            album: album,
            coverURL: cover,
            releaseYear: year,
            sourceEngine: .shazam,
            recognizedAt: Date()
        )
    }
}
