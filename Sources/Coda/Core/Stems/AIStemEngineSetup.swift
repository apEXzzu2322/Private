// SPDX-License-Identifier: AGPL-3.0-only
// 分轨引擎注入：把 StemKit（Mel-Band RoFormer + MLX/Metal）适配成
// AIStemSeparating，启动时注册进 AIStemSeparatorRegistry。
//
// 这是 CodaCore 里唯一 import StemKit 的文件。隔离边界：
// - 不注入 / metallib 缺失 / 非 arm64 时明确降级为「引擎不可用」，
//   分轨胶囊显示原因，播放、Studio、AutoMix 等基本功能零影响；
// - 模型不在启动时下载或加载：isAvailable 只看 metallib，模型就绪
//   由管线单独检查（AIStemModelStore），首次分离才 prepare 并常驻；
// - 分离只在管线的后台任务里跑，绝不占主线程，不碰主播放 deck。
import Foundation
import StemKit

public enum AIStemEngineSetup {
    private static let lock = NSLock()
    private static var installed = false

    /// 幂等：重复调用只注册一次。iOS / macOS 启动处各调一次。
    public static func install() {
        lock.lock()
        defer { lock.unlock() }
        guard !installed else { return }
        installed = true
        AIStemSeparatorRegistry.install(StemKitSeparatorAdapter())
    }
}

/// StemKit 适配器：模型常驻一份，窗口逐个分离。
/// 伴奏由管线用残差算，这里只回人声。
private final class StemKitSeparatorAdapter: AIStemSeparating, @unchecked Sendable {
    private let lock = NSLock()
    private var prepareTask: Task<StemSeparator, Error>?
    private var prepareToken: UUID?

    /// 引擎能否真的跑：arm64 + metallib 在包内。
    /// 不看模型文件——模型按需下载，管线会单独等它就绪；
    /// 这里若要求模型在盘，用户没下载时界面会误报「引擎未包含」。
    var isAvailable: Bool {
        #if arch(arm64)
        Self.metallibPresent
        #else
        false
        #endif
    }

    /// metallib 查找：StemKit 的 mlx.metallib 搜索（可执行文件旁 /
    /// bundle 资源），外加 Xcode 构建的 default.metallib
    /// （SwiftPM 把 Cmlx 的 Metal shader 编进其资源 bundle，
    /// MLX 运行时正是从那里加载）。两者任一在，才敢碰 MLX——
    /// 缺 metallib 时 MLX 不是抛 Swift 错误，而是硬失败。
    private static let metallibPresent: Bool = {
        if ResidentStemSeparator.metallibURL() != nil { return true }
        let fm = FileManager.default
        var candidates: [URL] = []
        if let resources = Bundle.main.resourceURL {
            candidates.append(resources.appendingPathComponent("default.metallib"))
            candidates.append(resources.appendingPathComponent("mlx.metallib"))
            let contents = (try? fm.contentsOfDirectory(
                at: resources, includingPropertiesForKeys: nil)) ?? []
            for bundle in contents where bundle.pathExtension == "bundle" {
                candidates.append(bundle.appendingPathComponent("default.metallib"))
                candidates.append(bundle.appendingPathComponent("mlx.metallib"))
                candidates.append(
                    bundle.appendingPathComponent("Contents/Resources/default.metallib"))
                candidates.append(
                    bundle.appendingPathComponent("Contents/Resources/mlx.metallib"))
            }
        }
        for bundle in Bundle.allBundles + Bundle.allFrameworks {
            if bundle.url(forResource: "default", withExtension: "metallib") != nil
                || bundle.url(forResource: "mlx", withExtension: "metallib") != nil {
                return true
            }
        }
        return candidates.contains { fm.fileExists(atPath: $0.path) }
    }()

    func separateVocals(samples: [[Float]], sampleRate: Double) async throws -> [[Float]] {
        guard isAvailable else { throw AIStemError.engineUnavailable }
        try Task.checkCancellation()
        let separator = try await residentSeparator()
        try Task.checkCancellation()
        // 单窗口 MLX 前向不可中断；取消在窗口之间由管线检查，
        // 这里返回后管线会抛 CancellationError 并清 partial。
        let stems = try await separator.separate(samples: samples, sampleRate: sampleRate)
        return stems.vocals
    }

    /// 首次分离才加载模型（管线已确认模型下载 + SHA 校验通过），
    /// 之后常驻。并发调用共享同一个 prepare 任务；失败清掉任务，
    /// 下次重试重新 prepare，不把失败缓存死。
    private func residentSeparator() async throws -> StemSeparator {
        let (task, token): (Task<StemSeparator, Error>, UUID) = {
            lock.lock()
            defer { lock.unlock() }
            if let prepareTask, let prepareToken { return (prepareTask, prepareToken) }
            // 模型目录与 AIStemModelStore 同一处，显式传入，
            // 不依赖 StemKit 默认命名空间与 bundle id 恰好一致。
            let store = ModelStore(directory: AIStemModelSpec.modelsDirectory)
            let task = Task.detached(priority: .userInitiated) {
                try await StemSeparator.prepare(modelStore: store)
            }
            let token = UUID()
            prepareTask = task
            prepareToken = token
            return (task, token)
        }()
        do {
            return try await task.value
        } catch {
            lock.lock()
            if prepareToken == token { prepareTask = nil; prepareToken = nil }
            lock.unlock()
            throw error
        }
    }
}
