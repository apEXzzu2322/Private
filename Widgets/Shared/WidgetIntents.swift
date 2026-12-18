#if os(iOS) || os(macOS)
import AppIntents
import Foundation

// The widgets' buttons. Compiled into the app as well as the extension: the open intent opens the app.
// The app connects it at launch (App/WidgetLinks.swift).

/// The app's handler. Nil in the widget extension, where this intent doesn't run.
@MainActor enum WidgetCommands {
    static var opener: ((URL) -> Void)?

    static func open(_ url: URL) async {
        for _ in 0..<30 where opener == nil { try? await Task.sleep(for: .milliseconds(100)) }
        opener?(url)
    }
}

/// Opens a `WidgetLink` in the app: the small Quick Actions widget's buttons (a small widget has one tap target, so
/// its four buttons are intents rather than links).
struct WidgetOpenIntent: AppIntent {
    static let title = LocalizedStringResource("Open in Yingxia", table: "Widgets")
    static let isDiscoverable = false
    static let openAppWhenRun = true
    @Parameter(title: LocalizedStringResource("Link", table: "Widgets"))
    var link: String
    init() {}
    init(_ url: URL) { link = url.absoluteString }
    @MainActor func perform() async throws -> some IntentResult {
        if let url = URL(string: link) { await WidgetCommands.open(url) }
        return .result()
    }
}
#endif
