// SPDX-License-Identifier: AGPL-3.0-only
// AI 分轨（人声 / 伴奏双轨最小版）的纯逻辑层：模型清单、错误、分块计划、
// 重叠相加与伴奏残差。这一层不碰主播放 deck、Studio、AutoMix，也不 import
// MLX——真实分离器通过 `AIStemSeparatorRegistry` 以闭包/协议注入（与归档
// `Archive/StemSeparation` 的 `StemSeparation.install` 同一思路），CodaCore
// 保持 MLX-free。
//
// 为什么本版不直接恢复 StemKit + mlx-swift：
// - mlx-swift 0.30.6 的最低平台是 iOS 17，本 app 部署目标 iOS 16（iPadOS
//   16 真机仍在用）；把依赖加进 Package.swift 会让整个 iOS 构建因平台
//   版本不符失败，等于为分轨拖垮全部功能，违反严格隔离。
// - MLX 的 Metal 内核靠 Xcode 编译 mlx.metallib 并随包签名；当前无 Xcode
//   环境无法确证未签名 IPA 里 metallib 的打包/重签名结果。
// 因此本版做完整接线（模型按需下载 + SHA 校验、本地文件前提、分块分离
// 管线、独立双轨引擎、导出、全部异常状态），分离器未注入时明确显示
// 「当前构建未包含分离引擎」，绝不假装可用。日后恢复 StemKit 时只需在
// 启动处 `AIStemSeparatorRegistry.install(...)` 注入一个适配器，其余
// 管线零改动。
import Foundation

/// 人声模型清单。镜像归档 `StemModelDownloader` / StemKit `ModelStore`
/// 的同一文件（同名、同大小、同 SHA-256、同安装目录），模型运行时按需
/// 下载到 Application Support，不进 IPA。只用双轨最小版的人声模型，
/// 不下载 264 MB 的四轨模型；伴奏 = 原曲 − 人声，精确残差。
enum AIStemModelSpec {
    static let fileName = "mel_roformer_vocals.safetensors"
    static let displayName = "人声分离模型"
    static let sha256 = "ef4aa052845a868cfaff93611477bd8f54d8081bc32f2742a9b3c738f0821191"
    static let byteCount: Int64 = 67_402_202
    /// 与归档一致的 GitHub release 资产地址；SHA 硬编码在本地校验，
    /// 发布地址只是传输通道，不是可信来源。
    static let downloadURL = URL(
        string: "https://github.com/XerWandeRer/kumone/releases/download/stem-models-v1/"
            + fileName)!

    static var sizeLabel: String {
        "\(Int((Double(byteCount) / 1_000_000).rounded())) MB"
    }

    /// `Application Support/<namespace>/Models/`，与存储空间页的
    /// 「人声分离模型」统计、归档 ModelStore 同一目录。
    static var modelsDirectory: URL { CodaDirectories.applicationSupport("Models") }
    static var modelURL: URL { modelsDirectory.appendingPathComponent(fileName) }
}

/// AI 分轨全部可预期失败。每个 case 都只影响分轨胶囊本身，文案直接给
/// 用户看下一步能做什么；不抛裸 NSError 到界面。
enum AIStemError: LocalizedError, Equatable {
    /// 当前构建没有注入分离引擎（见文件头说明）。
    case engineUnavailable
    case modelNotReady
    case noTrack
    case trackChanged
    /// 流式歌曲还没有本地文件，必须先下载/缓存完整。
    case trackNotLocal
    case downloadFailed(String)
    case verifyFailed
    case diskFull
    case thermalThrottled
    case memoryPressure
    case cancelled
    case backgrounded
    case decodeFailed(String)
    case separationFailed(String)
    case exportFailed(String)
    case playbackFailed(String)

    var errorDescription: String? {
        switch self {
        case .engineUnavailable:
            return String(localized: "当前构建未包含 AI 分离引擎，分轨暂不可用；模型可先下载好，引擎接入后即可使用")
        case .modelNotReady:
            return String(localized: "人声模型尚未下载完成")
        case .noTrack:
            return String(localized: "先播放一首歌曲，再打开 AI 分轨")
        case .trackChanged:
            return String(localized: "歌曲已切换，分轨已停止；点重试对新歌曲分轨")
        case .trackNotLocal:
            return String(localized: "这首歌还没有本地文件；流式播放不能直接分轨，请先下载")
        case .downloadFailed(let detail):
            return String(localized: "下载失败：\(detail)")
        case .verifyFailed:
            return String(localized: "模型校验未通过，文件可能已损坏，请重新下载")
        case .diskFull:
            return String(localized: "可用空间不足，无法继续；请清理空间后重试")
        case .thermalThrottled:
            return String(localized: "设备发热，已暂停分离；等冷却后点重试")
        case .memoryPressure:
            return String(localized: "可用内存不足，已暂停分离；关闭其他应用后点重试")
        case .cancelled:
            return String(localized: "已取消")
        case .backgrounded:
            return String(localized: "已切到后台，分离已暂停；回到前台点重试")
        case .decodeFailed(let detail):
            return String(localized: "音频解码失败：\(detail)")
        case .separationFailed(let detail):
            return String(localized: "分离失败：\(detail)")
        case .exportFailed(let detail):
            return String(localized: "导出失败：\(detail)")
        case .playbackFailed(let detail):
            return String(localized: "分轨播放失败：\(detail)")
        }
    }
}

/// 真实分离器的注入点。实现方（日后的 StemKit 适配器）只需把一段
/// 44.1 kHz 立体声样本分离成人声样本；伴奏由管线用残差算，不依赖
/// 模型输出第二轨。调用在后台任务里，允许长时间运行，但必须响应
/// Task 取消（在窗口之间检查 `Task.isCancelled` 并抛 CancellationError）。
protocol AIStemSeparating: Sendable {
    /// 引擎当前是否真的能跑（metallib 在包内、架构支持等）。false 时
    /// 界面明确显示不可用，不进入分离管线。
    var isAvailable: Bool { get }
    /// 分离一个窗口，返回人声（每声道一个数组，长度与输入一致）。
    func separateVocals(samples: [[Float]], sampleRate: Double) async throws -> [[Float]]
}

/// 分离器注册表。默认 nil = 本构建未包含引擎，这是明确降级状态，
/// 不是错误隐藏：界面据此显示原因并禁用分离入口。
enum AIStemSeparatorRegistry {
    private static let lock = NSLock()
    private static var provider: (any AIStemSeparating)?

    static func install(_ provider: (any AIStemSeparating)?) {
        lock.lock()
        self.provider = provider
        lock.unlock()
    }

    static var current: (any AIStemSeparating)? {
        lock.lock()
        defer { lock.unlock() }
        return provider
    }

    static var isEngineAvailable: Bool { current?.isAvailable == true }
}

/// 分块计划：整首歌切成带重叠的窗口逐个分离，重叠区线性交叉淡化，
/// 避免窗口边界咔哒声。窗口 10 s、重叠 2 s（步进 8 s）：单窗口的
/// MLX 瞬时内存与归档实测的 ~12 s 窗口同量级，又不至于窗口太多。
struct AIStemChunkPlanner: Equatable {
    let totalFrames: Int
    let windowFrames: Int
    let overlapFrames: Int

    init(totalFrames: Int, sampleRate: Double = 44_100,
         windowSeconds: Double = 10, overlapSeconds: Double = 2) {
        self.totalFrames = max(0, totalFrames)
        self.windowFrames = max(1, Int(windowSeconds * sampleRate))
        self.overlapFrames = min(max(0, Int(overlapSeconds * sampleRate)),
                                  self.windowFrames - 1)
    }

    var hopFrames: Int { windowFrames - overlapFrames }

    /// 每个窗口的 (起始帧, 长度)。最后一窗可能短于窗口长度；
    /// 总长为 0 时无窗口；总长小于一窗时只有一个窗口。
    var windows: [(start: Int, length: Int)] {
        guard totalFrames > 0 else { return [] }
        if totalFrames <= windowFrames { return [(0, totalFrames)] }
        var result: [(start: Int, length: Int)] = []
        var start = 0
        while start < totalFrames {
            let length = min(windowFrames, totalFrames - start)
            result.append((start, length))
            if start + length >= totalFrames { break }
            start += hopFrames
        }
        return result
    }
}

/// 重叠相加累加器：逐窗喂入人声样本，按交叉淡化权重累加，只把已经
/// 不会被后续窗口改写的帧吐出来落盘，内存里最多留一个窗口的尾巴，
/// 整首歌的人声不驻留内存。
///
/// 权重规则：窗口内部权重 1；与前一窗重叠的前 `overlap` 帧权重从 0
/// 线性升到 1，与后一窗重叠的后 `overlap` 帧从 1 降到 0。相邻两窗
/// 在重叠区的权重和恒为 1（首窗无淡入、末窗无淡出，由调用方用
/// isFirst/isLast 标明），所以恒定信号重组后仍是恒定信号。
struct AIStemOverlapAdd {
    let channels: Int
    let overlapFrames: Int
    /// 尚未吐出的累加缓冲（每声道），从 `flushedFrames` 处开始。
    private var pending: [[Float]]
    /// 已吐出的总帧数。
    private(set) var flushedFrames = 0

    init(channels: Int, overlapFrames: Int) {
        self.channels = max(1, channels)
        self.overlapFrames = max(0, overlapFrames)
        self.pending = Array(repeating: [], count: self.channels)
    }

    /// 喂入一个窗口的人声，返回本次可落盘的帧（每声道）。
    /// `windowStart` 必须与计划一致（首窗 0，之后每次前进一个 hop）；
    /// 对不齐时返回空并由调用方按分离失败处理，不静默错位拼接。
    mutating func add(window: [[Float]], windowStart: Int,
                      isFirst: Bool, isLast: Bool) -> [[Float]]? {
        guard window.count == channels,
              let length = window.first?.count,
              window.allSatisfy({ $0.count == length }),
              windowStart == flushedFrames
        else { return nil }

        // pending 当前覆盖 [flushedFrames, flushedFrames + pendingCount)，
        // 新窗口从 flushedFrames 开始，长度 length；先把 pending 扩到 length。
        let pendingCount = pending[0].count
        if pendingCount < length {
            for channel in 0..<channels {
                pending[channel].append(
                    contentsOf: repeatElement(0, count: length - pendingCount))
            }
        }
        for frame in 0..<length {
            let weight = Self.weight(frame: frame, length: length,
                                     overlap: overlapFrames,
                                     isFirst: isFirst, isLast: isLast)
            if weight == 0 { continue }
            for channel in 0..<channels {
                pending[channel][frame] += window[channel][frame] * weight
            }
        }

        // 非末窗只吐 hop 帧（length - overlap），尾部 overlap 帧还要等
        // 下一窗淡入；末窗全部吐出。
        let flushCount = isLast ? length : max(0, length - overlapFrames)
        guard flushCount > 0 else {
            return Array(repeating: [], count: channels)
        }
        var flushed: [[Float]] = []
        flushed.reserveCapacity(channels)
        for channel in 0..<channels {
            flushed.append(Array(pending[channel].prefix(flushCount)))
            pending[channel].removeFirst(min(flushCount, pending[channel].count))
        }
        flushedFrames += flushCount
        return flushed
    }

    static func weight(frame: Int, length: Int, overlap: Int,
                       isFirst: Bool, isLast: Bool) -> Float {
        guard overlap > 0, length > 0 else { return 1 }
        var weight: Float = 1
        if !isFirst, frame < overlap {
            // 淡入：0 → 1。与前一窗的淡出（1 → 0）逐帧互补。
            weight = min(weight, Float(frame + 1) / Float(overlap + 1))
        }
        if !isLast, frame >= length - overlap {
            let tailIndex = frame - (length - overlap)
            weight = min(weight, 1 - Float(tailIndex + 1) / Float(overlap + 1))
        }
        return weight
    }
}

/// 双轨数学：伴奏残差与混音。全部逐帧、钳制在有限值内，NaN/Inf
/// （模型异常输出）归零，绝不把爆音写进文件或喂给引擎。
enum AIStemMath {
    static func sanitized(_ value: Float) -> Float {
        value.isFinite ? value : 0
    }

    /// 伴奏 = 原曲 − 人声。长度取两者较短者，声道数取较少者；
    /// 调用方保证同长同声道，这里只做防御。
    static func accompaniment(original: [[Float]], vocals: [[Float]]) -> [[Float]] {
        let channels = min(original.count, vocals.count)
        return (0..<channels).map { channel in
            let count = min(original[channel].count, vocals[channel].count)
            return (0..<count).map { frame in
                sanitized(original[channel][frame]) - sanitized(vocals[channel][frame])
            }
        }
    }

    /// 滑杆百分比 → 线性增益，钳制 0...1，非有限值归 0。
    static func gain(percent: Double) -> Float {
        guard percent.isFinite else { return 0 }
        return Float(min(max(percent, 0), 100) / 100)
    }

    /// 导出混音：人声×增益 + 伴奏×增益，软钳制到 [-1, 1] 防削波爆音。
    static func mix(vocals: [[Float]], accompaniment: [[Float]],
                    vocalGain: Float, accompanimentGain: Float) -> [[Float]] {
        let channels = min(vocals.count, accompaniment.count)
        return (0..<channels).map { channel in
            let count = min(vocals[channel].count, accompaniment[channel].count)
            return (0..<count).map { frame in
                let value = sanitized(vocals[channel][frame]) * vocalGain
                    + sanitized(accompaniment[channel][frame]) * accompanimentGain
                return min(max(value, -1), 1)
            }
        }
    }
}

/// 分轨结果的磁盘缓存键：一首歌一个目录。identityKey 跨平台唯一，
/// 但含路径不安全字符，清洗后加短哈希防清洗碰撞。
enum AIStemCacheKey {
    static func directoryName(identityKey: String) -> String {
        let safe = identityKey.unicodeScalars.map { scalar -> Character in
            CharacterSet.alphanumerics.contains(scalar) || scalar == "-" || scalar == "_"
                ? Character(scalar) : "_"
        }
        // FNV-1a 短哈希：只防清洗碰撞，不做安全用途。
        var hash: UInt64 = 0xcbf2_9ce4_8422_2325
        for byte in identityKey.utf8 {
            hash ^= UInt64(byte)
            hash = hash &* 0x0000_0100_0000_01b3
        }
        return String(safe) + "-" + String(hash, radix: 16)
    }
}
