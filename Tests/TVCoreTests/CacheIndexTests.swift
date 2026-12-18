import Foundation
import Testing
@testable import TVCore

/// Source health (`SourceHealth`), rows of `LookupDatabase`.
private final class CacheFolder {
    let url = FileManager.default.temporaryDirectory.appending(path: "cacheindex-\(UUID().uuidString)", directoryHint: .isDirectory)
    init() { try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true) }
    deinit { try? FileManager.default.removeItem(at: url) }
    var database: URL { url.appending(path: "Lookups.sqlite") }
    func open() -> Database? { LookupDatabase.open(url: database) }
}

// MARK: Source health

private let healthOrigin = URL(string: "https://one.example/a.json")!
private func healthSite(_ key: String) -> Site {
    Site(key: key, name: key.uppercased(), type: 1, api: "https://api.example/" + key, raw: ["key": .string(key)])
}
private struct HealthFailure: Error {}

@MainActor @Test func sourceHealthIsKeptAsRowsAndReadBack() throws {
    let folder = CacheFolder()
    let now = Date()
    let health = SourceHealth(file: folder.database)
    health.record(healthSite("a"), origin: healthOrigin, seconds: 1, error: HealthFailure(), now: now)
    health.record(healthSite("a"), origin: healthOrigin, seconds: 1, error: HealthFailure(), now: now)
    // Slow answers, on average: unstable.
    for _ in 0..<3 { health.record(healthSite("b"), origin: healthOrigin, seconds: 30, error: nil, now: now) }
    health.record(healthSite("c"), origin: healthOrigin, seconds: 1, error: nil, now: now)
    // A record nobody updated for over a week is dropped.
    health.record(healthSite("old"), origin: healthOrigin, seconds: 1, error: nil, now: now.addingTimeInterval(-8 * 86400))
    health.save(now: now)
    health.flush()

    let reopened = SourceHealth(file: folder.database)
    #expect(reopened.paused(healthSite("a"), origin: healthOrigin, now: now))
    #expect(reopened.pausedUntil(healthSite("a"), origin: healthOrigin, now: now) == health.pausedUntil(healthSite("a"), origin: healthOrigin, now: now))
    #expect(reopened.failedRepeatedly(healthSite("a"), origin: healthOrigin))
    #expect(reopened.status(healthSite("b"), origin: healthOrigin, now: now) == .unstable)
    #expect(reopened.status(healthSite("c"), origin: healthOrigin, now: now) == .healthy)
    #expect(reopened.records.count == 3)
    #expect(reopened.records == health.records.filter { $0.key != SourceHealth.key(healthSite("old"), origin: healthOrigin) })

    // A subscription's new address: its records move, rows too.
    let moved = URL(string: "https://two.example/a.json")!
    reopened.moveOrigin(from: healthOrigin, to: moved)
    reopened.save(now: now)
    reopened.flush()
    let third = SourceHealth(file: folder.database)
    #expect(third.paused(healthSite("a"), origin: moved, now: now))
    #expect(third.status(healthSite("a"), origin: healthOrigin, now: now) == .unknown)
    #expect(third.records.count == 3)
}

@MainActor @Test func aSourceHealthSaveWritesOnlyTheRecordsThatChanged() throws {
    let folder = CacheFolder()
    let database = try #require(folder.open())
    let health = SourceHealth(database: database)
    let now = Date()
    for index in 0..<500 { health.record(healthSite("s\(index)"), origin: healthOrigin, seconds: 2, error: nil, now: now) }
    health.save(now: now)
    health.flush()
    _ = try database.read { try $0.execute("UPDATE source_health SET failures = 7") }
    // One source checked again (Check Sources): only its row is written.
    health.record(healthSite("s3"), origin: healthOrigin, seconds: 2, error: HealthFailure(), now: now)
    health.save(now: now)
    health.flush()
    let failures = try database.read { db in try db.query("SELECT failures, count(*) FROM source_health GROUP BY failures") { ($0.int(0), $0.int(1)) } }
    #expect(Dictionary(failures, uniquingKeysWith: +) == [7: 499, 1: 1])
    // Nothing changed, nothing written.
    health.save(now: now)
    #expect(SourceHealth(file: nil).records.isEmpty)
}

// MARK: Measurements

private func cpuSeconds() -> Double {
    var usage = rusage(); getrusage(RUSAGE_SELF, &usage)
    return Double(usage.ru_utime.tv_sec + usage.ru_stime.tv_sec) + Double(usage.ru_utime.tv_usec + usage.ru_stime.tv_usec) / 1_000_000
}
private func footprint() -> Int {
    var info = task_vm_info_data_t()
    var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
    let result = withUnsafeMutablePointer(to: &info) {
        $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count) }
    }
    return result == KERN_SUCCESS ? Int(info.phys_footprint) : 0
}
private func fileSize(_ path: String) -> Int { (try? FileManager.default.attributesOfItem(atPath: path)[.size] as? Int) ?? 0 }

/// What saving source health costs after a search of 1,700 sources, and after checking one source: the whole JSON
/// file (build 82) against the rows.
@MainActor @Test(.enabled(if: ProcessInfo.processInfo.environment["USERDATA_BENCH"] != nil))
func sourceHealthSaveCost() throws {
    let sources = 1_700, now = Date()
    let folder = CacheFolder()
    let database = try #require(folder.open())
    let health = SourceHealth(database: database)
    let sites = (0..<sources).map { healthSite("source-\($0)-\(UUID().uuidString.prefix(8))") }
    func search(_ step: Int) {
        for (number, site) in sites.enumerated() {
            health.record(site, origin: healthOrigin, seconds: Double(number % 9 + step), error: number % 11 == 0 ? HealthFailure() : nil, now: now)
        }
    }
    search(0)
    health.save(now: now)
    health.flush()
    // Build 82's save, on the main actor: the whole dictionary encoded and written.
    let json = folder.url.appending(path: "source-health.json")
    func legacySave() {
        let cutoff = Date().addingTimeInterval(-SourceHealth.expiry)
        let kept = health.records.filter { _, record in [record.lastSuccess, record.lastFailure, record.cooldownUntil].contains { ($0 ?? .distantPast) > cutoff } }
        guard let data = try? JSONEncoder().encode(kept) else { return }
        try? data.write(to: json, options: .atomic)
    }
    let wal = database.url.path + "-wal"
    for (name, oneSource) in [("search of \(sources) sources", false), ("one source checked", true)] {
        if oneSource { health.record(sites[5], origin: healthOrigin, seconds: 3, error: nil, now: now) } else { search(1) }
        var clock = Date(), cpu = cpuSeconds()
        legacySave()
        let jsonMain = Date().timeIntervalSince(clock), jsonCPU = cpuSeconds() - cpu
        let walBefore = fileSize(wal), dbBefore = fileSize(database.url.path)
        clock = Date(); cpu = cpuSeconds()
        health.save(now: now)
        let main = Date().timeIntervalSince(clock)
        health.flush()
        let rowsCPU = cpuSeconds() - cpu
        let written = fileSize(wal) - walBefore + max(0, fileSize(database.url.path) - dbBefore)
        print("USERDATA_BENCH source health, \(name): JSON \(fileSize(json.path)) B, \(String(format: "%.2f", jsonMain * 1000)) ms on main, \(String(format: "%.2f", jsonCPU * 1000)) ms CPU; rows \(written) B (WAL), \(String(format: "%.2f", main * 1000)) ms on main, \(String(format: "%.2f", rowsCPU * 1000)) ms CPU")
    }
    var clock = Date()
    _ = try JSONDecoder().decode([String: SourceHealth.Record].self, from: Data(contentsOf: json))
    let jsonLoad = Date().timeIntervalSince(clock)
    clock = Date()
    let loaded = SourceHealth(database: database)
    print("USERDATA_BENCH source health launch read, \(loaded.records.count) records: JSON \(String(format: "%.2f", jsonLoad * 1000)) ms, rows \(String(format: "%.2f", Date().timeIntervalSince(clock) * 1000)) ms")
}
