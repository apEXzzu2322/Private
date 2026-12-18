import Foundation

/// One profile's library as backups read and write it: the store's own objects for the open profile (so what is restored
/// shows at once and iCloud sync hears of it), or ones opened on another profile's defaults and folder.
@MainActor public struct BackupLibrary {
    /// Where the subscription list and the profile's preferences are saved.
    public let defaults: UserDefaults
    public let favorites: Favorites
    public let followedShows: FollowedShows
    public let followedTitles: FollowedTitles
    public let history: PlaybackHistory
    public let pinned: PinnedSources
    public let hidden: HiddenSources
    public let search: SearchSources
    public let order: SourceOrder
    public let watchNow: WatchNowLayout
    /// The viewer's own source groups (#3670).
    public let folders: SourceFolders
    /// The viewer's names and notes for sources (#7202).
    public let aliases: SourceAliases
    /// Category chips pinned to the front of their row, and each row's own order and hidden chips.
    public let pinnedTabs: PinnedTabs
    public let tabLayout: TabLayout

    public init(defaults: UserDefaults, favorites: Favorites, followedShows: FollowedShows,
                followedTitles: FollowedTitles, history: PlaybackHistory, pinned: PinnedSources, hidden: HiddenSources,
                search: SearchSources, order: SourceOrder, watchNow: WatchNowLayout,
                folders: SourceFolders, aliases: SourceAliases, pinnedTabs: PinnedTabs, tabLayout: TabLayout) {
        self.defaults = defaults; self.favorites = favorites; self.followedShows = followedShows
        self.followedTitles = followedTitles; self.history = history; self.pinned = pinned; self.hidden = hidden
        self.search = search
        self.order = order; self.watchNow = watchNow; self.folders = folders
        self.aliases = aliases
        self.pinnedTabs = pinnedTabs; self.tabLayout = tabLayout
    }

    /// A library that isn't open: read from, and written to, its saved state. `legacy` holds the switches that were
    /// global before they were each profile's (`WatchNowLayout`).
    public init(defaults: UserDefaults, playback: UserDefaults, history: PlaybackHistory, legacy: UserDefaults? = nil) {
        self.init(defaults: defaults, favorites: Favorites(defaults: defaults),
                  followedShows: FollowedShows(defaults: defaults), followedTitles: FollowedTitles(defaults: defaults), history: history,
                  pinned: PinnedSources(defaults: playback), hidden: HiddenSources(defaults: playback),
                  search: SearchSources(defaults: playback),
                  order: SourceOrder(defaults: playback),
                  watchNow: WatchNowLayout(defaults: playback, legacy: legacy),
                  folders: SourceFolders(defaults: playback), aliases: SourceAliases(defaults: playback),
                  pinnedTabs: PinnedTabs(defaults: playback), tabLayout: TabLayout(defaults: playback))
    }

    /// The subscription list saved in `defaults`.
    public static func savedSubscriptions(_ defaults: UserDefaults) -> [SubscriptionEntry] {
        defaults.data(forKey: "subscriptions").flatMap { try? JSONDecoder().decode([SubscriptionEntry].self, from: $0) } ?? []
    }

    public static func saveSubscriptions(_ entries: [SubscriptionEntry], to defaults: UserDefaults) {
        defaults.set(try? JSONEncoder().encode(entries), forKey: "subscriptions")
    }

    public func snapshot(_ profile: Profile, subscriptions: [SubscriptionEntry]) -> ProfileBackup {
        var backup = ProfileBackup(id: profile.id, name: profile.name)
        backup.subscriptions = subscriptions
        backup.importedFiles = Self.importedTexts(subscriptions.map(\.address))
        backup.favorites = favorites.items
        backup.favoriteFolders = favorites.folders
        backup.favoritePins = favorites.pins
        backup.history = history.entries
        backup.followedShows = followedShows.shows
        backup.followedTitles = followedTitles.titles
        backup.pinnedSources = pinned.savedKeys
        backup.hiddenSources = hidden.savedKeys
        backup.searchSourcesMode = search.mode.rawValue
        backup.searchSources = search.savedKeys
        backup.sourceOrder = order.savedKeys
        backup.sourceOrderOn = order.enabled
        backup.watchNowRows = watchNow.savedKeys
        backup.watchNowHidden = watchNow.hiddenSections
        backup.sourceGroups = folders.folders
        backup.sourceAliases = aliases.aliases
        backup.pinnedTabs = pinnedTabs.savedKeys
        backup.tabOrder = tabLayout.savedOrderKeys
        backup.hiddenTabs = tabLayout.savedHiddenKeys
        backup.settings = BackupSettings.read(defaults, keys: BackupSettings.profileKeys)
        backup.settingsKeys = BackupSettings.profileKeys.keys.sorted()
        return backup
    }

    /// Restores the profile's lists; returns the subscription list to keep, which the caller saves (the store, for the open
    /// profile, also loads the new ones). Only the `parts` the backup holds are touched (Copy from iPhone or iPad can leave
    /// some out): the others stay as they are, even on Replace.
    public func restore(_ backup: ProfileBackup, subscriptions local: [SubscriptionEntry], mode: BackupMode,
                        parts: Set<BackupPart> = Set(BackupPart.allCases)) -> [SubscriptionEntry] {
        if parts.contains(.favorites) { restoreFavorites(backup, mode: mode) }
        if parts.contains(.followed) {
            followedShows.restore(BackupMerge.apply(mode, local: followedShows.shows, backup: backup.followedShows, key: \.key))
            followedTitles.restore(BackupMerge.apply(mode, local: followedTitles.titles, backup: backup.followedTitles, key: \.key))
        }
        if parts.contains(.history) {
            // Continue Watching keeps the newer place of a title watched on both devices.
            history.adopt(BackupMerge.apply(mode, local: history.entries, backup: backup.history, key: \.id, changed: \.updatedAt))
            history.onChange?()
        }
        if parts.contains(.sourceSettings) { restoreSourceSettings(backup, mode: mode) }
        if parts.contains(.settings) {
            BackupSettings.write(backup.settings, to: defaults, keys: BackupSettings.profileKeys, mode: mode,
                                 covered: backup.settingsKeys.map(Set.init) ?? BackupSettings.legacyProfileKeys)
        }
        guard parts.contains(.subscriptions) else { return local }
        // A file the list names arrives before the list does, so loading it finds the file.
        ImportedFiles.adopt(backup.importedFiles)
        // A subscription in both keeps this device's name and switch: neither says which changed last.
        return BackupMerge.apply(mode, local: local, backup: backup.subscriptions, key: \.address)
    }

    private func restoreFavorites(_ backup: ProfileBackup, mode: BackupMode) {
        favorites.restore(BackupMerge.apply(mode, local: favorites.items, backup: backup.favorites, key: \.key))
        favorites.restoreShelves(folders: backup.favoriteFolders, pins: backup.favoritePins, replace: mode == .replace)
    }

    private func restoreSourceSettings(_ backup: ProfileBackup, mode: BackupMode) {
        pinned.adopt(mode == .replace ? backup.pinnedSources : BackupMerge.keys(pinned.savedKeys, backup.pinnedSources))
        pinned.onChange?()
        hidden.adopt(mode == .replace ? backup.hiddenSources : BackupMerge.keys(hidden.savedKeys, backup.hiddenSources))
        hidden.onChange?()
        // A merge keeps this device's rule once it has one: two lists of different rules don't add up.
        let backupMode = SearchSources.Mode(rawValue: backup.searchSourcesMode) ?? .except
        if mode == .replace || !search.isLimited { search.adopt(mode: backupMode, keys: backup.searchSources) }
        else if backupMode == search.mode { search.adopt(mode: backupMode, keys: BackupMerge.keys(search.savedKeys, backup.searchSources)) }
        search.onChange?()
        order.adopt(mode == .replace ? backup.sourceOrder : BackupMerge.keys(order.savedKeys, backup.sourceOrder))
        // Merge turns the custom order on when either device used it.
        let orderOn = mode == .replace ? backup.sourceOrderOn : backup.sourceOrderOn || order.enabled
        if order.enabled != orderOn { order.enabled = orderOn } else { order.onChange?() }
        // Watch Now's layout is one arrangement, not a set: a merge keeps this device's once it has one.
        if mode == .replace || watchNow.savedKeys.isEmpty { watchNow.adopt(backup.watchNowRows); watchNow.onChange?() }
        // The switches likewise: Replace takes the backup's, Merge keeps this device's. An older backup has none.
        if mode == .replace, let hidden = backup.watchNowHidden { watchNow.adoptHidden(hidden) }
        // Groups add up by id, or by name for groups made apart on two devices; Replace takes the backup's.
        if let backupGroups = backup.sourceGroups {
            let groups = mode == .replace ? backupGroups : SourceFolders.merged(folders.folders, backupGroups)
            if groups != folders.folders { folders.adopt(groups); folders.onChange?() }
        }
        // Names and notes for sources (#7202) add up, a source named on both keeping this device's; Replace takes the
        // backup's. An older backup has none and leaves this device's alone, even on Replace.
        if let backupAliases = backup.sourceAliases {
            let names = mode == .replace ? backupAliases : SourceAliases.merged(aliases.aliases, backupAliases)
            if names != aliases.aliases { aliases.adopt(names); aliases.onChange?() }
        }
        // Pinned chips, row order and hidden chips add up like the pinned sources; a row arranged on both
        // devices keeps this device's order for the chips both know, with the backup's other rows after.
        // An older backup has none of the three and leaves this device's alone, even on Replace.
        if let backupPinned = backup.pinnedTabs {
            pinnedTabs.adopt(mode == .replace ? backupPinned : BackupMerge.keys(pinnedTabs.savedKeys, backupPinned))
            pinnedTabs.onChange?()
        }
        if let backupOrder = backup.tabOrder {
            tabLayout.adoptOrder(mode == .replace ? backupOrder : BackupMerge.keys(tabLayout.savedOrderKeys, backupOrder))
        }
        if let backupHidden = backup.hiddenTabs {
            tabLayout.adoptHidden(mode == .replace ? backupHidden : BackupMerge.keys(tabLayout.savedHiddenKeys, backupHidden))
        }
        if backup.tabOrder != nil || backup.hiddenTabs != nil { tabLayout.onChange?() }
    }

    /// The text of each imported file the addresses name, by its name in the app. Unlike iCloud's, a backup has no size
    /// budget; a file that isn't text (a spider archive) stays behind.
    static func importedTexts(_ addresses: [String]) -> [String: String] {
        var texts: [String: String] = [:]
        for address in addresses where ImportedFiles.isImported(address) {
            guard let url = URL(string: address), let file = ImportedFiles.file(for: url), texts[file.lastPathComponent] == nil,
                  let data = try? Data(contentsOf: file), data.count <= 8 << 20, let text = String(data: data, encoding: .utf8) else { continue }
            texts[file.lastPathComponent] = text
        }
        return texts
    }
}

/// What a restore did, for the page to say.
public struct BackupReport: Sendable, Equatable {
    public var subscriptions = 0
    public var favorites = 0
    public var history = 0
    public var sources = 0
    public var servers = 0
    /// Sources that didn't restore, by name: their address no longer answers, or their script no longer runs.
    public var failed: [String] = []
    /// Sign-ins added from another device (Copy from iPhone or iPad); nil when none came.
    public var signIns: Int?
    public init() {}
}

/// The sources added for the whole app (subtitles) and the Cloud Files servers.
public enum BackupSources {
    /// Reads them into `document`. Off the main thread: it reads every script file.
    public static func snapshot(into document: inout BackupDocument) async {
        document.servers = AListServers.load().map(BackupServer.init)
        // A self-hosted server's private token sits in its path; like every other secret it stays out of the file.
        document.danmakuServers = DanmakuService.servers().filter { !DanmakuService.carriesToken($0) }
        document.subtitleSources = await subtitleScripts(of: .shared)
    }

    /// The subtitle sources for a backup (#6073): the app's own by key with their switch (their script ships with
    /// the app), added ones with their script. Their keys are in the Keychain and never reach the file.
    static func subtitleScripts(of library: SubtitleSourceLibrary) async -> [BackupScript] {
        var scripts: [BackupScript] = []
        for item in await library.items() {
            scripts.append(BackupScript(name: item.name, key: item.id, origin: item.origin, enabled: item.enabled,
                                        script: item.builtIn ? nil : await library.keptScript(for: item.id)))
        }
        return scripts
    }

    /// Adds what the backup lists and this device lacks; Replace also removes what it doesn't list. Sources are added as
    /// their pages add them, so each runs its script once to be checked; one that fails is named in the report.
    /// Only the parts the backup holds: one sent with some left out leaves those as they are here, even on Replace.
    public static func restore(_ document: BackupDocument, mode: BackupMode, report: inout BackupReport) async {
        if document.includes(.servers) { restoreServers(document.servers, mode: mode, report: &report) }
        if document.includes(.danmakuServers) { restoreDanmakuServers(document, mode: mode, report: &report) }
        if document.includes(.subtitleSources) { await restoreSubtitleSources(document, mode: mode, report: &report) }
    }

    static func restoreServers(_ servers: [BackupServer], mode: BackupMode, report: inout BackupReport) {
        let saved = AListServers.load()
        func same(_ a: AListServer, _ b: AListServer) -> Bool { a.address == b.address && a.root == b.root }
        let wanted = servers.map(\.server)
        // A server already here keeps its passwords: the backup has none.
        let added = wanted.filter { server in !saved.contains { same($0, server) } }
        var next = mode == .replace ? saved.filter { server in wanted.contains { same($0, server) } } : saved
        next += added
        guard next != saved else { return }
        do {
            try AListServers.save(next)
            NotificationCenter.default.post(name: AListServers.changed, object: nil)
            report.servers += added.count
        } catch {
            Diagnostics.shared.failure("backup", "restore servers", error)
        }
    }

    /// Danmaku servers, in order. One whose path holds a private token never reaches the file, so it is entered
    /// again on the new device.
    static func restoreDanmakuServers(_ document: BackupDocument, mode: BackupMode, report: inout BackupReport) {
        let backup = document.danmakuServers.compactMap(DanmakuService.canonical)
        let local = DanmakuService.servers()
        let merged = BackupMerge.apply(mode, local: local, backup: backup, key: { $0 })
        guard merged != local else { return }
        do {
            try DanmakuService.save(servers: merged)
            report.sources += merged.filter { !local.contains($0) }.count
        } catch {
            Diagnostics.shared.failure("backup", "restore danmaku servers", error)
        }
    }

    /// The subtitle sources (#6073). One already here keeps its keys: Merge only turns it on when the backup had
    /// it on, Replace takes the backup's switch. An older backup has none and leaves this device's as they are.
    static func restoreSubtitleSources(_ document: BackupDocument, mode: BackupMode, report: inout BackupReport,
                                       library: SubtitleSourceLibrary = .shared) async {
        guard let backup = document.subtitleSources else { return }
        let existing = await library.items()
        var kept = Set<String>(), seen = Set<String>()
        for item in backup {
            if let key = item.key {
                guard seen.insert(key).inserted else { continue }
                if let here = existing.first(where: { $0.id == key }) {
                    kept.insert(here.id)
                    if mode == .replace { await library.setEnabled(here.id, item.enabled) }
                    else if item.enabled && !here.enabled { await library.setEnabled(here.id, true) }
                    continue
                }
            }
            guard let script = await script(item) else { report.failed.append(item.name); continue }
            do {
                let added = try await library.add(script: script, origin: item.origin)
                if !item.enabled { await library.setEnabled(added.id, false) }
                kept.insert(added.id)
                report.sources += 1
            } catch {
                report.failed.append(item.name)
            }
        }
        if mode == .replace {
            for item in await library.items() where !item.builtIn && !kept.contains(item.id) { await library.remove(item.id) }
        }
    }

    /// A script source's text: the backup's copy, else a fresh one from its address.
    private static func script(_ item: BackupScript) async -> String? {
        if let script = item.script, !script.isEmpty { return script }
        guard let origin = item.origin, ["http", "https"].contains(origin.scheme?.lowercased() ?? ""),
              let data = try? await HTTPClient().get(origin).0 else { return nil }
        return String(data: data, encoding: .utf8)
    }
}
