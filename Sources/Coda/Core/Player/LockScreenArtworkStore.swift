// SPDX-License-Identifier: AGPL-3.0-only
// Ported from Heartbeat (AGPL-3.0) Lock Screen fullscreen artwork:
// static cover encoded as a 3:4 video for iOS 26 animated artwork.
// Adapted: self-contained Vision framing (no ArtworkFraming dependency).
#if os(iOS)
import CryptoKit
import Foundation
import OSLog
import UIKit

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

    private static let maximumPreviewBytes = 30 * 1_024 * 1_024
    /// Byte budget for the in-memory preview tier (the count cap alone
    /// let three multi-megabyte PNGs — or one corrupt giant — sit in RAM).
    private static let maximumPreviewMemoryBytes = 24 * 1_024 * 1_024
    /// A single preview file larger than this is corrupt/foreign: a
    /// 1440×1920 PNG cover never approaches it. Checked from the file
    /// size *before* reading, so a planted giant is never loaded.
    private static let maximumPreviewFileBytes = 16 * 1_024 * 1_024
    /// Cover bytes handed in by callers; beyond this it is not a cover.
    private static let maximumCoverBytes = 64 * 1_024 * 1_024

    private let encoder = LockScreenArtworkVideoEncoder()
    /// Separate encoder (own CIContext) so a transition encode
    /// never queues behind — or blocks — preview framing and the
    /// static encode on the shared encoder actor.
    private let transitionEncoder = LockScreenArtworkVideoEncoder()
    private var activeRequest: UUID?
    private var activeFileURL: URL?
    /// Partial files an encode is writing right now. Clearing the image
    /// cache must not delete one from under the writer — the encode
    /// then fails and the song gets no fullscreen artwork at all.
    private var activePartialURLs: Set<URL> = []
    /// The video file currently published on the Lock Screen. Trimming and
    /// clearing must never remove it while it is showing; the file the
    /// next song pre-warms is not this one (see `activeFileURL`).
    private var onScreenFileURL: URL?
    /// Newest artwork generation that set or cleared `onScreenFileURL`.
    /// Publish/remove notes arrive as unstructured tasks whose actor
    /// order is not guaranteed, so a stale note from an older song
    /// must not unprotect (or re-protect) the current song's file.
    private var protectionGeneration = -1
    private var hasRemovedIncompleteFiles = false
    /// Recently computed 3:4 previews, keyed by artwork identifier.
    /// The preview handler and the video encode both need the same
    /// crop; without this each switch ran the Vision framing +
    /// 1440×1920 render twice, serially, before the fullscreen
    /// artwork could appear. The same crop is also kept on disk
    /// (`<identifier>.preview`) so a repeat album — this launch or a
    /// later one — never pays the Vision framing again.
    private var previewCache: [String: Data] = [:]
    private var previewCacheOrder: [String] = []
    private var previewCacheBytes = 0

    init() {
        // Memory pressure: drop the in-memory preview tier (the disk
        // tier and the on-screen video stay; previews recompute or
        // reload on demand). Registered once per store creation; the
        // handler always targets the shared store.
        NotificationCenter.default.addObserver(
            forName: UIApplication.didReceiveMemoryWarningNotification,
            object: nil, queue: nil
        ) { _ in
            Task { await LockScreenArtworkStore.shared.handleMemoryWarning() }
        }
    }

    private func handleMemoryWarning() {
        previewCache = [:]
        previewCacheOrder = []
        previewCacheBytes = 0
    }
    /// Transition encodes in flight, keyed by transition identifier.
    /// A pre-warm and the skip it was warming for ask for the same
    /// transition; without this they encoded it twice, in parallel,
    /// competing for the GPU and hardware encoder at exactly the
    /// moment the result was needed. Waiters share the one encode
    /// (see `awaitSharedTransition` for the cancellation rules).
    /// Keyed by transition identifier; the token tells an
    /// encode's cleanup apart from a newer encode registered
    /// under the same key after this one was cancelled away.
    private var transitionEncodeTasks: [String: (id: UUID, task: Task<URL, Error>)] = [:]

    /// A previously computed preview, memory first then disk, without
    /// ever running the framing. Callers check this before deciding
    /// the crop is worth computing at all.
    func cachedPreviewData(from data: Data) -> Data? {
        guard !data.isEmpty, data.count <= Self.maximumCoverBytes else { return nil }
        let key = Self.identifier(data: data)
        if let cached = previewCache[key] {
            previewCacheOrder.removeAll { $0 == key }
            previewCacheOrder.append(key)
            return cached
        }
        let url = previewFileURL(key: key)
        // Size-check from metadata before reading a single byte.
        let fileSize = (try? url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? -1
        guard fileSize > 8, fileSize <= Self.maximumPreviewFileBytes,
              let preview = try? Data(contentsOf: url),
              preview.count <= Self.maximumPreviewFileBytes,
              Self.isPNG(preview) else {
            // A torn or foreign file must not poison the slot: the
            // caller would publish it as the preview image.
            removeIfPresent(url)
            return nil
        }
        try? touch(url)
        rememberPreview(preview, key: key)
        return preview
    }

    func previewData(from data: Data) async throws -> Data {
        guard !data.isEmpty, data.count <= Self.maximumCoverBytes else {
            throw URLError(.dataLengthExceedsMaximum)
        }
        if let cached = cachedPreviewData(from: data) { return cached }
        let preview = try await encoder.previewData(from: data)
        let key = Self.identifier(data: data)
        rememberPreview(preview, key: key)
        storePreviewOnDisk(preview, key: key)
        return preview
    }

    private func rememberPreview(_ preview: Data, key: String) {
        // Oversized previews are used by the caller but never retained.
        guard preview.count <= Self.maximumPreviewMemoryBytes else { return }
        if let replaced = previewCache[key] { previewCacheBytes -= replaced.count }
        previewCache[key] = preview
        previewCacheBytes += preview.count
        previewCacheOrder.removeAll { $0 == key }
        previewCacheOrder.append(key)
        while !previewCacheOrder.isEmpty,
              previewCacheOrder.count > 3
                || previewCacheBytes > Self.maximumPreviewMemoryBytes {
            let evicted = previewCacheOrder.removeFirst()
            if let data = previewCache.removeValue(forKey: evicted) {
                previewCacheBytes -= data.count
            }
        }
    }

    private func previewFileURL(key: String) -> URL {
        CodaPaths.lockScreenArtworks
            .appendingPathComponent(key)
            .appendingPathExtension("preview")
    }

    private static func isPNG(_ data: Data) -> Bool {
        data.count > 8 && data.prefix(8).elementsEqual(
            [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A])
    }

    /// Best-effort: a preview that cannot be stored is recomputed
    /// next time, exactly as before the disk tier existed.
    private func storePreviewOnDisk(_ preview: Data, key: String) {
        guard preview.count <= Self.maximumPreviewFileBytes else { return }
        let directory = CodaPaths.lockScreenArtworks
        guard (try? FileManager.default.createDirectory(
            at: directory, withIntermediateDirectories: true)) != nil,
              (try? preview.write(
                  to: previewFileURL(key: key), options: .atomic)) != nil
        else { return }
        trimPreviews(directory: directory)
    }

    private func trimPreviews(directory: URL) {
        let keys: [URLResourceKey] = [.fileSizeKey, .contentModificationDateKey]
        let files = ((try? FileManager.default.contentsOfDirectory(
            at: directory, includingPropertiesForKeys: keys)) ?? [])
            .filter { $0.pathExtension == "preview" }
        let entries = files.map { url in
            let values = try? url.resourceValues(forKeys: Set(keys))
            return (url: url, size: values?.fileSize ?? 0,
                    date: values?.contentModificationDate ?? .distantPast)
        }.sorted { $0.date < $1.date }
        var total = entries.reduce(0) { min($0 + max($1.size, 0), Int.max / 2) }
        for entry in entries where total > Self.maximumPreviewBytes {
            if removeIfPresent(entry.url) { total -= entry.size }
        }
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

    /// A cached video is only served when its size is plausible; a torn
    /// or foreign file is removed so the caller re-encodes instead of
    /// publishing something the system cannot play.
    private func cachedVideoIsUsable(_ url: URL) -> Bool {
        guard let size = (try? url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize,
              size > 0, size <= Self.maximumVideoBytes else {
            removeIfPresent(url)
            return false
        }
        return true
    }

    /// The video being prepared is for the song currently on screen when
    /// `onScreen` is true (the system asked for it through the artwork
    /// request); a pre-warm prepares the next song's video and passes
    /// false. Only an on-screen video is protected from trimming and
    /// clearing while it is showing.
    func prepare(
        data: Data,
        requestID: UUID,
        generation: Int = -1,
        onScreen: Bool = false
    ) async throws -> URL {
        try Task.checkCancellation()
        guard !data.isEmpty, data.count <= Self.maximumCoverBytes else {
            throw URLError(.dataLengthExceedsMaximum)
        }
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
                // Never a partial another prepare is writing now.
                guard !activePartialURLs.contains(url) else { continue }
                removeIfPresent(url)
            }
        }
        let key = Self.identifier(data: data)
        let output = directory.appendingPathComponent(key).appendingPathExtension("mp4")
        guard activeRequest == requestID else { throw CancellationError() }
        activeFileURL = output
        if onScreen, generation >= protectionGeneration {
            // A stale request finishing after a newer song took the
            // screen must not move the protection back to its file.
            protectionGeneration = generation
            onScreenFileURL = output
        }
        // The finished video first: a cached file needs no preview
        // crop at all, and computing one anyway (Vision framing +
        // 1440×1920 render) was pure battery cost on every repeat.
        if cachedVideoIsUsable(output) {
            try touch(output)
            try trim(directory: directory)
            return output
        }
        let preview = try await previewData(from: data)
        try Task.checkCancellation()
        guard activeRequest == requestID else { throw CancellationError() }

        let partial = directory.appendingPathComponent(UUID().uuidString)
            .appendingPathExtension("partial")
        activePartialURLs.insert(partial)
        defer {
            activePartialURLs.remove(partial)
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

    nonisolated static func transitionIdentifier(
        spec: LockScreenArtworkTransitionSpec
    ) -> String {
        // v4: quintic ease-in-out on every transition channel
        // (v3's cubic onset ramped up too fast against the still
        // cover and read as a stutter); same windows, gentler
        // first frames and settle, so v3 videos must not be
        // served again.
        // v3: frost transition with a direction cue, replacing
        // the v2 slide; the direction is part of the key, so a
        // pre-warmed next-direction video is never served for a
        // previous skip between the same covers (that encodes its
        // own, or falls back to the static publish on timeout).
        // v2: 60fps, no title/artist drawn into the video (v1 files
        // carry the text and must never be served again).
        var identity = Data(
            ("3x4-transition-1080x1440-h264-v4-60fps-frost-"
                + spec.direction.cacheKeyComponent).utf8)
        identity.append(spec.fromPreviewData)
        identity.append(spec.toPreviewData)
        return SHA256.hash(data: identity)
            .map { String(format: "%02x", $0) }.joined()
    }

    /// Encodes (or finds cached) the track-change transition video.
    /// Unlike `prepare`, this never touches `activeRequest` /
    /// `activeFileURL`: it runs while the previous song's artwork
    /// is still published and the system may ask for that video at
    /// any moment, and neither encode may invalidate the other.
    /// The partial is registered so cache clearing cannot delete
    /// it mid-write; the finished file joins the same 100 MiB LRU
    /// pool (it is a plain `.mp4`) and is protected while on
    /// screen via `noteTransitionPublished`.
    func prepareTransition(
        spec: LockScreenArtworkTransitionSpec
    ) async throws -> URL {
        try Task.checkCancellation()
        let directory = CodaPaths.lockScreenArtworks
        try FileManager.default.createDirectory(
            at: directory, withIntermediateDirectories: true)
        let key = Self.transitionIdentifier(spec: spec)
        let output = directory.appendingPathComponent(key)
            .appendingPathExtension("mp4")
        if cachedVideoIsUsable(output) {
            try? touch(output)
            return output
        }
        // No suspension between the cache check and registering the
        // encode, and both run on this actor, so two callers can
        // never both start one: the second joins the first. The
        // encode runs at user-initiated priority even when a
        // utility-priority pre-warm started it, so a skip that
        // joins mid-encode is not stuck behind background work.
        if let inFlight = transitionEncodeTasks[key] {
            return try await Self.awaitSharedTransition(inFlight.task)
        }
        // A different transition starting means every other
        // in-flight one is superseded (a stale pre-warm, or a
        // commit a rapid skip has moved past): cancel them
        // instead of letting them pile up on the hardware
        // encoder ahead of the one now needed. Their waiters
        // see the cancellation and fall back; the entries go
        // now so a later caller for that key starts fresh
        // instead of joining a cancelled encode.
        let superseded = transitionEncodeTasks
        transitionEncodeTasks = [:]
        for other in superseded.values { other.task.cancel() }
        let id = UUID()
        let task = Task(priority: .userInitiated) {
            try await self.encodeTransition(
                spec: spec, key: key, id: id,
                output: output, directory: directory)
        }
        transitionEncodeTasks[key] = (id: id, task: task)
        return try await Self.awaitSharedTransition(task)
    }

    /// The shared encode itself. A waiter that goes away (skip
    /// superseded, encode timeout) stops waiting via
    /// `awaitSharedTransition` without cancelling it, so the
    /// encode finishes into the cache, where a later switch to
    /// the same cover pair finds it; only a newer transition
    /// starting cancels it as superseded (see
    /// `prepareTransition`). The in-flight entry is dropped as
    /// the encode ends, after the finished file is in place, so
    /// the next caller either hits the cache or starts a fresh
    /// attempt.
    private func encodeTransition(
        spec: LockScreenArtworkTransitionSpec,
        key: String, id: UUID, output: URL, directory: URL
    ) async throws -> URL {
        defer {
            if transitionEncodeTasks[key]?.id == id {
                transitionEncodeTasks[key] = nil
            }
        }
        let partial = directory.appendingPathComponent(UUID().uuidString)
            .appendingPathExtension("partial")
        activePartialURLs.insert(partial)
        defer {
            activePartialURLs.remove(partial)
            removeIfPresent(partial)
        }
        try await transitionEncoder.encodeTransition(spec, to: partial)
        let size = try partial.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
        guard size > 0, size <= Self.maximumVideoBytes else {
            throw URLError(.dataLengthExceedsMaximum)
        }
        if !FileManager.default.fileExists(atPath: output.path) {
            try FileManager.default.moveItem(at: partial, to: output)
        }
        try? touch(output)
        try? trim(directory: directory, protecting: output)
        return output
    }

    /// Awaits a shared encode without owning it: cancelling the
    /// waiter throws `CancellationError` promptly (so the commit
    /// path's encode timeout still falls back to the static
    /// publish on time) but never cancels the encode other
    /// waiters — or the cache — still need. A plain
    /// `await task.value` would do the opposite on both counts:
    /// it ignores the waiter's cancellation, and the task group
    /// around it would wait for the encode anyway.
    private nonisolated static func awaitSharedTransition(
        _ task: Task<URL, Error>
    ) async throws -> URL {
        let waiter = SharedTransitionWaiter()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                waiter.install(continuation)
                Task { waiter.resume(with: await task.result) }
            }
        } onCancel: {
            waiter.resume(with: .failure(CancellationError()))
        }
    }

    /// The transition video just published: protect its file from
    /// trimming/clearing until the settle swap replaces it with
    /// the static artwork (which re-notes protection for itself).
    func noteTransitionPublished(url: URL, generation: Int) {
        guard generation >= protectionGeneration else { return }
        protectionGeneration = generation
        onScreenFileURL = url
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
    func noteArtworkPublished(data: Data, generation: Int) {
        guard generation >= protectionGeneration else { return }
        protectionGeneration = generation
        onScreenFileURL = CodaPaths.lockScreenArtworks
            .appendingPathComponent(Self.identifier(data: data))
            .appendingPathExtension("mp4")
    }

    /// The published fullscreen artwork was removed (track with no cover,
    /// feature turned off, playback cleared): the file that was showing is
    /// no longer protected from trimming or clearing. A removal noted
    /// for an older generation than the one now protected is stale —
    /// the notes are unstructured tasks and can land out of order.
    func noteArtworkRemoved(generation: Int) {
        guard generation >= protectionGeneration else { return }
        protectionGeneration = generation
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
            || url.pathExtension == "preview"
            || url.lastPathComponent.hasSuffix(".download.mp4") {
            // The on-screen video, the file being prepared and any
            // partial an encode is writing survive the clear; the
            // encode finishes and its result is cached as usual.
            guard url != onScreenFileURL, url != activeFileURL,
                  !activePartialURLs.contains(url) else { continue }
            let values = try? url.resourceValues(forKeys: [.totalFileAllocatedSizeKey, .fileAllocatedSizeKey, .fileSizeKey])
            let size = Int64(max(0, values?.totalFileAllocatedSize ?? values?.fileAllocatedSize ?? values?.fileSize ?? 0))
            if removeIfPresent(url) { deleted += size }
        }
        // The in-memory tier goes too, including previews whose
        // disk write never landed.
        previewCache = [:]
        previewCacheOrder = []
        previewCacheBytes = 0
        return deleted
    }

    private func touch(_ url: URL) throws {
        try FileManager.default.setAttributes(
            [.modificationDate: Date()],
            ofItemAtPath: url.path
        )
    }

    private func trim(directory: URL, protecting: URL? = nil) throws {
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
        var total = entries.reduce(0) { min($0 + max($1.size, 0), Int.max / 2) }
        for entry in entries where total > Self.maximumBytes
            && entry.url != activeFileURL && entry.url != onScreenFileURL
            && entry.url != protecting {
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

/// One waiter's continuation for a shared transition encode,
/// resumed exactly once by whichever arrives first: the encode's
/// result or the waiter's cancellation. The lock makes the two
/// racing resumes (and a cancellation that lands before the
/// continuation is even installed) safe.
private final class SharedTransitionWaiter: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<URL, Error>?
    private var result: Result<URL, Error>?

    func install(_ continuation: CheckedContinuation<URL, Error>) {
        lock.lock()
        if let result {
            lock.unlock()
            continuation.resume(with: result)
        } else {
            self.continuation = continuation
            lock.unlock()
        }
    }

    func resume(with result: Result<URL, Error>) {
        lock.lock()
        guard self.result == nil else {
            lock.unlock()
            return
        }
        self.result = result
        let continuation = self.continuation
        self.continuation = nil
        lock.unlock()
        continuation?.resume(with: result)
    }
}
#endif
