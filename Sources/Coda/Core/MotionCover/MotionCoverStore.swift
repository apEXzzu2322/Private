import Foundation

/// Motion covers on disk, and what is known about the albums that have none.
/// Lookups run in the background; until one succeeds the still cover shows.
@MainActor
final class MotionCoverStore {
    static let shared = MotionCoverStore()

    struct Entry: Codable, Equatable {
        /// File name of the video; nil when the album has no motion artwork
        /// or was not found (`matched`).
        var file: String?
        var matched: Bool
        var checkedAt: Date
    }

    enum Failure: Error { case badResponse, unusablePlaylist, tooLarge }

    nonisolated static let maximumBytes: Int64 = 300 * 1024 * 1024
    nonisolated static let maximumFileBytes: Int64 = 30 * 1024 * 1024
    private static let noVideoLifetime: TimeInterval = 7 * 86_400
    private static let unmatchedLifetime: TimeInterval = 86_400
    private static let failureLifetime: TimeInterval = 5 * 60

    private let directory: URL
    private let fetcher: MotionCoverFetcher
    private let now: () -> Date
    private var entries: [String: Entry]
    /// Network failures are only held for a while, and never saved.
    private var failures: [String: Date] = [:]
    private var inflight: [String: Task<URL?, Error>] = [:]
    /// Files already proven structurally valid, keyed by path with the
    /// size/mtime they were proven at. `cachedFile` runs during rendering;
    /// re-opening and walking box headers every time was main-thread IO.
    private var validatedFiles: [String: (size: Int64, modified: Date, valid: Bool)] = [:]
    private var generation = 0

    init(directory: URL = CodaPaths.motionCovers, fetcher: MotionCoverFetcher = .init(), now: @escaping () -> Date = Date.init) {
        self.directory = directory
        self.fetcher = fetcher
        self.now = now
        entries = (try? JSONDecoder().decode([String: Entry].self, from: Data(contentsOf: Self.index(in: directory)))) ?? [:]
        pruneStaleStaging()
    }

    /// A download killed mid-flight (app terminated, crash) leaves
    /// its `staging-*.partial` behind forever: `trim` only counts
    /// mp4s. Downloads time out in two minutes, so a partial older
    /// than ten is certainly orphaned; a younger one may belong to
    /// a lookup still running and is left alone.
    private func pruneStaleStaging() {
        let cutoff = now().addingTimeInterval(-600)
        let keys: Set<URLResourceKey> = [.contentModificationDateKey]
        let files = (try? FileManager.default.contentsOfDirectory(
            at: directory, includingPropertiesForKeys: Array(keys))) ?? []
        for file in files where file.pathExtension == "partial" {
            let modified = (try? file.resourceValues(forKeys: keys))?.contentModificationDate
            if let modified, modified < cutoff {
                try? FileManager.default.removeItem(at: file)
            }
        }
    }

    private static func index(in directory: URL) -> URL { directory.appendingPathComponent("index.json") }

    /// One key for every song of an album; nil when the album is unknown.
    static func albumKey(_ track: Track) -> String? {
        albumKey(name: track.album.name, artist: track.artists.first?.name ?? "")
    }

    static func albumKey(name: String, artist: String) -> String? {
        let album = RecordingMatcher.normalized(name)
        let artistKey = RecordingArtistName.key(artist)
        guard !album.isEmpty, !artistKey.isEmpty else { return nil }
        return "\(artistKey)|\(album)"
    }

    static func artistKey(name: String) -> String? {
        let key = RecordingArtistName.key(name)
        return key.isEmpty ? nil : "artist|\(key)"
    }

    /// A song that was not found says nothing about the rest of its album.
    private static func songKey(_ track: Track, album: String) -> String {
        "\(album)|\(RecordingMatcher.normalized(track.name))"
    }

    /// The saved video, without waiting.
    func cached(for track: Track) -> URL? {
        guard let key = Self.albumKey(track) else { return nil }
        return cachedFile(forKey: key)
    }

    /// What is known about a track's motion cover without waiting:
    /// a cached video, a current record that there is none (or a
    /// recent lookup failure, which `resolve` also answers nil
    /// for), or nothing yet — a lookup would actually search.
    /// The player page holds the still cover back only for the
    /// first, so unknown albums and albums known to have no
    /// video show their still cover at once.
    enum Knowledge { case cached, knownNone, unknown }

    func knowledge(for track: Track) -> Knowledge {
        guard let album = Self.albumKey(track) else { return .knownNone }
        if cachedFile(forKey: album) != nil { return .cached }
        let song = Self.songKey(track, album: album)
        if isCurrent(entries[album]) || isCurrent(entries[song]) {
            return .knownNone
        }
        if let failed = failures[song],
           now().timeIntervalSince(failed) < Self.failureLifetime {
            return .knownNone
        }
        return .unknown
    }

    func cached(forAlbumName name: String, artist: String, tracks: [Track]) -> URL? {
        if let first = tracks.first, let url = cached(for: first) { return url }
        guard let key = Self.albumKey(name: name, artist: artist) else { return nil }
        return cachedFile(forKey: key)
    }

    func cached(forArtist name: String) -> URL? {
        guard let key = Self.artistKey(name: name) else { return nil }
        return cachedFile(forKey: key)
    }

    private func cachedFile(forKey key: String) -> URL? {
        guard let file = entries[key]?.file else { return nil }
        let url = directory.appendingPathComponent(file)
        // Existence is not validity: a zero-byte or truncated file
        // left behind must read as a miss so it gets re-downloaded,
        // not be handed to the player forever. A file proven valid at
        // this exact size/mtime is not re-walked on every render; any
        // change (re-download, truncation, deletion) re-validates.
        let attributes = try? FileManager.default.attributesOfItem(atPath: url.path)
        let size = (attributes?[.size] as? NSNumber)?.int64Value
        let modified = attributes?[.modificationDate] as? Date
        if let size, let modified, let proven = validatedFiles[url.path],
           proven.size == size, proven.modified == modified {
            return proven.valid ? url : nil
        }
        // Cache failures too: a corrupt/truncated file otherwise gets
        // re-walked synchronously on the main thread on every render.
        let valid = Self.isValidVideoFile(at: url)
        if let size, let modified {
            if validatedFiles.count > 512 { validatedFiles.removeAll() }
            validatedFiles[url.path] = (size, modified, valid)
        }
        return valid ? url : nil
    }

    /// Whether the file is a structurally complete MP4: top-level
    /// boxes tile the file, starting with `ftyp` (or `styp`, the
    /// segment-type header some Apple variants lead with) and
    /// including a completed `moov` plus a completed `mdat`. A
    /// `moof` never substitutes for `moov`: a fragment without the
    /// init segment's `moov` is not playable on its own, however
    /// complete its `mdat` is (fragmented files that do carry
    /// `moov` alongside their `moof`s pass as usual). Catches zero-byte,
    /// truncated and garbage targets without decoding anything,
    /// without misjudging playable variants: once both required
    /// boxes are complete, trailing padding — a sub-header stub,
    /// zero fill, or a `free`/`skip`/`wide` box cut short, whose
    /// content is padding by definition — does not invalidate
    /// the video. A truncated `mdat`/`moov` still does: those
    /// boxes only count once tiled in full.
    nonisolated static func isValidVideoFile(at url: URL) -> Bool {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return false }
        defer { try? handle.close() }
        guard let size = (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? NSNumber)?.int64Value,
              size >= 8 else { return false }
        var offset: Int64 = 0
        var sawMoov = false, sawMdat = false, first = true
        while offset < size {
            let remaining = size - offset
            let complete = sawMoov && sawMdat
            // Trailing stub too short for a box header, after the
            // video itself is complete: alignment padding.
            if complete, remaining < 8 { return true }
            guard remaining >= 8,
                  (try? handle.seek(toOffset: UInt64(offset))) != nil,
                  let header = try? handle.read(upToCount: 8), header.count == 8
            else { return false }
            let declared = header.prefix(4).reduce(Int64(0)) { ($0 << 8) | Int64($1) }
            let type = String(decoding: header.suffix(4), as: UTF8.self)
            if first, type != "ftyp", type != "styp" { return false }
            first = false
            if complete {
                // Zero fill to the end of the file.
                if header.allSatisfy({ $0 == 0 }) {
                    return isZeroFilled(handle, from: offset, to: size)
                }
                // A padding box running to (or past) the end.
                if ["free", "skip", "wide"].contains(type),
                   declared == 0 || declared == 1 || declared >= remaining {
                    return true
                }
            }
            var boxSize = declared
            if declared == 1 {
                guard let extended = try? handle.read(upToCount: 8), extended.count == 8 else { return false }
                let large = extended.reduce(UInt64(0)) { ($0 << 8) | UInt64($1) }
                guard large >= 16, large <= UInt64(remaining) else { return false }
                boxSize = Int64(large)
            } else if declared == 0 {
                boxSize = remaining
            }
            guard boxSize >= 8, boxSize <= remaining else { return false }
            // Only a fully tiled box counts: a header whose payload
            // runs past the end is a truncation, not a video.
            if type == "moov" { sawMoov = true }
            if type == "mdat" { sawMdat = true }
            offset += boxSize
        }
        return offset == size && sawMoov && sawMdat
    }

    /// Whether every byte in `from..<to` is zero (trailing fill),
    /// read in chunks so a large pad is never loaded whole.
    nonisolated private static func isZeroFilled(_ handle: FileHandle, from: Int64, to: Int64) -> Bool {
        var offset = from
        while offset < to {
            guard (try? handle.seek(toOffset: UInt64(offset))) != nil,
                  let chunk = try? handle.read(upToCount: Int(min(Int64(65_536), to - offset))),
                  !chunk.isEmpty, chunk.allSatisfy({ $0 == 0 })
            else { return false }
            offset += Int64(chunk.count)
        }
        return true
    }

    /// The video for the song's album, matched and downloaded when needed.
    func video(for track: Track) async -> URL? {
        guard let album = Self.albumKey(track) else { return nil }
        let song = Self.songKey(track, album: album)
        return await resolve(cacheKey: album, unmatchedKey: song, logLabel: "Apple Music 专辑") {
            try await self.fetcher.find(track)
        }
    }

    /// The video for an album detail page, sharing cache keys with track playback.
    func video(forAlbumName name: String, artist: String, tracks: [Track]) async -> URL? {
        if let first = tracks.first, Self.albumKey(first) != nil {
            return await video(for: first)
        }
        guard let key = Self.albumKey(name: name, artist: artist) else { return nil }
        return await resolve(cacheKey: key, unmatchedKey: key, logLabel: "Apple Music 专辑") {
            try await self.fetcher.findAlbum(name: name, artist: artist, tracks: tracks)
        }
    }

    /// The hero motion video for an artist detail page.
    func video(forArtist name: String, aliases: [String] = []) async -> URL? {
        guard let key = Self.artistKey(name: name) else { return nil }
        return await resolve(cacheKey: key, unmatchedKey: key, logLabel: "Apple Music 歌手") {
            try await self.fetcher.findArtist(name: name, aliases: aliases)
        }
    }

    private func resolve(cacheKey: String,
                         unmatchedKey: String,
                         logLabel: String,
                         lookup: @escaping @Sendable () async throws -> MotionCoverMatcher.Outcome) async -> URL? {
        if let url = cachedFile(forKey: cacheKey) {
            // The mtime only feeds LRU trimming on a 30-day scale;
            // touching it on every resolve was a metadata write (and a
            // validation-memo invalidation) per play. Once a day is plenty.
            let modified = (try? FileManager.default.attributesOfItem(atPath: url.path))?[.modificationDate] as? Date
            if modified.map({ now().timeIntervalSince($0) >= 86_400 }) ?? true {
                try? FileManager.default.setAttributes([.modificationDate: now()], ofItemAtPath: url.path)
            }
            return url
        }
        if isCurrent(entries[cacheKey]) || isCurrent(entries[unmatchedKey]) { return nil }
        pruneFailures()
        if let failed = failures[unmatchedKey], now().timeIntervalSince(failed) < Self.failureLifetime { return nil }

        // Not tied to the caller: navigating away quickly must not throw away a
        // lookup that the next view for the same album/artist would start again.
        let task = inflight[unmatchedKey] ?? Task {
            try await self.load(cacheKey: cacheKey, unmatchedKey: unmatchedKey, logLabel: logLabel, lookup: lookup)
        }
        inflight[unmatchedKey] = task
        defer { if inflight[unmatchedKey] == task { inflight[unmatchedKey] = nil } }
        do {
            return try await task.value
        } catch is CancellationError {
            // Cancelled by a cache clear, not a lookup failure: it
            // must not poison the failure cache for the next attempt.
            return nil
        } catch {
            failures[unmatchedKey] = now()
            pruneFailures()
            RunLog.warning(.playback, "动态封面查找失败：\(RunLog.describe(error))")
            return nil
        }
    }

    /// Failure notes expire after `failureLifetime`; without pruning
    /// the dictionary grows by one entry per failed album forever.
    private func pruneFailures() {
        let cutoff = now().addingTimeInterval(-Self.failureLifetime)
        failures = failures.filter { $0.value > cutoff }
        // A burst of failures inside one lifetime window is bounded
        // too, oldest first.
        while failures.count > 200,
              let oldest = failures.min(by: { $0.value < $1.value })?.key {
            failures.removeValue(forKey: oldest)
        }
    }

    private func load(cacheKey: String,
                      unmatchedKey: String,
                      logLabel: String,
                      lookup: @Sendable () async throws -> MotionCoverMatcher.Outcome) async throws -> URL? {
        let started = generation
        switch try await lookup() {
        case .video(let mediaID, let playlist):
            let name = "\(mediaID).mp4"
            let url = directory.appendingPathComponent(name)
            if !Self.isValidVideoFile(at: url) {
                // Download beside the final name, never onto it: if
                // the cache is cleared mid-download and a fresh
                // lookup recreates the same file, this stale load
                // must only ever remove its own staging file, not
                // the new lookup's video. The `.partial` suffix also
                // keeps `trim` (mp4 only) away from it.
                let staging = directory
                    .appendingPathComponent("staging-\(UUID().uuidString)")
                    .appendingPathExtension("partial")
                do {
                    try await fetcher.download(playlist, to: staging)
                } catch {
                    try? FileManager.default.removeItem(at: staging)
                    throw error
                }
                guard generation == started else {
                    try? FileManager.default.removeItem(at: staging)
                    return nil
                }
                // Right length is not right content: never let a
                // corrupt download replace the target or be recorded.
                guard Self.isValidVideoFile(at: staging) else {
                    try? FileManager.default.removeItem(at: staging)
                    throw Failure.badResponse
                }
                if Self.isValidVideoFile(at: url) {
                    // A concurrent lookup for the same video won.
                    try? FileManager.default.removeItem(at: staging)
                } else {
                    // A corrupt/zero-byte target is not a win: clear
                    // it so the freshly downloaded staging replaces
                    // it instead of being discarded for a broken file.
                    try? FileManager.default.removeItem(at: url)
                    do {
                        try FileManager.default.moveItem(at: staging, to: url)
                    } catch {
                        // Success only if the target that appeared is
                        // a valid video; a broken file there must not
                        // be recorded as this album's cover.
                        let targetValid = Self.isValidVideoFile(at: url)
                        try? FileManager.default.removeItem(at: staging)
                        // The target appeared between the check and
                        // the move: that is success, not a failure —
                        // throwing would poison the failure cache
                        // for a video that is right there.
                        if !targetValid {
                            throw error
                        }
                    }
                }
            }
            // Cleared meanwhile: leave nothing behind. (The file at
            // `url` may belong to a post-clear lookup, so it stays.)
            guard generation == started else { return nil }
            entries[cacheKey] = Entry(file: name, matched: true, checkedAt: now())
            trim(keeping: name)
            save()
            RunLog.info(.playback, "已匹配动态封面（\(logLabel) \(mediaID)）")
            return url
        case .noVideo:
            guard generation == started else { return nil }
            entries[cacheKey] = Entry(file: nil, matched: true, checkedAt: now())
        case .unmatched:
            guard generation == started else { return nil }
            entries[unmatchedKey] = Entry(file: nil, matched: false, checkedAt: now())
        }
        save()
        return nil
    }

    private func isCurrent(_ entry: Entry?) -> Bool {
        guard let entry, entry.file == nil else { return false }
        return now().timeIntervalSince(entry.checkedAt) < (entry.matched ? Self.noVideoLifetime : Self.unmatchedLifetime)
    }

    func clear() {
        generation += 1
        entries = [:]
        failures = [:]
        // A lookup started before the clear must not be joined by the
        // next resolve; cancelling it also stops its network work
        // instead of letting it download into the cleared folder.
        // Its generation guard drops any result that still lands.
        for task in inflight.values { task.cancel() }
        inflight = [:]
        try? FileManager.default.removeItem(at: directory)
    }

    private func save() {
        entries = entries.filter { $0.value.file != nil || isCurrent($0.value) }
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try? JSONEncoder().encode(entries).write(to: Self.index(in: directory), options: .atomic)
    }

    /// Drops the videos unused for longest once the folder outgrows its limit.
    private func trim(keeping current: String) {
        pruneStaleStaging()
        let keys: Set<URLResourceKey> = [.fileSizeKey, .contentModificationDateKey]
        let files = ((try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: Array(keys))) ?? [])
            .filter { $0.pathExtension == "mp4" }
            .compactMap { url in (try? url.resourceValues(forKeys: keys)).map {
                (url: url, size: Int64($0.fileSize ?? 0), used: $0.contentModificationDate ?? .distantPast)
            } }
        var total = files.reduce(0) { $0 + $1.size }
        for file in files.sorted(by: { $0.used < $1.used }) where total > Self.maximumBytes && file.url.lastPathComponent != current {
            try? FileManager.default.removeItem(at: file.url)
            entries = entries.filter { $0.value.file != file.url.lastPathComponent }
            total -= file.size
        }
    }
}

/// The network side of motion covers.
struct MotionCoverFetcher: Sendable {
    /// Apple answers a desktop browser with the full page.
    private static let userAgent = "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.0 Safari/605.1.15"
    private static let storefront = Storefront()

    /// Apple redirects other regions' pages to the visitor's own storefront,
    /// dropping the search; the redirect tells which one to ask instead.
    actor Storefront {
        private(set) var code = "cn"
        func learn(_ code: String) { self.code = code }
    }

    let session: URLSession

    init(session: URLSession = MotionCoverFetcher.defaultSession) { self.session = session }

    static let defaultSession: URLSession = {
        // Pages are parsed once and the result is kept, so nothing is cached
        // here; no cookies either, the pages are public.
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 15
        configuration.timeoutIntervalForResource = 120
        configuration.allowsConstrainedNetworkAccess = false
        configuration.httpAdditionalHeaders = ["User-Agent": userAgent]
        return URLSession(configuration: configuration)
    }()

    func find(_ track: Track) async throws -> MotionCoverMatcher.Outcome {
        try await matcher().find(track)
    }

    func findAlbum(name: String, artist: String, tracks: [Track]) async throws -> MotionCoverMatcher.Outcome {
        try await matcher().findAlbum(name: name, artist: artist, tracks: tracks)
    }

    func findArtist(name: String, aliases: [String]) async throws -> MotionCoverMatcher.Outcome {
        try await matcher().findArtist(name: name, aliases: aliases)
    }

    private func matcher() -> MotionCoverMatcher {
        MotionCoverMatcher(
            searchPage: { term in
                try await page("search", query: [URLQueryItem(name: "term", value: term)])
            },
            albumPage: { id in try await page("album/\(id)") },
            artistPage: { id in try await page("artist/\(id)") }
        )
    }

    private func page(_ path: String, query: [URLQueryItem] = []) async throws -> String {
        for _ in 0..<2 {
            let code = await Self.storefront.code
            var address = URLComponents()
            address.scheme = "https"
            address.host = "music.apple.com"
            address.path = "/\(code)/\(path)"
            if !query.isEmpty { address.queryItems = query }
            guard let url = address.url else { throw MotionCoverStore.Failure.badResponse }
            let (data, response) = try await session.data(from: url)
            guard let http = response as? HTTPURLResponse else { throw MotionCoverStore.Failure.badResponse }
            if http.statusCode == 404 { return "" }
            guard (200..<300).contains(http.statusCode) else { throw MotionCoverStore.Failure.badResponse }
            if let landed = Self.storefrontCode(in: http.url), landed != code {
                await Self.storefront.learn(landed)
                continue
            }
            return String(decoding: data, as: UTF8.self)
        }
        throw MotionCoverStore.Failure.badResponse
    }

    static func storefrontCode(in url: URL?) -> String? {
        guard let code = url?.pathComponents.dropFirst().first, code.count == 2,
              code.allSatisfy({ $0.isASCII && $0.isLowercase }) else { return nil }
        return code
    }

    func download(_ master: URL, to destination: URL) async throws {
        guard let variant = MotionCoverPlaylist.variant(in: try await text(master), at: master),
              let media = MotionCoverPlaylist.mediaFile(in: try await text(variant), at: variant) else {
            throw MotionCoverStore.Failure.unusablePlaylist
        }
        guard media.length <= MotionCoverStore.maximumFileBytes else { throw MotionCoverStore.Failure.tooLarge }
        let (file, response) = try await session.download(from: media.url)
        defer { try? FileManager.default.removeItem(at: file) }
        let size = (try? FileManager.default.attributesOfItem(atPath: file.path)[.size] as? NSNumber)?.int64Value
        guard (response as? HTTPURLResponse)?.statusCode == 200, size == media.length else { throw MotionCoverStore.Failure.badResponse }
        try FileManager.default.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? FileManager.default.removeItem(at: destination)
        try FileManager.default.moveItem(at: file, to: destination)
    }

    private func text(_ url: URL) async throws -> String {
        let (data, response) = try await session.data(from: url)
        guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw MotionCoverStore.Failure.badResponse }
        return String(decoding: data, as: UTF8.self)
    }
}
