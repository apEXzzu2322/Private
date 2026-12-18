import Foundation

/// Sections a widget opens.
public enum WidgetSection: String, Codable, CaseIterable, Sendable {
    case home, discover, search, downloads, favorites, history
}

/// What a widget opens in the app: `yingxia://widget/<action>?id=...&profile=...` (App/WidgetLinks.swift handles it).
/// A link that names a profile switches to it first.
public enum WidgetLink: Hashable, Sendable {
    /// Resumes a title from the watch history (`PlaybackHistoryContext.id`).
    case watch(id: String, profile: String?)
    /// A favorite video's page (`FavoriteItem.key`).
    case favorite(id: String, profile: String?)
    /// A followed show's page (TMDB id).
    case show(id: Int, profile: String?)
    /// My Shows, the followed shows' calendar.
    case upNext(profile: String?)
    /// Discover, with what airs today.
    case calendar
    case section(WidgetSection)

    public static let scheme = "yingxia"
    public static let host = "widget"

    /// The profile the link belongs to, if any.
    public var profile: String? {
        switch self {
        case let .watch(_, profile), let .favorite(_, profile), let .show(_, profile), let .upNext(profile): profile
        case .calendar, .section: nil
        }
    }

    public var url: URL {
        var parts = URLComponents()
        parts.scheme = Self.scheme
        parts.host = Self.host
        let (action, query): (String, [(String, String?)]) = switch self {
        case let .watch(id, profile): ("watch", [("id", id), ("profile", profile)])
        case let .favorite(id, profile): ("favorite", [("id", id), ("profile", profile)])
        case let .show(id, profile): ("show", [("id", String(id)), ("profile", profile)])
        case let .upNext(profile): ("upnext", [("profile", profile)])
        case .calendar: ("calendar", [])
        case let .section(section): ("section", [("name", section.rawValue)])
        }
        parts.path = "/" + action
        let items = query.compactMap { name, value in value.map { URLQueryItem(name: name, value: $0) } }
        parts.queryItems = items.isEmpty ? nil : items
        return parts.url!
    }

    public init?(url: URL) {
        guard url.scheme?.lowercased() == Self.scheme, url.host?.lowercased() == Self.host,
              let parts = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return nil }
        var query: [String: String] = [:]
        for item in parts.queryItems ?? [] where query[item.name] == nil { query[item.name] = item.value }
        let profile = query["profile"].flatMap { $0.isEmpty ? nil : $0 }
        let id = query["id"].flatMap { $0.isEmpty ? nil : $0 }
        switch parts.path.split(separator: "/").first.map(String.init) {
        case "watch": guard let id else { return nil }; self = .watch(id: id, profile: profile)
        case "favorite": guard let id else { return nil }; self = .favorite(id: id, profile: profile)
        case "show": guard let number = id.flatMap(Int.init) else { return nil }; self = .show(id: number, profile: profile)
        case "upnext": self = .upNext(profile: profile)
        case "calendar": self = .calendar
        case "section": guard let section = query["name"].flatMap(WidgetSection.init(rawValue:)) else { return nil }; self = .section(section)
        default: return nil
        }
    }
}
