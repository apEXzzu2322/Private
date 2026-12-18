#if os(iOS) || os(macOS)
import SwiftUI
import WidgetData
import WidgetKit

/// Quick Actions: Search and three sections.
struct WidgetQuickActionsView: View {
    let entry: YingxiaEntry
    let family: WidgetFamily
    @Environment(\.widgetStrings) private var strings
    @Environment(\.colorScheme) private var scheme
    @Environment(\.widgetPalette) private var palette

    struct Action: Identifiable {
        let id: String
        let title: String
        let symbol: String
        let link: WidgetLink
    }

    private var actions: [Action] {
        [Action(id: "search", title: strings.text("Search"), symbol: "magnifyingglass", link: .section(.search)),
         Action(id: "discover", title: strings.text("Discover"), symbol: "sparkles.tv", link: .section(.discover)),
         Action(id: "favorites", title: strings.text("Favorites"), symbol: "heart", link: .section(.favorites)),
         Action(id: "history", title: strings.text("History"), symbol: "clock.arrow.circlepath", link: .section(.history))]
    }

    var body: some View {
        Group {
            if family == .systemSmall {
                Grid(horizontalSpacing: 10, verticalSpacing: 10) {
                    GridRow { button(actions[0]); button(actions[1]) }
                    GridRow { button(actions[2]); button(actions[3]) }
                }
            } else {
                VStack(spacing: 10) {
                    Link(destination: WidgetLink.section(.search).url) {
                        HStack(spacing: 8) {
                            Image(systemName: "magnifyingglass").font(.system(size: 14, weight: .bold))
                                .foregroundStyle(Self.tint("search")).widgetAccentable()
                            Text(strings.text("Search Yingxia")).font(.system(size: 14, weight: .medium)).foregroundStyle(.secondary).lineLimit(1)
                            Spacer(minLength: 0)
                        }
                        .padding(.horizontal, 14).frame(height: 38)
                        .background(Capsule().fill(.primary.opacity(0.1)))
                    }
                    HStack(spacing: 10) {
                        ForEach(actions.dropFirst()) { action in
                            Link(destination: action.link.url) { tile(action) }
                        }
                    }
                }
            }
        }
        .widgetCanvas(padding: family == .systemSmall ? 14 : 16)
    }

    private func button(_ action: Action) -> some View {
        Button(intent: WidgetOpenIntent(action.link.url)) { tile(action) }.buttonStyle(.plain)
    }

    /// A coloured tile, as Shortcuts draws them: the symbol at the top, the name at the foot, white on the section's colour.
    /// Grey tiles with a small grey symbol read as empty boxes.
    private func tile(_ action: Action) -> some View {
        let tint = Self.tint(action.id)
        return VStack(alignment: .leading, spacing: 0) {
            Image(systemName: action.symbol).font(.system(size: 18, weight: .semibold)).widgetAccentable()
            Spacer(minLength: 4)
            Text(action.title).font(.system(size: 13, weight: .semibold)).lineLimit(1).minimumScaleFactor(0.75)
        }
        .foregroundStyle(.white)
        .padding(10)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .fill(LinearGradient(colors: [tint, tint.opacity(0.72)], startPoint: .topLeading, endPoint: .bottomTrailing))
        )
    }

    /// Each section's colour, the same in every size.
    static func tint(_ id: String) -> Color {
        switch id {
        case "search": Color(red: 0.24, green: 0.52, blue: 1.0)
        case "history": Color(red: 0.96, green: 0.33, blue: 0.30)
        case "discover": Color(red: 0.55, green: 0.38, blue: 0.96)
        // Favorites: amber.
        default: Color(red: 0.97, green: 0.66, blue: 0.16)
        }
    }
}
#endif
