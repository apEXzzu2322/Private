// SPDX-License-Identifier: AGPL-3.0-only
// AI 分轨的独立双轨播放引擎：自己的 AVAudioEngine + 两个人声/伴奏
// player node，增益即滑杆音量。严格隔离——不碰主播放 deck、Studio
// 调音链、AutoMix，也不改 AVAudioSession 类别（主播放持有会话，
// 进页已暂停主播放，退出恢复；这里启停失败只影响分轨页）。
#if os(iOS)
import AVFoundation
import Foundation

@MainActor
final class AIStemPlaybackEngine {
    private let engine = AVAudioEngine()
    private let vocalNode = AVAudioPlayerNode()
    private let accompanimentNode = AVAudioPlayerNode()
    private var vocalFile: AVAudioFile?
    private var accompanimentFile: AVAudioFile?
    /// 本次调度的代次：旧调度迟到的完成回调不能把新播放误报结束。
    private var scheduleGeneration = 0
    private(set) var isLoaded = false
    private(set) var duration: TimeInterval = 0
    /// 自然播完（非暂停/停止）时回调，参数是调度代次。
    var onFinished: ((Int) -> Void)?

    init() {
        engine.attach(vocalNode)
        engine.attach(accompanimentNode)
        let format = AIStemAudioIO.stereoFormat
        engine.connect(vocalNode, to: engine.mainMixerNode, format: format)
        engine.connect(accompanimentNode, to: engine.mainMixerNode, format: format)
    }

    /// 载入人声/伴奏文件并预备引擎。文件打开或引擎启动失败抛
    /// playbackFailed，调用方只在本页报错，主播放不受影响。
    func load(vocals: URL, accompaniment: URL) throws {
        stop()
        do {
            vocalFile = try AVAudioFile(forReading: vocals)
            accompanimentFile = try AVAudioFile(forReading: accompaniment)
        } catch {
            isLoaded = false
            throw AIStemError.playbackFailed(error.localizedDescription)
        }
        guard let vocalFile, let accompanimentFile,
              vocalFile.length > 0, accompanimentFile.length > 0
        else {
            isLoaded = false
            throw AIStemError.playbackFailed(String(localized: "分轨文件为空"))
        }
        duration = Double(min(vocalFile.length, accompanimentFile.length))
            / AIStemAudioIO.sampleRate
        do {
            engine.prepare()
            try engine.start()
        } catch {
            isLoaded = false
            throw AIStemError.playbackFailed(error.localizedDescription)
        }
        isLoaded = true
    }

    func setGains(vocal: Float, accompaniment: Float) {
        vocalNode.volume = min(max(vocal, 0), 1)
        accompanimentNode.volume = min(max(accompaniment, 0), 1)
    }

    /// 从头调度并播放两轨。两 node 同引擎同格式，同步起播；
    /// 连点播放由调用方用状态挡，这里重复调用等价于重播。
    func playFromStart() throws {
        guard isLoaded, let vocalFile, let accompanimentFile else {
            throw AIStemError.playbackFailed(String(localized: "分轨尚未就绪"))
        }
        if !engine.isRunning {
            do {
                try engine.start()
            } catch {
                throw AIStemError.playbackFailed(error.localizedDescription)
            }
        }
        scheduleGeneration += 1
        let generation = scheduleGeneration
        vocalNode.stop()
        accompanimentNode.stop()
        vocalFile.framePosition = 0
        accompanimentFile.framePosition = 0
        // 只在人声轨挂完成回调：两轨等长，一次回调足够；
        // 代次不匹配（已重播/停止）的迟到回调直接忽略。
        vocalNode.scheduleFile(vocalFile, at: nil) { [weak self] in
            Task { @MainActor in
                guard let self, self.scheduleGeneration == generation else { return }
                self.onFinished?(generation)
            }
        }
        accompanimentNode.scheduleFile(accompanimentFile, at: nil)
        vocalNode.play()
        accompanimentNode.play()
    }

    func pause() {
        vocalNode.pause()
        accompanimentNode.pause()
    }

    func resume() throws {
        guard isLoaded else {
            throw AIStemError.playbackFailed(String(localized: "分轨尚未就绪"))
        }
        if !engine.isRunning {
            do {
                try engine.start()
            } catch {
                throw AIStemError.playbackFailed(error.localizedDescription)
            }
        }
        vocalNode.play()
        accompanimentNode.play()
    }

    /// 当前播放位置（秒）。node 时间不可用时返回 0，不猜。
    var position: TimeInterval {
        guard let renderTime = vocalNode.lastRenderTime,
              let playerTime = vocalNode.playerTime(forNodeTime: renderTime),
              playerTime.sampleRate > 0
        else { return 0 }
        let seconds = Double(playerTime.sampleTime) / playerTime.sampleRate
        return min(max(seconds, 0), duration)
    }

    var isPlaying: Bool { vocalNode.isPlaying }

    /// 停止并释放文件。退出胶囊、切歌、关闭开关都走这里；
    /// 引擎本身停掉，不留后台占用。
    func stop() {
        scheduleGeneration += 1
        vocalNode.stop()
        accompanimentNode.stop()
        if engine.isRunning { engine.stop() }
        vocalFile = nil
        accompanimentFile = nil
        isLoaded = false
        duration = 0
    }
}
#endif
