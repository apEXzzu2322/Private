import Foundation
#if !os(macOS)
import UIKit
#endif

/// Background time for work that must finish while the app is off screen and silent. Held until `release`, or until
/// the system ends it (about 30 seconds).
@MainActor final class BackgroundGrace {
    #if !os(macOS)
    private let name: String
    private var task: UIBackgroundTaskIdentifier = .invalid
    init(name: String) { self.name = name }
    func hold() {
        guard task == .invalid else { return }
        task = UIApplication.shared.beginBackgroundTask(withName: name) { [weak self] in
            MainActor.assumeIsolated { self?.release() }
        }
    }
    func release() {
        guard task != .invalid else { return }
        UIApplication.shared.endBackgroundTask(task)
        task = .invalid
    }
    #else
    init(name: String) {}
    func hold() {}
    func release() {}
    #endif
}
