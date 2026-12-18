// SPDX-License-Identifier: AGPL-3.0-only
// 人声模型的按需下载：运行时下载、SHA-256 校验、缓存到 Application
// Support，模型不进 IPA。改编自归档 `StemModelDownloader`（双模型版）
// 收缩为双轨最小版的单模型；下载/校验/取消/连点防护的竞态处理与
// 归档一致（每次下载用 token 认领槽位，旧任务不能覆盖新任务状态）。
// 与主播放、下载管理器完全独立：这里失败只影响分轨胶囊。
import Combine
import CryptoKit
import Foundation

enum AIStemModelState: Equatable, Sendable {
    case notInstalled
    /// 0...1，回调已合并节流。
    case downloading(progress: Double)
    case verifying
    case installed
    case failed(String)

    var isInstalled: Bool { self == .installed }
    var isBusy: Bool {
        switch self {
        case .downloading, .verifying: return true
        case .notInstalled, .installed, .failed: return false
        }
    }
}

@MainActor
final class AIStemModelStore: ObservableObject {
    static let shared = AIStemModelStore()

    @Published private(set) var state: AIStemModelState = .notInstalled

    private let directory: URL
    private let session: URLSession
    private var task: (token: UUID, task: Task<Void, Never>)?
    /// 本次运行已哈希校验过，避免每次进胶囊重哈希 67 MB。
    private var verifiedThisSession = false

    init(directory: URL = AIStemModelSpec.modelsDirectory,
         session: URLSession = .shared) {
        self.directory = directory
        self.session = session
        refresh()
    }

    private var modelURL: URL { directory.appendingPathComponent(AIStemModelSpec.fileName) }

    /// 重读磁盘状态（存在 + 大小）。便宜，进胶囊时调用；
    /// 大小对的先假定可用，真正分离前再 `verifyInstalled()` 哈希。
    func refresh() {
        guard !state.isBusy else { return }
        state = diskState()
    }

    private func diskState() -> AIStemModelState {
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: modelURL.path),
              let size = attributes[.size] as? Int64
        else { return .notInstalled }
        guard size == AIStemModelSpec.byteCount else {
            return .failed(String(localized: "模型文件不完整，请重新下载"))
        }
        return .installed
    }

    /// 哈希校验已安装模型；不符则删除坏文件并明确报错，绝不拿坏
    /// 权重去跑分离（那只会变成不可理解的引擎崩溃）。返回是否可用。
    @discardableResult
    func verifyInstalled(force: Bool = false) async -> Bool {
        guard state.isInstalled else { return false }
        if verifiedThisSession, !force { return true }
        let url = modelURL
        let ok = await Task.detached(priority: .utility) {
            (try? Self.sha256(of: url)) == AIStemModelSpec.sha256
        }.value
        // 校验期间用户可能删了模型或开始重下，只在仍是 installed 时改状态。
        guard state.isInstalled else { return false }
        if ok {
            verifiedThisSession = true
            return true
        }
        verifiedThisSession = false
        try? FileManager.default.removeItem(at: url)
        state = .failed(AIStemError.verifyFailed.errorDescription
            ?? String(localized: "模型校验未通过，请重新下载"))
        return false
    }

    /// 开始下载。连点/重复调用在任务进行中直接忽略，不叠加任务。
    /// 先查磁盘空间（模型 + 余量），不足直接明确失败不发请求。
    func download() {
        guard task == nil, !state.isBusy else { return }
        if let free = Self.freeBytes(at: directory),
           free < AIStemModelSpec.byteCount + 64_000_000 {
            state = .failed(AIStemError.diskFull.errorDescription
                ?? String(localized: "可用空间不足"))
            return
        }
        state = .downloading(progress: 0)
        let token = UUID()
        let destination = modelURL
        let directory = self.directory
        let session = self.session
        // 与目标同目录暂存，最终安装是同卷 rename；每次下载唯一文件名，
        // 取消残留不会污染下一次。
        let staged = directory.appendingPathComponent(
            ".\(AIStemModelSpec.fileName).\(token.uuidString).partial")

        let downloadTask = Task { [weak self] in
            guard let self else { return }
            do {
                let temporary = try await AIStemModelFetcher.download(
                    from: AIStemModelSpec.downloadURL,
                    expectedBytes: AIStemModelSpec.byteCount,
                    session: session
                ) { received, total in
                    Task { @MainActor in
                        self.report(token: token, received: received, total: total)
                    }
                }
                defer {
                    try? FileManager.default.removeItem(at: temporary)
                    try? FileManager.default.removeItem(at: staged)
                }
                try Task.checkCancellation()
                guard self.owns(token) else { return }
                self.state = .verifying
                try await Task.detached(priority: .utility) {
                    try Self.verify(temporary)
                    try FileManager.default.createDirectory(
                        at: directory, withIntermediateDirectories: true)
                    try FileManager.default.moveItem(at: temporary, to: staged)
                }.value

                try Task.checkCancellation()
                guard self.owns(token) else { return }
                if FileManager.default.fileExists(atPath: destination.path) {
                    _ = try FileManager.default.replaceItemAt(destination, withItemAt: staged)
                } else {
                    try FileManager.default.moveItem(at: staged, to: destination)
                }
                self.finish(token: token, state: .installed)
            } catch is CancellationError {
                self.finish(token: token, state: .notInstalled)
            } catch let error as AIStemError {
                self.finish(token: token, state: .failed(
                    error.errorDescription ?? String(localized: "下载失败")))
            } catch {
                // 断网、超时、DNS 等 URLError 落到这里，给可读原因。
                self.finish(token: token, state: .failed(
                    AIStemError.downloadFailed(error.localizedDescription).errorDescription
                        ?? error.localizedDescription))
            }
        }
        task = (token, downloadTask)
    }

    /// 取消下载。槽位立即释放、状态回到磁盘实况；旧任务迟到的回调
    /// 因 token 不匹配被忽略，不会把新状态冲掉。
    func cancelDownload() {
        task?.task.cancel()
        task = nil
        state = diskState()
    }

    /// 删除已下载模型（释放空间）。下载中先取消。
    func deleteModel() {
        cancelDownload()
        try? FileManager.default.removeItem(at: modelURL)
        verifiedThisSession = false
        state = .notInstalled
    }

    private func owns(_ token: UUID) -> Bool { task?.token == token }

    private func report(token: UUID, received: Int64, total: Int64) {
        guard owns(token), case .downloading = state else { return }
        let fraction = total > 0 ? min(1, Double(received) / Double(total)) : 0
        state = .downloading(progress: fraction)
    }

    private func finish(token: UUID, state newState: AIStemModelState) {
        guard owns(token) else { return }
        task = nil
        if newState == .installed {
            verifiedThisSession = true
            state = .installed
        } else if newState == .notInstalled {
            state = diskState()
        } else {
            verifiedThisSession = false
            state = newState
        }
    }

    // MARK: - 校验（后台线程）

    nonisolated static func verify(_ url: URL) throws {
        let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
        let size = (attributes[.size] as? Int64) ?? -1
        guard size == AIStemModelSpec.byteCount else {
            throw AIStemError.downloadFailed(
                String(localized: "文件大小不符（应为 \(AIStemModelSpec.byteCount) 字节，实际 \(size) 字节）"))
        }
        guard try sha256(of: url) == AIStemModelSpec.sha256 else {
            throw AIStemError.verifyFailed
        }
    }

    /// 流式哈希，67 MB 不整块驻留内存。
    nonisolated static func sha256(of url: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var hasher = SHA256()
        while let chunk = try handle.read(upToCount: 1 << 20), !chunk.isEmpty {
            hasher.update(data: chunk)
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    nonisolated static func freeBytes(at url: URL) -> Int64? {
        let values = try? url.resourceValues(forKeys: [
            .volumeAvailableCapacityForImportantUsageKey,
            .volumeAvailableCapacityKey,
        ])
        if let important = values?.volumeAvailableCapacityForImportantUsage {
            return important
        }
        if let available = values?.volumeAvailableCapacity {
            return Int64(available)
        }
        return nil
    }
}

/// URLSession 下载半边：用 downloadTask（不是 bytes 序列），进度回调
/// 节流合并，取消能真正中断传输。改编自归档 StemModelFetcher。
enum AIStemModelFetcher {
    static func download(
        from url: URL,
        expectedBytes: Int64,
        session: URLSession,
        progress: @escaping @Sendable (Int64, Int64) -> Void
    ) async throws -> URL {
        let delegate = Delegate(expectedBytes: expectedBytes, progress: progress)
        let task = session.downloadTask(with: url)
        task.delegate = delegate
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                delegate.continuation = continuation
                if Task.isCancelled {
                    delegate.resume(with: .failure(CancellationError()))
                } else {
                    task.resume()
                }
            }
        } onCancel: {
            task.cancel()
        }
    }

    private final class Delegate: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
        private let expectedBytes: Int64
        private let progress: @Sendable (Int64, Int64) -> Void
        private let lock = NSLock()
        private var finished = false
        private var lastFraction = -1.0
        private var lastReportedAt = Date.distantPast
        var continuation: CheckedContinuation<URL, Error>?

        init(expectedBytes: Int64, progress: @escaping @Sendable (Int64, Int64) -> Void) {
            self.expectedBytes = expectedBytes
            self.progress = progress
        }

        /// 只 resume 一次：URLSession 可能既报完成又报错误，
        /// continuation 重复 resume 会 trap。
        func resume(with result: Result<URL, Error>) {
            lock.lock()
            let pending = finished ? nil : continuation
            finished = true
            continuation = nil
            lock.unlock()
            pending?.resume(with: result)
        }

        func urlSession(_ session: URLSession,
                        downloadTask: URLSessionDownloadTask,
                        didWriteData bytesWritten: Int64,
                        totalBytesWritten: Int64,
                        totalBytesExpectedToWrite: Int64) {
            let total = totalBytesExpectedToWrite > 0 ? totalBytesExpectedToWrite : expectedBytes
            let fraction = total > 0 ? min(1, Double(totalBytesWritten) / Double(total)) : 0
            lock.lock()
            let now = Date()
            let worth = fraction >= 1
                || fraction - lastFraction >= 0.005
                || now.timeIntervalSince(lastReportedAt) >= 0.1
            if worth {
                lastFraction = fraction
                lastReportedAt = now
            }
            lock.unlock()
            guard worth else { return }
            progress(totalBytesWritten, total)
        }

        func urlSession(_ session: URLSession,
                        downloadTask: URLSessionDownloadTask,
                        didFinishDownloadingTo location: URL) {
            // 返回后临时文件即被删除，必须同步先移走。
            if let response = downloadTask.response as? HTTPURLResponse,
               !(200..<300).contains(response.statusCode) {
                resume(with: .failure(AIStemError.downloadFailed("HTTP \(response.statusCode)")))
                return
            }
            let temporary = FileManager.default.temporaryDirectory
                .appendingPathComponent("coda-stem-model-\(UUID().uuidString)")
            do {
                try FileManager.default.moveItem(at: location, to: temporary)
                resume(with: .success(temporary))
            } catch {
                resume(with: .failure(error))
            }
        }

        func urlSession(_ session: URLSession,
                        task: URLSessionTask,
                        didCompleteWithError error: Error?) {
            guard let error else { return }
            if (error as? URLError)?.code == .cancelled {
                resume(with: .failure(CancellationError()))
            } else {
                resume(with: .failure(error))
            }
        }
    }
}
