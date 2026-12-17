// SPDX-License-Identifier: AGPL-3.0-only
// 专属适配：91vrvd/Coda Studio 调音 -> 用户 Coda-Public-0.1.7-my-ui。
// 放置位置：Sources/Coda/Core/Player/Studio/StudioTuning.swift（与三个 Studio 文件同目录）
//
// 关键结构事实（已核对用户源码）：
// - AudioPlaybackDeck.load() 每首歌新建 AudioPlayer，第 122 行 autoMixEqualizer.attach(to: player)
// - AutoMixDeckTransitionController 有两个 deck（双引擎过渡），AVAudioNode 不能同时挂两个 engine，
//   因此每个 deck 必须有独立的 StudioAudioChain 实例，禁止共享单例节点。
@preconcurrency import AVFoundation
import Combine
import Foundation

/// 全局调音状态：开关 + 当前预设，持久化到 UserDefaults；变更广播给所有 deck 的处理器。
@MainActor
final class StudioTuningController: ObservableObject {
    static let shared = StudioTuningController()

    @Published var enabled: Bool {
        didSet { UserDefaults.standard.set(enabled, forKey: "studioTuning.enabled"); broadcast() }
    }
    @Published var presetID: String {
        didSet { UserDefaults.standard.set(presetID, forKey: "studioTuning.presetID"); broadcast() }
    }
    /// 用户在设置页手动调出的参数（EQ 滑杆等），presetID == customID 时生效。
    @Published var custom: AudioEffectPreset {
        didSet {
            if let data = try? JSONEncoder().encode(custom) {
                UserDefaults.standard.set(data, forKey: "studioTuning.custom")
            }
            broadcast()
        }
    }
    static let customID = "custom.user"

    var preset: AudioEffectPreset {
        if presetID == Self.customID { return custom }
        if presetID == AudioEffectPreset.flat.id { return .flat }
        return AudioEffectPreset.builtInPresets.first { $0.id == presetID } ?? .flat
    }

    /// 手动改任意参数：以当前预设为底切到「自定义」，后续滑杆都改 custom。
    func editCustom(_ mutate: (inout AudioEffectPreset) -> Void) {
        var next = preset
        mutate(&next)
        next.name = "自定义"
        next.category = .custom
        next.isBuiltIn = false
        custom = next
        if presetID != Self.customID { presetID = Self.customID }
    }

    func resetCustom() {
        custom = .flat
        presetID = AudioEffectPreset.flat.id
    }

    private var processors: [ObjectIdentifier: WeakProcessor] = [:]
    private struct WeakProcessor { weak var value: StudioDeckProcessor? }

    private init() {
        enabled = UserDefaults.standard.object(forKey: "studioTuning.enabled") as? Bool ?? false
        presetID = UserDefaults.standard.string(forKey: "studioTuning.presetID")
            ?? AudioEffectPreset.flat.id
        if let data = UserDefaults.standard.data(forKey: "studioTuning.custom"),
           let saved = try? JSONDecoder().decode(AudioEffectPreset.self, from: data) {
            custom = saved
        } else {
            custom = .flat
        }
    }

    func register(_ processor: StudioDeckProcessor) {
        processors[ObjectIdentifier(processor)] = WeakProcessor(value: processor)
        processor.apply(enabled: enabled, preset: preset)
    }

    private func broadcast() {
        processors = processors.filter { $0.value.value != nil }
        for entry in processors.values { entry.value?.apply(enabled: enabled, preset: preset) }
    }
}

/// 每 deck 一个实例，模式与现有 AutoMixEqualizerProcessor 一致。
/// 手动渲染引擎不能挂 bypass 的 reverb/第三方 AU（91 版 streamingNodes 的教训），
/// 因此只挂当前配置真正需要的节点，配置变化时 detach 旧节点、attach 新节点。
@MainActor
final class StudioDeckProcessor {
    private let chain = StudioAudioChain(includeOutputLimiter: true)
    private weak var player: AudioPlayer?
    private var attachedNodes: [AVAudioNode] = []
    private var config: StudioRenderConfiguration = .bypass
    /// Node-set change deferred while playing (see syncGraph); cancelled and
    /// rescheduled by every newer apply/attach via `syncGeneration`.
    private var pendingSyncTask: Task<Void, Never>?
    private var syncGeneration = 0

    init() { StudioTuningController.shared.register(self) }

    /// 在 AudioPlaybackDeck.load() 里紧跟 autoMixEqualizer.attach(to: player) 调用。
    func attach(to player: AudioPlayer) {
        // The chain's nodes are reused across songs: detach them from the
        // previous player's engine first. Attaching a node that still belongs
        // to another AVAudioEngine traps. If the old player already died, its
        // engine is gone and the nodes' `engine` is nil, so nothing to do.
        pendingSyncTask?.cancel()
        pendingSyncTask = nil
        syncGeneration += 1
        if let oldPlayer = self.player, oldPlayer !== player {
            for node in attachedNodes where node.engine != nil {
                oldPlayer.detach(node: node)
            }
        }
        attachedNodes = []
        self.player = player
        let controller = StudioTuningController.shared
        apply(enabled: controller.enabled, preset: controller.preset)
    }

    func apply(enabled: Bool, preset: AudioEffectPreset) {
        if enabled, !preset.isTransparent {
            var next = StudioRenderConfiguration()
            next.fxEnabled = true
            next.eqGains = preset.eqGains
            next.preampDB = preset.preampDB
            next.reverbKind = preset.reverbKind
            next.reverbWetMix = preset.reverbWetMix
            next.dynamicsMode = preset.dynamicsMode
            next.spatialSnapshot = StudioDSPSnapshot(
                stereoWidth: preset.stereoWidth,
                spatialMode: preset.spatialMode,
                spatialDepth: preset.spatialDepth,
                bassPunch: preset.bassPunch,
                detailExciter: preset.detailExciter,
                tubeWarmth: preset.tubeWarmth,
                transientClarity: preset.transientClarity,
                softLimiterEnabled: true)
            config = next
        } else {
            config = .bypass
        }
        chain.apply(config)
        syncGraph()
    }

    private func syncGraph() {
        guard let player else { return }
        let wanted = chain.streamingNodes(for: config)
        guard wanted.count != attachedNodes.count
                || zip(wanted, attachedNodes).contains(where: { $0 !== $1 }) else {
            pendingSyncTask?.cancel()
            pendingSyncTask = nil
            return
        }
        // Rewiring the graph (detach/attach/connect) while the manual-render
        // engine is playing can trap or glitch; parameter/bypass changes from
        // chain.apply() already took effect, so only the node set is deferred
        // until playback pauses/stops (or the next song attaches). Slider
        // drags therefore only tweak parameters of already-attached nodes.
        if player.state == .playing || player.state == .running || player.state == .bufferring {
            scheduleDeferredSync(for: player)
            return
        }
        pendingSyncTask?.cancel()
        pendingSyncTask = nil
        for node in attachedNodes where node.engine != nil { player.detach(node: node) }
        // Only nodes free of any engine may be attached; a node still owned
        // elsewhere is skipped rather than trapping the whole graph change.
        let attachable = wanted.filter { $0.engine == nil }
        attachedNodes = attachable
        if !attachable.isEmpty { player.attach(nodes: attachable) }
    }

    private func scheduleDeferredSync(for player: AudioPlayer) {
        pendingSyncTask?.cancel()
        syncGeneration += 1
        let generation = syncGeneration
        pendingSyncTask = Task { [weak self, weak player] in
            // Poll briefly; give up after ~60s, the next apply/attach retries.
            for _ in 0..<120 {
                try? await Task.sleep(for: .milliseconds(500))
                guard let self, !Task.isCancelled, self.syncGeneration == generation,
                      let player, self.player === player else { return }
                if player.state != .playing && player.state != .running && player.state != .bufferring {
                    self.pendingSyncTask = nil
                    self.syncGraph()
                    return
                }
            }
        }
    }
}
