// SPDX-License-Identifier: AGPL-3.0-only
// Ported from Heartbeat (AGPL-3.0) Lock Screen fullscreen artwork:
// static cover encoded as a 3:4 video for iOS 26 animated artwork.
// Adapted: self-contained Vision framing (no ArtworkFraming dependency).
#if os(iOS)
import Foundation
import OSLog

/// One pending Lock Screen artwork video preparation.
///
/// The system asks for the video only when it actually shows the fullscreen
/// artwork, so the encode work in ``LockScreenArtworkStore`` runs
/// lazily through ``fileURL()`` and is shared by repeated requests for the
/// same song. Cancelling (track change, stop, toggle off) drops the work
/// without touching the cached file.
@MainActor
final class LockScreenArtworkRequest {
    let id: UUID
    private let data: Data
    /// Artwork generation this request belongs to, so the store can
    /// tell its on-screen protection apart from a newer song's.
    private let generation: Int
    private var task: Task<URL?, Never>?
    private var isCancelled = false
    /// A failed encode may retry, but bounded: the system can ask
    /// for the video again on every Lock Screen wake, and retrying
    /// a 1440×1920 encode each time is pure battery cost. At most
    /// three attempts, at least 45s apart — a transient failure
    /// (timeout, cache clear mid-encode) recovers within the song,
    /// a deterministic one stops. The preview image stays up
    /// throughout, so a failed video never shows a placeholder.
    private var failureCount = 0
    private var lastFailureAt: Date?
    /// Identifies the in-flight attempt so concurrent system
    /// requests awaiting the same task count one failure, not one
    /// per caller.
    private var attemptID: UUID?
    private static let logger = Logger(
        subsystem: "Coda",
        category: "LockScreenArtwork"
    )

    init(id: UUID, data: Data, generation: Int) {
        self.id = id
        self.data = data
        self.generation = generation
    }

    @available(iOS 26.0, *)
    func fileURL() async -> URL? {
        guard !isCancelled, failureCount < 3 else { return nil }
        if let lastFailureAt, Date().timeIntervalSince(lastFailureAt) < 45 {
            return nil
        }
        if task == nil {
            attemptID = UUID()
            let requestID = id
            let generation = generation
            task = Task { [data] in
                do {
                    let url = try await withThrowingTaskGroup(of: URL.self) { group in
                        group.addTask {
                            try await LockScreenArtworkStore.shared.prepare(
                                data: data,
                                requestID: requestID,
                                generation: generation,
                                onScreen: true
                            )
                        }
                        group.addTask {
                            try await Task.sleep(for: .seconds(25))
                            throw URLError(.timedOut)
                        }
                        defer { group.cancelAll() }
                        guard let url = try await group.next() else {
                            throw URLError(.cannotCreateFile)
                        }
                        return url
                    }
                    try Task.checkCancellation()
                    return url
                } catch {
                    if !Task.isCancelled {
                        Self.logger.error("Failed to prepare Lock Screen artwork video: \(error.localizedDescription, privacy: .public)")
                    }
                    return nil
                }
            }
        }
        let attempt = attemptID
        let url = await task?.value
        if url == nil, !isCancelled, attemptID == attempt {
            failureCount += 1
            lastFailureAt = Date()
            attemptID = nil
            task = nil
        }
        return isCancelled ? nil : url
    }

    @available(iOS 26.0, *)
    func cancel() {
        isCancelled = true
        task?.cancel()
        task = nil
        attemptID = nil
        let requestID = id
        Task { await LockScreenArtworkStore.shared.deactivate(requestID: requestID) }
    }
}
#endif
