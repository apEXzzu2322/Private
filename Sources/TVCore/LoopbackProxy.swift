import Foundation

/// Addresses on the Android player's own local server (`http://127.0.0.1:9978/proxy?…`) that TVBox
/// configurations and spiders hand out. Nothing listens there on Apple devices, or only the plugin
/// runtime's stand-in while a JAR source is open, so the app reads these addresses itself: a
/// JavaScript source's `do=js` proxy addresses go to that source (`SpiderProxy`), and a JAR spider's
/// `Proxy.proxy` answers through the plugin runtime (`CatalogClient.spiderProxy`).
public enum LoopbackProxy {
    /// 127.x.x.x, localhost, 0.0.0.0 or ::1: this device, where Android players run their server.
    public static func isLoopback(_ url: URL) -> Bool {
        guard url.scheme == "http" || url.scheme == "https", let host = url.host(percentEncoded: false)?.lowercased() else { return false }
        if ["localhost", "0.0.0.0", "::1", "[::1]"].contains(host) { return true }
        return host.range(of: #"^127\.\d{1,3}\.\d{1,3}\.\d{1,3}$"#, options: .regularExpression) != nil
    }

    /// The query split by hand, as `CatalogClient.pluginProxyQuery` does: these values are often not encoded.
    static func parameters(_ query: String) -> [URLQueryItem] {
        func decode(_ text: Substring) -> String { String(text).removingPercentEncoding ?? String(text) }
        return query.split(separator: "&").map { pair in
            let parts = pair.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
            return URLQueryItem(name: decode(parts[0]), value: parts.count > 1 ? decode(parts[1]) : nil)
        }
    }

    /// What the spider's proxy answered (`Proxy.proxy`'s status, content type, body and any redirect).
    public struct Answer: Sendable, Equatable {
        public let status: Int
        public let body: Data
        public let location: URL?
        init(status: Int, body: Data, location: URL?) { self.status = status; self.body = body; self.location = location }
        init(_ json: [String: JSONValue]) throws {
            guard let status = json["status"]?.int else { throw TVError.unsupported(L10n.text("The plugin returned no content. Try another source.")) }
            self.status = status
            body = json["body"]?.string.flatMap { Data(base64Encoded: $0) } ?? Data()
            location = json["location"]?.string.flatMap { try? WebAddress.resolve($0) }
        }
    }

    static let needsPlugin = TVError.unsupported(L10n.text("This address comes from its subscription's plugin, which this device can't run."))
}
