import SwiftUI
#if os(iOS)
import UIKit
#endif
import TVCore

// Coda-style presentation layer (entry-only build): black-and-white liquid-glass capsules, press
// deformation with elastic rebound, and Settings behind the top-left avatar like Coda. Presentation
// only — no feature code, storage or bindings change here. The accent is Coda red (#EC4949)
// in both themes, as the user asked.

/// Coda's button press: the label sinks a little and springs back on release.
struct CodaPressStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed ? 0.96 : 1)
            .opacity(configuration.isPressed ? 0.85 : 1)
            .animation(.spring(response: 0.32, dampingFraction: 0.62), value: configuration.isPressed)
    }
}

extension View {
    /// A black-and-white frosted-glass card, as Coda's grouped cards: one glass layer, quiet edge.
    func codaCard(radius: CGFloat = 22) -> some View {
        let shape = RoundedRectangle(cornerRadius: radius, style: .continuous)
        return background { shape.fill(.primary.opacity(0.05)).glassSurface(.regular, in: shape) }
            .overlay { shape.strokeBorder(Color.primary.opacity(0.08), lineWidth: 1) }
            .clipShape(shape)
            .contentShape(shape)
    }
}

#if os(iOS)
/// One Settings subpage shown in a bottom capsule.
struct SettingsCapsuleItem: Identifiable {
    let id = UUID()
    let title: String
    /// Height as a fraction of the page, as Coda's capsules size theirs: long content near full
    /// height, short groups only as tall as they need. `minHeight` floors it on small screens.
    var heightFraction: CGFloat = 0.95
    var minHeight: CGFloat = 300
    let page: @MainActor () -> AnyView
    init<Page: View>(title: String, heightFraction: CGFloat = 0.95, minHeight: CGFloat = 300,
                     @ViewBuilder page: @escaping @MainActor () -> Page) {
        self.title = title
        self.heightFraction = heightFraction
        self.minHeight = minHeight
        self.page = { AnyView(page()) }
    }
}

/// A bottom capsule over Settings, presented as Coda presents its capsules: a system native
/// sheet, so the pull-down follow, rebound and close decision are all UIKit's, the whole card
/// moves as one layer (no ghosting), and a sheet over a sheet dismisses only the inner one.
/// It must be a sheet, never a hand-written overlay: a NavigationStack nested inside a pushed page
/// corrupts the outer stack and freezes Settings (the first film-only build's freeze).
struct SettingsCapsuleModifier: ViewModifier {
    @Binding var item: SettingsCapsuleItem?
    /// Page height, for turning `minHeight` into a detent fraction.
    @State private var containerHeight: CGFloat = 0
    func body(content: Content) -> some View {
        content
            .background {
                GeometryReader { proxy in
                    Color.clear
                        .onAppear { containerHeight = proxy.size.height }
                        // While a capsule is open the presenting page is scaled down behind the
                        // sheet (a sheet over a sheet shrinks the outer one a lot). Feeding that
                        // shrunken height into the minHeight conversion inflates the fraction —
                        // a short capsule opened at its own height, then jumped to near-full.
                        // The height is only for sizing the next capsule, so freeze it while one
                        // is open; it refreshes when the page is back at full size.
                        .onChange(of: proxy.size.height) { height in
                            if item == nil { containerHeight = height }
                        }
                }
            }
            .sheet(item: $item) { item in
                SettingsCapsuleSheet(item: item, containerHeight: containerHeight)
            }
    }
}

extension View {
    func settingsCapsule(item: Binding<SettingsCapsuleItem?>) -> some View {
        modifier(SettingsCapsuleModifier(item: item))
    }
}

private struct SettingsCapsuleSheet: View {
    let item: SettingsCapsuleItem
    let containerHeight: CGFloat
    @Environment(\.dismiss) private var dismiss
    @Environment(Store.self) private var store
    @State private var stack = RoutePath()
    /// The detent the viewer dragged to; nil falls back to the capsule's own fraction, so a new
    /// capsule never inherits the last one's height.
    @State private var selectedDetent: PresentationDetent?
    /// The fraction decided when this capsule was created, frozen for its whole presentation.
    /// Recomputing it live let the presenting page's scale-down behind the sheet inflate it
    /// mid-presentation, and swapping the single declared detent made the system jump the
    /// sheet to the new height (short capsules visibly leapt to near-full; long ones were
    /// already clamped at 0.95 and hid it). Coda's rule is the same: the declared detent set
    /// never changes under an open sheet, only the selection moves.
    @State private var fraction: CGFloat
    /// Hides the bottom frosted fade while the keyboard is up, so it can never sit over a
    /// text field the keyboard pushed to the capsule's bottom edge.
    @State private var keyboardVisible = false

    init(item: SettingsCapsuleItem, containerHeight: CGFloat) {
        self.item = item
        self.containerHeight = containerHeight
        // Floored by minHeight and clamped as Coda clamps: a strip of dimmed page always
        // stays at the top to tap, and long content scrolls inside.
        let minFraction = containerHeight > 0 ? item.minHeight / containerHeight : 0
        _fraction = State(initialValue: min(max(max(item.heightFraction, minFraction), 0.25), 0.95))
    }

    var body: some View {
        // One title only: the page's own inline navigation title, content right under it.
        // Close is Coda's: a plain 32pt circle at the leading edge, 13pt semibold xmark.
        NavigationStack(path: $stack.path) {
            item.page().routeDestinations()
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button { dismiss() } label: {
                            Image(systemName: "xmark")
                                .font(.system(size: 13, weight: .semibold))
                                .foregroundStyle(.secondary)
                                .frame(width: 44, height: 44)
                                .contentShape(Circle())
                        }
                        .buttonStyle(.plain)
                        .keyboardShortcut(.cancelAction)
                        .accessibilityLabel(L10n.text("Close"))
                    }
                }
        }
        // Bottom frosted fade (user, 2026-12-19): the capsule's regularMaterial let the page
        // behind show through at the bottom edge, text included. A gradient-masked material
        // strip hugging the bottom — solid at the edge, dissolving upward — frosts that zone
        // without thickening the whole capsule or changing its corners. Strictly visual and
        // isolated: no hit testing (taps, scrolls and the sheet's own drag-to-dismiss pass
        // straight through), no layout or safe-area change (detent sizing untouched), hidden
        // while the keyboard is up. Each capsule carries its own, so inner capsules are
        // unaffected beyond their own fade.
        .overlay(alignment: .bottom) {
            Rectangle()
                .fill(.regularMaterial)
                .mask {
                    LinearGradient(stops: [
                        .init(color: .clear, location: 0),
                        .init(color: .black.opacity(0.35), location: 0.55),
                        .init(color: .black, location: 1),
                    ], startPoint: .top, endPoint: .bottom)
                }
                .frame(height: 64)
                .opacity(keyboardVisible ? 0 : 1)
                .animation(.easeOut(duration: 0.2), value: keyboardVisible)
                .allowsHitTesting(false)
                .ignoresSafeArea(.container, edges: .bottom)
        }
        .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardWillShowNotification)) { _ in
            keyboardVisible = true
        }
        .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardWillHideNotification)) { _ in
            keyboardVisible = false
        }
        .environment(\.openRoute, stack.opener)
        .environment(\.settingsHideRowIcons, true)
        .environment(\.settingsInCapsule, true)
        .environment(store)
        // The sheet layer carries Coda red, so picker arrows, switches and sliders match the rows.
        .tint(Brand.accent)
        // One declared detent at the capsule's frozen fraction; the set never changes while
        // the sheet is open, so the system has no new height to jump to.
        .presentationDetents([.fraction(fraction)], selection: Binding(
            get: { selectedDetent ?? .fraction(fraction) },
            set: { selectedDetent = $0 }
        ))
        .presentationDragIndicator(.visible)
        // Coda's sheet glass: regular material, 32pt corners; the system dims behind it.
        .presentationBackground(.regularMaterial)
        .presentationCornerRadius(32)
    }
}
#endif

#if os(iOS)
/// Coda's page swipe, adapted to the tab pages: an edge drag moves the page with the finger and
/// blurs it out; past the threshold it settles onto the neighbouring tab, short of it it springs
/// back with a slight rebound. Edge-only, so shelves and lists keep their own horizontal scrolls,
/// and simultaneous, so vertical scrolling is never taken away.
struct CodaEdgePageSwipe: ViewModifier {
    @Environment(Store.self) private var store
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var drag: CGFloat = 0
    /// The tab order the swipe walks, matching the default bar plus Settings.
    private static let order: [AppSection] = [.discover, .search, .home, .settings]

    func body(content: Content) -> some View {
        content
            .offset(x: reduceMotion ? 0 : drag * 0.55)
            .blur(radius: reduceMotion ? 0 : min(5, abs(drag) / 36))
            .opacity(reduceMotion ? 1 : 1 - min(0.2, abs(drag) / 900))
            .simultaneousGesture(
                DragGesture(minimumDistance: 24)
                    .onChanged { value in
                        guard Self.order.contains(store.section) else { return }
                        let start = value.startLocation.x
                        let width = UIScreen.main.bounds.width
                        guard start < 20 || start > width - 20 else { if drag != 0 { drag = 0 }; return }
                        guard abs(value.translation.width) > abs(value.translation.height) * 1.5 else { if drag != 0 { drag = 0 }; return }
                        drag = value.translation.width
                    }
                    .onEnded { value in
                        defer {
                            if reduceMotion { drag = 0 }
                            else { withAnimation(.spring(response: 0.38, dampingFraction: 0.72)) { drag = 0 } }
                        }
                        // Judge this gesture, not the stored drag: a drag that came back to its start
                        // must not switch, and a quick flick short of the threshold still should.
                        let travel = value.translation.width
                        let projected = value.predictedEndTranslation.width
                        guard drag != 0, abs(travel) > 56 || (abs(travel) > 24 && abs(projected) > 120 && (travel < 0) == (projected < 0)),
                              let index = Self.order.firstIndex(of: store.section) else { return }
                        let next = travel < 0 ? index + 1 : index - 1
                        guard Self.order.indices.contains(next) else { return }
                        store.section = Self.order[next]
                    }
            )
    }
}

extension View {
    func codaEdgePageSwipe() -> some View { modifier(CodaEdgePageSwipe()) }
}
#endif
