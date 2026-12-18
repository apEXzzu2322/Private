import Foundation
import WidgetData

/// Where a widget thumbnail comes from; App/WidgetPublisher.swift fetches it the way the app's own views do.
public enum WidgetImageSource: Hashable, Sendable {
    /// A poster, cover, logo or artwork address, with the headers its host needs (PosterResource).
    case poster(URL, headers: [String: String])
    /// The thumbnail's file name in the widgets' container.
    public var fileName: String {
        switch self {
        case let .poster(url, _): WidgetStorage.imageName(for: url.absoluteString)
        }
    }
}

/// A widget item and the image to fetch for it.
public struct WidgetEntry: Hashable, Sendable {
    public var item: WidgetItem
    public var image: WidgetImageSource?
    public init(item: WidgetItem, image: WidgetImageSource?) {
        var item = item
        item.image = image?.fileName
        self.item = item; self.image = image
    }
}

/// The app's data as widget items (Docs/widgets.md). Plain functions of the models, so tests cover them.
public enum WidgetItems {
    /// How many items a list keeps: the large and extra large sizes show up to eight.
    public static let limit = 8

    /// Progress to the nearest percent, so a playing video's position saves don't rewrite the snapshot each time.
    static func rounded(_ value: Double) -> Double { (value * 100).rounded() / 100 }

    /// Continue Watching: unfinished titles, newest first, one per title (the history keeps one entry per video).
    public static func watching(_ entries: [PlaybackHistoryEntry], profile: String) -> [WidgetEntry] {
        var seen = Set<String>()
        return entries.filter { !$0.completed && $0.duration > 0 && seen.insert($0.context.id).inserted }.prefix(limit).map { entry in
            let context = entry.context
            let episode = context.episodeName.trimmingCharacters(in: .whitespaces)
            return WidgetEntry(
                item: WidgetItem(id: context.id, title: context.videoName,
                                 subtitle: episode.isEmpty || episode == context.videoName ? nil : episode,
                                 caption: context.sourceName.isEmpty ? nil : context.sourceName,
                                 progress: rounded(entry.progress), date: entry.updatedAt,
                                 link: .watch(id: context.id, profile: profile)),
                image: context.poster.map { .poster($0, headers: context.posterHeaders ?? [:]) })
        }
    }

    /// Favorites: videos and saved episodes, newest first.
    public static func favorites(_ items: [FavoriteItem], profile: String) -> [WidgetEntry] {
        items.compactMap { item -> WidgetEntry? in
            let video: FavoriteVideo, subtitle: String?
            switch item {
            case let .video(saved): video = saved; subtitle = saved.year
            case let .episode(saved): video = saved.video; subtitle = saved.episodeName
            default: return nil
            }
            return WidgetEntry(
                item: WidgetItem(id: item.key, title: video.videoName, subtitle: subtitle.flatMap { $0.isEmpty ? nil : $0 },
                                 caption: video.sourceName.isEmpty ? nil : video.sourceName, link: .favorite(id: item.key, profile: profile)),
                image: video.poster.map { .poster($0, headers: video.posterHeaders) })
        }.prefix(limit * 2).map { $0 }
    }

    /// Up Next: followed shows with an episode coming, soonest first. `caption` words the day ("Tonight", "Thu").
    public static func upNext(_ upcoming: [AirSchedule.Upcoming], profile: String,
                              caption: (AirSchedule.Upcoming) -> String?) -> [WidgetEntry] {
        upcoming.filter { $0.day != nil }.prefix(limit).map { entry in
            let show = entry.show
            let episodes = entry.day.map(\.range).flatMap { $0.isEmpty ? nil : $0 }
            let label = episodes.map { range in entry.schedule.map { "S\($0.season) E" + range } ?? "E" + range }
            return WidgetEntry(
                item: WidgetItem(id: String(show.id), title: show.name, subtitle: caption(entry), caption: label,
                                 date: entry.day.flatMap { AirSchedule.date($0.date) },
                                 link: .show(id: show.id, profile: profile)),
                image: show.poster.map { .poster($0, headers: [:]) })
        }
    }

    /// What airs today (TMDB calendar), soonest first.
    public static func airing(_ items: [TMDBCalendar.Item]) -> [WidgetEntry] {
        items.sorted { ($0.airDate ?? .distantFuture) < ($1.airDate ?? .distantFuture) }.prefix(limit * 2).map { item in
            let episode: String? = switch (item.season, item.episode) {
            case let (season?, episode?): "S\(season) E\(episode)"
            case let (nil, episode?): "E\(episode)"
            default: nil
            }
            return WidgetEntry(
                item: WidgetItem(id: item.id, title: item.title, subtitle: episode, caption: item.network, date: item.airDate, link: .calendar),
                image: item.cover.map { .poster($0, headers: [:]) })
        }
    }
}
