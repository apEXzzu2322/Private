#if DEBUG && os(iOS)
import QuartzCore
import UIKit

/// `-qaFrameGaps 1`: logs every late frame (a display-link tick more than half a frame late) and the notes views leave
/// with `QAFrameGaps.note`, to tmp/qa-frames.log, for measuring hitches during an animation in the simulator.
@MainActor final class QAFrameGaps: NSObject {
    static let enabled = UserDefaults.standard.bool(forKey: "qaFrameGaps")
    private static var shared: QAFrameGaps?
    private var link: CADisplayLink?
    private var last: CFTimeInterval = 0
    private var lines: [String] = []
    private static let file = FileManager.default.temporaryDirectory.appending(path: "qa-frames.log")

    static func start() {
        guard enabled, shared == nil else { return }
        try? Data().write(to: file)
        let gaps = QAFrameGaps()
        shared = gaps
        let link = CADisplayLink(target: gaps, selector: #selector(tick(_:)))
        link.preferredFrameRateRange = CAFrameRateRange(minimum: 60, maximum: 120, preferred: 120)
        link.add(to: .main, forMode: .common)
        gaps.link = link
        Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { _ in MainActor.assumeIsolated { shared?.flush() } }
    }

    static func note(_ text: String) {
        guard enabled else { return }
        shared?.lines.append(String(format: "%.4f %.3f note %@", CACurrentMediaTime(), Date().timeIntervalSince1970, text))
    }

    @objc private func tick(_ link: CADisplayLink) {
        let now = link.timestamp, frame = link.targetTimestamp - link.timestamp
        if last > 0, now - last > frame * 1.5 {
            lines.append(String(format: "%.4f %.3f gap %.1f ms (%d missed)", now, Date().timeIntervalSince1970, (now - last) * 1000, Int(((now - last) / frame).rounded()) - 1))
        }
        last = now
        if Self.tabState { sampleTabs() }
    }

    /// `-qaTabState`: the tab bar and its bottom accessory as drawn (frames, placement, minimizing), logged when they
    /// change, to catch the two out of step (#5309).
    static let tabState = UserDefaults.standard.bool(forKey: "qaTabState")
    private var lastTabs = ""
    private var tabTicks = 0
    private func sampleTabs() {
        tabTicks += 1
        guard tabTicks % 4 == 0, #available(iOS 26, *) else { return }
        let windows = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.flatMap(\.windows)
        func find(_ c: UIViewController?) -> UITabBarController? {
            guard let c else { return nil }
            if let t = c as? UITabBarController { return t }
            for child in c.children { if let t = find(child) { return t } }
            return nil
        }
        guard let window = windows.first(where: \.isKeyWindow), let tabs = find(window.rootViewController) else { return }
        func r(_ f: CGRect) -> String { "\(Int(f.minX)),\(Int(f.minY)),\(Int(f.width))x\(Int(f.height))" }
        func drawn(_ v: UIView) -> CGRect { (v.layer.presentation() ?? v.layer).convert((v.layer.presentation() ?? v.layer).bounds, to: nil) }
        var parts = ["beh=\(tabs.tabBarMinimizeBehavior.rawValue)", "bar=\(r(drawn(tabs.tabBar)))"]
        let plates = tabs.tabBar.subviews.filter { !$0.isHidden && $0.alpha > 0.01 && $0.bounds.width > 40 }.map { "\(type(of: $0)):\(r(drawn($0)))" }
        parts.append("plates=[\(plates.joined(separator: " "))]")
        if let content = tabs.bottomAccessory?.contentView {
            parts.append("acc=\(r(drawn(content))) env=\(content.traitCollection.tabAccessoryEnvironment.rawValue)")
            if let host = content.superview { parts.append("accHost=\(type(of: host)):\(r(drawn(host)))") }
        } else {
            parts.append("acc=nil")
        }
        let line = parts.joined(separator: " ")
        guard line != lastTabs else { return }
        lastTabs = line
        lines.append(String(format: "%.4f %.3f tabs %@", CACurrentMediaTime(), Date().timeIntervalSince1970, line))
    }

    private func flush() {
        guard !lines.isEmpty, let handle = try? FileHandle(forWritingTo: Self.file) else { return }
        handle.seekToEndOfFile()
        handle.write(Data((lines.joined(separator: "\n") + "\n").utf8))
        try? handle.close()
        lines = []
    }
}
#endif
