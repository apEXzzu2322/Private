#if DEBUG
import SwiftUI

#if os(iOS)
/// Moves the page's biggest scroll view down and back up for a while at a finger's speed, a step every frame, and
/// counts the frames that came late.
@MainActor final class QAScroller: NSObject {
    static let shared = QAScroller()
    private var link: CADisplayLink?
    private weak var view: UIScrollView?
    private var last: CFTimeInterval = 0
    private var started: CFTimeInterval = 0
    private var direction: CGFloat = 1
    private var frames: [Double] = []

    func start() {
        let windows = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.flatMap(\.windows)
        var found: [UIScrollView] = []
        func walk(_ view: UIView) {
            if let scroll = view as? UIScrollView, scroll.contentSize.height > scroll.bounds.height * 1.5, scroll.window != nil { found.append(scroll) }
            view.subviews.forEach(walk)
        }
        // A sheet's list over its page: only what the topmost presented screen shows (All Episodes, #6279).
        for window in windows {
            var top = window.rootViewController
            while let presented = top?.presentedViewController { top = presented }
            if let view = top?.view { walk(view) }
        }
        view = found.max { $0.bounds.width * $0.bounds.height < $1.bounds.width * $1.bounds.height }
        guard view != nil else { return }
        let link = CADisplayLink(target: self, selector: #selector(tick(_:)))
        link.preferredFrameRateRange = CAFrameRateRange(minimum: 60, maximum: 120, preferred: 120)
        link.add(to: .main, forMode: .common)
        self.link = link
    }

    @objc private func tick(_ link: CADisplayLink) {
        guard let view else { stop(); return }
        if started == 0 { started = link.timestamp; last = link.timestamp; return }
        frames.append((link.timestamp - last) * 1000)
        last = link.timestamp
        let maxY = max(0, view.contentSize.height - view.bounds.height + view.adjustedContentInset.bottom)
        var y = view.contentOffset.y + direction * 1500 * CGFloat(link.duration)
        if y >= maxY { y = maxY; direction = -1 } else if y <= -view.adjustedContentInset.top { y = -view.adjustedContentInset.top; direction = 1 }
        view.contentOffset.y = y
        if link.timestamp - started > 20 { stop() }
    }

    private func stop() {
        link?.invalidate(); link = nil
        let late = frames.filter { $0 > 25 }
        var text = "frames \(frames.count) late>25ms \(late.count) late>50ms \(frames.filter { $0 > 50 }.count) worst \(Int(frames.max() ?? 0))ms\n"
        text += frames.enumerated().filter { $0.element > 25 }.map { "#\($0.offset) \(Int($0.element))ms" }.joined(separator: "\n")
        let url = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0].appendingPathComponent("qa-scroll.txt")
        try? text.write(to: url, atomically: true, encoding: .utf8)
    }
}
#endif
#endif
