import Foundation
@testable import TVCore

/// iCloud key-value storage in memory, shared by the devices of a test.
@MainActor final class SourceSyncCloud: CloudValueStore {
    var values: [String: Data] = [:]
    var dictionaryRepresentation: [String: Any] { values }
    func data(forKey key: String) -> Data? { values[key] }
    func set(_ data: Data?, forKey key: String) { values[key] = data }
    func synchronize() -> Bool { true }
}
