import CryptoKit
import Foundation

/// What a downloaded model's files need: parts joined in catalog order, each checked by SHA-256
/// (`SpeechModel`, Generate Subtitles).
enum ModelFiles {
    /// Joins the parts of a file in order, then removes them.
    nonisolated static func join(_ parts: [URL], into destination: URL) throws {
        let manager = FileManager.default
        let joined = destination.appendingPathExtension("joining")
        try? manager.removeItem(at: joined)
        guard manager.createFile(atPath: joined.path, contents: nil) else { throw ModelFileError.corrupt(destination.lastPathComponent) }
        let output = try FileHandle(forWritingTo: joined)
        do {
            for part in parts {
                let input = try FileHandle(forReadingFrom: part)
                defer { try? input.close() }
                while let chunk = try input.read(upToCount: 4 << 20), !chunk.isEmpty { try output.write(contentsOf: chunk) }
            }
            try output.close()
        } catch {
            try? output.close()
            try? manager.removeItem(at: joined)
            throw error
        }
        try? manager.removeItem(at: destination)
        try manager.moveItem(at: joined, to: destination)
        for part in parts where part != destination { try? manager.removeItem(at: part) }
    }

    nonisolated static func sha256(of url: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var hasher = SHA256()
        while let chunk = try handle.read(upToCount: 4 << 20), !chunk.isEmpty { hasher.update(data: chunk) }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }
}

enum ModelFileError: Error {
    case download(String), corrupt(String)
}

/// One file downloaded to a temporary file, with its progress: the speech model's network file is over 100 MB.
final class FileDownload: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
    private let progress: @Sendable (Int64) -> Void
    private var continuation: CheckedContinuation<URL, Error>?
    private var moved: URL?
    private let lock = NSLock()

    private init(progress: @escaping @Sendable (Int64) -> Void) { self.progress = progress }

    static func run(_ url: URL, progress: @escaping @Sendable (Int64) -> Void) async throws -> URL {
        let download = FileDownload(progress: progress)
        let configuration = URLSessionConfiguration.default
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.timeoutIntervalForRequest = 60
        let session = URLSession(configuration: configuration, delegate: download, delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }
        let task = session.downloadTask(with: url)
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                download.lock.withLock { download.continuation = continuation }
                task.resume()
            }
        } onCancel: {
            task.cancel()
        }
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didWriteData bytesWritten: Int64,
                    totalBytesWritten: Int64, totalBytesExpectedToWrite: Int64) {
        progress(totalBytesWritten)
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {
        guard (downloadTask.response as? HTTPURLResponse)?.statusCode == 200 else { return }
        // The file is gone once this returns: keep it.
        let kept = FileManager.default.temporaryDirectory.appending(path: "model-" + UUID().uuidString)
        if (try? FileManager.default.moveItem(at: location, to: kept)) != nil { lock.withLock { moved = kept } }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        let (continuation, file) = lock.withLock { () -> (CheckedContinuation<URL, Error>?, URL?) in
            defer { self.continuation = nil }
            return (self.continuation, moved)
        }
        if let error {
            continuation?.resume(throwing: (error as? URLError)?.code == .cancelled ? CancellationError() : error)
        } else if let file {
            continuation?.resume(returning: file)
        } else {
            continuation?.resume(throwing: ModelFileError.download(task.originalRequest?.url?.lastPathComponent ?? "-"))
        }
    }
}
