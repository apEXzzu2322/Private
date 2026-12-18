#if os(iOS)
import SwiftUI
import UIKit

/// iOS 26 minimizes the phone's tab bar while a page scrolls down (Settings › Appearance & Tab Bar › Collapse Tab Bar
/// When Scrolling), but brings it back only at the very top of the page or with a tap on the small button left of it,
/// so people lost their tabs (#3923). Checked on the iOS 27.2 simulator with a bare TabView: scrolling back up left it
/// minimized. Now any downward drag, which scrolls a page back up, brings the bar back: the minimizing goes off for a
/// moment, which expands the bar, then on again for the next scroll down.
///
/// It is switched on the tab bar controller itself, not through SwiftUI's `tabBarMinimizeBehavior`: from RootView's
/// state, each switch updated the whole root view and had SwiftUI hand the tab bar its full configuration again, about
/// 40 ms of main thread as the bar came back.
///
/// The drag is watched on the window, alongside every scroll view's own pan, so no page needs to report its scrolling.
struct TabBarScrollUpWatcher: UIViewRepresentable {
    func makeUIView(context: Context) -> Anchor {
        // Only a place to find the window from; touches go to the pages as before.
        let view = Anchor()
        view.isUserInteractionEnabled = false
        view.coordinator = context.coordinator
        return view
    }
    func updateUIView(_ view: Anchor, context: Context) {}
    static func dismantleUIView(_ view: Anchor, coordinator: Coordinator) { coordinator.detach() }
    func makeCoordinator() -> Coordinator { Coordinator() }

    final class Anchor: UIView {
        weak var coordinator: Coordinator?
        override func didMoveToWindow() { super.didMoveToWindow(); coordinator?.attach(self) }
    }

    @MainActor final class Coordinator: NSObject, UIGestureRecognizerDelegate {
        private weak var anchor: UIView?
        private var pan: UIPanGestureRecognizer?
        /// Once per drag.
        private var fired = false
        /// Runs while the bar comes back.
        private var link: CADisplayLink?
        private var step = Step.idle
        /// When the current step started, and the minimizing to put back.
        private var since: CFTimeInterval = 0
        /// `UITabBarController.MinimizeBehavior`, as its raw value (iOS 26).
        private var behavior = 0
        private weak var tabs: UITabBarController?

        private enum Step {
            case idle
            /// Minimizing is off and the bar is coming back; it goes on again once the bar is in place.
            case expanding
        }

        func attach(_ anchor: UIView) {
            guard anchor.window !== pan?.view else { return }
            detach()
            guard let window = anchor.window else { return }
            let pan = UIPanGestureRecognizer(target: self, action: #selector(handle(_:)))
            pan.cancelsTouchesInView = false
            pan.delaysTouchesEnded = false
            pan.delegate = self
            pan.name = "tabBar.scrollUp"
            window.addGestureRecognizer(pan)
            self.pan = pan
            self.anchor = anchor
        }

        func detach() {
            if let pan { pan.view?.removeGestureRecognizer(pan) }
            pan = nil
            // Collapse Tab Bar When Scrolling went off (this view goes with it), or the window: SwiftUI's own setting
            // stands, nothing to put back.
            stop()
        }

        /// A scroll up: bring a minimized bar back.
        private func scrolledUp() {
            guard #available(iOS 26, *), case .idle = step,
                  let tabs = Self.tabBarController(in: anchor?.window?.rootViewController) else { return }
            let behavior = tabs.tabBarMinimizeBehavior
            guard behavior != .never else { return }
            self.tabs = tabs
            self.behavior = behavior.rawValue
            since = CACurrentMediaTime()
            expand(tabs)
        }

        @available(iOS 26, *)
        private func expand(_ tabs: UITabBarController) {
            note(String(format: "scroll up: expand (%.2f s after the drag)", CACurrentMediaTime() - since))
            tabs.tabBarMinimizeBehavior = .never
            go(.expanding)
        }

        private func go(_ next: Step) {
            step = next
            since = CACurrentMediaTime()
            guard link == nil else { return }
            let link = CADisplayLink(target: self, selector: #selector(tick))
            link.add(to: .main, forMode: .common)
            self.link = link
        }

        private func stop() {
            link?.invalidate()
            link = nil
            step = .idle
        }

        @objc private func tick() {
            guard #available(iOS 26, *), let tabs else { return stop() }
            advance(tabs)
        }

        @available(iOS 26, *)
        private func advance(_ tabs: UITabBarController) {
            let waited = CACurrentMediaTime() - since
            switch step {
            case .idle:
                stop()
            case .expanding:
                // 400 ms with minimizing off, as before: the bar is back.
                guard waited > 0.4 else { return }
                if tabs.tabBarMinimizeBehavior == .never { tabs.tabBarMinimizeBehavior = .init(rawValue: behavior) ?? .automatic }
                note(String(format: "scroll up: minimizing on again (%.2f s)", waited))
                stop()
            }
        }

        private func note(_ text: String) {
            #if DEBUG
            QAFrameGaps.note(text)
            #endif
        }

        private static func tabBarController(in controller: UIViewController?) -> UITabBarController? {
            guard let controller else { return nil }
            if let tabs = controller as? UITabBarController { return tabs }
            for child in controller.children { if let tabs = tabBarController(in: child) { return tabs } }
            return nil
        }

        /// Only for the tabs themselves: not under a sheet or the full-screen player.
        func gestureRecognizer(_ gesture: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
            guard let anchor, let window = anchor.window else { return false }
            var top = window.rootViewController
            while let next = top?.presentedViewController, !next.isBeingDismissed { top = next }
            return top.map { anchor.isDescendant(of: $0.view) } ?? false
        }

        func gestureRecognizer(_ gesture: UIGestureRecognizer, shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool { true }

        @objc private func handle(_ pan: UIPanGestureRecognizer) {
            switch pan.state {
            case .began:
                fired = false
            case .changed:
                guard !fired, let view = pan.view else { return }
                let moved = pan.translation(in: view)
                // Mostly up or down: a sideways swipe along a row of chips or posters doesn't count.
                guard abs(moved.y) > 30, abs(moved.y) > abs(moved.x) * 1.5 else { return }
                // Up (the page scrolls down) can still turn into a scroll up within the same drag.
                if moved.y < 0 { return }
                fired = true
                #if DEBUG
                if UserDefaults.standard.bool(forKey: "qaNoScrollUpWatcher") { return }
                #endif
                scrolledUp()
            default: break
            }
        }
    }
}
#endif
