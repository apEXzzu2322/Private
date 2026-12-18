import Combine
import Foundation
import SwiftUI
#if os(iOS)
import UIKit
#endif

private struct MainTabVisibleKey: EnvironmentKey {
    static let defaultValue = true
}

extension EnvironmentValues {
    /// False when an enclosing tab/page is parked offscreen or covered by a full-window overlay.
    var isMainTabVisible: Bool {
        get { self[MainTabVisibleKey.self] }
        set { self[MainTabVisibleKey.self] = newValue }
    }
}

/// Reports whether the enclosing page is actually on screen, combining the
/// iPhone parked-tab signal (`isMainTabVisible`) with the wide-window
/// reference signal (`tabVisibility`, iPad/Mac). Leaf animations observe this
/// so parked pages stop compositing on both form factors; only the leaf
/// re-evaluates, never the whole tab.
private struct PageVisibilityObserver: ViewModifier {
    @Environment(\.isMainTabVisible) private var isMainTabVisible
    @Environment(\.tabVisibility) private var tabVisibility
    @State private var wideVisible = true
    @State private var lastReported: Bool?
    let action: (Bool) -> Void

    /// Reports only on change. The publisher below is recreated on
    /// every body pass and replays its current value on resubscribe
    /// (`Just(true)` on iPhone, the subject on wide windows); writing
    /// the same `@State` back invalidated the leaf, whose redraw
    /// resubscribed and replayed again — a main-thread self-trigger
    /// loop that froze the app wherever a leaf (playing indicator,
    /// skeleton, download arc, status dot) was mounted.
    private func report(_ visible: Bool) {
        guard visible != lastReported else { return }
        lastReported = visible
        action(visible)
    }

    func body(content: Content) -> some View {
        content
            .onReceive(tabVisibility?.isVisible.eraseToAnyPublisher()
                       ?? Just(true).eraseToAnyPublisher()) { visible in
                if visible != wideVisible { wideVisible = visible }
                report(visible && isMainTabVisible)
            }
            .onChange(of: isMainTabVisible) { visible in
                report(visible && wideVisible)
            }
            .onAppear {
                let visible = tabVisibility?.isVisible.value ?? true
                if visible != wideVisible { wideVisible = visible }
                report(visible && isMainTabVisible)
            }
    }
}

extension View {
    func onPageVisibilityChange(_ action: @escaping (Bool) -> Void) -> some View {
        modifier(PageVisibilityObserver(action: action))
    }
}

/// Whether the main window is actually on screen.
///
/// The now-playing page runs several per-frame animations — the spinning
/// vinyl, the tonearm's wobble, the karaoke wipe. SwiftUI keeps their
/// `TimelineView`s ticking while the window is miniaturised, hidden by the
/// close interceptor or fully occluded, burning CPU on frames nobody can see.
/// `MainWindowConfigurator`'s coordinator feeds this from the live `NSWindow`
/// and the page's timelines pause while it reads `false`. On iOS it follows
/// the background state: Control Center, Notification Center and the app
/// switcher only resign the app while its window stays on screen, so the
/// karaoke wipe and the background keep moving there and pause once the app
/// is actually backgrounded.
final class MainWindowVisibility: ObservableObject {
    static let shared = MainWindowVisibility()

    /// On screen — not miniaturised, not ordered out, not covered. Focus does
    /// not matter: a visible window that lost key status keeps animating. The
    /// page's per-frame animations pause while this reads `false`.
    @Published private(set) var isVisible = true
    /// The same idea without the occlusion clause: `false` only while the
    /// window is miniaturised or ordered out. Page identity is retained during
    /// native window transitions so Dock snapshots match the restored surface.
    @Published private(set) var isOnScreen = true
    /// Visible and frontmost. On iOS this drops as soon as the app resigns
    /// (Control Center, the app switcher), before it is backgrounded: the
    /// system scales and snapshots the window then, so offscreen effects such
    /// as the lyric blur step aside while per-frame animation continues.
    @Published private(set) var isActive = true

    #if os(iOS)
    private var observers: [NSObjectProtocol] = []

    private init() {
        let center = NotificationCenter.default
        observers = [
            center.addObserver(forName: UIApplication.willResignActiveNotification, object: nil,
                               queue: .main) { [weak self] _ in
                self?.setActive(false)
            },
            center.addObserver(forName: UIApplication.didEnterBackgroundNotification, object: nil,
                               queue: .main) { [weak self] _ in
                self?.update(isVisible: false, isOnScreen: false)
            },
            center.addObserver(forName: UIApplication.willEnterForegroundNotification, object: nil,
                               queue: .main) { [weak self] _ in
                self?.update(isVisible: true, isOnScreen: true)
            },
            center.addObserver(forName: UIApplication.didBecomeActiveNotification, object: nil,
                               queue: .main) { [weak self] _ in
                self?.update(isVisible: true, isOnScreen: true)
                self?.setActive(true)
            },
        ]
    }
    #endif

    func update(isVisible: Bool, isOnScreen: Bool) {
        if isVisible != self.isVisible {
            self.isVisible = isVisible
        }
        if isOnScreen != self.isOnScreen {
            self.isOnScreen = isOnScreen
        }
        #if os(macOS)
        // A Mac window that stays visible keeps every effect while unfocused.
        setActive(isVisible)
        #endif
    }

    private func setActive(_ active: Bool) {
        if active != isActive { isActive = active }
    }
}
