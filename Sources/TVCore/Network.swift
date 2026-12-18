import Foundation

public struct HTTPClient: Sendable {
    public static let userAgent = "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36"
    // Subscription hosts often send a landing page to browser user agents.
    public static let subscriptionUserAgent = "okhttp/3.12.13"
    public let session: URLSession
    let mirrors: GitHubMirrors
    public init(session: URLSession = .shared) { self.init(session: session, mirrors: .shared) }
    init(session: URLSession, mirrors: GitHubMirrors) { self.session = session; self.mirrors = mirrors }
    /// Most downloads stop at 20 MB; a subscription can run past that, so its limit is higher.
    public static let subscriptionLimit = 64_000_000
    /// `fresh` asks the server again instead of taking a copy from this device's HTTP cache. `limit` is the most bytes
    /// accepted.
    public func get(_ url: URL, headers: [String: String] = [:], fresh: Bool = false, limit: Int = 20_000_000) async throws -> (Data, URL) {
        if let data = try Self.inlineData(url, limit: limit) { return (data, url) }
        if let data = try ImportedFiles.data(at: url) { return (data, url) }
        return try await mirrors.fetch(url, timeout: 25) { [session] address, timeout in
            // The subscription's `hosts` redirects apply to the address actually fetched, mirror
            // or origin; a mirror's address still isn't the file's origin (below).
            let mirrored = address != url
            let address = HostRedirects.shared.rewrite(address)
            var request = URLRequest(url: address, timeoutInterval: timeout)
            request.setValue(Self.userAgent, forHTTPHeaderField: "User-Agent")
            if fresh { request.cachePolicy = .reloadIgnoringLocalCacheData }
            for (key, value) in headers { request.setValue(value, forHTTPHeaderField: key) }
            let data: Data, response: URLResponse
            do {
                // The status before the size: a refused request with a large error page reports the refusal.
                (data, response) = try await BoundedHTTPData.load(request, session: session, maximumBytes: limit) { response in
                    guard let http = response as? HTTPURLResponse else { throw TVError.invalidConfiguration }
                    guard (200..<300).contains(http.statusCode) else { throw TVError.http(http.statusCode) }
                }
            } catch let error as URLError where error.code == .dataLengthExceedsMaximum {
                throw TVError.unsupported(limit == 20_000_000 ? L10n.text("The file exceeds 20 MB. Use a smaller subscription.")
                                          : L10n.text("The file is larger than %lld MB.", limit / 1_000_000))
            }
            // A mirror's address isn't the file's origin: relative paths resolve against the original.
            return (data, mirrored ? url : response.url ?? url)
        }
    }
    /// What a `data:` address (RFC 2397) holds, base64 or percent-encoded, without asking URLSession, which refuses
    /// the scheme (#4449). Nil for any other address.
    static func inlineData(_ url: URL, limit: Int) throws -> Data? {
        guard url.scheme?.lowercased() == "data" else { return nil }
        let text = url.absoluteString
        guard let comma = text.firstIndex(of: ","), text.utf8.count <= limit * 3 else { throw TVError.invalidURL }
        let header = text[text.index(text.startIndex, offsetBy: 5)..<comma].lowercased()
        guard var data = percentDecoded(text[text.index(after: comma)...]) else { throw TVError.invalidURL }
        if header.hasSuffix(";base64") {
            guard let decoded = Data(base64Encoded: data, options: .ignoreUnknownCharacters) else { throw TVError.invalidURL }
            data = decoded
        }
        guard data.count <= limit else { throw TVError.unsupported(L10n.text("The file is larger than %lld MB.", limit / 1_000_000)) }
        return data
    }

    private static func percentDecoded(_ text: Substring) -> Data? {
        func hex(_ byte: UInt8) -> UInt8? {
            switch byte {
            case UInt8(ascii: "0")...UInt8(ascii: "9"): byte - UInt8(ascii: "0")
            case UInt8(ascii: "a")...UInt8(ascii: "f"): byte - UInt8(ascii: "a") + 10
            case UInt8(ascii: "A")...UInt8(ascii: "F"): byte - UInt8(ascii: "A") + 10
            default: nil
            }
        }
        var bytes: [UInt8] = []
        bytes.reserveCapacity(text.utf8.count)
        var input = text.utf8.makeIterator()
        while let byte = input.next() {
            guard byte == UInt8(ascii: "%") else { bytes.append(byte); continue }
            guard let high = input.next().flatMap(hex), let low = input.next().flatMap(hex) else { return nil }
            bytes.append(high << 4 | low)
        }
        return Data(bytes)
    }

    public func subscription(_ url: URL) async throws -> Subscription {
        if let channel = TelegramSource.channel(url) { return TelegramSource.subscription(channel, origin: url) }
        // As in `subscriptionImport`: a Telegram address that names no public channel has no
        // public preview, so refuse it plainly instead of fetching its landing page.
        if TelegramSource.isTelegramHost(url) {
            throw TVError.unsupported(L10n.text("Only public Telegram channels can be added. Invite links and private channels have no public preview."))
        }
        let (data, finalURL) = try await get(url, headers: ["User-Agent": Self.subscriptionUserAgent])
        if let bundle = CatPawOpen.bundle(data, at: finalURL) { return try await CatPawOpen.subscription(bundle: bundle, origin: finalURL, http: self) }
        return try await Subscription.parse(data, origin: finalURL).sniffingScripts(http: self)
    }
}
