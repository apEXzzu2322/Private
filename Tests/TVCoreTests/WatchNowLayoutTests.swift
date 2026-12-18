import Foundation
import Testing
@testable import TVCore

private let origin = URL(string: "https://subscription.example/tv.json")!
private let moved = URL(string: "https://moved.example/tv.json")!
private func source(_ key: String) -> Site {
    Site(key: key, name: key, type: 1, api: "https://api.example/" + key, raw: ["key": .string(key)])
}
private let sections = ["continueWatching", "pinnedSources", "recommendations", "favorites", "upNext"]

@Test func rowOrderKeepsSavedOrderAndPlacesNewSectionsByDefault() {
    #expect(RowOrder.arrange([], defaults: sections) == sections)
    // A section new in an update goes after the default row before it.
    #expect(RowOrder.arrange(["favorites", "continueWatching", "upNext"], defaults: sections)
            == ["favorites", "continueWatching", "pinnedSources", "recommendations", "upNext"])
    // A first default row missing goes first; unknown rows and repeats are dropped unless kept.
    #expect(RowOrder.arrange(["upNext", "gone", "upNext"], defaults: ["a", "upNext"]) == ["a", "upNext"])
    #expect(RowOrder.arrange(["source:x", "upNext"], defaults: ["upNext"], keeps: { $0.hasPrefix("source:") }) == ["source:x", "upNext"])
}

@Test func rowOrderMovesAsAListDragDoes() {
    let rows = ["a", "b", "c", "d"]
    #expect(RowOrder.move(rows, fromOffsets: [0], toOffset: 3) == ["b", "c", "a", "d"])
    #expect(RowOrder.move(rows, fromOffsets: [3], toOffset: 0) == ["d", "a", "b", "c"])
    #expect(RowOrder.move(rows, fromOffsets: [1, 2], toOffset: 4) == ["a", "d", "b", "c"])
    #expect(RowOrder.step(rows, "b", by: -1) == ["b", "a", "c", "d"])
    #expect(RowOrder.step(rows, "d", by: 1) == rows)
}

@Test @MainActor func watchNowLayoutAddsSourceRowsPerProfileDefaults() throws {
    let suite = "watchnow." + UUID().uuidString
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    let layout = WatchNowLayout(defaults: defaults)
    var changes = 0
    layout.onChange = { changes += 1 }
    let a = source("a"), b = source("b")
    layout.toggle(a, origin: origin, sections: sections)
    layout.toggle(b, origin: origin, sections: sections)
    let rowA = WatchNowLayout.row(a, origin: origin), rowB = WatchNowLayout.row(b, origin: origin)
    #expect(layout.rows(sections: sections) == sections + [rowA, rowB])
    #expect(layout.contains(a, origin: origin) && !layout.contains(a, origin: moved))
    layout.reorder(RowOrder.move(layout.rows(sections: sections), fromOffsets: [6], toOffset: 0))
    #expect(layout.rows(sections: sections).first == rowB)
    #expect(WatchNowLayout(defaults: defaults).sourceRows == [rowB, rowA])
    layout.toggle(b, origin: origin, sections: sections)
    #expect(layout.sourceRows == [rowA])
    layout.moveOrigin(from: origin, to: moved)
    #expect(layout.contains(a, origin: moved))
    #expect(changes == 5)
    layout.adopt(layout.savedKeys)
    #expect(changes == 5)
}

@Test @MainActor func watchNowLayoutTravelsInBackups() throws {
    func library() -> BackupLibrary {
        let defaults = UserDefaults(suiteName: "watchNowBackup." + UUID().uuidString)!
        let history = PlaybackHistory(file: FileManager.default.temporaryDirectory.appending(path: "wn-\(UUID().uuidString).json"), defaults: defaults)
        return BackupLibrary(defaults: defaults, playback: defaults, history: history)
    }
    var backup = ProfileBackup(id: Profile.mainID, name: "")
    backup.watchNowRows = ["source:a", "favorites", "upNext"]
    let decoded = try JSONDecoder().decode(ProfileBackup.self, from: JSONEncoder().encode(backup))
    #expect(decoded.watchNowRows == backup.watchNowRows)
    // Older backups have none.
    #expect(try JSONDecoder().decode(ProfileBackup.self, from: Data(#"{"id":"main"}"#.utf8)).watchNowRows.isEmpty)

    let fresh = library()
    _ = fresh.restore(decoded, subscriptions: [], mode: .merge)
    #expect(fresh.watchNow.savedKeys == backup.watchNowRows)
    // A merge keeps an arrangement this device already has; Replace takes the backup's.
    let used = library()
    used.watchNow.adopt(["upNext", "source:b"])
    _ = used.restore(decoded, subscriptions: [], mode: .merge)
    #expect(used.watchNow.savedKeys == ["upNext", "source:b"])
    _ = used.restore(decoded, subscriptions: [], mode: .replace)
    #expect(used.watchNow.savedKeys == backup.watchNowRows)
    #expect(fresh.snapshot(Profile(id: Profile.mainID, name: ""), subscriptions: []).watchNowRows == backup.watchNowRows)
}

/// Watch Now's section switches were one app-wide setting each (`homeShows.<section>`); now each profile keeps its own.
/// The first read in a profile copies the app-wide values, so every existing profile opens as it looked.
@Test @MainActor func watchNowSwitchesMoveIntoEveryProfile() throws {
    let app = UserDefaults(suiteName: "watchNowSwitches.app." + UUID().uuidString)!
    app.set(false, forKey: "homeShows.upNext")
    app.set(false, forKey: "homeShows.recommendations")
    app.set(true, forKey: "homeShows.favorites")
    let kid = UserDefaults(suiteName: "watchNowSwitches.kid." + UUID().uuidString)!

    // The main profile keeps its settings in the app's own defaults; another profile in its own.
    let main = WatchNowLayout(defaults: app)
    let other = WatchNowLayout(defaults: kid, legacy: app)
    for layout in [main, other] {
        #expect(layout.hiddenSections == ["recommendations", "upNext"])
        #expect(!layout.shows("upNext") && !layout.shows("recommendations"))
        #expect(layout.shows("favorites") && layout.shows("continueWatching"))
    }

    // From then on they are apart: one profile's change leaves the other, and a later read, as they were.
    other.setShows("upNext", true)
    other.setShows("favorites", false)
    #expect(other.hiddenSections == ["favorites", "recommendations"])
    #expect(!main.shows("upNext"))
    #expect(WatchNowLayout(defaults: kid, legacy: app).hiddenSections == ["favorites", "recommendations"])
    #expect(WatchNowLayout(defaults: app).hiddenSections == ["recommendations", "upNext"])
    // The app-wide values stay for profiles not opened yet.
    #expect(app.object(forKey: "homeShows.upNext") as? Bool == false)

    // A profile with no app-wide switches off shows everything.
    let clean = WatchNowLayout(defaults: UserDefaults(suiteName: "watchNowSwitches.clean." + UUID().uuidString)!,
                               legacy: UserDefaults(suiteName: "watchNowSwitches.none." + UUID().uuidString)!)
    #expect(clean.hiddenSections.isEmpty)

    // Backups carry them; Replace takes the backup's, Merge keeps this device's, an older backup changes nothing.
    let history = PlaybackHistory(file: FileManager.default.temporaryDirectory.appending(path: "wns-\(UUID().uuidString).json"), defaults: kid)
    let library = BackupLibrary(defaults: kid, playback: kid, history: history, legacy: app)
    let snapshot = library.snapshot(Profile(id: "kid", name: "Kid"), subscriptions: [])
    #expect(snapshot.watchNowHidden == ["favorites", "recommendations"])
    let decoded = try JSONDecoder().decode(ProfileBackup.self, from: JSONEncoder().encode(snapshot))
    #expect(decoded.watchNowHidden == ["favorites", "recommendations"])
    var backup = decoded
    backup.watchNowHidden = ["recommendations"]
    _ = library.restore(backup, subscriptions: [], mode: .merge)
    #expect(library.watchNow.hiddenSections == ["favorites", "recommendations"])
    _ = library.restore(backup, subscriptions: [], mode: .replace)
    #expect(library.watchNow.hiddenSections == ["recommendations"])
    backup.watchNowHidden = nil
    _ = library.restore(backup, subscriptions: [], mode: .replace)
    #expect(library.watchNow.hiddenSections == ["recommendations"])
}
