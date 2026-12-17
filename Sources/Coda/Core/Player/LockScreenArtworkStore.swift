// SPDX-License-Identifier: AGPL-3.0-only
// Ported from Heartbeat (AGPL-3.0) Lock Screen fullscreen artwork:
// static cover encoded as a 3:4 video for iOS 26 animated artwork.
// Adapted: self-contained Vision framing (no ArtworkFraming dependency).
#if os(iOS)
import CryptoKit
import Foundation
import OSLog

/// Prepares and caches the 1440×1920 videos the iOS 26 Lock Screen shows
/// for fullscreen artwork.
///
/// Static covers only: a short still video encoded from the song's cover
/// (with face/saliency-aware framing). Completed videos are cached in Caches under
/// a key of cover bytes + encoder version, capped at
/// 100 MiB total with least-recently-used eviction that never removes
/// the video currently on screen.
@available(iOS 26.0, *)
actor LockScreenArtworkStore {
    static let shared = LockScreenArtworkStore()
    private static let maximumBytes = 100 * 1_024 * 1_024
    private static let maximumVideoBytes = 50 * 1_024 * 1_024
    private static let logger = Logger(
        subsystem: "Coda",
        category: "LockScreenArtwork"
    )

    private let encoder = LockScreenArtworkVideoEncoder()
    private var activeRequest: UUID?
    private var activeFileURL: URL?
    /// The video file currently published on the Lock Screen. Trimming and
    /// clearing must never remove it while it is showing; the file the
    /// next song pre-warms is not this one (see `activeFileURL`).
    private var onScreenFileURL: URL?
    private var hasRemovedIncompleteFiles = false
    /// Recently computed 3:4 previews, keyed by artwork identifier.
    /// The preview handler and the video encode both need the same
    /// crop; without this each switch ran the Vision framing +
    /// 1440×1920 render twice, serially, before the fullscreen
    /// artwork could appear.
    private var previewCache: [String: Data] = [:]
    private var previewCacheOrder: [String] = []

    func previewData(from data: Data) async throws -> Data {
        let key = Self.identifier(data: data)
        if let cached = previewCache[key] { return cached }
        let preview = try await encoder.previewData(from: data)
        previewCache[key] = preview
        previewCacheOrder.removeAll { $0 == key }
        previewCacheOrder.append(key)
        while previewCacheOrder.count > 3 {
            previewCache.removeValue(forKey: previewCacheOrder.removeFirst())
        }
        return preview
    }

    nonisolated static func identifier(data: Data) -> String {
        // v4: BT.709 colour tags on the video (v3 files could shift
        // colour against the sRGB preview and flash on appearance).
        // v3: face/saliency-aware framing replaced the v2 centre crop.
        // The "static" marker keeps the cache key identical to the old
        // videoURL: nil case, so videos cached by earlier builds are
        // still found instead of being orphaned.
        var identity = Data("3x4-1440x1920-h264-v4".utf8)
        identity.append(data)
        identity.append(Data("static".utf8))
        return SHA256.hash(data: identity)
            .map { String(format: "%02x", $0) }.joined()
    }

    /// The video being prepared is for the song currently on screen when
    /// `onScreen` is true (the system asked for it through the artwork
    /// request); a pre-warm prepares the next song's video and passes
    /// false. Only an on-screen video is protected from trimming and
    /// clearing while it is showing.
    func prepare(
        data: Data,
        requestID: UUID,
        onScreen: Bool = false
    ) async throws -> URL {
        try Task.checkCancellation()
        activeRequest = requestID
        let directory = CodaPaths.lockScreenArtworks
        try FileManager.default.createDirectory(
            at: directory,
            withIntermediateDirectories: true
        )
        if !hasRemovedIncompleteFiles {
            hasRemovedIncompleteFiles = true
            let leftovers = try FileManager.default.contentsOfDirectory(
                at: directory,
                includingPropertiesForKeys: nil
            )
            for url in leftovers where ["partial", "download"].contains(url.pathExtension)
                || url.lastPathComponent.hasSuffix(".download.mp4") {
                removeIfPresent(url)
            }
        }
        let preview = try await previewData(from: data)
        try Task.checkCancellation()
        let key = Self.identifier(data: data)
        let output = directory.appendingPathComponent(key).appendingPathExtension("mp4")
        guard activeRequest == requestID else { throw CancellationError() }
        activeFileURL = output
        if onScreen {
            onScreenFileURL = output
        }
        if FileManager.default.fileExists(atPath: output.path) {
            try touch(output)
            try trim(directory: directory)
            return output
        }

        let partial = directory.appendingPathComponent(UUID().uuidString)
            .appendingPathExtension("partial")
        defer {
            removeIfPresent(partial)
        }
        try await encoder.encode(previewData: preview, to: partial)
        try Task.checkCancellation()
        guard activeRequest == requestID else { throw CancellationError() }
        let size = try partial.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
        guard size > 0, size <= Self.maximumVideoBytes else {
            throw URLError(.dataLengthExceedsMaximum)
        }
        // The same artwork may be referenced by different tracks; reuse a
        // finished cache file instead of encoding it twice.
        if !FileManager.default.fileExists(atPath: output.path) {
            try FileManager.default.moveItem(at: partial, to: output)
        }
        try touch(output)
        try trim(directory: directory)
        return output
    }

    func deactivate(requestID: UUID) {
        guard activeRequest == requestID else { return }
        activeRequest = nil
        activeFileURL = nil
    }

    /// The video for the song just published on the Lock Screen: mark
    /// its file on-screen now, not only when the system asks for the
    /// video. Until the system requests it, the file was protected
    /// only by `activeFileURL`, which the next song's pre-warm
    /// overwrites — and its trim could then evict the video that is
    /// showing, forcing a re-encode.
    func noteArtworkPublished(data: Data) {
        onScreenFileURL = CodaPaths.lockScreenArtworks
            .appendingPathComponent(Self.identifier(data: data))
            .appendingPathExtension("mp4")
    }

    /// The published fullscreen artwork was removed (track with no cover,
    /// feature turned off, playback cleared): the file that was showing is
    /// no longer protected from trimming or clearing.
    func noteArtworkRemoved() {
        onScreenFileURL = nil
    }

    /// Removes every cached fullscreen video except the one currently on
    /// screen and any file being prepared right now. The on-screen video
    /// keeps playing; everything else is re-encoded on demand. Called
    /// from the storage page. Returns the bytes actually removed.
    func clearCache() -> Int64 {
        let directory = CodaPaths.lockScreenArtworks
        let files = (try? FileManager.default.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: [.totalFileAllocatedSizeKey, .fileAllocatedSizeKey, .fileSizeKey]
        )) ?? []
        var deleted: Int64 = 0
        for url in files where url.pathExtension == "mp4"
            || url.pathExtension == "partial"
            || url.lastPathComponent.hasSuffix(".download.mp4") {
            guard url != onScreenFileURL, url != activeFileURL else { continue }
            let values = try? url.resourceValues(forKeys: [.totalFileAllocatedSizeKey, .fileAllocatedSizeKey, .fileSizeKey])
            let size = Int64(max(0, values?.totalFileAllocatedSize ?? values?.fileAllocatedSize ?? values?.fileSize ?? 0))
            if removeIfPresent(url) { deleted += size }
        }
        return deleted
    }

    private func touch(_ url: URL) throws {
        try FileManager.default.setAttributes(
            [.modificationDate: Date()],
            ofItemAtPath: url.path
        )
    }

    private func trim(directory: URL) throws {
        let files = try FileManager.default.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: [.fileSizeKey, .contentModificationDateKey]
        ).filter {
            $0.pathExtension == "mp4" && !$0.lastPathComponent.hasSuffix(".download.mp4")
        }
        let entries = try files.map { url in
            let values = try url.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey])
            return (url: url, size: values.fileSize ?? 0, date: values.contentModificationDate ?? .distantPast)
        }.sorted { $0.date < $1.date }
        var total = entries.reduce(0) { $0 + $1.size }
        for entry in entries where total > Self.maximumBytes
            && entry.url != activeFileURL && entry.url != onScreenFileURL {
            try FileManager.default.removeItem(at: entry.url)
            total -= entry.size
        }
    }

    @discardableResult
    private func removeIfPresent(_ url: URL) -> Bool {
        guard FileManager.default.fileExists(atPath: url.path) else { return false }
        do {
            try FileManager.default.removeItem(at: url)
            return true
        } catch {
            Self.logger.error("Failed to remove artwork file: \(error.localizedDescription, privacy: .public)")
            return false
        }
    }
}
#endif
