#if os(iOS) || os(macOS)
import AppIntents
import TVCore

// Deep-link actions for Shortcuts (#6550, #3142, #6683): Search, Open Source, Play Link and Continue Watching, each
// doing what its `yingxia://` link does (`AppLink`, App/WidgetLinks.swift). They open the app.

struct SearchYingxiaIntent: AppIntent {
    static let title: LocalizedStringResource = "Search Yingxia"
    static let description = IntentDescription("Opens Global Search and searches your sources for the words.")
    static let openAppWhenRun = true
    @Parameter(title: "Search For") var query: String

    @MainActor func perform() async throws -> some IntentResult {
        guard let text = AppLink.text(query) else { throw AppLinkIntentError.noWords }
        if await AppLinkBridge.perform(.search(text), store: try AppLinkBridge.current()) == .searchOff { throw AppLinkIntentError.searchOff }
        return .result()
    }
}

struct OpenSourceIntent: AppIntent {
    static let title: LocalizedStringResource = "Open Source"
    static let description = IntentDescription("Opens one of your sources.")
    static let openAppWhenRun = true
    @Parameter(title: "Source") var source: SourceEntity

    @MainActor func perform() async throws -> some IntentResult {
        if await AppLinkBridge.perform(.source(source.id), store: try AppLinkBridge.current()) == .noSource { throw AppLinkIntentError.noSource }
        return .result()
    }
}

struct PlayLinkIntent: AppIntent {
    static let title: LocalizedStringResource = "Play Link"
    static let description = IntentDescription("Plays a video link, as Play a URL in Settings does.")
    static let openAppWhenRun = true
    @Parameter(title: "Link") var link: URL

    @MainActor func perform() async throws -> some IntentResult {
        guard let url = AppLink.playable(link.absoluteString) else { throw AppLinkIntentError.notPlayable }
        await AppLinkBridge.perform(.play(url), store: try AppLinkBridge.current())
        return .result()
    }
}

struct ContinueWatchingIntent: AppIntent {
    static let title: LocalizedStringResource = "Continue Watching"
    static let description = IntentDescription("Carries on with the latest title in your playback history.")
    static let openAppWhenRun = true

    @MainActor func perform() async throws -> some IntentResult {
        if await AppLinkBridge.perform(.continueWatching, store: try AppLinkBridge.current()) == .noHistory { throw AppLinkIntentError.noHistory }
        return .result()
    }
}

/// A source of the subscriptions that are on, for Open Source; its id is the source's key.
struct SourceEntity: AppEntity {
    static var typeDisplayRepresentation: TypeDisplayRepresentation { TypeDisplayRepresentation(name: "Source") }
    static var defaultQuery: SourceEntityQuery { SourceEntityQuery() }
    let id: String
    let name: String
    var displayRepresentation: DisplayRepresentation { DisplayRepresentation(title: "\(name)") }
}

struct SourceEntityQuery: EntityStringQuery {
    @MainActor func entities(for identifiers: [String]) async throws -> [SourceEntity] {
        await all().filter { identifiers.contains($0.id) }
    }

    @MainActor func entities(matching string: String) async throws -> [SourceEntity] {
        await all().filter { $0.name.localizedCaseInsensitiveContains(string) || $0.id == string }
    }

    @MainActor func suggestedEntities() async throws -> [SourceEntity] { await all() }

    @MainActor private func all() async -> [SourceEntity] {
        guard let store = try? AppLinkBridge.current() else { return [] }
        return await AppLinkBridge.sources(store).map { SourceEntity(id: $0.key, name: $0.name) }
    }
}

extension AppLinkBridge {
    /// The store a Shortcuts action works on; the app always has one once it has launched.
    static func current() throws -> Store {
        guard let store else { throw AppLinkIntentError.notReady }
        return store
    }
}

enum AppLinkIntentError: Error, CustomLocalizedStringResourceConvertible {
    case noWords, searchOff, noSource, notPlayable, noHistory, notReady
    var localizedStringResource: LocalizedStringResource {
        switch self {
        case .notReady: "Yingxia is still starting. Try again in a moment."
        case .noWords: "Enter the words to search for."
        case .searchOff: "Global Search isn't available right now."
        case .noSource: "That source isn't in your subscriptions, or it's hidden in Sources."
        case .notPlayable: "Only http and https links can be played."
        case .noHistory: "Nothing to continue yet: your playback history is empty."
        }
    }
}

struct YingxiaShortcuts: AppShortcutsProvider {
    static var appShortcuts: [AppShortcut] {
        AppShortcut(intent: SearchYingxiaIntent(), phrases: [
            "Search in \(.applicationName)",
            "Search \(.applicationName)",
        ], shortTitle: "Search", systemImageName: "magnifyingglass")
        AppShortcut(intent: OpenSourceIntent(), phrases: [
            "Open a source in \(.applicationName)",
        ], shortTitle: "Open Source", systemImageName: "square.stack")
        AppShortcut(intent: PlayLinkIntent(), phrases: [
            "Play a link in \(.applicationName)",
            "Play a link with \(.applicationName)",
        ], shortTitle: "Play Link", systemImageName: "link")
        AppShortcut(intent: ContinueWatchingIntent(), phrases: [
            "Continue watching in \(.applicationName)",
            "Resume watching in \(.applicationName)",
        ], shortTitle: "Continue Watching", systemImageName: "play.circle")
    }
}
#endif
