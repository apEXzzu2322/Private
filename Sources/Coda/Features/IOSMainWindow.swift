import SwiftUI

#if os(iOS)
enum IPadChrome {
    case native
    case legacy
}

private struct IPadChromeKey: EnvironmentKey {
    static let defaultValue: IPadChrome = .legacy
}

private struct LegacyIPadSystemInsetsKey: EnvironmentKey {
    static let defaultValue = EdgeInsets()
}

private struct LegacyIPadKeyboardOverlapKey: EnvironmentKey {
    static let defaultValue: CGFloat = 0
}

private struct NowPlayingTransitionNamespaceKey: EnvironmentKey {
    static let defaultValue: Namespace.ID? = nil
}

extension EnvironmentValues {
    var legacyIPadKeyboardOverlap: CGFloat {
        get { self[LegacyIPadKeyboardOverlapKey.self] }
        set { self[LegacyIPadKeyboardOverlapKey.self] = newValue }
    }

    var legacyIPadSystemInsets: EdgeInsets {
        get { self[LegacyIPadSystemInsetsKey.self] }
        set { self[LegacyIPadSystemInsetsKey.self] = newValue }
    }

    var nowPlayingTransitionNamespace: Namespace.ID? {
        get { self[NowPlayingTransitionNamespaceKey.self] }
        set { self[NowPlayingTransitionNamespaceKey.self] = newValue }
    }

    var iPadChrome: IPadChrome {
        get { self[IPadChromeKey.self] }
        set { self[IPadChromeKey.self] = newValue }
    }
}

@available(iOS 26.0, *)
private struct NativeIPadRoot: View {
    @Binding var path: [Destination]

    var body: some View {
        MainWindow(path: $path)
            .environment(\.iPadChrome, .native)
    }
}

private struct LegacyIPadRoot: View {
    @Binding var path: [Destination]
    @Environment(\.scenePhase) private var scenePhase
    @State private var lastActiveSystemInsets: EdgeInsets?
    @State private var keyboardOcclusion: CGFloat = 0

    var body: some View {
        // Keep one full-window canvas. Keyboard avoidance is applied once,
        // explicitly, to destinations and chrome rather than to this root.
        GeometryReader { viewport in
            let isCompact = viewport.size.width < WindowLayout.compactWidth
            let insets = scenePhase == .active ? viewport.safeAreaInsets
                : (lastActiveSystemInsets ?? viewport.safeAreaInsets)
            MainWindow(path: $path)
                .environment(\.iPadChrome, .legacy)
                .environment(\.legacyIPadSystemInsets, insets)
                .environment(\.legacyIPadKeyboardOverlap,
                             max(0, keyboardOcclusion - insets.bottom))
                .ignoresSafeArea(.container, edges: isCompact ? [] : .vertical)
                .onAppear {
                    if scenePhase == .active { lastActiveSystemInsets = viewport.safeAreaInsets }
                }
                .onChange(of: viewport.safeAreaInsets) { next in
                    if scenePhase == .active { lastActiveSystemInsets = next }
                }
                .onChange(of: scenePhase) { phase in
                    if phase == .active { lastActiveSystemInsets = viewport.safeAreaInsets }
                }
        }
        .ignoresSafeArea(.keyboard, edges: .bottom)
        .background(LegacyIPadKeyboardObserver(occlusion: $keyboardOcclusion))
    }
}

@MainActor
private protocol LegacyKeyboardSafeAreaHosting {
    func configureLegacySafeArea(ownsContainerInsets: Bool, preservesContainerInsets: Bool)
}

extension UIHostingController: LegacyKeyboardSafeAreaHosting {
    fileprivate func configureLegacySafeArea(ownsContainerInsets: Bool, preservesContainerInsets: Bool) {
        if #available(iOS 16.4, *) {
            let excluded: SafeAreaRegions = ownsContainerInsets ? .all : .keyboard
            // The wide canvas owns its insets. Compact navigation restores
            // container regions so UIKit can reserve the real bar and indicators.
            let next = preservesContainerInsets
                ? safeAreaRegions.union(.container).subtracting(.keyboard)
                : safeAreaRegions.subtracting(excluded)
            if safeAreaRegions != next { safeAreaRegions = next }
        }
    }
}

@MainActor
private func configureLegacyHostingSafeAreas(_ controller: UIViewController,
                                            insideNavigation: Bool = false,
                                            preservesContainerInsets: Bool? = nil) {
    let preservesContainerInsets = preservesContainerInsets
        ?? ((controller.viewIfLoaded?.window?.bounds.width ?? .infinity) < WindowLayout.compactWidth)
    let ownsContainerInsets = insideNavigation || controller is UINavigationController
    (controller as? LegacyKeyboardSafeAreaHosting)?
        .configureLegacySafeArea(ownsContainerInsets: ownsContainerInsets,
                                  preservesContainerInsets: preservesContainerInsets)
    for child in controller.children {
        configureLegacyHostingSafeAreas(child, insideNavigation: ownsContainerInsets,
                                        preservesContainerInsets: preservesContainerInsets)
    }
}

/// A pushed destination can get a new hosting controller without resizing the
/// window. Configure that controller before it accepts text input as well.
struct LegacyIPadHostingSafeAreaProbe: UIViewRepresentable {
    func makeUIView(context: Context) -> Probe { Probe() }
    func updateUIView(_ view: Probe, context: Context) { view.scheduleConfiguration() }

    final class Probe: UIView {
        private var pending = false

        override init(frame: CGRect) {
            super.init(frame: frame)
            isUserInteractionEnabled = false
            accessibilityElementsHidden = true
        }
        required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
        override func didMoveToWindow() {
            super.didMoveToWindow()
            scheduleConfiguration()
        }
        func scheduleConfiguration() {
            guard window != nil, !pending else { return }
            pending = true
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.pending = false
                if let root = self.window?.rootViewController { configureLegacyHostingSafeAreas(root) }
            }
        }
    }
}

/// Observe the keyboard in this window's coordinates, independently of
/// SwiftUI's keyboard-safe-area propagation through NavigationStack on iOS 16.
private struct LegacyIPadKeyboardObserver: UIViewRepresentable {
    @Binding var occlusion: CGFloat

    func makeUIView(context: Context) -> Probe { Probe() }

    func updateUIView(_ view: Probe, context: Context) {
        view.onChange = { height, duration in
            guard occlusion != height else { return }
            withAnimation(.easeOut(duration: duration)) { occlusion = height }
        }
    }

    static func dismantleUIView(_ view: Probe, coordinator: Void) {
        view.onChange = nil
    }

    final class Probe: UIView {
        var onChange: ((CGFloat, TimeInterval) -> Void)?
        private var keyboardFrame: CGRect?
        private var updatePending = false

        override init(frame: CGRect) {
            super.init(frame: frame)
            isUserInteractionEnabled = false
            accessibilityElementsHidden = true
            for name in [UIResponder.keyboardWillChangeFrameNotification,
                         UIResponder.keyboardWillHideNotification] {
                NotificationCenter.default.addObserver(self, selector: #selector(keyboardChanged(_:)),
                                                       name: name, object: nil)
            }
        }

        required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
        deinit { NotificationCenter.default.removeObserver(self) }

        @objc private func keyboardChanged(_ notification: Notification) {
            if let root = window?.rootViewController { configureLegacyHostingSafeAreas(root) }
            if notification.name == UIResponder.keyboardWillHideNotification {
                keyboardFrame = nil
            } else {
                keyboardFrame = notification.userInfo?[UIResponder.keyboardFrameEndUserInfoKey] as? CGRect
            }
            publish(duration: notification.userInfo?[UIResponder.keyboardAnimationDurationUserInfoKey]
                    as? TimeInterval ?? 0.25)
        }

        override func layoutSubviews() {
            super.layoutSubviews()
            guard !updatePending else { return }
            updatePending = true
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.updatePending = false
                if let root = self.window?.rootViewController {
                    configureLegacyHostingSafeAreas(root)
                }
                self.publish(duration: 0)
            }
        }

        private func publish(duration: TimeInterval) {
            guard let window else { return }
            guard let keyboardFrame else { onChange?(0, duration); return }
            let frame = window.convert(keyboardFrame, from: window.screen.coordinateSpace)
            let covered = window.bounds.intersection(frame)
            // Floating/split keyboards must not collapse the whole page.
            let docked = !covered.isNull && covered.width >= window.bounds.width * 0.95
                && covered.maxY >= window.bounds.maxY - 1
            onChange?(docked ? covered.height : 0, duration)
        }
    }
}

struct IPadSplitStyle: ViewModifier {
    func body(content: Content) -> some View {
        content.navigationSplitViewStyle(.balanced)
    }
}

/// Before iOS 18 the player is presented by UIKit rather than `fullScreenCover`.
/// A full-screen cover takes the page underneath out of the window once it is
/// up, so dragging the player down showed a black window, and the page was put
/// back with a flash on dismissal. An over-full-screen presentation keeps the
/// page in place underneath for the whole time the player is shown.
///
/// UIKit only mounts the player here (no system animation). Opening, closing
/// and the handle drag all run through `CoverZoomMotion`, which grows the
/// player out of the mini player and shrinks it back, like the iOS 18 zoom.
private struct OverFullScreenCover<CoverContent: View>: UIViewControllerRepresentable {
    @Binding var isPresented: Bool
    var onDismiss: () -> Void
    @ViewBuilder var content: () -> CoverContent

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeUIViewController(context: Context) -> UIViewController {
        let anchor = UIViewController()
        anchor.view.backgroundColor = .clear
        anchor.view.isUserInteractionEnabled = false
        anchor.view.isAccessibilityElement = false
        return anchor
    }

    func updateUIViewController(_ anchor: UIViewController, context: Context) {
        let coordinator = context.coordinator
        coordinator.anchor = anchor
        coordinator.onDismiss = onDismiss
        coordinator.wantsPresented = { isPresented }
        let binding = $isPresented
        coordinator.requestDismiss = { binding.wrappedValue = false }
        coordinator.makeContent = { AnyView(content()) }
        if let hosting = coordinator.hosting { hosting.rootView = AnyView(content()) }
        coordinator.sync()
    }

    static func dismantleUIViewController(_ anchor: UIViewController, coordinator: Coordinator) {
        coordinator.wantsPresented = { false }
        coordinator.sync()
    }

    @MainActor
    final class Coordinator {
        weak var anchor: UIViewController?
        var hosting: UIHostingController<AnyView>?
        var onDismiss: () -> Void = {}
        var wantsPresented: () -> Bool = { false }
        var requestDismiss: () -> Void = {}
        var makeContent: () -> AnyView = { AnyView(EmptyView()) }
        private var motion: CoverZoomMotion?
        private var isTransitioning = false
        private var syncScheduled = false

        /// Brings UIKit in line with the binding. Runs after the current
        /// SwiftUI update and never starts a transition while one is running.
        func sync() {
            guard !syncScheduled else { return }
            syncScheduled = true
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.syncScheduled = false
                guard !self.isTransitioning else { return }
                if self.wantsPresented() { self.present() } else { self.dismiss() }
            }
        }

        private func present() {
            guard hosting == nil, let anchor, let window = anchor.view.window,
                  var top = window.rootViewController else { return }
            while let next = top.presentedViewController, !next.isBeingDismissed { top = next }
            let hosting = UIHostingController(rootView: makeContent())
            hosting.modalPresentationStyle = .overFullScreen
            hosting.modalPresentationCapturesStatusBarAppearance = true
            hosting.view.backgroundColor = .clear
            // Hidden until the motion takes over, so the first mounted frame
            // never shows the player at full size.
            hosting.view.alpha = 0
            self.hosting = hosting
            let motion = CoverZoomMotion(surface: hosting.view) { [weak self] in
                self?.requestDismiss()
            }
            self.motion = motion
            isTransitioning = true
            top.present(hosting, animated: false) { [weak self] in
                motion.open { [weak self] in
                    self?.isTransitioning = false
                    self?.sync()
                }
            }
        }

        private func dismiss() {
            guard let hosting else { return }
            guard let presenter = hosting.presentingViewController else {
                finishDismissal()
                return
            }
            isTransitioning = true
            let unmount = { [weak self] in
                presenter.dismiss(animated: false) { [weak self] in
                    self?.finishDismissal()
                }
            }
            if let motion { motion.close(completion: unmount) } else { unmount() }
        }

        private func finishDismissal() {
            motion?.invalidate()
            motion = nil
            hosting = nil
            isTransitioning = false
            onDismiss()
            sync()
        }
    }
}

/// Drives the pre-iOS 18 player surface: grows it out of the mini player,
/// follows a downward drag from the handle, and shrinks it back into the mini
/// player with the release velocity. The surface keeps its full-size layout
/// throughout; only its transform and a rounded mask change, so the lyrics
/// and the Metal background are never laid out at in-between sizes.
///
/// The drag is a UIKit recognizer measured in window coordinates: the surface
/// itself moves under the finger, so its own coordinates cannot be used.
@MainActor
private final class CoverZoomMotion: NSObject, UIGestureRecognizerDelegate {
    private weak var surface: UIView?
    private let requestDismiss: () -> Void
    private let mask = UIView()
    private var animator: UIViewPropertyAnimator?
    private var fadeAnimator: UIViewPropertyAnimator?
    private var pan: UIPanGestureRecognizer?
    /// Normalized release velocity for the next close, set by a dismissing drag.
    private var pendingCloseVelocity: CGFloat = 0
    private var dragStart: CGFloat = 0

    private static let dragCornerRadius: CGFloat = 36
    private static let dragMinimumScale: CGFloat = 0.86

    private var reduceMotion: Bool { UIAccessibility.isReduceMotionEnabled }

    init(surface: UIView, requestDismiss: @escaping () -> Void) {
        self.surface = surface
        self.requestDismiss = requestDismiss
        super.init()
        mask.backgroundColor = .black
        mask.layer.cornerCurve = .continuous
        let pan = UIPanGestureRecognizer(target: self, action: #selector(handlePan(_:)))
        pan.delegate = self
        pan.maximumNumberOfTouches = 1
        pan.isEnabled = false
        surface.addGestureRecognizer(pan)
        self.pan = pan
    }

    func invalidate() {
        animator?.stopAnimation(true)
        animator = nil
        fadeAnimator?.stopAnimation(true)
        fadeAnimator = nil
        if let pan { pan.view?.removeGestureRecognizer(pan) }
        pan = nil
    }

    // MARK: Open / close

    func open(completion: @escaping () -> Void) {
        guard let surface else { completion(); return }
        surface.layoutIfNeeded()
        // The player takes the handle drag and the close from its first frame:
        // both interrupt the open, so the transition ends for the presenter now
        // rather than when the spring finally settles.
        defer {
            pan?.isEnabled = true
            completion()
        }
        if reduceMotion {
            run(UIViewPropertyAnimator(duration: 0.2, curve: .easeInOut) { surface.alpha = 1 }) { position in
                if position == .end { self.settleOpen() }
            }
            return
        }
        apply(collapsedGeometry(of: surface), to: surface)
        surface.alpha = 0
        // The player covers the mini player within the first few frames, so
        // the grow reads as one surface rather than a fade over a scale.
        UIView.animate(withDuration: 0.2, delay: 0, options: [.curveEaseOut, .allowUserInteraction]) {
            surface.alpha = 1
        }
        // Response-based like the iOS 18 zoom: a soft start, no hard stop.
        let animator = UIViewPropertyAnimator(
            duration: 0,
            timingParameters: Self.spring(response: 0.5, dampingFraction: 0.94)
        )
        animator.addAnimations { self.apply(.expanded(surface.bounds), to: surface) }
        run(animator) { position in
            if position == .end { self.settleOpen() }
        }
    }

    func close(completion: @escaping () -> Void) {
        guard let surface else { completion(); return }
        pan?.isEnabled = false
        let velocity = pendingCloseVelocity
        pendingCloseVelocity = 0
        animator?.stopAnimation(true)
        animator = nil
        if reduceMotion {
            run(UIViewPropertyAnimator(duration: 0.2, curve: .easeInOut) { surface.alpha = 0 }) { _ in
                completion()
            }
            return
        }
        if surface.mask == nil { installMask(on: surface, geometry: .expanded(surface.bounds)) }
        let target = collapsedGeometry(of: surface)
        let animator = UIViewPropertyAnimator(
            duration: 0,
            timingParameters: Self.spring(response: 0.42, dampingFraction: 1, velocity: velocity)
        )
        animator.addAnimations { self.apply(target, to: surface) }
        guard target.fades else {
            run(animator) { _ in completion() }
            return
        }
        // Cross-fade into the mini player as the shrink lands. The fade, not
        // the spring's long settling tail, ends the transition.
        var finished = false
        let finish = { [weak self] in
            guard !finished else { return }
            finished = true
            self?.animator?.stopAnimation(true)
            self?.animator = nil
            self?.fadeAnimator = nil
            completion()
        }
        let fade = UIViewPropertyAnimator(duration: 0.2, controlPoint1: CGPoint(x: 0.42, y: 0),
                                          controlPoint2: CGPoint(x: 1, y: 1)) { surface.alpha = 0 }
        fade.addCompletion { _ in finish() }
        fadeAnimator = fade
        run(animator) { _ in finish() }
        fade.startAnimation(afterDelay: velocity > 1 ? 0.1 : 0.16)
    }

    /// A spring described like SwiftUI's `.spring(response:dampingFraction:)`.
    /// UIKit derives the duration from it, so the motion never stops abruptly.
    private static func spring(response: CGFloat, dampingFraction: CGFloat,
                               velocity: CGFloat = 0) -> UISpringTimingParameters {
        let stiffness = pow(2 * .pi / response, 2)
        let damping = 4 * .pi * dampingFraction / response
        return UISpringTimingParameters(mass: 1, stiffness: stiffness, damping: damping,
                                        initialVelocity: CGVector(dx: velocity, dy: velocity))
    }

    private func settleOpen() {
        guard let surface else { return }
        surface.transform = .identity
        surface.alpha = 1
        surface.mask = nil
        pan?.isEnabled = true
    }

    private func run(_ animator: UIViewPropertyAnimator,
                     completion: @escaping (UIViewAnimatingPosition) -> Void) {
        self.animator = animator
        animator.addCompletion { [weak self] position in
            if self?.animator === animator { self?.animator = nil }
            completion(position)
        }
        animator.startAnimation()
    }

    // MARK: Geometry

    private struct Geometry {
        var transform: CGAffineTransform
        /// Visible part of the surface, in its own (untransformed) bounds.
        var maskFrame: CGRect
        var cornerRadius: CGFloat
        var fades = false

        static func expanded(_ bounds: CGRect) -> Geometry {
            Geometry(transform: .identity, maskFrame: bounds, cornerRadius: 0)
        }
    }

    /// The surface scaled to the mini player's width, centered on it, and
    /// masked to a strip of the mini player's height. Without a visible mini
    /// player it slides off the bottom edge instead.
    private func collapsedGeometry(of surface: UIView) -> Geometry {
        let bounds = surface.bounds
        guard let window = surface.window,
              let zoomSource = NowPlayingZoomSource.source(within: window.bounds),
              bounds.width > 0 else {
            return Geometry(
                transform: CGAffineTransform(translationX: 0, y: bounds.height),
                maskFrame: bounds,
                cornerRadius: 0
            )
        }
        // The surface fills the window, so window and surface centers agree.
        let source = zoomSource.frame
        let center = CGPoint(x: window.bounds.midX, y: window.bounds.midY)
        let scale = max(0.05, source.width / bounds.width)
        let height = min(bounds.height, source.height / scale)
        let radius = zoomSource.cornerRadius / scale
        return Geometry(
            transform: CGAffineTransform(translationX: source.midX - center.x, y: source.midY - center.y)
                .scaledBy(x: scale, y: scale),
            maskFrame: CGRect(x: 0, y: bounds.midY - height / 2, width: bounds.width, height: height),
            cornerRadius: radius,
            fades: true
        )
    }

    private func dragGeometry(of surface: UIView, translation: CGFloat) -> Geometry {
        let bounds = surface.bounds
        let progress = min(1, max(0, translation) / max(1, bounds.height))
        let scale = 1 - (1 - Self.dragMinimumScale) * progress
        let radius = Self.dragCornerRadius * min(1, translation / 40)
        return Geometry(
            transform: CGAffineTransform(translationX: 0, y: max(0, translation))
                .scaledBy(x: scale, y: scale),
            maskFrame: bounds,
            cornerRadius: max(0, radius) / scale
        )
    }

    private func installMask(on surface: UIView, geometry: Geometry) {
        mask.frame = geometry.maskFrame
        mask.layer.cornerRadius = geometry.cornerRadius
        surface.mask = mask
    }

    private func apply(_ geometry: Geometry, to surface: UIView) {
        if surface.mask == nil { surface.mask = mask }
        surface.transform = geometry.transform
        mask.frame = geometry.maskFrame
        mask.layer.cornerRadius = geometry.cornerRadius
    }

    // MARK: Drag

    /// Only drags that start on the handle row and head downward close the
    /// player; elsewhere drags stay with lyrics and controls.
    func gestureRecognizerShouldBegin(_ recognizer: UIGestureRecognizer) -> Bool {
        guard let pan = recognizer as? UIPanGestureRecognizer, let surface else { return false }
        let velocity = pan.velocity(in: surface.window)
        guard velocity.y > abs(velocity.x) else { return false }
        let inset = surface.safeAreaInsets
        let height = surface.bounds.height - inset.top - inset.bottom
        let handleInset = UIDevice.current.userInterfaceIdiom == .pad
            ? NowPlayingSplitGeometry.verticalInset(height: height)
            : NowPlayingPresentationMetrics.indicatorTopSpacing
        return pan.location(in: surface).y <= inset.top + handleInset + 44
    }

    func gestureRecognizer(_ recognizer: UIGestureRecognizer,
                           shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool {
        true
    }

    @objc private func handlePan(_ pan: UIPanGestureRecognizer) {
        guard let surface else { return }
        // Window coordinates do not move with the surface under the finger.
        let translation = pan.translation(in: surface.window).y
        switch pan.state {
        case .began:
            // May interrupt the open; the drag continues from full size.
            animator?.stopAnimation(true)
            animator = nil
            surface.alpha = 1
            dragStart = translation
            if !reduceMotion { installMask(on: surface, geometry: .expanded(surface.bounds)) }
        case .changed:
            let distance = max(0, translation - dragStart)
            if reduceMotion {
                surface.alpha = 1 - min(1, distance / max(1, surface.bounds.height))
            } else {
                apply(dragGeometry(of: surface, translation: distance), to: surface)
            }
        case .ended, .cancelled, .failed:
            let distance = max(0, translation - dragStart)
            let velocity = pan.state == .ended ? pan.velocity(in: surface.window).y : 0
            if pan.state == .ended, NowPlayingPresentationMetrics.shouldDismiss(
                translation: distance,
                predictedTranslation: distance + velocity * 0.25
            ) {
                pendingCloseVelocity = closeVelocity(of: surface, velocity: velocity)
                requestDismiss()
            } else {
                springBack(surface, velocity: velocity)
            }
        default:
            break
        }
    }

    /// UIKit springs take velocity relative to the distance left to travel.
    private func closeVelocity(of surface: UIView, velocity: CGFloat) -> CGFloat {
        guard velocity > 0 else { return 0 }
        let current = surface.transform.ty
        let target = collapsedGeometry(of: surface).transform.ty
        let remaining = target - current
        guard abs(remaining) > 1 else { return 0 }
        return min(8, max(0, velocity / remaining))
    }

    private func springBack(_ surface: UIView, velocity: CGFloat) {
        if reduceMotion {
            run(UIViewPropertyAnimator(duration: 0.2, curve: .easeOut) { surface.alpha = 1 }) { _ in
                self.settleOpen()
            }
            return
        }
        let remaining = surface.transform.ty
        let relative = remaining > 1 ? min(8, max(0, -velocity / remaining)) : 0
        let animator = UIViewPropertyAnimator(
            duration: 0,
            timingParameters: Self.spring(response: 0.38, dampingFraction: 0.86, velocity: relative)
        )
        animator.addAnimations { self.apply(.expanded(surface.bounds), to: surface) }
        run(animator) { position in
            if position == .end { self.settleOpen() }
        }
    }
}

/// Before iOS 18 SwiftUI inherits UIKit's rotation animation and interpolates
/// the whole player's layout from the old size to the new one, so lyrics and
/// controls are drawn at in-between sizes and clipped while the screen turns.
/// While this flag is set the cover drops that inherited animation: the player
/// takes its final layout at once and turns with the window, like UIKit views.
@MainActor
enum CoverRotation {
    static let didEnd = Notification.Name("CoverRotationDidEnd")
    /// Counted, so a turn that starts before the previous one finishes keeps
    /// the flag set until both have ended.
    private static var active = 0
    static var isActive: Bool { active > 0 }

    static func begin() { active += 1 }

    static func end() {
        guard active > 0 else { return }
        active -= 1
        if active == 0 { NotificationCenter.default.post(name: didEnd, object: nil) }
    }
}

/// Before iOS 18 the cover's window bounds turn through in-between sizes while
/// its content already has the final layout, and the transparent cover would
/// show the page underneath at the corners. This embedded controller receives
/// the system's rotation callbacks and, for the length of the rotation only,
/// puts a snapshot of the player's own background behind the cover, scaled to
/// fill a square on the screen's long side. UIKit keeps it centered, so it
/// covers both orientations without being resized or rendered a second time.
private struct CoverRotationBackdrop: UIViewControllerRepresentable {
    func makeUIViewController(context: Context) -> Controller { Controller() }
    func updateUIViewController(_ controller: Controller, context: Context) {}

    final class Controller: UIViewController {
        private var backdrop: UIView?
        private var coverSurface: UIView? {
            var root: UIViewController = self
            while let parent = root.parent { root = parent }
            return root.view
        }

        override func loadView() {
            view = UIView()
            view.backgroundColor = .clear
            view.isUserInteractionEnabled = false
            view.isAccessibilityElement = false
        }

        override func viewWillTransition(to size: CGSize,
                                         with coordinator: UIViewControllerTransitionCoordinator) {
            // Set before super: UIKit resizes the cover right after this call.
            CoverRotation.begin()
            showBackdrop()
            super.viewWillTransition(to: size, with: coordinator)
            coordinator.animate(alongsideTransition: { [weak self] _ in
                // The cover already has its final layout, but UIKit also gives
                // the cover and the native views inside it (such as the Metal
                // background) frame animations from the old size. Drop them:
                // the content keeps its final size and only the cover's center
                // follows the turning window, so everything stays centered.
                guard let surface = self?.coverSurface else { return }
                Self.settle(surface)
                DispatchQueue.main.async { Self.settle(surface) }
            }) { [weak self] _ in
                CoverRotation.end()
                self?.hideBackdrop()
            }
        }

        override func viewWillDisappear(_ animated: Bool) {
            super.viewWillDisappear(animated)
            backdrop?.removeFromSuperview()
            backdrop = nil
        }

        private func showBackdrop() {
            guard let surface = coverSurface, let container = surface.superview,
                  let background = Self.firstView(of: FluidBackgroundNativeView.self, in: surface),
                  background.bounds.width > 0, background.bounds.height > 0,
                  let snapshot = background.snapshotView(afterScreenUpdates: false) else { return }
            backdrop?.removeFromSuperview()
            let screen = container.window?.screen.bounds.size ?? UIScreen.main.bounds.size
            let side = max(screen.width, screen.height)
            let square = UIView(frame: CGRect(x: 0, y: 0, width: side, height: side))
            square.center = CGPoint(x: container.bounds.midX, y: container.bounds.midY)
            square.autoresizingMask = [.flexibleLeftMargin, .flexibleRightMargin,
                                       .flexibleTopMargin, .flexibleBottomMargin]
            square.backgroundColor = .black
            square.isUserInteractionEnabled = false
            square.accessibilityElementsHidden = true
            // Aspect-fill the square with the current background.
            let scale = side / min(background.bounds.width, background.bounds.height)
            snapshot.center = CGPoint(x: side / 2, y: side / 2)
            snapshot.transform = CGAffineTransform(scaleX: scale, y: scale)
            square.addSubview(snapshot)
            container.insertSubview(square, belowSubview: surface)
            backdrop = square
        }

        private func hideBackdrop() {
            guard let square = backdrop else { return }
            backdrop = nil
            UIView.animate(withDuration: 0.15, animations: { square.alpha = 0 }) { _ in
                square.removeFromSuperview()
            }
        }

        private static func settle(_ surface: UIView) {
            surface.layer.removeAnimation(forKey: "bounds.size")
            surface.layer.removeAnimation(forKey: "bounds.origin")
            func settleDescendants(of layer: CALayer) {
                for child in layer.sublayers ?? [] {
                    for key in ["position", "bounds.size", "bounds.origin", "anchorPoint"] {
                        child.removeAnimation(forKey: key)
                    }
                    settleDescendants(of: child)
                }
            }
            settleDescendants(of: surface.layer)
        }

        private static func firstView<T: UIView>(of type: T.Type, in root: UIView) -> T? {
            if let match = root as? T { return match }
            for child in root.subviews {
                if let match = firstView(of: type, in: child) { return match }
            }
            return nil
        }
    }
}

public struct IOSMainWindow: View {
    @Environment(\.scenePhase) private var scenePhase
    // The root observes neither the player nor its chrome flags, so playback
    // updates (buffering, quality, lyrics, queue, volume) do not re-diff the
    // entire iOS/iPadOS tree, and opening or closing the player leaves the tab
    // view alone: a pass that reconfigured it would hand UIKit a fresh, empty
    // mini player accessory mid-zoom, and the player would grow out of, or
    // land back with a flash in place of, the mini player. What follows the
    // flags reads them in the `PlayerChrome…` modifiers below.
    private var player: PlayerService { PlayerService.shared }
    @StateObject private var account = AccountStore.shared
    @StateObject private var settings = SettingsManager.shared
    @StateObject private var toasts = ToastCenter.shared
    @StateObject private var updater = IOSUpdater.shared
    @StateObject private var artworkStore = NowPlayingArtworkStore()
    @State private var pendingPlayerDestination: (() -> Void)?
    @State private var destinationRouter = DestinationRouter()
    @State private var loginRouter = ActionRouter()
    @Namespace private var nowPlayingTransition
    @Environment(\.colorScheme) private var systemColorScheme
    @Environment(\.verticalSizeClass) private var verticalSizeClass

    /// A turned iPhone swaps the tab bar for `LandscapeChromeBar`.
    private var isPhoneLandscape: Bool {
        UIDevice.current.userInterfaceIdiom == .phone && verticalSizeClass == .compact
    }

    /// The app's intended scheme, read on this ancestor so the search-active
    /// tab environment can't invert it (#31).
    private var resolvedColorScheme: ColorScheme {
        settings.appearance.colorScheme ?? systemColorScheme
    }

    @State private var selectedTab: IOSTab = .home
    /// The tab the iOS 16–25 tab stack is moved to. Only the push animates; the pages
    /// themselves change at once, so nothing inside them drifts.
    @State private var pagerTab: IOSTab = .home
    /// The tab being pushed out while the next is pushed in (iOS 16–25 tab stack).
    @State private var leavingTab: IOSTab?
    @State private var slideCount = 0
    @State private var portraitGlideOffset: CGFloat = 0
    /// The iOS 26 TabView's own selection. A plain `@State` binding, like the one 0.1.4
    /// gave it: with the computed `tabSelection` the Now Playing zoom lost the mini
    /// player as its source (see `iOS26TabInterface`).
    @State private var nativeTab: IOSTab = .home
    /// Bumped when the search tab is entered from another tab, so the search
    /// page clears its previous query/results and starts over.
    @State private var searchEntryToken = 0
    /// Interactive blank-area tab swipe: drag offset for the custom
    /// (pre-iOS 26) pages, observed only by the page wrapper.
    @StateObject private var tabSwipeModel = TabSwipeDragModel()
    /// A swipe preview in flight. On iOS 26 the selection already
    /// points at the previewed tab (so the real adjacent page can
    /// follow the finger) but entry side effects — clearing search,
    /// resigning its keyboard — are deferred until the swipe
    /// commits; cancelling restores the original tab untouched,
    /// pushed search state included.
    @State private var tabSwipePreview: TabSwipePreview?
    /// Generation of the current/last preview and of the one whose
    /// deferred finish is still queued: a grab before that queued
    /// turn runs starts a fresh preview instead of retargeting the
    /// finishing one, and the old turn then cannot clear the new
    /// preview or re-apply its entry side effects to it.
    @State private var tabSwipePreviewGeneration = 0
    @State private var tabSwipeFinishingGeneration: Int?
    @State private var previousSelectedTab: IOSTab = .home
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @State private var showLogin = false
    @State private var homePath: [Destination] = []
    @State private var explorePath: [Destination] = []
    @State private var libraryPath: [Destination] = []
    @State private var searchPath: [Destination] = []
    @State private var iPadPath: [Destination] = []

    public init() {}

    private static func applyWindowStyle(_ appearance: AppAppearance) {
        let style: UIUserInterfaceStyle = switch appearance {
        case .auto: .unspecified
        case .light: .light
        case .dark: .dark
        }
        for scene in UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }) {
            for window in scene.windows { window.overrideUserInterfaceStyle = style }
        }
    }

    public var body: some View {
        presentationRoot
            .environment(\.nowPlayingTransitionNamespace, nowPlayingTransition)
            .modifier(PlayerChromeGate { showsNowPlaying in
                OfflinePlaybackAlert(player: player, onDownloads: { openDestination(.downloaded) }, enabled: !showsNowPlaying)
            })
            .modifier(PlayerChromeGate { MeteredDownloadAlert(enabled: !$0) })
            .modifier(AddToPlaylistPresentation())
            .environmentObject(player)
            .environmentObject(account)
        .onChange(of: account.sessionRevision) { _ in
            homePath = []; explorePath = []; libraryPath = []; searchPath = []; iPadPath = []
        }
            .environmentObject(settings)
            .environmentObject(toasts)
            .environmentObject(artworkStore)
            .tint(Theme.accent)
            .preferredColorScheme(settings.appearance.colorScheme)
            // `.preferredColorScheme(nil)` does not reliably hand a fixed theme
            // back to the system; set the windows' own style too.
            .onAppear { Self.applyWindowStyle(settings.appearance) }
            .onChange(of: settings.appearance) { Self.applyWindowStyle($0) }
            .environment(\.openLogin, loginRouter.action { showLogin = true })
            .environment(\.openDestination, destinationRouter.action(openDestination))
            .modifier(PlaybackLifecycle())
            .modifier(PluginInterfaceHost())
            .modifier(PlayerChromeGate { ScreenAwake(enabled: settings.keepNowPlayingAwake && $0) })
            .task {
                // Prepare independently of authentication/download setup and page transitions.
                _ = await ArtworkFlowRenderer.prepared()
            }
            .task {
                // Warm the explore page's first shelves in the
                // background (low priority, account-aware; see
                // `ExplorePrewarm`). Started once here so it runs
                // before the first swipe into 探索, not on entry.
                ExplorePrewarm.shared.start()
            }
            .task {
                await DownloadManager.shared.start()
                await account.bootstrap()
                if settings.autoCheckUpdates {
                    IOSUpdater.shared.check(interactive: false)
                }
            }
            .task(id: needsSharedArtwork) {
                artworkStore.setArtworkNeeded(needsSharedArtwork)
            }
            .sheet(isPresented: $updater.showSheet) {
                IOSUpdaterSheet()
            }
            .loginSheet(isPresented: $showLogin)
            .modifier(FirstLaunchOnboarding())
            .modifier(PlayerChromeTopOverlay(toasts: toasts))
            .animation(.spring(duration: 0.3), value: toasts.current)
    }

    /// The player loads its own artwork; the shared copy serves the ambient background.
    private var needsSharedArtwork: Bool {
        settings.showMainWindowAmbientBackground
    }

    @ViewBuilder
    private var presentationRoot: some View {
        if #available(iOS 18.0, *) {
            zoomNowPlayingRoot
        } else {
            coverNowPlayingRoot
        }
    }

    @available(iOS 18.0, *)
    private var zoomNowPlayingRoot: some View {
        appContent
            .modifier(PlayerChromeCover(style: .fullScreen, onDismiss: finishPlayerDismissal) { isPresented in
                systemNowPlayingPresentation(isPresented: isPresented)
                    .navigationTransition(
                        .zoom(
                            sourceID: NowPlayingTransitionID.surface,
                            in: nowPlayingTransition
                        )
                    )
            })
    }

    @ViewBuilder
    private func systemNowPlayingPresentation(isPresented: Binding<Bool>) -> some View {
        if #available(iOS 16.4, *) {
            nowPlayingPresentation(isPresented: isPresented)
                .presentationBackground(.clear)
        } else {
            nowPlayingPresentation(isPresented: isPresented)
        }
    }

    /// iOS 16–17 present the player over the full screen through UIKit, so the
    /// system owns sizing, safe areas and rotation while the page stays in
    /// place underneath. The system zoom transition is iOS 18+, so the cover
    /// zooms out of the mini player and closes by handle drag on its own.
    private var coverNowPlayingRoot: some View {
        appContent
            .modifier(PlayerChromeCover(style: .overFullScreen, onDismiss: finishPlayerDismissal) { isPresented in
                systemNowPlayingPresentation(isPresented: isPresented)
                    .transaction { transaction in
                        guard CoverRotation.isActive else { return }
                        transaction.animation = nil
                        transaction.disablesAnimations = true
                    }
                    .background(CoverRotationBackdrop())
                    // A UIKit presentation does not inherit this tree's environment.
                    .environment(\.nowPlayingTransitionNamespace, nowPlayingTransition)
                    .environmentObject(player)
                    .environmentObject(account)
                    .environmentObject(settings)
                    .environmentObject(toasts)
                    .environmentObject(artworkStore)
                    .tint(Theme.accent)
                    .preferredColorScheme(settings.appearance.colorScheme)
                    .environment(\.openLogin, loginRouter.action { showLogin = true })
                    .environment(\.openDestination, destinationRouter.action(openDestination))
                    // iPadOS 16 does not keep scenePhase current inside a
                    // UIKit-presented host; pass the window's own phase.
                    .environment(\.scenePhase, scenePhase)
            })
    }

    private func openPlayerDestination(_ destination: Destination) {
        guard player.showNowPlaying else {
            openDestination(destination)
            return
        }
        pendingPlayerDestination = { openDestination(destination) }
        player.showNowPlaying = false
    }

    private func finishPlayerDismissal() {
        // Only when a destination waits: writing even `nil` to this closure
        // state re-renders the window as the zoom lands (see `player` above).
        guard let destination = pendingPlayerDestination else { return }
        pendingPlayerDestination = nil
        destination()
    }

    @ViewBuilder
    private var appContent: some View {
        if UIDevice.current.userInterfaceIdiom == .pad {
            if #available(iOS 26.0, *) {
                NativeIPadRoot(path: $iPadPath)
            } else {
                LegacyIPadRoot(path: $iPadPath)
            }
        } else {
            let activeCoverFlow = isPhoneLandscape && PhoneCoverFlow.Page(tab: selectedTab, path: binding(for: selectedTab).wrappedValue) != nil
            tabInterface
                .environment(\.isMainTabVisible, !activeCoverFlow && !PlayerChromeState.shared.showNowPlaying)
                .overlay {
                    let path = binding(for: selectedTab)
                    Group {
                        if let page = PhoneCoverFlow.Page(tab: selectedTab, path: path.wrappedValue) {
                            PhoneCoverFlow(page: page,
                                           previous: path.wrappedValue.isEmpty ? nil
                                               : PhoneCoverFlow.Page(tab: selectedTab, path: path.wrappedValue.dropLast()),
                                           onBack: path.wrappedValue.isEmpty ? nil : { slide(forward: false) { _ = path.wrappedValue.popLast() } },
                                           current: coverFlowShortcut(path: path.wrappedValue),
                                           onShortcut: applyShortcut,
                                           onLeaveShortcut: openShortcut,
                                           pageAfter: coverFlowPage(after:))
                                .transition(coverFlowTransition)
                        }
                    }
                    // Cover Flow is pushed over ordinary pages as it comes and goes, as the pages below are.
                    .animation(reduceMotion ? AppAnimation.standard : AppAnimation.PageSlide.animation,
                               value: PhoneCoverFlow.Page(tab: selectedTab, path: path.wrappedValue) != nil)
                }
                .overlay {
                    if isPhoneLandscape {
                        // Above Cover Flow, so the bar and the back button stay put while it is
                        // pushed in and out; while a row is up they act through it.
                        ZStack {
                            Color.clear
                            // Like the portrait tab bar, the tab stays marked on pages pushed below it.
                            LandscapeChromeBar(current: coverFlowShortcut(path: binding(for: selectedTab).wrappedValue) ?? .tab(selectedTab),
                                               transitionNamespace: nowPlayingTransition,
                                               onSelect: selectLandscapeShortcut)
                                .frame(maxHeight: .infinity, alignment: .bottom)
                            landscapeBackButton
                                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                        }
                        .ignoresSafeArea()
                    }
                }
                .overlay {
                    if settings.showMainWindowAmbientBackground {
                        MainWindowAmbientBackground(
                            colors: artworkStore.colors,
                            intensity: settings.mainWindowAmbientBackgroundIntensity
                        )
                        .ignoresSafeArea()
                    }
                }
        }
    }

    private func nowPlayingPresentation(
        isPresented: Binding<Bool>,
        showsDismissIndicator: Bool = true
    ) -> some View {
        IOSNowPlayingPresentation(
            isPresented: isPresented,
            showsDismissIndicator: showsDismissIndicator,
            deferDismissCompletion: { pendingPlayerDestination = $0 }
        ) {
            NowPlayingView(onOpenDestination: openPlayerDestination, backgroundColorScheme: resolvedColorScheme)
                .environmentObject(player)
                .environmentObject(account)
                .environmentObject(settings)
        }
        .modifier(NowPlayingLoginPresenter())
        // The cover sits above the root overlay, so it shows toasts itself.
        .modifier(ToastOverlay())
    }

    @ViewBuilder
    private var tabInterface: some View {
        Group {
            #if compiler(>=6.2)
            if #available(iOS 26.0, *) {
                iOS26TabInterface
            } else {
                customTabInterface
            }
            #else
            customTabInterface
            #endif
        }
        .onChange(of: selectedTab) { tab in
            let previous = previousSelectedTab
            previousSelectedTab = tab
            // Preview switches defer entry side effects to commit.
            guard tabSwipePreview == nil else { return }
            if tab == .search { searchEntryToken += 1 }
            if previous == .search, tab != .search { Self.resignKeyboard() }
        }
        // Blank-area horizontal swipe between 推荐/探索/搜索 only; the
        // recognizer itself classifies shelves, controls, edges and
        // chrome. The host observes the player chrome itself: this
        // root deliberately does not, so reading `showNowPlaying`
        // here left the recognizer stuck disabled after the player
        // had been opened and closed (no root pass re-enabled it).
        .background {
            TabSwipeHost(
                baseEnabled: (tabSwipeBaseEnabled || tabSwipePreview != nil)
                    && !isPhoneLandscape,
                usesNativePages: usesNativeTabPages,
                reduceMotion: reduceMotion,
                onPreview: beginOrChangeTabSwipePreview,
                onDrag: { offset, direction in
                    tabSwipeModel.offset = offset
                    tabSwipeModel.direction = direction
                },
                onFinish: finishTabSwipePreview
            )
        }
        .modifier(MiniPlayerAccessoryModifier(
            transitionNamespace: nowPlayingTransition,
            isEnabled: !isPhoneLandscape
        ))
    }

    #if compiler(>=6.2)
    @available(iOS 26.0, *)
    private var iOS26TabInterface: some View {
        iOS26TabView
            .tabBarMinimizeBehavior(.onScrollDown)
            .modifier(MiniPlayerAccessoryModifier(
                transitionNamespace: nowPlayingTransition,
                isEnabled: !isPhoneLandscape
            ))
            // Turned, the tab bar gives way to `LandscapeChromeBar`. Neither is done with
            // modifiers on the tabs themselves (`.toolbar(_:for: .tabBar)`,
            // `.safeAreaInset`): with those in place the bar's bottom accessory stopped
            // being found as the Now Playing zoom source, so the player grew out of, and
            // shrank back into, the middle of the screen.
            // Pass `nil` in portrait so SwiftUI keeps automatic scroll margins for
            // `.tabBarMinimizeBehavior(.onScrollDown)` instead of overriding them with 0.
            .contentMargins(.bottom, isPhoneLandscape ? LandscapeChromeBar.height : nil)
            .background(NativeTabBarVisibility(hidesBar: isPhoneLandscape))
    }

    @available(iOS 26.0, *)
    private var iOS26TabView: some View {
        let activeCoverFlow = isPhoneLandscape && PhoneCoverFlow.Page(tab: selectedTab, path: binding(for: selectedTab).wrappedValue) != nil
        return TabView(selection: $nativeTab) {
            Tab("推荐", systemImage: "house", value: .home) {
                tabStack(.home) { HomeView() }
                    .environment(\.isMainTabVisible, nativeTab == .home && !activeCoverFlow && !PlayerChromeState.shared.showNowPlaying)
            }
            Tab("探索", systemImage: "safari", value: .explore) {
                tabStack(.explore) { ExploreView().id(account.sessionRevision) }
                    .environment(\.isMainTabVisible, nativeTab == .explore && !activeCoverFlow && !PlayerChromeState.shared.showNowPlaying)
            }
            Tab("搜索", systemImage: "magnifyingglass", value: .search) {
                tabStack(.search) { SearchView(query: "", tabEntryToken: searchEntryToken).id(account.sessionRevision) }
                    // During a swipe preview away from search the page
                    // is still the one being dragged, so its keyboard
                    // resigns only when the swipe commits.
                    .environment(\.isMainTabVisible, (nativeTab == .search || tabSwipePreview?.from == .search) && !activeCoverFlow && !PlayerChromeState.shared.showNowPlaying)
            }
            Tab(value: .library, role: .search) {
                tabStack(.library) { LibraryView(showLogin: $showLogin) }
                    .environment(\.isMainTabVisible, nativeTab == .library && !activeCoverFlow && !PlayerChromeState.shared.showNowPlaying)
            } label: {
                Label {
                    Text("音乐库")
                } icon: {
                    Image(uiImage: LibraryStackIcon.tabBarImage)
                        .renderingMode(.template)
                }
            }
        }
        .tint(Theme.accent)
        .accentColor(Theme.accent)
        // Native portrait tab taps switch directly without offscreen CATransition capture;
        // changes made from code (the landscape bar, Cover Flow) are mirrored back.
        .onChange(of: nativeTab) { tab in
            if tabSwipePreview != nil {
                // A bar tap mid-preview/settle does not hijack the
                // swipe; the selection snaps back to the previewed tab.
                if tab != selectedTab { nativeTab = selectedTab }
                return
            }
            if tab != selectedTab { selectPortraitTab(tab) }
        }
        .onChange(of: selectedTab) { tab in
            if nativeTab != tab { nativeTab = tab }
        }
    }
    #endif

    private var customTabInterface: some View {
        ZStack(alignment: .bottom) {
            GeometryReader { proxy in
                // Far enough that a page pushed aside shows nothing, safe areas included.
                let width = proxy.size.width + proxy.safeAreaInsets.leading + proxy.safeAreaInsets.trailing
                ZStack {
                    page(.home, width: width) { tabStack(.home) { HomeView() } }
                    page(.explore, width: width) { tabStack(.explore) { ExploreView().id(account.sessionRevision) } }
                    page(.library, width: width) { tabStack(.library) { LibraryView(showLogin: $showLogin) } }
                    page(.search, width: width) { tabStack(.search) { SearchView(query: "", tabEntryToken: searchEntryToken).id(account.sessionRevision) } }
                    // Frosted-glass veil over both pages mid-swipe,
                    // peaking as they exchange underneath it (native
                    // pages get the same from the recognizer's
                    // overlay). Inside the page stack, so the tab
                    // bar and mini player above it are never veiled.
                    TabSwipeFrostVeil(model: tabSwipeModel, pagerTab: pagerTab,
                                      width: width, reduceMotion: reduceMotion)
                }
            }
            // Changes made under Cover Flow's own row push follow at once.
            .onChange(of: selectedTab) { tab in
                if pagerTab != tab { pagerTab = tab }
            }

            if !isPhoneLandscape {
                GlassTabBar(items: IOSTab.barItems, selection: tabSelection, onReselect: popToRoot)
                    .frame(height: Theme.Layout.FloatingChrome.tabBarHeight)
                    .padding(.horizontal, Theme.Layout.FloatingChrome.horizontalMargin)
                    .padding(.bottom, Theme.Layout.FloatingChrome.bottomMargin)
            }
        }
        // Behind the stacked pages mid-swipe; they cover it
        // entirely at rest.
        .background(Color(uiColor: .systemBackground))
    }

    /// With the title bar hidden in landscape, pages below the root still need a way back.
    @ViewBuilder
    private var landscapeBackButton: some View {
        let path = binding(for: selectedTab)
        if !path.wrappedValue.isEmpty {
            Button {
                if isCoverFlowUp, let back = CoverFlowControls.shared.back { return back() }
                slide(forward: false) { _ = path.wrappedValue.popLast() }
            } label: {
                Image(systemName: "chevron.backward")
                    .font(.system(size: 18, weight: .semibold))
                    .foregroundStyle(.primary)
                    .frame(width: 44, height: 44)
                    .compatGlass(interactive: true, in: Circle())
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("返回")
            .padding(.leading, LandscapeChromeBar.sideInset)
            .padding(.top, 6)
        }
    }

    private func coverFlowShortcut(path: [Destination]) -> LandscapeShortcut? {
        guard let last = path.last else { return .tab(selectedTab) }
        guard selectedTab == .library, path.count == 1 else { return nil }
        let shortcut = LandscapeShortcut.library(last)
        return LandscapeShortcut.trailing.contains(shortcut) ? shortcut : nil
    }

    /// A Cover Flow row is up: it handles the bar's buttons itself.
    private var isCoverFlowUp: Bool {
        isPhoneLandscape && PhoneCoverFlow.Page(tab: selectedTab, path: binding(for: selectedTab).wrappedValue) != nil
    }

    private func selectLandscapeShortcut(_ shortcut: LandscapeShortcut) {
        if isCoverFlowUp, let select = CoverFlowControls.shared.select { return select(shortcut) }
        openShortcut(shortcut)
    }

    /// The landscape bar's buttons, pushing the next page in from the side the
    /// buttons' order points to. Between two Cover Flow rows the row pushes itself
    /// (`PhoneCoverFlow.select`).
    private func openShortcut(_ shortcut: LandscapeShortcut) {
        let order = LandscapeShortcut.leading + LandscapeShortcut.trailing
        let from = coverFlowShortcut(path: binding(for: selectedTab).wrappedValue).flatMap { order.firstIndex(of: $0) } ?? 0
        slide(forward: (order.firstIndex(of: shortcut) ?? 0) >= from) { applyShortcut(shortcut) }
    }

    /// The Cover Flow row a shortcut would lead to, as `applyShortcut` leaves the paths.
    private func coverFlowPage(after shortcut: LandscapeShortcut) -> PhoneCoverFlow.Page? {
        switch shortcut {
        case .tab(let tab):
            let poppedToRoot = tab == .library || tab == selectedTab
            return PhoneCoverFlow.Page(tab: tab, path: poppedToRoot ? [] : binding(for: tab).wrappedValue)
        case .library(let destination):
            return PhoneCoverFlow.Page(tab: .library, path: [destination])
        }
    }

    // MARK: - Pushing pages

    /// Portrait bottom tab bar selection switches tabs immediately without full-screen
    /// slide/offscreen transition overhead, keeping the tab bar animation locked at 120Hz.
    private var tabSelection: Binding<IOSTab> {
        Binding(get: { selectedTab }, set: { tab in
            selectPortraitTab(tab)
        })
    }

    private func selectPortraitTab(_ tab: IOSTab) {
        guard tabSwipePreview == nil, tab != selectedTab else { return }
        let forward = Self.order(of: tab) > Self.order(of: selectedTab)
        var usesNativeTabs = false
        if #available(iOS 26.0, *) { usesNativeTabs = true }

        var transaction = Transaction()
        transaction.disablesAnimations = true
        withTransaction(transaction) {
            leavingTab = nil
            selectedTab = tab
            pagerTab = tab
            if !usesNativeTabs && !reduceMotion {
                portraitGlideOffset = forward ? 38 : -38
            } else {
                portraitGlideOffset = 0
            }
        }

        guard !reduceMotion else { return }
        if #available(iOS 26.0, *) {
            NativeTabPush.glide(forward: forward)
        } else {
            withAnimation(.timingCurve(0.22, 1, 0.36, 1, duration: 0.24)) {
                portraitGlideOffset = 0
            }
        }
    }

    private static func order(of tab: IOSTab) -> Int {
        IOSTab.barItems.firstIndex { $0.tab == tab } ?? 0
    }

    /// The swipe switches tabs only from a root page of 推荐/探索/搜索 in
    /// portrait: pushed pages keep the edge back gesture, landscape keeps
    /// Cover Flow, and the library is never entered or left by swiping.
    private var tabSwipeEnabled: Bool {
        tabSwipeBaseEnabled && !PlayerChromeState.shared.showNowPlaying
    }

    /// `tabSwipeEnabled` without the player flag, for `TabSwipeHost`
    /// to combine with the chrome state it observes itself.
    private var tabSwipeBaseEnabled: Bool {
        [.home, .explore, .search].contains(selectedTab)
            && !isPhoneLandscape
            && binding(for: selectedTab).wrappedValue.isEmpty
    }

    private var usesNativeTabPages: Bool {
        #if compiler(>=6.2)
        if #available(iOS 26.0, *) { return true }
        #endif
        return false
    }

    private static func resignKeyboard() {
        UIApplication.shared.sendAction(
            #selector(UIResponder.resignFirstResponder),
            to: nil, from: nil, for: nil)
    }

    /// Starts (or retargets, when the drag reverses) a swipe preview
    /// toward `direction`. Returns whether a target page exists on
    /// that side; the edge tabs rubber-band with no preview page.
    private func beginOrChangeTabSwipePreview(_ direction: Int) -> Bool {
        let tabs: [IOSTab] = [.home, .explore, .search]
        // A preview whose finish is already queued is over: this
        // grab starts fresh from the tab actually selected, rather
        // than retargeting the finishing preview (whose queued turn
        // would then kill this one and clear search under it).
        let finishing = tabSwipePreview != nil
            && tabSwipePreview?.generation == tabSwipeFinishingGeneration
        let from = finishing ? selectedTab : (tabSwipePreview?.from ?? selectedTab)
        guard let index = tabs.firstIndex(of: from) else { return false }
        let target = tabs.indices.contains(index + direction)
            ? tabs[index + direction] : nil
        if tabSwipePreview == nil || finishing {
            guard tabSwipeEnabled else { return false }
            tabSwipePreviewGeneration += 1
            tabSwipePreview = TabSwipePreview(from: from, to: target,
                                              generation: tabSwipePreviewGeneration)
        } else {
            tabSwipePreview?.to = target
        }
        if usesNativeTabPages {
            // Show the real adjacent page under the outgoing
            // snapshot; side effects wait for `finishTabSwipePreview`.
            switchTabSuppressingSideEffects(to: target ?? from)
        }
        return target != nil
    }

    private func switchTabSuppressingSideEffects(to tab: IOSTab) {
        var instant = Transaction()
        instant.disablesAnimations = true
        withTransaction(instant) {
            leavingTab = nil
            portraitGlideOffset = 0
            selectedTab = tab
            pagerTab = tab
            nativeTab = tab
        }
    }

    /// The swipe settled: commit applies the deferred entry side
    /// effects exactly once; cancel restores the original tab with
    /// its query, keyboard and pushed state untouched.
    private func finishTabSwipePreview(commit: Bool) {
        tabSwipeModel.offset = 0
        tabSwipeModel.direction = 0
        guard let preview = tabSwipePreview,
              preview.generation != tabSwipeFinishingGeneration else { return }
        tabSwipeFinishingGeneration = preview.generation
        let committedTarget = commit ? preview.to : nil
        if let target = committedTarget, target != preview.from {
            if !usesNativeTabPages {
                switchTabSuppressingSideEffects(to: target)
            }
        } else if usesNativeTabPages {
            switchTabSuppressingSideEffects(to: preview.from)
        }
        // Clear the preview a turn later: the switch above must
        // still read as a preview switch in `onChange`, or a cancel
        // back into search would clear its query and a commit would
        // apply the entry side effects twice.
        DispatchQueue.main.async {
            // Only clear the preview this finish belongs to: a newer
            // preview may already be in flight, and killing it would
            // also drop its deferred side-effect suppression. The
            // committed entry effects below are this swipe's own and
            // still apply exactly once.
            if tabSwipePreview?.generation == preview.generation {
                tabSwipePreview = nil
            }
            if tabSwipeFinishingGeneration == preview.generation {
                tabSwipeFinishingGeneration = nil
            }
            if let target = committedTarget, target != preview.from {
                if target == .search { searchEntryToken += 1 }
                if preview.from == .search { Self.resignKeyboard() }
            }
        }
    }

    /// Landscape Cover Flow comes in from the side the next page does, and leaves towards
    /// the other. The bar above it stays put.
    private var coverFlowTransition: AnyTransition {
        guard !reduceMotion else { return .opacity }
        // Coming in, and going back to an ordinary page, Cover Flow pushes its own picture
        // with Core Animation (`PhoneCoverFlow.enter`, `PhoneCoverFlow.exit`).
        return .asymmetric(
            insertion: .identity,
            removal: .modifier(active: CoverFlowPush(phase: 1, leaving: true), identity: CoverFlowPush(phase: 0, leaving: true)))
    }

    /// Makes a change of page as a push from one side: tabs, landscape shortcuts and
    /// Cover Flow coming or going all move the same way, with the same timing.
    /// `tapped`: the native tab bar chose the tab itself, before this runs.
    private func slide(forward: Bool, tapped: Bool = false, _ change: @escaping () -> Void) {
        PageSlideDirection.forward = forward
        PageSlideDirection.leavingForward = forward
        let from = selectedTab
        var usesNativeTabs = false
        if #available(iOS 26.0, *) { usesNativeTabs = true }
        if !usesNativeTabs {
            var instant = Transaction()
            instant.disablesAnimations = true
            withTransaction(instant) { leavingTab = from }
        }
        // A tab chosen from code (the landscape bar): the native tab view would fade the
        // pages over each other, so the shown page is covered with its own picture first.
        var prepared: NativeTabPush.Prepared?
        if #available(iOS 26.0, *), !reduceMotion, !tapped { prepared = NativeTabPush.prepare() }
        let coverFlowBefore = isCoverFlowUp
        change()
        guard selectedTab != from else {
            prepared?.cancel()
            if !usesNativeTabs { leavingTab = nil }
            return settle()
        }
        if #available(iOS 26.0, *), !reduceMotion {
            let tabForward = Self.order(of: selectedTab) > Self.order(of: from)
            // A page under Cover Flow is never shown in landscape: not the one it covered,
            // nor the one it is coming in over, which the tab view swaps in some frames
            // before Cover Flow's own push catches up.
            if let prepared {
                prepared.run(forward: tabForward, tab: Self.order(of: selectedTab),
                             hidesOld: coverFlowBefore, hidesNew: isCoverFlowUp)
            } else { NativeTabPush.push(forward: tabForward) }
        }
        if !usesNativeTabs {
            withAnimation(reduceMotion ? nil : AppAnimation.PageSlide.animation) { pagerTab = selectedTab }
        }
        settle()

        func settle() {
            slideCount += 1
            let count = slideCount
            // Well after the push has ended, so nothing still moving reads the reset.
            DispatchQueue.main.asyncAfter(deadline: .now() + AppAnimation.PageSlide.duration + 0.3) {
                guard count == slideCount else { return }
                if !usesNativeTabs { leavingTab = nil }
                PageSlideDirection.forward = true
            }
        }
    }

    private func applyShortcut(_ shortcut: LandscapeShortcut) {
        switch shortcut {
        case .tab(let tab):
            if tab == .library || selectedTab == tab { popToRoot(tab) }
            selectedTab = tab
        case .library(let destination):
            if destination == .cloud && !account.hasAuthCookie {
                showLogin = true
                return
            }
            selectedTab = .library
            libraryPath = [destination]
        }
    }

    private func popToRoot(_ tab: IOSTab) {
        switch tab {
        case .home: homePath = []
        case .explore: explorePath = []
        case .library: libraryPath = []
        case .search: searchPath = []
        }
    }

    private func openDestination(_ destination: Destination) {
        player.showNowPlaying = false
        if UIDevice.current.userInterfaceIdiom == .pad {
            iPadPath.appendIfNotCurrent(destination)
            return
        }

        let path = binding(for: selectedTab)
        var destinations = path.wrappedValue
        destinations.appendIfNotCurrent(destination)
        path.wrappedValue = destinations
    }

    @ViewBuilder
    private func tabStack<Content: View>(
        _ tab: IOSTab,
        @ViewBuilder _ content: () -> Content
    ) -> some View {
        NavigationStack(path: binding(for: tab)) {
            content()
                .appDestinations()
        }
        // The title bar goes too; `landscapeBackButton` stands in for its back button.
        .environment(\.phoneLandscapeChrome, isPhoneLandscape)
    }

    /// Every tab stays mounted. The shown one sits in place and the others wait off to
    /// the side their bar item lies on, so a switch pushes one out as the next comes in.
    @ViewBuilder
    private func page<Content: View>(
        _ tab: IOSTab,
        width: CGFloat,
        @ViewBuilder _ content: () -> Content
    ) -> some View {
        let isShown = pagerTab == tab
        let isTabOnScreen = isShown || leavingTab == tab
        let activeCoverFlow = isPhoneLandscape && PhoneCoverFlow.Page(tab: selectedTab, path: binding(for: selectedTab).wrappedValue) != nil
        let side: CGFloat = Self.order(of: tab) < Self.order(of: pagerTab) ? -1 : 1
        content()
            .environment(\.isMainTabVisible, isShown && leavingTab == nil && !activeCoverFlow && !PlayerChromeState.shared.showNowPlaying)
            // Pages keep their last rows clear of the landscape bar.
            .safeAreaInset(edge: .bottom, spacing: 0) {
                if isPhoneLandscape { Color.clear.frame(height: LandscapeChromeBar.height) }
            }
            .modifier(TabSwipePageEffect(
                model: tabSwipeModel, tab: tab, pagerTab: pagerTab,
                leavingTab: leavingTab, width: width, side: side,
                glideOffset: portraitGlideOffset, reduceMotion: reduceMotion))
            .transaction { transaction in
                if !isTabOnScreen {
                    transaction.animation = nil
                    transaction.disablesAnimations = true
                }
            }
            .animation(nil, value: isTabOnScreen)
            .allowsHitTesting(selectedTab == tab)
    }

    private func binding(for tab: IOSTab) -> Binding<[Destination]> {
        switch tab {
        case .home: return $homePath
        case .explore: return $explorePath
        case .library: return $libraryPath
        case .search: return $searchPath
        }
    }
}

/// Shared geometry/feel for the blank-area tab swipe: a
/// frosted-glass crossfade, not pages travelling side by side.
/// The two pages stack full-frame — no gap, no feathered strip,
/// no background showing between them. Progress is signed
/// travel toward the target over one page width, so it follows
/// the finger 1:1; the settle spring is critically damped and
/// every visual channel clamps progress to 0…1, so nothing
/// overshoots or rebounds past rest. As progress runs, the outgoing
/// page blurs into frosted glass, shrinks a touch, dims under
/// the veil and drifts a parallax fraction of the finger's
/// travel; the incoming page fades in behind the frost,
/// blurred, then sharpens and settles to full size as the
/// frost clears. The veil (system background plus a whisper
/// of dimming, so it adapts to both themes) peaks at the
/// midpoint, covering the exchange: the outgoing sharp layer
/// (its title) is gone before the incoming sharp layer (its
/// title) starts, and neither page ever ends at a hard edge
/// against bare background. Direction reads in the incoming
/// page's settle: swiping left it comes from the right
/// slightly small and grows back to rest; swiping right it
/// comes from the left slightly large and shrinks back. On
/// native pages the blur is a pre-rendered snapshot crossfaded
/// by opacity; per frame only translation, scale and opacity
/// move — all compositor properties on static textures, never
/// a re-blurred backdrop.
private enum TabSwipeMetrics {
    /// Custom pages only (native pages crossfade to a pre-rendered
    /// blurred snapshot, see `apply`): quantized in coarse steps,
    /// so the live page is re-filtered at most a few times per
    /// swipe instead of at a new radius every frame.
    static let maxBlur: CGFloat = 10
    /// The outgoing page's slight shrink into the frost.
    static let outgoingScale: CGFloat = 0.96
    /// Incoming start scale by direction: left swipe (next tab)
    /// grows back from slightly small, right swipe (previous
    /// tab) shrinks back from slightly large.
    static let incomingScaleForward: CGFloat = 0.965
    static let incomingScaleBackward: CGFloat = 1.03
    /// Fraction of the finger's travel the outgoing page drifts;
    /// the rest of the follow is the frost progress itself.
    static let outgoingParallax: CGFloat = 0.35
    /// How far toward its own side the incoming page starts.
    static let incomingTravel: CGFloat = 64

    static func quantized(_ value: CGFloat, step: CGFloat) -> CGFloat {
        (value / step).rounded() * step
    }

    /// Smoothstep of `progress` between `from` and `to`.
    static func ramp(_ progress: CGFloat, from: CGFloat, to: CGFloat) -> CGFloat {
        guard to > from else { return progress >= to ? 1 : 0 }
        let t = min(max((progress - from) / (to - from), 0), 1)
        return t * t * (3 - 2 * t)
    }

    /// Visual progress for the frost exchange. Raw progress is
    /// finger travel over a full page width, so a normal swipe
    /// (a quarter to a third of the width) left both pages
    /// ghosting over each other at quarter-frost, and the
    /// settle spring then had to traverse the remaining
    /// progress slowly before the incoming page sharpened —
    /// the sluggish, washed-out feel. Easing the exchange
    /// ahead of the finger (1.5x at first, settling to 0.5x)
    /// completes most of it within a natural swipe while
    /// staying fully reversible mid-drag. Scale/offset clamp
    /// progress to 0…1 so the settle never draws past rest.
    static func eased(_ progress: CGFloat) -> CGFloat {
        let t = min(max(progress, 0), 1)
        return t * (1.5 - 0.5 * t)
    }

    /// Frost strength 0…1: nothing at either rest, peaking as
    /// the pages exchange underneath it.
    static func frost(_ progress: CGFloat) -> CGFloat {
        sin(eased(progress) * .pi)
    }

    /// Veil alphas at the frost peak: the system background
    /// (white in light mode, black in dark, so the background
    /// colour hands over with the pages) plus a slight dimming
    /// pressing the outgoing page down in either theme.
    static func veilAlpha(_ progress: CGFloat) -> CGFloat {
        // Middle of the exchange the frost is full: a strong
        // system-background wash (white in light, black in
        // dark) covers the hand-over so neither page's text
        // ghosts through; gone at both rests.
        frost(progress) * 0.5
    }

    static func dimAlpha(_ progress: CGFloat) -> CGFloat {
        frost(progress) * 0.10
    }

    // Layer alphas, sequenced so text never ghosts: the
    // outgoing sharp layer (its title) is gone by 0.38 and
    // its blurred twin by 0.58; only then does the incoming
    // sharp layer start (0.62). Between them the frost veil
    // is at full strength, covering the hand-over — the dip
    // in page presence reads as frosted glass, never as two
    // titles overlapping or bare background.
    static func outgoingSharpAlpha(_ progress: CGFloat) -> CGFloat {
        1 - ramp(eased(progress), from: 0, to: 0.38)
    }

    /// The blurred twin sits under its sharp layer, so it can
    /// reach full presence almost at once: crossfading the
    /// sharp layer out then mixes sharp -> frosted at constant
    /// total presence instead of dipping toward the background.
    static func outgoingBlurredAlpha(_ progress: CGFloat) -> CGFloat {
        ramp(eased(progress), from: 0, to: 0.08)
            * (1 - ramp(eased(progress), from: 0.38, to: 0.58))
    }

    /// Custom pages have one live layer instead of sharp/blurred
    /// twins: its blur (below) takes the title away on the same
    /// schedule, and its total fade matches the blurred twin's.
    static func outgoingAlpha(_ progress: CGFloat) -> CGFloat {
        1 - ramp(eased(progress), from: 0.38, to: 0.58)
    }

    static func incomingBlurredAlpha(_ progress: CGFloat) -> CGFloat {
        ramp(eased(progress), from: 0.48, to: 0.68)
    }

    static func incomingSharpAlpha(_ progress: CGFloat) -> CGFloat {
        ramp(eased(progress), from: 0.62, to: 1)
    }

    /// The incoming page's total presence, for the custom live
    /// page and the native real-page fallback before its
    /// snapshot lands: rises behind the full frost only after
    /// the outgoing page has gone, so capture landing swaps
    /// it for its blurred twin at matching presence.
    static func incomingAlpha(_ progress: CGFloat) -> CGFloat {
        incomingBlurredAlpha(progress)
    }

    /// Blur amount 0…1 for each side (custom pages), on the
    /// sharp layers' schedule above.
    static func outgoingBlur(_ progress: CGFloat) -> CGFloat {
        ramp(eased(progress), from: 0, to: 0.38)
    }

    static func incomingBlur(_ progress: CGFloat) -> CGFloat {
        1 - ramp(eased(progress), from: 0.62, to: 1)
    }

    /// Reduce Motion: a plain opacity crossfade — no blur, no
    /// scale, no parallax, no veil, and the settle spring is
    /// critically damped so there is no overshoot either.
    static func outgoingReducedAlpha(_ progress: CGFloat) -> CGFloat {
        1 - ramp(progress, from: 0.1, to: 0.45)
    }

    static func incomingReducedAlpha(_ progress: CGFloat) -> CGFloat {
        ramp(progress, from: 0.55, to: 0.9)
    }

    static func outgoingScaleValue(_ progress: CGFloat) -> CGFloat {
        1 - (1 - outgoingScale) * ramp(eased(progress), from: 0, to: 0.65)
    }

    /// Linear in progress, clamped to 0…1: the scale settles
    /// exactly to rest and never past it — no rebound, even
    /// on a hard fling whose spring velocity is large.
    static func incomingScaleValue(_ progress: CGFloat, direction: Int) -> CGFloat {
        let start = direction > 0 ? incomingScaleForward : incomingScaleBackward
        let t = min(max(progress, 0), 1)
        return start + (1 - start) * t
    }

    /// Incoming offset from centre: starts toward its own side
    /// and settles exactly to 0, clamped so it never crosses
    /// centre and bounces back.
    static func incomingOffsetX(_ progress: CGFloat, direction: Int) -> CGFloat {
        let t = min(max(progress, 0), 1)
        return CGFloat(direction) * incomingTravel * (1 - t)
    }

    /// Outgoing parallax drift, clamped to the same 0…1
    /// progress so a fast settle cannot drag the outgoing
    /// page past its rest drift and rebound.
    static func outgoingOffsetX(_ progress: CGFloat, direction: Int,
                                pageDistance: CGFloat) -> CGFloat {
        let t = min(max(progress, 0), 1)
        return -CGFloat(direction) * pageDistance * t * outgoingParallax
    }
}

/// Hosts the tab-swipe recognizer, observing the player chrome so
/// opening/closing the player (and the mini player's presence,
/// which sets the bottom exclusion band) reaches the recognizer
/// without re-rendering the window (see `tabInterface`).
private struct TabSwipeHost: View {
    @ObservedObject private var chrome = PlayerChromeState.shared
    let baseEnabled: Bool
    let usesNativePages: Bool
    let reduceMotion: Bool
    let onPreview: (Int) -> Bool
    let onDrag: (CGFloat, Int) -> Void
    let onFinish: (Bool) -> Void

    var body: some View {
        TabSwipeGestureView(
            isEnabled: baseEnabled && !chrome.showNowPlaying,
            usesNativePages: usesNativePages,
            reduceMotion: reduceMotion,
            hasMiniPlayer: chrome.hasCurrentTrack,
            onPreview: onPreview,
            onDrag: onDrag,
            onFinish: onFinish
        )
    }
}

/// A blank-area tab swipe preview in flight (see `IOSMainWindow`).
private struct TabSwipePreview {
    let from: IOSTab
    var to: IOSTab?
    let generation: Int
}

/// Drag offset for the custom (pre-iOS 26) tab pages, observed only
/// by `TabSwipePageEffect` so a finger drag never re-evaluates the
/// whole window.
private final class TabSwipeDragModel: ObservableObject {
    @Published var offset: CGFloat = 0
    /// +1 toward the next tab, -1 toward the previous, 0 at rest.
    @Published var direction: Int = 0
}

/// The frosted-glass veil on custom (pre-iOS 26) pages: a
/// full-frame wash of system background plus a whisper of
/// dimming over both stacked pages, peaking mid-swipe as they
/// exchange underneath it and gone at both rests, matching
/// the native pages' veil overlay. Full-frame, so it has no
/// edge of its own; the system background adapts to either
/// theme. Observes only the drag model, so a swipe never
/// re-evaluates the pages for it. Sits inside the page stack,
/// under the tab bar and mini player.
private struct TabSwipeFrostVeil: View {
    @ObservedObject var model: TabSwipeDragModel
    let pagerTab: IOSTab
    let width: CGFloat
    let reduceMotion: Bool

    var body: some View {
        // No veil at the edge tabs, where there is no page to
        // exchange with and the current page only rubber-bands.
        let tabs: [IOSTab] = [.home, .explore, .search]
        let hasTarget = tabs.firstIndex(of: pagerTab).map {
            tabs.indices.contains($0 + model.direction)
        } ?? false
        let progress = (model.direction != 0 && hasTarget && width > 0)
            ? -model.offset * CGFloat(model.direction) / width : 0
        ZStack {
            Color(uiColor: .systemBackground)
                .opacity(reduceMotion ? 0
                         : Double(TabSwipeMetrics.veilAlpha(progress)))
                .allowsHitTesting(false)
            Color.black
                .opacity(reduceMotion ? 0
                         : Double(TabSwipeMetrics.dimAlpha(progress)))
                .allowsHitTesting(false)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}

/// Custom tab pages following a blank-area swipe as a frosted
/// crossfade (see `TabSwipeMetrics`): the current page stays
/// stacked over the adjacent one, blurring, shrinking a touch
/// and drifting a parallax fraction of the finger's travel
/// before fading out under the veil, while the adjacent page
/// is present behind it, blurred, then sharpens and settles
/// to full size. At rest this is exactly the old
/// offset/opacity/z-index arrangement, and at the edge tabs
/// (no target) the current page rubber-bands whole.
private struct TabSwipePageEffect: ViewModifier {
    @ObservedObject var model: TabSwipeDragModel
    let tab: IOSTab
    let pagerTab: IOSTab
    let leavingTab: IOSTab?
    let width: CGFloat
    let side: CGFloat
    let glideOffset: CGFloat
    let reduceMotion: Bool

    func body(content: Content) -> some View {
        let tabs: [IOSTab] = [.home, .explore, .search]
        let target = tabs.firstIndex(of: pagerTab).flatMap { index in
            tabs.indices.contains(index + model.direction)
                ? tabs[index + model.direction] : nil
        }
        let isCurrent = tab == pagerTab
        let isTarget = model.direction != 0 && tab == target
        let isOnScreen = isCurrent || leavingTab == tab
        // Signed travel toward the target over one page width:
        // follows the finger; visual channels clamp it to
        // 0…1, so the settle never draws past rest.
        let progress = (model.direction != 0 && width > 0)
            ? -model.offset * CGFloat(model.direction) / width : 0
        let moving = model.direction != 0 && target != nil
            && (isCurrent || isTarget)
        let offset: CGFloat = model.direction == 0
            ? (isCurrent ? glideOffset : side * width)
            : target == nil
            ? (isCurrent ? model.offset : side * width)
            : isCurrent
            ? (reduceMotion ? 0
               : TabSwipeMetrics.outgoingOffsetX(
                    progress, direction: model.direction,
                    pageDistance: width))
            : isTarget
            ? (reduceMotion ? 0
               : TabSwipeMetrics.incomingOffsetX(progress, direction: model.direction))
            : side * width
        let scale: CGFloat = (reduceMotion || !moving) ? 1
            : isCurrent ? TabSwipeMetrics.outgoingScaleValue(progress)
            : TabSwipeMetrics.incomingScaleValue(progress, direction: model.direction)
        let blur: CGFloat = (reduceMotion || !moving) ? 0
            : TabSwipeMetrics.quantized(
                (isCurrent ? TabSwipeMetrics.outgoingBlur(progress)
                           : TabSwipeMetrics.incomingBlur(progress))
                    * TabSwipeMetrics.maxBlur, step: 2)
        // Sequenced sharpness, overlapping presence (see
        // `TabSwipeMetrics`): the old title blurs away before
        // the new one sharpens, and the new page is fully
        // present behind the frost before the old one fades.
        let opacity: Double = model.direction == 0
            ? (isOnScreen ? 1 : 0)
            : target == nil ? (isCurrent ? 1 : 0)
            : isCurrent
            ? Double(reduceMotion
                     ? TabSwipeMetrics.outgoingReducedAlpha(progress)
                     : TabSwipeMetrics.outgoingAlpha(progress))
            : isTarget
            ? Double(reduceMotion
                     ? TabSwipeMetrics.incomingReducedAlpha(progress)
                     : TabSwipeMetrics.incomingAlpha(progress))
            : 0
        content
            .blur(radius: blur)
            // A tab passing behind the two in motion stays out of
            // sight without group-opacity fading.
            .opacity(opacity)
            .scaleEffect(scale)
            .offset(x: offset)
            .zIndex(isCurrent ? 1 : 0)
    }
}

/// Blank-area horizontal swipe between the 推荐/探索/搜索 root pages,
/// as a frosted-glass crossfade (see `TabSwipeMetrics`): the
/// outgoing page blurs into frost, shrinks a touch and dims
/// under a veil that peaks mid-swipe, while the incoming page
/// fades in behind the frost and sharpens as it settles to
/// full size — no gap, no hard edge, no background strip
/// between them. On release a critically damped spring
/// (release velocity carried) snaps the new page home or
/// returns the old one. Grabbing mid-settle takes over from
/// the visual position.
///
/// Gesture isolation, and why the old version failed outright and
/// mis-tapped the daily cards:
/// - The old recognizer was a passive window pan gated on the hit
///   view descending from an assumed `superview.superview`
///   container, and classified "interactive" by walking ancestors
///   up to that container — counting every scroll view on the way.
///   On the native tab pages that walk reaches container scroll
///   views above the page itself, so blank touches were rejected
///   as interactive (or never received at all): the swipe was dead.
/// - It also never cancelled touches (`cancelsTouchesInView =
///   false`) and rejected card touches up front, so nothing ever
///   cancelled a card's press: a left swipe starting on a 250pt
///   daily/radio card released still inside the card and the
///   button fired — near-100% at the featured row, whose cards are
///   wide enough that a shelf swipe ends inside them.
///
/// Now a direction-locking pan stays `.possible` until travel is
/// clearly horizontal, then recognizes and drives the tab swipe
/// — but only for touches that start on a blank area. A touch
/// starting on a shelf/card/control is not received at all
/// (`shouldReceive` returns false), so the shelf, the card and
/// SwiftUI's own gesture recognizers behave exactly as they did
/// before this recognizer existed. Receiving those touches just
/// to suppress the tap — even with `cancelsTouchesInView`
/// dynamically off — still froze the home shelves on device:
/// once this window pan recognized, every non-simultaneous
/// recognizer in the touch failed, and the shelf never scrolled.
/// Tap suppression where it is actually needed (the wide daily/
/// radio cards, whose swipe can release still inside the card)
/// is local to those cards (`CardTapDragGuard`); every other
/// shelf card relies on the shelf's own scrolling cancelling
/// its press, as in the original app. Classification is by
/// actual scroll/control ancestors only: counting ancestor
/// gestures/traits in SwiftUI's flattened tree made section
/// gaps "interactive" and left the home page with no blank area
/// at all. Taps, vertical scrolls, long presses and diagonals
/// never recognize the pan. Drag-owning controls (sliders,
/// switches, segmented controls, text inputs) are rejected up
/// front so their own drags are never disturbed.
///
/// On iOS 26 the adjacent page is the real native page: the
/// selection previews it under a snapshot of the outgoing page
/// (entry side effects deferred to commit by `IOSMainWindow`).
/// Before iOS 26 every page stays mounted and the real pages move
/// (`TabSwipePageEffect`).
private struct TabSwipeGestureView: UIViewRepresentable {
    var isEnabled: Bool
    var usesNativePages: Bool
    var reduceMotion: Bool
    /// Whether the mini player sits above the tab bar; the bottom
    /// chrome dead zone is measured from the window's safe area
    /// plus the floating-chrome heights, not hardcoded.
    var hasMiniPlayer: Bool
    /// Begins/retargets the preview; returns whether a target page
    /// exists in that direction (edge tabs rubber-band).
    var onPreview: (Int) -> Bool
    /// Custom pages only: drag offset + direction per frame.
    var onDrag: (CGFloat, Int) -> Void
    var onFinish: (Bool) -> Void

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeUIView(context: Context) -> HostView {
        let view = HostView()
        view.isUserInteractionEnabled = false
        view.backgroundColor = .clear
        let coordinator = context.coordinator
        view.onWindowChange = { window in
            coordinator.attach(to: window)
        }
        return view
    }

    func updateUIView(_ view: HostView, context: Context) {
        let coordinator = context.coordinator
        coordinator.isEnabled = isEnabled
        coordinator.usesNativePages = usesNativePages
        coordinator.reduceMotion = reduceMotion
        coordinator.hasMiniPlayer = hasMiniPlayer
        coordinator.onPreview = onPreview
        coordinator.onDrag = onDrag
        coordinator.onFinish = onFinish
        coordinator.attach(to: view.window)
        // Disabling can finish a settle, whose `onFinish` mutates
        // SwiftUI state: never do that synchronously inside a view
        // update (opening the player or rotating mid-settle lands
        // here). Defer it a turn; re-enabling before that turn
        // cancels the deferral.
        if isEnabled {
            coordinator.cancelScheduledDisable()
        } else {
            coordinator.scheduleDisable()
        }
    }

    static func dismantleUIView(_ view: HostView, coordinator: Coordinator) {
        coordinator.detach()
    }

    final class HostView: UIView {
        var onWindowChange: ((UIWindow?) -> Void)?
        override func didMoveToWindow() {
            super.didMoveToWindow()
            onWindowChange?(window)
        }
    }

    /// What a touch starting here may do once it locks horizontal.
    private enum TouchKind {
        /// Blank page area: drive the tab swipe.
        case blank
        /// Card/row/shelf/control: the pan does not receive the
        /// touch at all, so its own horizontal function (shelf
        /// scrolling) and tap behave exactly as without the pan.
        case interactive
        /// Chrome, edges, drag-owning controls, presented content:
        /// never receive the touch.
        case reject
    }

    final class Coordinator: NSObject, UIGestureRecognizerDelegate {
        var isEnabled = false
        var usesNativePages = false
        var reduceMotion = false
        var hasMiniPlayer = false
        var onPreview: ((Int) -> Bool)?
        var onDrag: ((CGFloat, Int) -> Void)?
        var onFinish: ((Bool) -> Void)?

        private var recognizer: TabSwipeHorizontalPan?
        /// Bumped on every disable, however brief: a touch received
        /// before it must never lock afterwards, even if the
        /// recognizer was re-enabled while the finger was still
        /// down (player opened and closed under one touch).
        private var disableEpoch = 0
        private var pendingEpoch = 0

        private enum Phase { case idle, dragging, settling(commit: Bool) }
        private var phase: Phase = .idle
        /// Preview direction: +1 next tab, -1 previous, 0 none yet.
        private var direction = 0
        private var hasTarget = false
        private var dragBaseOffset: CGFloat = 0
        private var dragBaseTranslation = CGPoint.zero
        private var currentOffset: CGFloat = 0
        private var startWidth: CGFloat = 0

        /// One page of signed travel; the pages stack, so
        /// there is no gap in the distance any more.
        private var pageDistance: CGFloat { startWidth }

        // Native-page preview overlays.
        private weak var pageContainer: UIView?
        private var snapshot: UIView?
        /// Full-frame frosted veil over both pages (system
        /// background wash plus a slight dimming), peaking
        /// mid-swipe as they exchange underneath it. Static
        /// solid layers inside the page container's host, so
        /// the tab bar and mini player above that host are
        /// never veiled; per frame only their alpha moves.
        private var frostVeil: UIView?
        private var frostDim: UIView?
        /// Set when a settle finishes: overlays stay one turn so a
        /// cancel switch-back never flashes the previewed page, and
        /// the next preview must recapture rather than reuse them.
        private var overlaysStale = false
        private var cleanupGeneration = 0
        /// Pre-rendered blurred twins of the outgoing/incoming
        /// snapshots (see `blurredImageView(of:)`): static textures
        /// crossfaded by opacity, never re-blurred per frame.
        private var outgoingBlurred: UIImageView?
        private var incomingSnapshot: UIView?
        private var incomingBlurred: UIImageView?
        /// Direction the incoming snapshot was captured for; a
        /// reversal invalidates it and recaptures the other side.
        private var incomingDirection = 0
        private var incomingCaptureGeneration = 0
        /// Opaque cover over the real incoming page for the one
        /// synchronous capture turn (see
        /// `scheduleIncomingCapture`): the page must be reset to
        /// rest/alpha 1 to be photographed, and the cover keeps
        /// that reset from ever presenting as the new page
        /// snapping home. Nil outside that turn; removed by
        /// `removeIncoming` on every teardown path regardless.
        private var captureCover: UIView?
        /// The previous incoming pair, crossfading out over its
        /// recaptured replacement (see `recaptureIncoming`).
        /// `apply` keeps its transform following the finger while
        /// the fade runs; removed by the fade, the settle, or any
        /// teardown, whichever comes first.
        private var fadingIncomingSnapshot: UIView?
        private var fadingIncomingBlurred: UIImageView?
        /// The fading pair's alphas when its fade began, so
        /// `apply` can scale the new pair by the fade's remaining
        /// fraction and total presence stays constant.
        private var fadingStartSharpAlpha: CGFloat = 0
        private var fadingStartBlurredAlpha: CGFloat = 0
        /// Recapture bookkeeping: a generation so a debounced
        /// recapture never fires into a later preview, a count cap
        /// and a last-fire time so content arriving in a stream
        /// cannot make a held swipe re-photograph (a forced
        /// full-page layout) over and over.
        private var recaptureGeneration = 0
        private var recaptureCount = 0
        private var lastRecaptureAt: CFTimeInterval = 0

        // Settle spring, integrated per display frame so a grab
        // mid-settle takes over the exact visual offset/velocity.
        private var displayLink: CADisplayLink?
        private var disableScheduled = false
        private var disableGeneration = 0
        private var settleTarget: CGFloat = 0
        private var settleVelocity: CGFloat = 0
        private var lastTick: CFTimeInterval = 0

        override init() {
            super.init()
            // Generic "the incoming page gained content" signal
            // (posted by whichever page filled in — the
            // coordinator never reads that page's model): the
            // incoming snapshot is a still photograph, so content
            // landing mid-swipe is invisible until the settle
            // reveals the real page. Re-photograph it instead.
            NotificationCenter.default.addObserver(
                self, selector: #selector(incomingContentDidChange),
                name: .incomingPageContentChanged, object: nil)
        }

        deinit {
            NotificationCenter.default.removeObserver(self)
        }

        func attach(to window: UIWindow?) {
            guard let window else {
                // Left the window hierarchy: the recognizer must
                // not stay on the old window and a drag/settle in
                // flight must finish its preview instead of
                // stranding the phase (and the preview state).
                teardown()
                return
            }
            if let recognizer {
                if recognizer.view === window { return }
                // Window changed mid-flight: same teardown, then
                // a fresh recognizer on the new window.
                teardown()
            }
            let pan = TabSwipeHorizontalPan(target: self, action: #selector(handlePan(_:)))
            pan.delegate = self
            pan.minimumNumberOfTouches = 1
            pan.maximumNumberOfTouches = 1
            // Only blank-area touches are ever received (see
            // `shouldReceive`), so recognizing — only once travel
            // is clearly horizontal — always cancels the press
            // and the page's vertical scroller underneath as the
            // pages take over. Shelf/card touches never reach
            // this recognizer, so nothing here can freeze a shelf
            // or fail SwiftUI's own recognizers. Touches are
            // never delayed, so taps and press feedback are
            // immediate.
            pan.cancelsTouchesInView = true
            pan.delaysTouchesBegan = false
            pan.delaysTouchesEnded = false
            recognizer = pan
            window.addGestureRecognizer(pan)
        }

        func detach() {
            teardown()
        }

        /// Removes the recognizer and overlays and resolves any
        /// preview in flight exactly once, a turn later so no
        /// SwiftUI state mutates inside a view update or dismantle.
        /// The finish closure is captured strongly: the coordinator
        /// may be gone by that turn, the preview state is not.
        private func teardown() {
            disableGeneration += 1
            disableScheduled = false
            if let recognizer { recognizer.view?.removeGestureRecognizer(recognizer) }
            recognizer = nil
            stopSettle()
            cleanupOverlays()
            direction = 0
            hasTarget = false
            currentOffset = 0
            let finish = onFinish
            switch phase {
            case .dragging:
                phase = .idle
                DispatchQueue.main.async { finish?(false) }
            case .settling(let commit):
                phase = .idle
                DispatchQueue.main.async { finish?(commit) }
            case .idle:
                break
            }
        }

        /// Disabled mid-flight (landscape, player), deferred out
        /// of the view update that noticed it (see `updateUIView`).
        /// A drag returns to its page; a committed settle lands.
        func scheduleDisable() {
            disableEpoch += 1
            switch phase {
            case .idle:
                return
            case .dragging, .settling:
                break
            }
            guard !disableScheduled else { return }
            disableScheduled = true
            disableGeneration += 1
            let generation = disableGeneration
            DispatchQueue.main.async { [weak self] in
                guard let self, generation == disableGeneration, !isEnabled else { return }
                disable()
            }
        }

        func cancelScheduledDisable() {
            disableGeneration += 1
            disableScheduled = false
        }

        private func disable() {
            disableScheduled = false
            switch phase {
            case .dragging:
                // Not yet committed: return to the original page
                // rather than switching tabs under the player or
                // in landscape.
                beginSettle(commit: false, velocity: 0)
            case .settling(let commit):
                finishSettle(commit: commit)
            case .idle:
                break
            }
        }

        // MARK: Touch classification

        func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer,
                               shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool {
            // Nothing runs alongside a blank-area tab swipe: the
            // page's vertical scroller, tap/long-press and
            // SwiftUI's own recognizers all fail once this pan
            // locks horizontal, so the pages never drag under a
            // scroll or end as a tap. (Shelf touches are never
            // received, so no shelf recognizer is ever failed by
            // this.) A long press that already recognized
            // (context menu) conversely keeps this pan from
            // beginning at all.
            return false
        }

        func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer,
                               shouldReceive touch: UITouch) -> Bool {
            // Single finger only: a second touch must not re-seed
            // the pan's start point and jump the swipe / reset
            // its stillness clock.
            guard gestureRecognizer.numberOfTouches == 0,
                  isEnabled, let hit = touch.view, let window = hit.window,
                  !Self.hasVisiblePresentedContent(in: window) else { return false }
            // Self-heal a phase whose touch ended without the
            // handler running (system interruption paths that
            // never deliver ended/cancelled to a recognizer that
            // had already recognized): a stuck `.dragging`
            // rejected every later touch here, which reads as
            // "swiping is completely dead" until relaunch. A new
            // touch arriving while the recognizer tracks none
            // proves the old touch is gone.
            if case .dragging = phase { cancelDrag() }
            // A drag is already driving the pages; no second
            // touch may join it.
            if case .dragging = phase { return false }
            let point = touch.location(in: window)
            let bounds = window.bounds
            // Top/bottom chrome (status bar, tab bar, mini
            // player) keeps every touch; classification decides
            // the rest. Measured from the window's safe area and
            // the floating-chrome heights so other devices and
            // chrome changes do not strand a hardcoded band.
            let chrome = Theme.Layout.FloatingChrome.self
            let bottomChrome = window.safeAreaInsets.bottom + chrome.bottomMargin
                + chrome.tabBarHeight
                + (hasMiniPlayer ? chrome.barSpacing + chrome.miniPlayerHeight : 0)
            guard point.y >= window.safeAreaInsets.top,
                  point.y <= bounds.height - bottomChrome
            else { return false }
            // Blank areas only, and never the screen edges, which
            // belong to the system back/forward gestures. A touch
            // on a shelf/card/control is not received at all: the
            // shelf scrolls and the card taps exactly as they did
            // before this recognizer existed (see the type
            // comment). While settling, a blank touch grabs the
            // pages mid-spring; anything else leaves them be.
            guard classify(hit, window: window) == .blank else { return false }
            let leadingEdge = window.safeAreaInsets.left + 20
            let trailingEdge = bounds.width - window.safeAreaInsets.right - 20
            guard point.x >= leadingEdge, point.x <= trailingEdge else { return false }
            pendingEpoch = disableEpoch
            return true
        }

        /// Any sheet/alert/menu/popover currently presented
        /// anywhere in the window's controller tree, or in a
        /// window above ours. The old check read only the root
        /// controller and required the presented view to be
        /// visible in this window, which missed presentations
        /// owned by child (tab/navigation/hosting) controllers,
        /// alerts/menus living in their own window, and sheets
        /// still animating in (view not yet in the window or
        /// fading from alpha 0) — a swipe on the exposed page
        /// beside them switched tabs underneath.
        private static func hasVisiblePresentedContent(in window: UIWindow) -> Bool {
            var stack: [UIViewController] = []
            if let root = window.rootViewController { stack.append(root) }
            var visited = 0
            while let controller = stack.popLast(), visited < 256 {
                visited += 1
                if let presented = controller.presentedViewController {
                    let visibleInWindow = presented.viewIfLoaded.map {
                        $0.window === window && !$0.isHidden && $0.alpha > 0.01
                    } ?? false
                    // Visible, or still animating in. A presented
                    // controller whose view is not in this window
                    // and is not being presented (dismissed but
                    // retained, or covered by another presentation
                    // the walk reaches separately) must not block
                    // swiping for good.
                    if visibleInWindow || presented.isBeingPresented {
                        return true
                    }
                    stack.append(presented)
                }
                stack.append(contentsOf: controller.children)
            }
            // Menus, alerts and popovers can live in their own
            // window above ours; touches there never reach this
            // recognizer, but the exposed page beside them must
            // not swipe underneath. Keyboard/status-bar windows
            // are not presented content.
            for scene in UIApplication.shared.connectedScenes
                .compactMap({ $0 as? UIWindowScene })
            where scene.activationState == .foregroundActive {
                for other in scene.windows
                where other !== window && !other.isHidden && other.alpha > 0.01
                    && other.windowLevel > .normal && other.rootViewController != nil {
                    let name = String(describing: type(of: other))
                    if name.contains("Keyboard") || name.contains("TextEffects")
                        || name.contains("StatusBar") {
                        continue
                    }
                    return true
                }
            }
            return false
        }

        /// Blank vs interactive, decided by the actual scroll /
        /// control ancestors of the hit view — and nothing else.
        ///
        /// The previous version also counted tap/long-press
        /// recognizers, context-menu interactions and button/link
        /// accessibility traits on every ancestor up to the first
        /// scroller. In SwiftUI's flattened view tree those live
        /// on section-sized hosting views, so the blank gaps
        /// inside a section (between header and shelf, between
        /// sections) inherited the section's gestures/traits and
        /// classified interactive: on the home page, where
        /// sections cover nearly everything, there was effectively
        /// no blank area left and the tab swipe was dead. A card
        /// or row that matters sits in a shelf/panel (interactive
        /// via that scroller) or is a real UIKit control/cell;
        /// a standalone SwiftUI button/header the swipe starts on
        /// is treated as blank, and its tap is cancelled when the
        /// pan locks horizontal, so it cannot mis-fire either.
        /// Long presses are protected by the pan's stillness
        /// failure, not by classification.
        private func classify(_ hit: UIView, window: UIWindow) -> TouchKind {
            // A precise hit on a small UIKit-backed control view
            // (not a SwiftUI hosting container, whose gestures and
            // traits aggregate a whole section) is interactive.
            let hitClass = String(describing: type(of: hit))
            if !(hit is UIScrollView), !(hit is UIControl),
               !hitClass.contains("Hosting"),
               Self.isRowSized(hit, window: window) {
                if hit.accessibilityTraits.contains(.adjustable) {
                    return .reject
                }
                if hit.accessibilityTraits.contains(.button)
                    || hit.accessibilityTraits.contains(.link)
                    || Self.hasTapLikeGesture(hit, window: window) {
                    return .interactive
                }
            }
            var view: UIView? = hit
            while let current = view, !(current is UIWindow) {
                if current is UITabBar || current is UINavigationBar {
                    return .reject
                }
                // Menu/popover containers are presented content,
                // not page, even when the presented check above
                // could not see their controller.
                let className = String(describing: type(of: current))
                if className.contains("ContextMenu") || className.contains("UIMenu")
                    || className.contains("Popover") {
                    return .reject
                }
                // Text inputs own their drags (cursor, selection).
                if current is UITextField || current is UITextView {
                    return .reject
                }
                if let control = current as? UIControl {
                    // Drag-owning controls keep their drags whole.
                    if control is UISlider || control is UISwitch
                        || control is UISegmentedControl || control is UIStepper
                        || control is UIDatePicker || control is UIPageControl {
                        return .reject
                    }
                    return .interactive
                }
                if current is UITableViewCell || current is UICollectionViewCell {
                    return .interactive
                }
                if let scroll = current as? UIScrollView {
                    let fullPage = scroll.bounds.width >= window.bounds.width - 2
                        && scroll.bounds.height >= window.bounds.height * 0.8
                    let widthOverflow = scroll.contentSize.width - scroll.bounds.width
                    let heightOverflow = scroll.contentSize.height - scroll.bounds.height
                    if fullPage {
                        // The page's own vertical scroller: blank,
                        // and the walk stops here — above it sit
                        // the navigation/tab containers, whose
                        // scrollers/traits say nothing about this
                        // touch. A full-page horizontal scroller is
                        // blank only when it is the tab container
                        // above the page; a full-screen horizontal
                        // container inside the page (paging module)
                        // owns its swipe like any shelf.
                        let horizontal = scroll.alwaysBounceHorizontal
                            && !scroll.alwaysBounceVertical
                            && widthOverflow > heightOverflow
                        return horizontal && !Self.isTabContainer(scroll)
                            ? .interactive : .blank
                    }
                    // Nested scroller. Only a clearly vertical one
                    // (vertical bounce, no horizontal bounce, no
                    // horizontal-dominant overflow) is a panel the
                    // walk may pass through — it may sit inside a
                    // horizontal shelf that owns the swipe, or on
                    // the page, where blank stands. Everything
                    // else is a shelf/panel and owns its horizontal
                    // swipe. The one exception is a scroller that
                    // cannot move horizontally at all (below): a
                    // shelf whose content fits does not overflow
                    // and, with automatic bounce behaviour, may
                    // not declare `alwaysBounceHorizontal` either.
                    let verticalPanel = scroll.alwaysBounceVertical
                        && !scroll.alwaysBounceHorizontal
                        && heightOverflow >= widthOverflow
                    // A nested scroller that cannot move
                    // horizontally at all (no overflow, no
                    // horizontal bounce) owns no swipe: pass
                    // through it, or a fitted shelf/panel was a
                    // dead band where neither the shelf nor the
                    // page switch moved.
                    let canScrollHorizontally = scroll.alwaysBounceHorizontal
                        || widthOverflow > 1
                    if canScrollHorizontally, !verticalPanel {
                        return .interactive
                    }
                }
                view = current.superview
            }
            return .blank
        }

        /// Whether a full-page horizontal scroller is the native
        /// tab container rather than page content: walking up, a
        /// tab bar sibling marks the tab controller, a navigation
        /// bar sibling marks a navigation stack inside a page —
        /// whichever is met first decides.
        private static func isTabContainer(_ scroll: UIScrollView) -> Bool {
            var view: UIView? = scroll.superview
            var depth = 0
            while let current = view, !(current is UIWindow), depth < 12 {
                depth += 1
                if current.subviews.contains(where: { $0 is UITabBar }) {
                    return true
                }
                if current.subviews.contains(where: { $0 is UINavigationBar }) {
                    return false
                }
                view = current.superview
            }
            return false
        }

        /// Row-sized: full-width rows are short, cards are
        /// narrow; a page-sized container spans both.
        private static func isRowSized(_ view: UIView, window: UIWindow) -> Bool {
            view.bounds.width < window.bounds.width - 2
                || view.bounds.height < window.bounds.height * 0.5
        }

        private static func hasTapLikeGesture(_ view: UIView, window: UIWindow) -> Bool {
            guard isRowSized(view, window: window) else { return false }
            if let recognizers = view.gestureRecognizers {
                for recognizer in recognizers where recognizer.isEnabled {
                    if recognizer is UITapGestureRecognizer
                        || recognizer is UILongPressGestureRecognizer {
                        return true
                    }
                    let name = String(describing: type(of: recognizer))
                    if name.contains("Tap") || name.contains("LongPress")
                        || name.contains("ContextMenu") {
                        return true
                    }
                }
            }
            // Drag interactions own their drag. Context menus do
            // not count: the pan fails on a still hold, so a
            // long press still opens its menu, and counting the
            // interaction made whole header rows interactive.
            return view.interactions.contains { interaction in
                String(describing: type(of: interaction)).contains("Drag")
            }
        }

        // MARK: Pan handling

        @objc private func handlePan(_ gesture: UIPanGestureRecognizer) {
            guard let pan = gesture as? TabSwipeHorizontalPan,
                  let view = pan.view as? UIWindow else { return }
            let translation = pan.translationFromStart
            switch pan.state {
            case .began:
                // Disabled after this touch landed (player opened,
                // rotation), even if already re-enabled: never
                // start driving the pages from it. The deferred
                // disable resolves any settle.
                guard isEnabled, pendingEpoch == disableEpoch else { return }
                // The pan only begins on clear horizontal travel
                // from a blank area, and recognizing has already
                // cancelled the press underneath (see `attach`).
                startWidth = view.bounds.width
                if case .settling = phase {
                    // Take over the settle from its visual position,
                    // with no jump: travel is measured from here.
                    stopSettle()
                    phase = .dragging
                    dragBaseOffset = currentOffset
                    dragBaseTranslation = translation
                } else {
                    phase = .dragging
                    direction = translation.x < 0 ? 1 : -1
                    hasTarget = false
                    currentOffset = 0
                    dragBaseOffset = 0
                    // Report travel from just past the lock so the
                    // page does not jump by the pre-lock distance,
                    // yet stays close under the finger.
                    dragBaseTranslation = CGPoint(
                        x: translation.x + CGFloat(direction) * 6,
                        y: translation.y)
                    beginPreview(direction)
                    dragChanged(translation)
                }
            case .changed:
                // Frozen while disabled; the deferred disable
                // returns the page a turn later.
                guard isEnabled, case .dragging = phase else { return }
                guard pan.numberOfTouches == 1,
                      abs(view.bounds.width - startWidth) <= 1 else {
                    cancelDrag()
                    return
                }
                dragChanged(translation)
            case .ended:
                switch phase {
                case .dragging where !isEnabled:
                    beginSettle(commit: false, velocity: 0)
                case .dragging:
                    dragEnded(translation, velocityX: pan.velocityX)
                default:
                    break
                }
            case .cancelled, .failed:
                switch phase {
                case .dragging:
                    // System interruption / second finger: settle to
                    // the nearer page, so a grabbed committed swipe
                    // is not cancelled by the interruption.
                    beginSettle(commit: hasTarget && pageDistance > 0
                                    && abs(currentOffset) > pageDistance * 0.5,
                                velocity: 0)
                default:
                    break
                }
            default:
                break
            }
        }

        private func dragChanged(_ translation: CGPoint) {
            let rawDx = dragBaseOffset + (translation.x - dragBaseTranslation.x)
            let dy = translation.y - dragBaseTranslation.y
            // Curved clearly vertical after locking: hand the page
            // back instead of dragging it sideways under a scroll.
            if abs(dy) > 72, abs(dy) > abs(rawDx) * 0.9 {
                cancelDrag()
                return
            }
            let desired = rawDx < -14 ? 1 : rawDx > 14 ? -1 : direction
            if desired != direction, desired != 0 {
                direction = desired
                beginPreview(direction)
            }
            apply(mappedOffset(rawDx))
        }

        private func dragEnded(_ translation: CGPoint, velocityX: CGFloat) {
            let rawDx = dragBaseOffset + (translation.x - dragBaseTranslation.x)
            let dy = translation.y - dragBaseTranslation.y
            let width = startWidth
            let signMatches = direction > 0 ? rawDx < 0 : rawDx > 0
            let velocityMatches = direction > 0 ? velocityX < 0 : velocityX > 0
            let projected = rawDx + velocityX * 0.22
            let commits = hasTarget && signMatches
                && abs(dy) <= max(64, abs(rawDx) * 0.9)
                && (abs(projected) > width * 0.30
                    || abs(rawDx) > width * 0.42
                    || (velocityMatches && abs(velocityX) > 650 && abs(rawDx) > 24))
            beginSettle(commit: commits,
                        velocity: hasTarget ? velocityX : velocityX * 0.3)
        }

        private func cancelDrag() {
            guard case .dragging = phase else { return }
            beginSettle(commit: hasTarget && pageDistance > 0
                            && abs(currentOffset) > pageDistance * 0.5,
                        velocity: 0)
        }

        /// Rubber-band mapping: 1:1 toward a target page (soft cap
        /// past one page of travel), resisted at the edge tabs.
        private func mappedOffset(_ rawDx: CGFloat) -> CGFloat {
            guard pageDistance > 0 else { return 0 }
            if hasTarget {
                guard abs(rawDx) > pageDistance else { return rawDx }
                let excess = abs(rawDx) - pageDistance
                return (rawDx < 0 ? -1 : 1)
                    * (pageDistance + 44 * (1 - exp(-excess / 90)))
            }
            return (rawDx < 0 ? -1 : 1) * 56 * (1 - exp(-abs(rawDx) / 70))
        }

        // MARK: Preview + applying offset

        private func beginPreview(_ direction: Int) {
            cleanupGeneration += 1
            if usesNativePages, overlaysStale {
                cleanupOverlays()
            }
            if usesNativePages, snapshot == nil {
                captureSnapshot()
            }
            // A reversal previews the other neighbour: the old
            // incoming snapshot is the wrong page now.
            if usesNativePages, incomingDirection != direction {
                removeIncoming()
                incomingDirection = direction
            }
            // The page showing before the preview switch, so the
            // incoming capture can tell the swap has actually
            // landed instead of photographing this page again.
            let showingBefore = usesNativePages
                ? NativeTabPush.pages()?.controller.selectedViewController
                : nil
            hasTarget = onPreview?(direction) ?? false
            if usesNativePages {
                if hasTarget {
                    insertOverlays()
                    scheduleIncomingCapture(direction, showingBefore: showingBefore)
                    if let pageContainer {
                        NativeTabPush.dropFades(in: pageContainer, depth: 4)
                        DispatchQueue.main.async {
                            NativeTabPush.dropFades(in: pageContainer, depth: 4)
                        }
                    }
                } else {
                    removeOverlays()
                }
            }
        }

        /// The incoming page only exists in the container once
        /// SwiftUI and the native tab view have applied the
        /// preview selection, which can lag `beginPreview` by
        /// several frames (the same lag `NativeTabPush.Prepared`
        /// polls through). Capturing on a fixed two-turn delay
        /// could photograph the outgoing page as the incoming
        /// one, so poll — at frame intervals, not bare runloop
        /// turns, which can spin through any count before
        /// SwiftUI has even applied the selection — until the
        /// selected controller is no longer the one showing
        /// before the switch. If that never lands within the
        /// bounded wait the capture is abandoned rather than
        /// photographing the wrong page: `apply` keeps moving
        /// the real page itself, which is the correct page once
        /// the swap does land, just without the blur crossfade.
        /// Until capture lands `apply` likewise holds the real
        /// page behind the frost at its total alpha (sharp, but
        /// covered by the outgoing page and veil), and if the
        /// swipe settles first the capture is dropped and the
        /// real page is simply revealed.
        private func scheduleIncomingCapture(
            _ direction: Int, showingBefore: UIViewController?
        ) {
            guard incomingSnapshot == nil else { return }
            incomingCaptureGeneration += 1
            let generation = incomingCaptureGeneration
            let beforeID = showingBefore.map(ObjectIdentifier.init)
            func check(waited: Int) {
                DispatchQueue.main.async { [weak self] in
                    guard let self, generation == incomingCaptureGeneration,
                          hasTarget, self.direction == direction,
                          incomingSnapshot == nil, snapshot != nil,
                          let pageContainer,
                          pageContainer.superview != nil else { return }
                    switch phase {
                    case .dragging, .settling: break
                    case .idle: return
                    }
                    let selected = NativeTabPush.pages()?
                        .controller.selectedViewController
                    let swapped = beforeID == nil || selected.map {
                        ObjectIdentifier($0) != beforeID
                            && $0.viewIfLoaded?.isDescendant(of: pageContainer) == true
                    } == true
                    guard swapped else {
                        // ~36 frame intervals ≈ 300ms at 120Hz.
                        if waited < 36 {
                            DispatchQueue.main.asyncAfter(
                                deadline: .now() + 1.0 / 120.0
                            ) { check(waited: waited + 1) }
                        }
                        return
                    }
                    // Photograph the page at rest, fully opaque.
                    // `apply` has been holding the real page
                    // behind the frost at the incoming total
                    // alpha (nearly hidden early on), and a snapshot
                    // taken `afterScreenUpdates: false` in the
                    // same turn as resetting those captures the
                    // last rendered state — the hidden page —
                    // which is exactly the pure-black entering
                    // half seen on device: the sharp layer was
                    // an empty texture and the blurred twin was
                    // its opaque system-background fill. So
                    // cover the page, reset it, and force the
                    // update into the snapshot; the cover (below
                    // the outgoing layers, above the real page)
                    // keeps the forced update from presenting
                    // the new page snapped home, and the
                    // in-flight frame is restored in the same
                    // turn.
                    let cover = UIView(frame: pageContainer.frame)
                    cover.backgroundColor = .systemBackground
                    cover.isUserInteractionEnabled = false
                    captureCover = cover
                    insertOverlays()
                    pageContainer.transform = .identity
                    pageContainer.alpha = 1
                    pageContainer.layoutIfNeeded()
                    incomingSnapshot = pageContainer.snapshotView(afterScreenUpdates: true)
                    incomingSnapshot?.frame = pageContainer.frame
                    incomingSnapshot?.isUserInteractionEnabled = false
                    incomingBlurred = (reduceMotion || incomingSnapshot == nil)
                        ? nil : Self.blurredImageView(of: pageContainer)
                    cover.removeFromSuperview()
                    captureCover = nil
                    insertOverlays()
                    recaptureCount = 0
                    lastRecaptureAt = 0
                    apply(currentOffset)
                }
            }
            check(waited: 0)
        }

        @objc private func incomingContentDidChange() {
            // Posted from view updates on the main thread, but
            // never trust that: hop, then let the guards decide.
            DispatchQueue.main.async { [weak self] in
                self?.scheduleIncomingRecapture()
            }
        }

        /// Whether a recapture may run right now: native pages
        /// only (custom pages move the real page, so new content
        /// simply shows), a target previewed in a direction, its
        /// snapshot already captured, and the swipe still being
        /// dragged or settling onto that page — never settling
        /// back on a cancel, never after the settle landed
        /// (`overlaysStale`), so a cancelled preview is not
        /// flashed and no cover can leak into the next preview.
        private var canRecaptureIncoming: Bool {
            guard usesNativePages, hasTarget, !overlaysStale,
                  direction != 0, incomingSnapshot != nil,
                  snapshot != nil, captureCover == nil,
                  recaptureCount < 6,
                  let pageContainer, pageContainer.superview != nil
            else { return false }
            switch phase {
            case .dragging:
                return true
            case .settling(let commit):
                return commit
            case .idle:
                return false
            }
        }

        /// Coalesces a burst of arrivals (several shelves filling
        /// at once) into one recapture, and spaces recaptures out:
        /// each is a forced full-page layout
        /// (`afterScreenUpdates: true`), which must not chase
        /// every arrival during a held swipe.
        private func scheduleIncomingRecapture() {
            guard canRecaptureIncoming else { return }
            recaptureGeneration += 1
            let generation = recaptureGeneration
            let wait = max(0.3, 0.6 - (CACurrentMediaTime() - lastRecaptureAt))
            DispatchQueue.main.asyncAfter(deadline: .now() + wait) { [weak self] in
                guard let self, generation == recaptureGeneration,
                      canRecaptureIncoming else { return }
                recaptureIncoming()
            }
        }

        /// Re-photographs the incoming page with its newly arrived
        /// content and crossfades the old pair out over the new
        /// one — the same cover/reset/restore turn as the first
        /// capture, so the real page never presents snapped home.
        /// The new sharp+blurred pair is swapped in atomically in
        /// this turn and `apply`d at the current offset before the
        /// old pair starts fading: removing the old pair first
        /// would expose the cover, and replacing only the sharp
        /// layer would crossfade against a stale blurred twin
        /// (ghosting). Cover artwork still loading asynchronously
        /// is not in the photograph; it fades in on the real page
        /// once revealed.
        private func recaptureIncoming() {
            guard canRecaptureIncoming, let pageContainer,
                  let oldSnapshot = incomingSnapshot else { return }
            let oldBlurred = incomingBlurred
            removeFadingIncoming()
            let cover = UIView(frame: pageContainer.frame)
            cover.backgroundColor = .systemBackground
            cover.isUserInteractionEnabled = false
            captureCover = cover
            insertOverlays()
            pageContainer.transform = .identity
            pageContainer.alpha = 1
            pageContainer.layoutIfNeeded()
            let newSnapshot = pageContainer.snapshotView(afterScreenUpdates: true)
            newSnapshot?.frame = pageContainer.frame
            newSnapshot?.isUserInteractionEnabled = false
            let newBlurred = (reduceMotion || newSnapshot == nil)
                ? nil : Self.blurredImageView(of: pageContainer)
            guard let newSnapshot else {
                // Keep the old pair; just restore the held frame.
                cover.removeFromSuperview()
                captureCover = nil
                apply(currentOffset)
                return
            }
            incomingSnapshot = newSnapshot
            incomingBlurred = newBlurred
            insertOverlays()
            apply(currentOffset)
            cover.removeFromSuperview()
            captureCover = nil
            recaptureCount += 1
            lastRecaptureAt = CACurrentMediaTime()
            if reduceMotion {
                oldSnapshot.removeFromSuperview()
                oldBlurred?.removeFromSuperview()
            } else {
                // Crossfade the pairs: the new pair starts at 0
                // and rises to the alphas `apply` just set while
                // the old pair falls, so the page's total presence
                // neither bumps (both at full alpha) nor dips.
                // While the finger moves, `apply` takes over the
                // new pair's alpha from the fade's progress.
                fadingIncomingSnapshot = oldSnapshot
                fadingIncomingBlurred = oldBlurred
                fadingStartSharpAlpha = oldSnapshot.alpha
                fadingStartBlurredAlpha = oldBlurred?.alpha ?? 0
                let targetSharpAlpha = newSnapshot.alpha
                let targetBlurredAlpha = newBlurred?.alpha ?? 0
                newSnapshot.alpha = 0
                newBlurred?.alpha = 0
                UIView.animate(
                    withDuration: 0.28, delay: 0,
                    options: [.curveEaseOut, .beginFromCurrentState]
                ) {
                    oldSnapshot.alpha = 0
                    oldBlurred?.alpha = 0
                    newSnapshot.alpha = targetSharpAlpha
                    newBlurred?.alpha = targetBlurredAlpha
                } completion: { [weak self] _ in
                    oldSnapshot.removeFromSuperview()
                    oldBlurred?.removeFromSuperview()
                    if self?.fadingIncomingSnapshot === oldSnapshot {
                        self?.fadingIncomingSnapshot = nil
                        self?.fadingIncomingBlurred = nil
                    }
                }
            }
        }

        private func removeFadingIncoming() {
            fadingIncomingSnapshot?.layer.removeAllAnimations()
            fadingIncomingBlurred?.layer.removeAllAnimations()
            fadingIncomingSnapshot?.removeFromSuperview()
            fadingIncomingBlurred?.removeFromSuperview()
            fadingIncomingSnapshot = nil
            fadingIncomingBlurred = nil
            fadingStartSharpAlpha = 0
            fadingStartBlurredAlpha = 0
        }

        /// How much of a fading layer is still showing, 0…1.
        private static func fadeRemaining(of view: UIView, from start: CGFloat) -> CGFloat {
            guard start > 0.01 else { return 0 }
            let current = CGFloat(view.layer.presentation()?.opacity ?? 0)
            return min(max(current / start, 0), 1)
        }

        /// A pre-rendered blurred twin of a page: the page drawn
        /// once into a bitmap ~8x smaller, scaled back up by the
        /// image view's interpolation. That is the whole blur —
        /// a static texture the compositor crossfades by opacity
        /// and translation, with no per-frame filter work. (The
        /// previous full-screen `UIVisualEffectView` overlays
        /// re-blurred their backdrop every frame, and animating
        /// their alpha is unsupported: both pages read as frosted
        /// material sheets mid-swipe and the frame rate fell.)
        private static func blurredImageView(of view: UIView) -> UIImageView? {
            guard view.bounds.width > 0, view.bounds.height > 0 else { return nil }
            let format = UIGraphicsImageRendererFormat()
            format.scale = 1.0 / 8.0
            format.opaque = true
            let image = UIGraphicsImageRenderer(size: view.bounds.size,
                                                format: format).image { _ in
                UIColor.systemBackground.setFill()
                UIRectFill(view.bounds)
                // `true`, like the sharp snapshot: the caller has
                // just reset the page to rest/alpha 1 in this
                // turn, and drawing without incorporating that
                // update can produce only the background fill
                // above — a solid black/white "blurred" twin.
                view.drawHierarchy(in: view.bounds, afterScreenUpdates: true)
            }
            let imageView = UIImageView(image: image)
            imageView.frame = view.frame
            imageView.contentMode = .scaleToFill
            imageView.isUserInteractionEnabled = false
            imageView.alpha = 0
            return imageView
        }

        /// One frame of the swipe. Only translation, scale and
        /// opacity move — compositor properties on static
        /// snapshot textures, continuous (unquantized) so
        /// nothing steps. The pages stack full-frame: the
        /// outgoing page drifts a parallax fraction of the
        /// finger's travel, crossfading sharp -> blurred,
        /// shrinking a touch and dimming under the veil before
        /// fading out; the incoming page is present behind the
        /// frost from early on, blurred, then crossfades to
        /// sharp and settles to full size as the veil (peaking
        /// at the midpoint, covering the exchange) clears.
        /// Titles ride their sharp layers, which are sequenced,
        /// so the old title is frosted away before the new one
        /// reads. No gap, feather or background strip ever
        /// shows between the pages.
        private func apply(_ offset: CGFloat) {
            currentOffset = offset
            guard pageDistance > 0 else { return }
            // Signed travel toward the target: follows the
            // finger; visual channels clamp it to 0…1, so
            // the settle never draws past rest.
            let progress = direction == 0 ? 0
                : -offset * CGFloat(direction) / pageDistance
            if usesNativePages {
                if hasTarget, let snapshot {
                    let outgoingX = reduceMotion ? 0
                        : TabSwipeMetrics.outgoingOffsetX(
                            progress, direction: direction,
                            pageDistance: pageDistance)
                    let outgoingScale = reduceMotion ? 1
                        : TabSwipeMetrics.outgoingScaleValue(progress)
                    let incomingX = reduceMotion ? 0
                        : TabSwipeMetrics.incomingOffsetX(progress, direction: direction)
                    let incomingScale = reduceMotion ? 1
                        : TabSwipeMetrics.incomingScaleValue(progress, direction: direction)
                    let outgoingTransform = CGAffineTransform(
                        translationX: outgoingX, y: 0)
                        .scaledBy(x: outgoingScale, y: outgoingScale)
                    let incomingTransform = CGAffineTransform(
                        translationX: incomingX, y: 0)
                        .scaledBy(x: incomingScale, y: incomingScale)
                    snapshot.transform = outgoingTransform
                    snapshot.alpha = reduceMotion
                        ? TabSwipeMetrics.outgoingReducedAlpha(progress)
                        : TabSwipeMetrics.outgoingSharpAlpha(progress)
                    outgoingBlurred?.transform = outgoingTransform
                    outgoingBlurred?.alpha = reduceMotion ? 0
                        : TabSwipeMetrics.outgoingBlurredAlpha(progress)
                    if let incomingSnapshot {
                        // The real incoming page stays hidden
                        // under its snapshots until the settle
                        // lands; moving the live SwiftUI page per
                        // frame is what made the old swipe hitch.
                        pageContainer?.transform = .identity
                        pageContainer?.alpha = 0
                        incomingSnapshot.transform = incomingTransform
                        var sharpAlpha = reduceMotion
                            ? TabSwipeMetrics.incomingReducedAlpha(progress)
                            : TabSwipeMetrics.incomingSharpAlpha(progress)
                        var blurredAlpha = reduceMotion ? 0
                            : TabSwipeMetrics.incomingBlurredAlpha(progress)
                        if let fadingIncomingSnapshot {
                            // A recapture crossfade is running: the
                            // old pair follows the finger too, and
                            // the new pair's alpha is scaled by how
                            // much of the old pair remains, keeping
                            // total presence on the metrics curve.
                            // Taking the alpha over cancels the
                            // fade-in animation `recaptureIncoming`
                            // started for the held-still case.
                            fadingIncomingSnapshot.transform = incomingTransform
                            fadingIncomingBlurred?.transform = incomingTransform
                            incomingSnapshot.layer.removeAllAnimations()
                            incomingBlurred?.layer.removeAllAnimations()
                            sharpAlpha *= 1 - Self.fadeRemaining(
                                of: fadingIncomingSnapshot,
                                from: fadingStartSharpAlpha)
                            if let fadingIncomingBlurred {
                                blurredAlpha *= 1 - Self.fadeRemaining(
                                    of: fadingIncomingBlurred,
                                    from: fadingStartBlurredAlpha)
                            }
                        }
                        incomingSnapshot.alpha = sharpAlpha
                        incomingBlurred?.transform = incomingTransform
                        incomingBlurred?.alpha = blurredAlpha
                    } else {
                        // Incoming snapshot not captured yet (or
                        // capture failed/abandoned): the real page
                        // sits behind the frost at the same total
                        // alpha its blurred twin would have, so it
                        // is present from early on and capture
                        // landing only swaps sharp for blurred at
                        // matching presence.
                        pageContainer?.transform = incomingTransform
                        pageContainer?.alpha = reduceMotion
                            ? TabSwipeMetrics.incomingReducedAlpha(progress)
                            : TabSwipeMetrics.incomingAlpha(progress)
                    }
                    // The veil peaks as the pages exchange and
                    // is gone at both rests; alpha only, on
                    // static full-frame layers.
                    frostVeil?.alpha = reduceMotion ? 0
                        : TabSwipeMetrics.veilAlpha(progress)
                    frostDim?.alpha = reduceMotion ? 0
                        : TabSwipeMetrics.dimAlpha(progress)
                } else if hasTarget {
                    // Snapshot capture failed: the selection already
                    // previews the incoming page, so leave it at
                    // rest instead of dragging it the wrong way.
                    pageContainer?.transform = .identity
                    pageContainer?.alpha = 1
                } else {
                    // Edge tab rubber-band: the current page itself
                    // follows, resisted, with no neighbour.
                    pageContainer?.transform = CGAffineTransform(
                        translationX: offset, y: 0)
                    pageContainer?.alpha = 1
                }
            } else {
                onDrag?(offset, direction)
            }
        }

        private func captureSnapshot() {
            guard let (_, pageContainer) = NativeTabPush.pages(),
                  let host = pageContainer.superview else { return }
            self.pageContainer = pageContainer
            if host.backgroundColor == nil {
                host.backgroundColor = .systemBackground
            }
            // Capture at rest: an edge rubber-band transform (or a
            // reversed drag's alpha) must not bake into the
            // outgoing page's picture. Forcing the update matters
            // here too: after a settle the real page was last
            // rendered hidden under the incoming snapshot
            // (alpha 0), and a swipe begun before the stale
            // overlays cleaned up would otherwise photograph
            // that hidden state as a black outgoing page. This
            // page is the one that should be on screen, so
            // presenting the reset is harmless.
            pageContainer.transform = .identity
            pageContainer.alpha = 1
            pageContainer.layoutIfNeeded()
            snapshot = pageContainer.snapshotView(afterScreenUpdates: true)
            snapshot?.frame = pageContainer.frame
            snapshot?.isUserInteractionEnabled = false
            outgoingBlurred = reduceMotion ? nil
                : Self.blurredImageView(of: pageContainer)
            // Frosted veil over both pages: a full-frame system
            // background wash (dynamic colour, so it follows
            // either theme and the background hands over with
            // the pages) plus a slight dimming. Static solid
            // layers; `apply` moves only their alpha.
            frostVeil?.removeFromSuperview()
            frostDim?.removeFromSuperview()
            frostVeil = UIView(frame: pageContainer.frame)
            frostVeil?.backgroundColor = .systemBackground
            frostVeil?.isUserInteractionEnabled = false
            frostVeil?.alpha = 0
            frostDim = UIView(frame: pageContainer.frame)
            frostDim?.backgroundColor = .black
            frostDim?.isUserInteractionEnabled = false
            frostDim?.alpha = 0
        }

        private func insertOverlays() {
            guard let pageContainer, let host = pageContainer.superview,
                  let snapshot else { return }
            // Capture cover (only during the capture turn)
            // directly over the real page, incoming blurred
            // under its sharp twin, outgoing blurred under its
            // sharp twin, the outgoing page stacked over the
            // incoming one, and the frosted veil topmost. All
            // inside the page container's host, below the tab
            // bar and mini player.
            var below = pageContainer
            let layers: [UIView?] = [captureCover, incomingBlurred,
                                     incomingSnapshot, outgoingBlurred,
                                     snapshot, frostVeil, frostDim]
            for layer in layers {
                guard let layer else { continue }
                if layer.superview == nil {
                    host.insertSubview(layer, aboveSubview: below)
                }
                below = layer
            }
        }

        private func removeIncoming() {
            incomingCaptureGeneration += 1
            // A debounced recapture must never fire into the next
            // preview, and its budget starts over with it.
            recaptureGeneration += 1
            recaptureCount = 0
            lastRecaptureAt = 0
            removeFadingIncoming()
            captureCover?.removeFromSuperview()
            captureCover = nil
            incomingSnapshot?.removeFromSuperview()
            incomingBlurred?.removeFromSuperview()
            incomingSnapshot = nil
            incomingBlurred = nil
            incomingDirection = 0
        }

        private func removeOverlays() {
            snapshot?.removeFromSuperview()
            outgoingBlurred?.removeFromSuperview()
            frostVeil?.removeFromSuperview()
            frostDim?.removeFromSuperview()
            snapshot = nil
            outgoingBlurred = nil
            frostVeil = nil
            frostDim = nil
            removeIncoming()
            pageContainer?.transform = .identity
            pageContainer?.alpha = 1
        }

        private func cleanupOverlays() {
            removeOverlays()
            pageContainer = nil
            overlaysStale = false
        }

        // MARK: Settle spring

        private func beginSettle(commit: Bool, velocity: CGFloat) {
            phase = .settling(commit: commit)
            settleTarget = commit ? -CGFloat(direction) * pageDistance : 0
            settleVelocity = min(max(velocity, -1600), 1600)
            if abs(currentOffset - settleTarget) < 0.6, abs(settleVelocity) < 14 {
                finishSettle(commit: commit)
                return
            }
            stopSettle()
            lastTick = CACurrentMediaTime()
            let link = CADisplayLink(target: self, selector: #selector(settleTick))
            // Without this the settle ticks at 60Hz on a 120Hz
            // screen and the spring visibly steps.
            link.preferredFrameRateRange = CAFrameRateRange(
                minimum: 80, maximum: 120, preferred: 120)
            link.add(to: .main, forMode: .common)
            displayLink = link
        }

        private func stopSettle() {
            displayLink?.invalidate()
            displayLink = nil
        }

        @objc private func settleTick() {
            guard case .settling(let commit) = phase else {
                stopSettle()
                return
            }
            // Rotated mid-settle: the page distance and snapshot
            // frame are stale; land the settle at once (from the
            // display link, not a view update) instead of springing
            // to a portrait target in landscape.
            if startWidth > 0, let window = recognizer?.view,
               abs(window.bounds.width - startWidth) > 1 {
                finishSettle(commit: commit)
                return
            }
            let now = CACurrentMediaTime()
            let dt = min(max(now - lastTick, 0.001), 0.05)
            lastTick = now
            // Critically damped (damping = 2·√stiffness ≈ 37):
            // snaps home promptly and stops exactly at the
            // target — no overshoot, no rebound back past
            // centre, release velocity carried (capped in
            // `beginSettle`), no long ghosting tail. Visual
            // channels also clamp progress to 0…1, so even a
            // hard fling never draws past rest.
            let stiffness: CGFloat = 340
            let damping: CGFloat = 37
            let acceleration = -stiffness * (currentOffset - settleTarget)
                - damping * settleVelocity
            settleVelocity += acceleration * CGFloat(dt)
            let next = currentOffset + settleVelocity * CGFloat(dt)
            apply(next)
            if abs(next - settleTarget) < 0.6, abs(settleVelocity) < 14 {
                finishSettle(commit: commit)
            }
        }

        private func finishSettle(commit: Bool) {
            stopSettle()
            // No recapture may fire past the settle, and a
            // crossfade still running snaps off so the final
            // frame is exactly the page being revealed (or, on
            // cancel, exactly the outgoing page covering it).
            recaptureGeneration += 1
            removeFadingIncoming()
            // Land the exact final frame before revealing the
            // real page, however the settle ended (spring,
            // disable, rotation): the covering snapshot must
            // already match the page underneath it.
            if usesNativePages, hasTarget, snapshot != nil {
                apply(commit ? -CGFloat(direction) * pageDistance : 0)
            }
            phase = .idle
            direction = 0
            hasTarget = false
            currentOffset = 0
            // Keep the outgoing snapshot covering for one turn: on
            // cancel the selection switches back underneath it, so
            // the previewed page never flashes full-screen.
            overlaysStale = usesNativePages && snapshot != nil
            cleanupGeneration += 1
            let generation = cleanupGeneration
            onFinish?(commit)
            if overlaysStale {
                DispatchQueue.main.async { [weak self] in
                    guard let self, generation == self.cleanupGeneration else { return }
                    self.cleanupOverlays()
                }
            } else {
                cleanupOverlays()
            }
        }
    }
}

/// A pan that stays `.possible` until the drag is clearly
/// horizontal (the artwork pan's pattern), so it can recognize —
/// and thereby cancel the press underneath — only for a real
/// horizontal swipe: taps, vertical scrolls, long presses and
/// diagonals never begin it and are never disturbed. Direction
/// locks once from the first clear travel with vertical priority:
/// vertical locks out earlier and shallower than horizontal locks
/// in, a sustained diagonal fails, and a touch held still long
/// enough to be a long press (context menu) fails rather than
/// cancelling the menu's own drag — while a slow swipe that was
/// already travelling may take over 0.5s to lock. The lock needs
/// only 10pt at 1.5:1, so the first swipe is sensitive without
/// misfiring on a scroll start.
private final class TabSwipeHorizontalPan: UIPanGestureRecognizer {
    /// The one touch this pan tracks. Extra fingers are ignored
    /// whole: feeding one to `super` (maximum one touch) or
    /// re-seeding from it jumped the swipe and reset the
    /// stillness clock a long press relies on.
    private weak var activeTouch: UITouch?
    private var startPoint: CGPoint?
    /// Stillness anchor: reset whenever the touch travels 10pt
    /// from it. A touch that stays within that radius for the
    /// hold window — at the start, or after drifting a little and
    /// then holding (the old first-travel exemption let exactly
    /// that bypass the protection and cancel a context menu's
    /// drag) — belongs to a long press. A slow swipe that keeps
    /// travelling resets the anchor and may take as long as it
    /// needs to lock.
    private var stillAnchor: CGPoint?
    private var stillSince: TimeInterval = 0
    private var minDy: CGFloat = 0
    private var maxDy: CGFloat = 0
    private var samples: [(time: TimeInterval, point: CGPoint)] = []

    /// Travel since touch-down, in window coordinates. Tracked
    /// here because the superclass is not fed the pre-lock samples
    /// (see `touchesMoved`), so its own translation/velocity would
    /// miss the lock distance.
    private(set) var translationFromStart = CGPoint.zero
    /// Horizontal velocity from the last ~100ms of samples.
    private(set) var velocityX: CGFloat = 0

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent) {
        guard activeTouch == nil, touches.count == 1,
              let touch = touches.first else { return }
        activeTouch = touch
        super.touchesBegan(touches, with: event)
        let point = touch.location(in: nil)
        startPoint = point
        stillAnchor = point
        stillSince = touch.timestamp
        minDy = 0
        maxDy = 0
        translationFromStart = .zero
        velocityX = 0
        samples = [(touch.timestamp, point)]
    }

    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent) {
        guard let activeTouch, touches.contains(activeTouch) else {
            if activeTouch == nil, state == .possible { state = .failed }
            return
        }
        let touch = activeTouch
        let point = touch.location(in: nil)
        record(touch: touch, point: point)
        guard state == .possible else {
            super.touchesMoved([touch], with: event)
            return
        }
        guard let startPoint else {
            state = .failed
            return
        }
        let dx = point.x - startPoint.x
        let dy = point.y - startPoint.y
        let ax = abs(dx), ay = abs(dy)
        minDy = min(minDy, dy)
        maxDy = max(maxDy, dy)
        // Hold expiry is judged before the anchor can reset: a
        // touch held still past the long-press window and then
        // jumping straight past the lock distance in one sample
        // used to reset `stillSince` first and lock as a swipe,
        // cancelling the context menu it had already opened.
        if touch.timestamp - stillSince > 0.45 {
            state = .failed
            return
        }
        if let stillAnchor,
           hypot(point.x - stillAnchor.x, point.y - stillAnchor.y) >= 10 {
            self.stillAnchor = point
            stillSince = touch.timestamp
        }
        if (ay >= 10 && ay >= ax * 0.9) || maxDy - minDy >= 28 {
            // Vertical-first (or a vertical wiggle): rejected for
            // good, so a scroll can never curve into a tab swipe.
            state = .failed
        } else if ax >= 10, ax >= ay * 1.5 {
            // No super call on this sample: `.began` must be
            // delivered before any `.changed`.
            state = .began
        } else if hypot(dx, dy) >= 56 {
            // Sustained diagonal: neither axis won clearly.
            state = .failed
        }
        // Otherwise stay possible: more travel will decide.
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent) {
        guard let activeTouch, touches.contains(activeTouch) else { return }
        record(touch: activeTouch, point: activeTouch.location(in: nil))
        self.activeTouch = nil
        startPoint = nil
        super.touchesEnded([activeTouch], with: event)
    }

    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent) {
        guard let activeTouch, touches.contains(activeTouch) else { return }
        self.activeTouch = nil
        startPoint = nil
        super.touchesCancelled([activeTouch], with: event)
    }

    override func reset() {
        // `translationFromStart`/`velocityX` deliberately survive
        // reset: the coordinator reads them in its ended handler,
        // and they are re-seeded on the next touch-down.
        activeTouch = nil
        startPoint = nil
        stillAnchor = nil
        minDy = 0
        maxDy = 0
        samples = []
        super.reset()
    }

    private func record(touch: UITouch, point: CGPoint) {
        if let startPoint {
            translationFromStart = CGPoint(x: point.x - startPoint.x,
                                           y: point.y - startPoint.y)
        }
        samples.append((touch.timestamp, point))
        samples.removeAll { touch.timestamp - $0.time > 0.1 }
        if let first = samples.first, let last = samples.last,
           samples.count > 1, last.time > first.time {
            velocityX = (last.point.x - first.point.x)
                / CGFloat(last.time - first.time)
        } else {
            // Paused before release: no flick to carry.
            velocityX = 0
        }
    }
}

/// The native tab view (iOS 26) swaps its pages with no motion. A system push
/// transition on the view holding the pages slides the next one in over the same
/// time and curve as everything else, while the floating tab bar stays put.
/// Used on iOS 26, where the native tab view holds the pages.
@MainActor
enum NativeTabPush {
    private static var lastGlideAt: CFTimeInterval = 0

    /// Lightweight render-server directional glide for portrait tab taps: avoids
    /// `CATransition(.push)`'s synchronous dual-page rasterization while keeping clear
    /// left/right directional feedback, and drops stacking during rapid bar scrubbing.
    static func glide(forward: Bool) {
        guard let (controller, container) = pages() else { return }
        if controller.view.backgroundColor == nil {
            controller.view.backgroundColor = .systemBackground
        }
        let now = CACurrentMediaTime()
        let delta = now - lastGlideAt
        lastGlideAt = now
        if delta < 0.09 {
            container.layer.removeAnimation(forKey: "coda.tabGlide")
            container.layer.removeAnimation(forKey: "coda.tabFade")
            return
        }
        let distance = min(42, max(28, container.bounds.width * 0.105))
        let slide = CABasicAnimation(keyPath: "transform.translation.x")
        slide.fromValue = (forward ? 1 : -1) * distance
        slide.toValue = 0
        slide.isAdditive = true
        slide.duration = 0.24
        slide.timingFunction = CAMediaTimingFunction(controlPoints: 0.22, 1, 0.36, 1)
        container.layer.add(slide, forKey: "coda.tabGlide")

        let fade = CABasicAnimation(keyPath: "opacity")
        fade.fromValue = 0.48
        fade.toValue = 1.0
        fade.duration = 0.16
        fade.timingFunction = CAMediaTimingFunction(name: .easeOut)
        container.layer.add(fade, forKey: "coda.tabFade")
    }

    /// A tab tapped in the native bar: the swap is still to be drawn, and a system push
    /// transition on the page container animates it.
    static func push(forward: Bool) {
        guard let container = pageContainer() else { return }
        let transition = CATransition()
        transition.type = .push
        transition.subtype = forward ? .fromRight : .fromLeft
        transition.duration = AppAnimation.PageSlide.duration
        transition.timingFunction = AppAnimation.PageSlide.timing
        container.layer.add(transition, forKey: "coda.tabPush")
    }

    /// A tab chosen from code. The native tab view fades the two pages over each other,
    /// which no push on top can hide, so this one is done by hand: the shown page's
    /// picture covers the swap and moves out, the container brings the next page in,
    /// and the tab view's own fade is dropped.
    @MainActor
    final class Prepared {
        private let controller: UITabBarController
        private let container: UIView
        private let picture: UIView?

        init(controller: UITabBarController, container: UIView, picture: UIView?) {
            self.controller = controller
            self.container = container
            self.picture = picture
        }

        func cancel() { picture?.removeFromSuperview() }

        /// The tab view puts the next page in place only once SwiftUI has built it, some
        /// frames later. The picture keeps the old page up until then; the push starts
        /// with the swap, together with Cover Flow, which comes in the same update.
        func run(forward: Bool, tab index: Int, hidesOld: Bool, hidesNew: Bool) {
            if hidesOld { picture?.isHidden = true }
            var waited = 0
            func check() {
                let shown = controller.selectedIndex == index
                    && controller.selectedViewController?.viewIfLoaded?.isDescendant(of: container) == true
                if shown || waited > 60 { return start(forward: forward, hidesNew: hidesNew) }
                waited += 1
                DispatchQueue.main.async(execute: check)
            }
            check()
        }

        private func start(forward: Bool, hidesNew: Bool) {
            let width = container.bounds.width
            let side: CGFloat = forward ? 1 : -1
            let duration = AppAnimation.PageSlide.duration
            CATransaction.begin()
            if hidesNew {
                let hide = CABasicAnimation(keyPath: "opacity")
                hide.fromValue = 0
                hide.toValue = 0
                // Until Cover Flow, a little behind, has covered it.
                hide.duration = duration + 0.3
                container.layer.add(hide, forKey: "coda.tabHide")
            }
            CATransaction.setCompletionBlock { [picture] in picture?.removeFromSuperview() }
            let incoming = CABasicAnimation(keyPath: "transform.translation.x")
            incoming.fromValue = side * width
            incoming.toValue = 0
            incoming.isAdditive = true
            incoming.duration = duration
            incoming.timingFunction = AppAnimation.PageSlide.timing
            container.layer.add(incoming, forKey: "coda.tabPush")
            NativeTabPush.dropFades(in: container, depth: 4)
            if let picture {
                let outgoing = CABasicAnimation(keyPath: "transform.translation.x")
                outgoing.fromValue = 0
                outgoing.toValue = -side * width
                outgoing.duration = duration
                outgoing.timingFunction = AppAnimation.PageSlide.timing
                outgoing.fillMode = .forwards
                outgoing.isRemovedOnCompletion = false
                picture.layer.add(outgoing, forKey: "coda.tabPush")
            }
            CATransaction.commit()
            // The tab view starts its fade as SwiftUI hands it the selection, in this pass
            // or the next; drop it in both.
            let container = container
            DispatchQueue.main.async {
                NativeTabPush.dropFades(in: container, depth: 4)
                DispatchQueue.main.async { NativeTabPush.dropFades(in: container, depth: 4) }
            }
        }
    }

    static func prepare() -> Prepared? {
        guard let (controller, container) = pages(), let host = container.superview else { return nil }
        let picture = container.snapshotView(afterScreenUpdates: false)
        if let picture {
            picture.frame = container.frame
            picture.isUserInteractionEnabled = false
            host.insertSubview(picture, aboveSubview: container)
        }
        return Prepared(controller: controller, container: container, picture: picture)
    }

    /// Removes cross-fades only: opacity animations and transitions, not the page's own motion.
    static func dropFades(in view: UIView, depth: Int) {
        let layer = view.layer
        for key in layer.animationKeys() ?? [] where !key.hasPrefix("coda.") {
            guard let animation = layer.animation(forKey: key) else { continue }
            if animation is CATransition || (animation as? CAPropertyAnimation)?.keyPath == "opacity" {
                layer.removeAnimation(forKey: key)
            }
        }
        guard depth > 0 else { return }
        for subview in view.subviews { dropFades(in: subview, depth: depth - 1) }
    }

    /// The tab bar controller's child holding the pages (`UITransitionView`), beside the
    /// tab bar's own. Found by layout, not by the shown page: by the time the selection
    /// reaches SwiftUI the next page is chosen but not yet added, and the swap is still
    /// to be drawn, which is what the push animates.
    private static func pageContainer() -> UIView? { pages()?.container }

    static func pages() -> (controller: UITabBarController, container: UIView)? {
        let windows = UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .flatMap(\.windows)
            .filter(\.isKeyWindow)
        for window in windows {
            guard let controller = tabBarController(in: window.rootViewController) else { continue }
            let container = controller.view.subviews.first { view in
                !view.isHidden && view.bounds.size == controller.view.bounds.size
                    && !controller.tabBar.isDescendant(of: view)
            }
            return container.map { (controller, $0) }
        }
        return nil
    }

    private static func tabBarController(in controller: UIViewController?) -> UITabBarController? {
        guard let controller else { return nil }
        if let tabs = controller as? UITabBarController { return tabs }
        for child in controller.children {
            if let tabs = tabBarController(in: child) { return tabs }
        }
        return nil
    }
}

/// Holds off auto-lock while `enabled`. Reapplied on activation so nothing
/// that touched the app-wide flag in between can leave it out of step.
/// Applies a modifier that depends on whether the player is shown, observing
/// the flag here rather than in `IOSMainWindow.body` (see its `player`).
private struct PlayerChromeGate<Gated: ViewModifier>: ViewModifier {
    @ObservedObject private var chrome = PlayerChromeState.shared
    let gated: (_ showsNowPlaying: Bool) -> Gated

    func body(content: Content) -> some View {
        content.modifier(gated(chrome.showNowPlaying))
    }
}

/// The player's cover, bound to `PlayerChromeState` here so presenting and
/// dismissing it re-renders only this modifier, not the window.
private struct PlayerChromeCover<Cover: View>: ViewModifier {
    enum Style { case fullScreen, overFullScreen }

    @ObservedObject private var chrome = PlayerChromeState.shared
    let style: Style
    let onDismiss: () -> Void
    @ViewBuilder let cover: (_ isPresented: Binding<Bool>) -> Cover

    @ViewBuilder
    func body(content: Content) -> some View {
        switch style {
        case .fullScreen:
            content.fullScreenCover(isPresented: $chrome.showNowPlaying, onDismiss: onDismiss) {
                cover($chrome.showNowPlaying)
            }
        case .overFullScreen:
            content.background(
                OverFullScreenCover(isPresented: $chrome.showNowPlaying, onDismiss: onDismiss) {
                    cover($chrome.showNowPlaying)
                }
            )
        }
    }
}

/// Toasts and the hand-off banner over the window, hidden while the player is up.
private struct PlayerChromeTopOverlay: ViewModifier {
    @ObservedObject private var chrome = PlayerChromeState.shared
    @ObservedObject var toasts: ToastCenter

    func body(content: Content) -> some View {
        content
            .overlay(alignment: .top) {
                VStack(spacing: 8) {
                    if !chrome.showNowPlaying, let toast = toasts.current {
                        ToastView(toast: toast)
                            .frame(maxWidth: 460)
                            .padding(.horizontal, 16)
                            .transition(.move(edge: .top).combined(with: .opacity))
                    }
                    if !chrome.hasCurrentTrack {
                        PlaybackHandoffBanner()
                    }
                }
                .padding(.top, 8)
            }
            .animation(.spring(duration: 0.35), value: chrome.hasCurrentTrack)
    }
}

private struct ScreenAwake: ViewModifier {
    let enabled: Bool
    @Environment(\.scenePhase) private var scenePhase

    func body(content: Content) -> some View {
        content
            .onAppear { apply(enabled) }
            .onDisappear { apply(false) }
            .onChange(of: enabled) { apply($0) }
            .onChange(of: scenePhase) { phase in
                if phase == .active { apply(enabled) }
            }
    }

    private func apply(_ awake: Bool) {
        UIApplication.shared.isIdleTimerDisabled = awake
    }
}

private enum NowPlayingTransitionID {
    static let surface = "now-playing-surface"
}

/// Login requested from the player must be presented by the player itself:
/// the main window is already presenting its full-screen cover on iOS 18+.
/// Keeping this state here also makes cancellation return to the same player.
private struct NowPlayingLoginPresenter: ViewModifier {
    @State private var showLogin = false
    @State private var loginRouter = ActionRouter()

    func body(content: Content) -> some View {
        content
            .environment(\.openLogin, loginRouter.action { showLogin = true })
            .loginSheet(isPresented: $showLogin)
    }
}

// MARK: - Mini player bar for iOS

#if compiler(>=6.2)
/// Shows or hides the system tab bar through its `UITabBarController`, from outside the
/// `TabView`, so the tabs carry no `.toolbar(_:for: .tabBar)` (see `iOS26TabInterface`).
/// Also keeps the mini player's glass in step with the bar's (`TabAccessoryGlassSync`).
@available(iOS 26.0, *)
private struct NativeTabBarVisibility: UIViewRepresentable {
    let hidesBar: Bool

    func makeUIView(context: Context) -> Probe { Probe() }

    func updateUIView(_ probe: Probe, context: Context) {
        guard probe.hidesBar != hidesBar || !probe.didApplyOnce else { return }
        probe.hidesBar = hidesBar
        probe.apply()
    }

    final class Probe: UIView {
        var hidesBar = false
        var didApplyOnce = false
        private let glassSync = TabAccessoryGlassSync()

        override func didMoveToWindow() {
            super.didMoveToWindow()
            apply()
        }

        func apply() {
            guard window != nil else { return glassSync.stop() }
            // At launch this view arrives before the tab bar controller does, so the
            // sync keeps looking for it by itself; launched turned, the bar hides once found.
            glassSync.start { [weak self] in self?.updatedTabBarController() }
            updatedTabBarController()
        }

        @discardableResult
        private func updatedTabBarController() -> UITabBarController? {
            guard let tabs = window?.rootViewController.flatMap(Self.tabBarController) else { return nil }
            didApplyOnce = true
            let accent = UIColor(Theme.accent)
            if tabs.tabBar.tintColor != accent {
                tabs.tabBar.tintColor = accent
            }
            if tabs.view.tintColor != accent {
                tabs.view.tintColor = accent
            }
            if let window, window.tintColor != accent {
                window.tintColor = accent
            }
            if tabs.tabBarMinimizeBehavior != .onScrollDown {
                tabs.tabBarMinimizeBehavior = .onScrollDown
            }
            if tabs.isTabBarHidden != hidesBar { tabs.setTabBarHidden(hidesBar, animated: false) }
            return tabs
        }

        private static func tabBarController(in controller: UIViewController) -> UITabBarController? {
            if let tabs = controller as? UITabBarController { return tabs }
            for child in controller.children {
                if let tabs = tabBarController(in: child) { return tabs }
            }
            return nil
        }
    }
}

/// The color of the tab bar's own (unselected) titles right now: black, or white
/// while the bar sits over something dark. The mini player above it uses the same.
@MainActor
private final class TabBarInk: ObservableObject {
    static let shared = TabBarInk()
    /// Nil until the bar's titles have been found.
    @Published fileprivate(set) var isLight: Bool?

    var color: Color? { isLight.map { $0 ? .white : .black } }
}

/// Over dark content iOS gives the container holding both the tab bar and the
/// accessory a dark style. The bar keeps its own titles out of that until its glass
/// really is dark; the accessory has no such exception, so its content turned white
/// beside black titles. This copies the bar's title color to `TabBarInk` for the mini
/// player's content, and gives the accessory's glass the matching style.
@available(iOS 26.0, *)
@MainActor
private final class TabAccessoryGlassSync {
    private weak var tabs: UITabBarController?
    private var locate: (() -> UITabBarController?)?
    private weak var label: UILabel?
    private var registration: (any UITraitChangeRegistration)?
    private var timer: Timer?
    private var observers: [NSObjectProtocol] = []

    func start(locating locate: @escaping () -> UITabBarController?) {
        self.locate = locate
        if observers.isEmpty {
            let center = NotificationCenter.default
            observers = [
                center.addObserver(forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main) { [weak self] _ in
                    MainActor.assumeIsolated { self?.stop() }
                },
                center.addObserver(forName: UIApplication.willEnterForegroundNotification, object: nil, queue: .main) { [weak self] _ in
                    MainActor.assumeIsolated { self?.resume() }
                },
            ]
        }
        resume()
    }

    deinit {
        timer?.invalidate()
        for observer in observers { NotificationCenter.default.removeObserver(observer) }
    }

    /// Trait changes report a switch at once. The bar also rebuilds its titles,
    /// which ends that registration silently, so a slow check finds the new ones.
    private func resume() {
        guard locate != nil else { return }
        refresh()
        guard timer == nil else { return }
        let timer = Timer(timeInterval: 0.4, repeats: true) { [weak self] timer in
            guard let self else { return timer.invalidate() }
            MainActor.assumeIsolated { self.refresh() }
        }
        timer.tolerance = 0.1
        // Common modes: the bar switches while the page is being scrolled.
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    func stop() {
        timer?.invalidate()
        timer = nil
    }

    private func refresh() {
        // Off screen (turned, or under a full-screen player) the last color stands.
        if tabs == nil { tabs = locate?() }
        guard let tabs, !tabs.isTabBarHidden, tabs.tabBar.window != nil else { return }
        if label.map({ !Self.isPlainTitle($0) }) ?? true {
            guard let found = Self.plainTitle(in: tabs.tabBar) else { return }
            if let label, let registration { label.unregisterForTraitChanges(registration) }
            label = found
            registration = found.registerForTraitChanges([UITraitUserInterfaceStyle.self]) { [weak self] (_: UILabel, _) in
                self?.refresh()
            }
        }
        guard let label, let white = Self.gray(of: label) else { return }
        let isLight = white > 0.5
        let ink = TabBarInk.shared
        if ink.isLight != isLight {
            #if DEBUG
            RunLog.info(.app, "[玻璃] 标签栏文字灰度 \(white)，样式 \(label.traitCollection.userInterfaceStyle.rawValue)，播放条文字改为\(isLight ? "白" : "黑")，播放条玻璃\(accessoryGlass.map { String(describing: type(of: $0)) } ?? "未找到")")
            #endif
            withAnimation(.easeInOut(duration: 0.25)) { ink.isLight = isLight }
        }
        let style: UIUserInterfaceStyle = isLight ? .dark : .light
        if let glass = accessoryGlass, glass.overrideUserInterfaceStyle != style {
            UIView.animate(withDuration: 0.25, delay: 0, options: [.allowUserInteraction, .beginFromCurrentState]) {
                glass.overrideUserInterfaceStyle = style
            }
        }
    }

    /// The accessory's outermost own view, which its glass sits in: the last one
    /// on the way up that does not hold the tab bar as well.
    private var accessoryGlass: UIView? {
        guard let tabs, let content = tabs.bottomAccessory?.contentView, content.window != nil else { return nil }
        var view = content
        while let parent = view.superview, parent !== tabs.view, !tabs.tabBar.isDescendant(of: parent) {
            view = parent
        }
        // Reached the window without meeting the tab bar: not a hierarchy we know.
        return view is UIWindow ? nil : view
    }

    private static func plainTitle(in view: UIView) -> UILabel? {
        for child in view.subviews where !child.isHidden {
            if let label = child as? UILabel, isPlainTitle(label) { return label }
            if let label = plainTitle(in: child) { return label }
        }
        return nil
    }

    private static func isPlainTitle(_ label: UILabel) -> Bool {
        label.window != nil && !label.isHidden && label.text?.isEmpty == false && gray(of: label) != nil
    }

    /// How light the title is drawn, or nil for the selected one in the accent color.
    private static func gray(of label: UILabel) -> CGFloat? {
        var red: CGFloat = 0, green: CGFloat = 0, blue: CGFloat = 0, alpha: CGFloat = 0
        guard let color = label.textColor?.resolvedColor(with: label.traitCollection),
              color.getRed(&red, green: &green, blue: &blue, alpha: &alpha),
              max(red, green, blue) - min(red, green, blue) < 0.12 else { return nil }
        return (red + green + blue) / 3
    }
}

#endif

/// Docks the mini player above the tab bar on every release: the same bar and, from
/// iOS 18 on, the same system zoom into the player. iOS 26 holds it as the tab bar's own
/// accessory and gives it Liquid Glass; before that the app places it over `GlassTabBar`,
/// on the system material.
private struct MiniPlayerAccessoryModifier: ViewModifier {
    let transitionNamespace: Namespace.ID
    /// Off while the phone is turned: `LandscapeChromeBar` carries the mini player.
    let isEnabled: Bool

    /// Always attached so the TabView keeps its identity: adding the
    /// accessory later would rebuild every tab on first playback.
    ///
    /// Nothing here may change when the player opens or closes: a different
    /// accessory value makes SwiftUI hand UIKit a fresh, still empty accessory
    /// view in that update, and the zoom, finding no source in it, grows out
    /// of the middle of the screen. The same happens when any tab's root view
    /// differs on each body pass (see `SettingsDestinationRouting` in LibraryView.swift).
    ///
    /// As in MeloX, a turned phone has no accessory content at all on iOS 26.0,
    /// which has no `isEnabled:`; otherwise its zoom source would share its ID
    /// with `LandscapeChromeBar`'s while out of sight.
    func body(content: Content) -> some View {
        #if compiler(>=6.2)
        if #available(iOS 26.1, *) {
            content.tabViewBottomAccessory(isEnabled: isEnabled) { accessory }
        } else if #available(iOS 26.0, *) {
            content.tabViewBottomAccessory {
                if isEnabled { accessory }
            }
        } else {
            docked(content)
        }
        #else
        docked(content)
        #endif
    }

    private func docked(_ content: Content) -> some View {
        content.overlay(alignment: .bottom) {
            if isEnabled {
                IOSMiniPlayerBar(presentation: .legacyOverlay, transitionNamespace: transitionNamespace)
                    .frame(height: Theme.Layout.FloatingChrome.miniPlayerHeight)
                    .padding(.horizontal, Theme.Layout.FloatingChrome.horizontalMargin)
                    .padding(.bottom, Theme.Layout.FloatingChrome.bottomMargin
                        + Theme.Layout.FloatingChrome.tabBarHeight + Theme.Layout.FloatingChrome.barSpacing)
            }
        }
    }

    /// No `colorScheme` override: the content takes the tab bar's title color, which
    /// Liquid Glass switches to stay legible over what scrolls beneath (white over
    /// a dark artist hero, black otherwise); see `TabAccessoryGlassSync`.
    #if compiler(>=6.2)
    @available(iOS 26.0, *)
    private var accessory: some View {
        IOSMiniPlayerAccessory(transitionNamespace: transitionNamespace)
    }
    #endif
}

#if compiler(>=6.2)
@available(iOS 26.0, *)
private struct IOSMiniPlayerAccessory: View {
    private final class PlacementMemory {
        var isInline = false
    }

    @Environment(\.tabViewBottomAccessoryPlacement) private var placement
    let transitionNamespace: Namespace.ID
    /// Preserve the last resolved placement across transient `nil` intervals
    /// without mutating `@State` (which would trigger a second SwiftUI pass
    /// mid-morph and make the iOS 26 Liquid Glass tab bar icons flash).
    @State private var memory = PlacementMemory()
    @ObservedObject private var ink = TabBarInk.shared

    var body: some View {
        IOSMiniPlayerBar(presentation: presentation, ink: ink.color)
            .nowPlayingTransitionSource(in: transitionNamespace)
    }

    private var presentation: IOSMiniPlayerBar.Presentation {
        if let placement {
            memory.isInline = placement == .inline
        }
        return memory.isInline ? .inlineAccessory : .bottomAccessory
    }
}
#endif

extension View {
    @ViewBuilder
    func nowPlayingTransitionSource(in namespace: Namespace.ID?) -> some View {
        if #available(iOS 26.0, *), let namespace {
            // Unclipped: a clip applies at rest too and would cut off the bar's shadow,
            // leaving Liquid Glass without an edge over a white page.
            matchedTransitionSource(id: NowPlayingTransitionID.surface, in: namespace)
        } else if #available(iOS 18.0, *), let namespace {
            // Without its shape the player lands square behind the material.
            // Every player bar is 52pt tall or has this corner radius.
            matchedTransitionSource(id: NowPlayingTransitionID.surface, in: namespace) {
                $0.clipShape(RoundedRectangle(cornerRadius: Theme.Layout.iPadChromeCornerRadius, style: .continuous))
            }
        } else {
            // Pre-18 the cover zooms out of the mini player by hand (see
            // CoverZoomMotion), so it needs the mini player's frame.
            modifier(NowPlayingZoomSourceReporter(cornerRadius: Theme.Layout.iPadChromeCornerRadius))
        }
    }
}

#endif
