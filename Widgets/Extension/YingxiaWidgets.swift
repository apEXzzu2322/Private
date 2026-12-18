import AppIntents
import SwiftUI
import WidgetData
import WidgetKit

// Yingxia's widgets (Docs/widgets.md). The views are in Widgets/Shared, which the app compiles too.

@main
struct YingxiaWidgets: WidgetBundle {
    var body: some Widget {
        ContinueWatchingWidget()
        UpNextWidget()
        FavoritesWidget()
        QuickActionsWidget()
        if #available(iOS 18, macOS 26, *) {
            SearchControl()
            ContinueWatchingControl()
        }
    }
}

private extension WidgetConfiguration {
    func families(_ desktop: [WidgetFamily], lockScreen: [WidgetFamily] = []) -> some WidgetConfiguration {
        #if os(iOS)
        supportedFamilies(desktop + lockScreen)
        #else
        supportedFamilies(desktop)
        #endif
    }
}

#if os(iOS)
private let ring: [WidgetFamily] = [.accessoryCircular], card: [WidgetFamily] = [.accessoryRectangular], line: [WidgetFamily] = [.accessoryInline]
#else
private let ring: [WidgetFamily] = [], card: [WidgetFamily] = [], line: [WidgetFamily] = []
#endif

struct ContinueWatchingWidget: Widget {
    var body: some WidgetConfiguration {
        let strings = WidgetEntries.strings
        return AppIntentConfiguration(kind: WidgetKind.continueWatching.rawValue, intent: ProfileWidgetIntent.self,
                                      provider: ProfileProvider(lists: [.watching])) { entry in
            WidgetFamilyReader { WidgetListView(spec: .watching(entry.strings), entry: entry, family: $0) }.widgetEnvironment(entry)
        }
        .configurationDisplayName(Text(strings.text("Continue Watching")))
        .description(Text(strings.text("Pick up the shows and movies you're watching.")))
        .families([.systemSmall, .systemMedium, .systemLarge, .systemExtraLarge], lockScreen: ring + card + line)
    }
}

struct UpNextWidget: Widget {
    var body: some WidgetConfiguration {
        let strings = WidgetEntries.strings
        return AppIntentConfiguration(kind: WidgetKind.upNext.rawValue, intent: ProfileWidgetIntent.self,
                                      provider: ProfileProvider(lists: [.upNext, .airingToday], days: 3)) { entry in
            WidgetFamilyReader { family in
                WidgetListView(spec: .upNext(entry.strings, airing: entry.library.items(.upNext).isEmpty), entry: entry, family: family)
            }
            .widgetEnvironment(entry)
        }
        .configurationDisplayName(Text(strings.text("My Shows")))
        .description(Text(strings.text("New episodes of the shows you follow, and what airs today.")))
        .families([.systemSmall, .systemMedium, .systemLarge], lockScreen: card + line)
    }
}

struct FavoritesWidget: Widget {
    var body: some WidgetConfiguration {
        let strings = WidgetEntries.strings
        return AppIntentConfiguration(kind: WidgetKind.favorites.rawValue, intent: ProfileWidgetIntent.self,
                                      provider: ProfileProvider(lists: [.favorites])) { entry in
            WidgetFamilyReader { WidgetPosterWall(entry: entry, family: $0) }.widgetEnvironment(entry)
        }
        .configurationDisplayName(Text(strings.text("Favorites")))
        .description(Text(strings.text("Your favorite shows and movies, a tap away.")))
        .families([.systemMedium, .systemLarge, .systemExtraLarge])
    }
}

struct QuickActionsWidget: Widget {
    var body: some WidgetConfiguration {
        let strings = WidgetEntries.strings
        return StaticConfiguration(kind: WidgetKind.quickActions.rawValue, provider: SharedProvider(lists: [])) { entry in
            WidgetFamilyReader { WidgetQuickActionsView(entry: entry, family: $0) }.widgetEnvironment(entry)
        }
        .configurationDisplayName(Text(strings.text("Quick Actions")))
        .description(Text(strings.text("Search, or jump to a section.")))
        .families([.systemSmall, .systemMedium])
    }
}
