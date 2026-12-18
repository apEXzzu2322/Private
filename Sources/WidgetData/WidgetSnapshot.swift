import Foundation

// What the widgets show (Docs/widgets.md). The app (App/WidgetPublisher.swift) writes these into the App Group
// container; the widget extension (Widgets/) only reads them, never the app's stores or the network. Kept small and
// free of TVCore, so the extension links nothing but this module.

/// One thing a widget lists: a title being watched, an episode coming up.
public struct WidgetItem: Codable, Hashable, Sendable, Identifiable {
    /// Stable within its list; also what the item's link carries.
    public var id: String
    public var title: String
    /// The episode.
    public var subtitle: String?
    /// A short third line: the source, "Tonight".
    public var caption: String?
    /// How far through, 0...1, for progress bars and rings.
    public var progress: Double?
    /// When it airs, or when it was last watched.
    public var date: Date?
    /// The thumbnail's file name in the container's images folder.
    public var image: String?
    /// What a tap opens: a `WidgetLink` URL.
    public var link: String?

    public init(id: String, title: String, subtitle: String? = nil, caption: String? = nil, progress: Double? = nil,
                date: Date? = nil, image: String? = nil, link: WidgetLink? = nil) {
        self.id = id; self.title = title; self.subtitle = subtitle; self.caption = caption
        self.progress = progress.map { min(1, max(0, $0)) }; self.date = date; self.image = image
        self.link = link?.url.absoluteString
    }

    public var url: URL? { link.flatMap(URL.init(string:)) }
}

public struct WidgetProfile: Codable, Hashable, Sendable, Identifiable {
    public var id: String
    public var name: String
    public init(id: String, name: String) { self.id = id; self.name = name }
}

/// One profile's lists. Written while that profile is open in the app; a widget set to it reads this file.
public struct WidgetProfileSnapshot: Codable, Equatable, Sendable {
    public var profile: WidgetProfile
    /// The profile's own lock: the lists are left empty and the widget shows a lock.
    public var locked: Bool
    public var watching: [WidgetItem]
    public var favorites: [WidgetItem]
    /// Followed shows with their next episodes, soonest first.
    public var upNext: [WidgetItem]
    public var updated: Date

    public init(profile: WidgetProfile, locked: Bool = false, watching: [WidgetItem] = [], favorites: [WidgetItem] = [],
                upNext: [WidgetItem] = [], updated: Date = Date()) {
        self.profile = profile; self.locked = locked; self.watching = watching; self.favorites = favorites
        self.upNext = upNext; self.updated = updated
    }

    /// The same lists with nothing personal: what a locked profile writes.
    public func withheld() -> WidgetProfileSnapshot {
        WidgetProfileSnapshot(profile: profile, locked: true, updated: updated)
    }
}

/// A colour in sRGB, 0...1.
public struct WidgetRGB: Codable, Hashable, Sendable {
    public var red: Double, green: Double, blue: Double
    public init(_ red: Double, _ green: Double, _ blue: Double) { self.red = red; self.green = green; self.blue = blue }
}

/// The app's colour theme (Settings › Color Theme), so the widgets match it.
public struct WidgetTheme: Codable, Hashable, Sendable {
    public var accentLight: WidgetRGB, accentDark: WidgetRGB
    public var canvasLight: WidgetRGB, canvasDark: WidgetRGB
    public var panelLight: WidgetRGB, panelDark: WidgetRGB
    public init(accentLight: WidgetRGB, accentDark: WidgetRGB, canvasLight: WidgetRGB, canvasDark: WidgetRGB,
                panelLight: WidgetRGB, panelDark: WidgetRGB) {
        self.accentLight = accentLight; self.accentDark = accentDark; self.canvasLight = canvasLight
        self.canvasDark = canvasDark; self.panelLight = panelLight; self.panelDark = panelDark
    }

    /// Classic, the app's default (App/ColorThemes.swift): navy canvases, a neutral highlight.
    public static let classic = WidgetTheme(
        accentLight: WidgetRGB(0.12, 0.12, 0.12), accentDark: WidgetRGB(0.92, 0.92, 0.92),
        canvasLight: WidgetRGB(0.955, 0.965, 0.985), canvasDark: WidgetRGB(0.020, 0.035, 0.090),
        panelLight: WidgetRGB(0.915, 0.935, 0.965), panelDark: WidgetRGB(0.075, 0.105, 0.19))
}

/// What every profile shares: the profile list and today's airings.
public struct WidgetSharedSnapshot: Codable, Equatable, Sendable {
    public var currentProfile: String
    public var profiles: [WidgetProfile]
    /// The language the app is shown in, so the widgets use it too.
    public var language: String?
    public var theme: WidgetTheme?
    /// What airs today (TMDB calendar), for Up Next before anything is followed.
    public var airingToday: [WidgetItem]
    public var updated: Date

    public init(currentProfile: String, profiles: [WidgetProfile],
                language: String? = nil, theme: WidgetTheme? = nil,
                airingToday: [WidgetItem] = [], updated: Date = Date()) {
        self.currentProfile = currentProfile; self.profiles = profiles
        self.language = language; self.theme = theme
        self.airingToday = airingToday; self.updated = updated
    }
}
