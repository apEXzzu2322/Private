import Foundation
import Testing
@testable import TVCore

// #3782 follow-up: the sign-ins that were still plain files or user defaults (Bilibili, the recommended
// sources' accounts) move into a SecretStore the same way.

private func folder() throws -> URL {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent("secret-accounts-" + UUID().uuidString, isDirectory: true)
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
}

private func writePlain(_ object: Any, to file: URL) throws {
    try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
    try JSONSerialization.data(withJSONObject: object).write(to: file)
}

private func exists(_ file: URL) -> Bool { FileManager.default.fileExists(atPath: file.path) }

/// Outside the app nothing is moved, and every vault is in memory.
@Test func signInVaultsMoveNothingOutsideTheApp() throws {
    try #require(!SecretStores.isApp)
    for vault in [BilibiliAccount.vault, SourceAccount.vault("quark")] {
        #expect(vault.store is MemorySecretStore)
        #expect(vault.legacyFile == nil && vault.legacyDefaults == nil && vault.legacyOther == nil)
    }
}

@Test func bilibiliSignInMovesToTheStore() throws {
    let root = try folder()
    defer { try? FileManager.default.removeItem(at: root) }
    let legacy = root.appendingPathComponent("Bilibili/account.json")
    try writePlain(["cookie": "SESSDATA=abc; bili_jct=x", "name": "Viewer", "vip": true], to: legacy)
    let store = MemorySecretStore()
    let vault = SecretVault(store: store, account: "bilibili-account", legacyFile: legacy)
    // Migrate and read.
    let account = BilibiliAccount.load(from: vault)
    #expect(account.signedIn && account.name == "Viewer" && account.vip)
    #expect(!exists(legacy))
    #expect(try store.data("bilibili-account") != nil)
    // A later launch reads the store.
    #expect(BilibiliAccount.load(from: SecretVault(store: store, account: "bilibili-account", legacyFile: legacy)) == account)
    // Save.
    var renamed = account
    renamed.name = "Renamed"
    try renamed.save(to: vault)
    #expect(BilibiliAccount.load(from: SecretVault(store: store, account: "bilibili-account", legacyFile: legacy)).name == "Renamed")
    #expect(!exists(legacy))
    // Delete.
    vault.remove()
    #expect(try store.data("bilibili-account") == nil)
    #expect(!BilibiliAccount.load(from: vault).signedIn)
}

@Test func lockedStoreKeepsThePlainSignInAndRefusesSaves() throws {
    let root = try folder()
    defer { try? FileManager.default.removeItem(at: root) }
    let store = MemorySecretStore()
    var saved = SourceAccount(cookie: "sessionid=1", name: "Saved")
    try saved.save(to: SecretVault(store: store, account: "source-account-Example", legacyFile: nil))
    store.failure = -25308  // errSecInteractionNotAllowed: a locked device
    // Nothing plain: reads as signed out, and a save can't replace what the store really holds.
    let locked = SecretVault(store: store, account: "source-account-Example", legacyFile: root.appendingPathComponent("Example/account.json"))
    #expect(!SourceAccount.load(from: locked).signedIn)
    #expect(throws: SecretStoreError.self) { try SourceAccount(cookie: "sessionid=2").save(to: locked) }
    locked.remove()
    store.failure = nil
    #expect(SourceAccount.load(from: SecretVault(store: store, account: "source-account-Example", legacyFile: nil)) == saved)
    // A plain file the store can't take stays, and is used from there.
    let legacy = root.appendingPathComponent("Example/account.json")
    try writePlain(["cookie": "sessionid=3", "name": "Plain"], to: legacy)
    store.failure = -25308
    let moving = SecretVault(store: store, account: "source-account-Example", legacyFile: legacy)
    #expect(SourceAccount.load(from: moving).name == "Plain")
    #expect(exists(legacy))
    // Unlocked, the next launch moves it.
    store.failure = nil
    saved = SourceAccount.load(from: SecretVault(store: store, account: "source-account-Example", legacyFile: legacy))
    #expect(saved.name == "Plain" && !exists(legacy))
}

@Test func sourceSignInsMoveToTheStore() throws {
    let root = try folder()
    defer { try? FileManager.default.removeItem(at: root) }
    let legacy = root.appendingPathComponent("Quark/account.json")
    try writePlain(["cookie": "__puus=1", "name": "Q"], to: legacy)
    try writePlain(["cookie": "SESSDATA=1", "name": "B", "vip": false], to: root.appendingPathComponent("Bilibili/account.json"))
    try FileManager.default.createDirectory(at: root.appendingPathComponent("CloudDrive"), withIntermediateDirectories: true)
    // tvOS kept a copy in user defaults, `<id>Account`.
    let suite = "secret-accounts-" + UUID().uuidString
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    defaults.set(try JSONEncoder().encode(SourceAccount(cookie: "a=1", name: "TV")), forKey: "pan115Account")
    defaults.set(Data("not an account".utf8), forKey: "otherAccount")
    #expect(SourceAccount.legacyIDs(root: root, defaults: defaults) == ["pan115", "quark"])
    #expect(SourceAccount.legacyIDs(root: root) == ["quark"])
    // Both spellings of an id are one sign-in; Bilibili is the app's own.
    #expect(SourceAccount.vault("quark") === SourceAccount.vault("Quark"))
    #expect(SourceAccount.vault("bilibili") === BilibiliAccount.vault)

    let store = MemorySecretStore()
    let vault = SecretVault(store: store, account: "source-account-Quark", legacyFile: legacy)
    #expect(SourceAccount.load(from: vault) == SourceAccount(cookie: "__puus=1", name: "Q"))
    #expect(!exists(legacy))
    try SourceAccount(cookie: "__puus=2", name: "Q").save(to: vault)
    #expect(SourceAccount.load(from: SecretVault(store: store, account: "source-account-Quark", legacyFile: legacy)).cookie == "__puus=2")
    let tv = SecretVault(store: store, account: "source-account-Pan115", legacyFile: nil, legacyDefaults: (defaults, "pan115Account"))
    #expect(SourceAccount.load(from: tv).name == "TV")
    #expect(defaults.object(forKey: "pan115Account") == nil)
    vault.remove()
    #expect(try store.data("source-account-Quark") == nil)
    #expect(!SourceAccount.load(from: vault).signedIn)
}

@Test func nativeTelegramLeftoversAreRemoved() throws {
    let root = try folder()
    defer { try? FileManager.default.removeItem(at: root) }
    let session = root.appendingPathComponent("Support/Telegram"), files = root.appendingPathComponent("Caches/Telegram")
    try writePlain(["db": 1], to: session.appendingPathComponent("database/td.binlog"))
    try writePlain(["f": 1], to: files.appendingPathComponent("videos/1.json"))
    #expect(SecretMigration.removeTelegramSession(folders: [session, files]))
    #expect(!exists(session) && !exists(files))
    #expect(!SecretMigration.removeTelegramSession(folders: [session, files]))
}
