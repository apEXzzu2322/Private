import CryptoKit
import Foundation
import Security

/// A Yingxia account, kept by the accounts server (the private yingxia-accounts repo): who signed in (with Apple or
/// Telegram), and the Pro entitlement an existing account may still carry (it unlocks the Pro app icons and is what
/// sources read as `yingxia_tier`/`yingxia_skus`). The app keeps the session token in the keychain and the last copy
/// of the account in its preferences, so Settings shows it at once and Pro holds offline. Fields an older server or a
/// saved copy still sends (points, feedback, audiences, supporters, leaderboards) are simply not decoded.
public struct Account: Codable, Sendable, Equatable {
    public struct Identity: Codable, Sendable, Equatable, Identifiable {
        /// `apple` or `telegram`.
        public var provider: String
        /// An email address, @username or name.
        public var label: String
        public var created: Double
        /// Telegram's numeric user ID (nil for Apple, whose ID stays on the server).
        public var subject: String?
        public var id: String { provider }
    }

    public struct Pro: Codable, Sendable, Equatable {
        public var active: Bool
        /// Unix seconds; nil when never Pro.
        public var until: Double?
        public var lifetime: Bool
    }

    /// What the server signed: the person and when Pro ends. `ProEntitlement.until` checks it.
    public struct Entitlement: Codable, Sendable, Equatable {
        public var payload: String
        public var signature: String
    }

    public var id: String
    public var name: String
    public var identities: [Identity]
    /// Optional so an account without it (an older saved copy, a server that stopped sending it) still decodes.
    public var pro: Pro?
    /// Core: given by the developer, without Pro; sources read it as `yingxia_tier`. Nil from a server from before.
    public var core: Pro?
    public var entitlement: Entitlement?
    /// The SKU IDs of the Pro bought (yingxia-accounts src/skus.ts), e.g. `ifdian-pro-2`; sources read them as
    /// `yingxia_skus`. Nil from a server from before.
    public var skus: [String]?

    public func has(_ provider: String) -> Bool { identities.contains { $0.provider == provider } }
    /// Telegram's public profile picture, when its identity has a public username.
    public var telegramAvatar: URL? {
        guard let label = identities.first(where: { $0.provider == "telegram" })?.label,
              label.range(of: #"^@[A-Za-z0-9_]{1,32}$"#, options: .regularExpression) != nil
        else { return nil }
        return URL(string: "https://t.me/i/userpic/320/\(label.dropFirst()).jpg")
    }
    /// The name, or how they signed in.
    public var displayName: String { name.isEmpty ? identities.first?.label ?? "" : name }
}

/// The accounts server's routes.
public enum AccountService {
    public static let address = URL(string: "https://yingxia-accounts.getmegaportal.com")!

    /// Debug builds take another server with `-qaAccounts <url>`, or the one built in with `ACCOUNTS_SERVER=<url>`.
    static var base: URL {
        #if DEBUG
        if let text = UserDefaults.standard.string(forKey: "qaAccounts"), let url = URL(string: text) { return url }
        if let text = Bundle.main.object(forInfoDictionaryKey: "YingxiaAccountsServer") as? String, !text.isEmpty,
           let url = URL(string: text) { return url }
        #endif
        return address
    }

    public enum Failure: LocalizedError, Equatable {
        case signedOut, rejected, identityTaken, expired, tooMany, unavailable, failed
        public var errorDescription: String? {
            switch self {
            case .signedOut: L10n.text("You've been signed out. Sign in again.")
            case .rejected: L10n.text("Couldn't sign in. Please try again.")
            case .identityTaken: L10n.text("This sign-in already belongs to another Yingxia account.")
            case .expired: L10n.text("This sign-in link has expired. Start again.")
            case .tooMany: L10n.text("Too many tries. Wait a minute and try again.")
            case .unavailable: L10n.text("Accounts aren't available right now. Please try again later.")
            case .failed: L10n.text("Couldn't reach the server. Please try again.")
            }
        }
    }

    public struct SignIn: Sendable {
        /// A new session; nil when an account already signed in only gained a way to sign in.
        public let token: String?
        public let account: Account
    }

    /// A sign-in finished somewhere else: in the Telegram bot, or on Apple's web page (yingxia-accounts
    /// src/appleweb.ts). The app asks with `code` until it is done.
    public struct PendingLogin: Codable, Sendable, Equatable {
        public let code: String
        /// Telegram: t.me/<bot>?start=<code>, whose Start finishes the sign-in. Apple: the page that goes on to Apple's
        /// sign-in (a web sheet, or a QR code on Apple TV); its ticket isn't `code`.
        public let url: URL
        public let expires: Double
    }
    public typealias TelegramLogin = PendingLogin

    private struct SignInBody: Decodable { let token: String?; let account: Account }
    private struct ErrorBody: Decodable { let error: String }

    private static func call(_ path: String, method: String = "POST", body: [String: String]? = nil, token: String? = nil,
                             session: URLSession = .shared) async throws -> (Data, Int) {
        var request = URLRequest(url: base.appending(path: path), timeoutInterval: 20)
        request.httpMethod = method
        if let token { request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization") }
        if let body {
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = try JSONEncoder().encode(body)
        }
        let data: Data, response: URLResponse
        do { (data, response) = try await session.data(for: request) } catch { throw Failure.failed }
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        switch status {
        case 200..<300: return (data, status)
        case 401: throw Failure.signedOut
        case 409 where (try? JSONDecoder().decode(ErrorBody.self, from: data))?.error == "identity_taken": throw Failure.identityTaken
        case 410: throw Failure.expired
        case 429: throw Failure.tooMany
        case 503: throw Failure.unavailable
        default: throw Failure.failed
        }
    }

    private struct AvailableBody: Decodable { let available: Bool }

    /// Whether the server offers Sign in with Apple on Apple's web page (yingxia-accounts src/appleweb.ts): for builds
    /// that can't show the system's sheet. False from a server without it (404).
    public static func appleWebAvailable() async throws -> Bool {
        var request = URLRequest(url: base.appending(path: "v1/auth/apple/web"), timeoutInterval: 20)
        request.cachePolicy = .reloadIgnoringLocalCacheData
        let data: Data, response: URLResponse
        do { (data, response) = try await URLSession.shared.data(for: request) } catch { throw Failure.failed }
        switch (response as? HTTPURLResponse)?.statusCode ?? 0 {
        case 200: return (try? JSONDecoder().decode(AvailableBody.self, from: data))?.available ?? false
        case 404, 405: return false
        default: throw Failure.failed
        }
    }

    /// Starts Sign in with Apple on Apple's web page; `token`: already signed in, so Apple joins that account.
    public static func startAppleWeb(token: String?) async throws -> PendingLogin {
        let (data, _) = try await call("v1/auth/apple/web", body: device, token: token)
        return try JSONDecoder().decode(PendingLogin.self, from: data)
    }

    /// The sign-in once the person finished on Apple's page, nil while it is still waiting. 409: that Apple ID belongs
    /// to another account (`identityTaken`).
    public static func pollAppleWeb(code: String, token: String?) async throws -> SignIn? {
        let (data, status) = try await call("v1/auth/apple/web/poll", body: ["code": code], token: token)
        if status == 202 { return nil }
        let decoded = try JSONDecoder().decode(SignInBody.self, from: data)
        return SignIn(token: decoded.token, account: decoded.account)
    }

    /// The install and platform, as the server asks for them at sign-in.
    private static var device: [String: String] { ["install": DeviceInfo.install, "platform": DeviceInfo.platform] }

    /// `token`: already signed in (with Telegram), so Apple joins that account.
    public static func signInWithApple(identityToken: String, authorizationCode: String?, name: String?, token: String?) async throws -> SignIn {
        var body = device
        body["identityToken"] = identityToken
        if let authorizationCode { body["authorizationCode"] = authorizationCode }
        if let name, !name.isEmpty { body["name"] = name }
        do {
            let (data, _) = try await call("v1/auth/apple", body: body, token: token)
            let decoded = try JSONDecoder().decode(SignInBody.self, from: data)
            return SignIn(token: decoded.token, account: decoded.account)
        } catch Failure.signedOut where token == nil {
            throw Failure.rejected // without a session, a 401 means Apple's token didn't check out
        }
    }

    public static func startTelegram(token: String?) async throws -> TelegramLogin {
        let (data, _) = try await call("v1/auth/telegram", body: device, token: token)
        return try JSONDecoder().decode(TelegramLogin.self, from: data)
    }

    /// The sign-in once the bot has seen it, nil while it is still waiting.
    public static func pollTelegram(code: String, token: String?) async throws -> SignIn? {
        let (data, status) = try await call("v1/auth/telegram/poll", body: ["code": code], token: token)
        if status == 202 { return nil }
        let decoded = try JSONDecoder().decode(SignInBody.self, from: data)
        return SignIn(token: decoded.token, account: decoded.account)
    }

    public static func account(token: String) async throws -> Account {
        let (data, _) = try await call("v1/me", method: "GET", token: token)
        return try JSONDecoder().decode(Account.self, from: data)
    }

    public static func signOut(token: String) async {
        _ = try? await call("v1/sign-out", token: token)
    }

    /// Deletes the account and everything the server keeps about the person; Apple's sign-in is revoked too.
    public static func delete(token: String) async throws {
        _ = try await call("v1/me", method: "DELETE", token: token)
    }
}

/// Pro, as the app knows it offline: the server's signed entitlement, checked with its Ed25519 public key. The
/// private key is the accounts server's ENTITLEMENT_KEY secret.
public enum ProEntitlement {
    static let publicKey = "Z+s/rd1C+C0Nf5M7LNT0oWnzq2EsSK7f8uWEZ1HnJLE="

    private struct Payload: Decodable { let v: Int; let user: String; let until: Double }

    /// When Pro ends for `user`, or nil when the entitlement isn't the server's, is someone else's, or gives no Pro.
    public static func until(_ entitlement: Account.Entitlement, user: String) -> Date? {
        until(entitlement, user: user, key: publicKey)
    }

    static func until(_ entitlement: Account.Entitlement, user: String, key: String) -> Date? {
        guard let raw = Data(base64Encoded: key), let publicKey = try? Curve25519.Signing.PublicKey(rawRepresentation: raw),
              let payload = Data(base64URL: entitlement.payload), let signature = Data(base64URL: entitlement.signature),
              publicKey.isValidSignature(signature, for: payload),
              let decoded = try? JSONDecoder().decode(Payload.self, from: payload),
              decoded.v == 1, decoded.user == user, decoded.until > 0 else { return nil }
        return Date(timeIntervalSince1970: decoded.until)
    }
}

extension Data {
    init?(base64URL text: String) {
        var plain = text.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        plain += String(repeating: "=", count: (4 - plain.count % 4) % 4)
        self.init(base64Encoded: plain)
    }
}

/// The session token, in the keychain (this device only). QA runs with `-qaIsolatedData` keep their own. A pending
/// Telegram sign-in is kept beside it (#5918): its code can be exchanged for a session, so it gets the session's
/// storage, not UserDefaults'.
public enum AccountKeychain {
    static var service: String {
        "com.jo32.yingxia.account" + (UserDefaults.standard.bool(forKey: "qaIsolatedData") ? ".qa" : "")
    }

    private static func query(_ account: String) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service, kSecAttrAccount as String: account]
    }

    private static func data(_ account: String) -> Data? {
        var query = query(account)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var item: CFTypeRef?
        guard Keychain.copyMatching(query as CFDictionary, &item) == errSecSuccess else { return nil }
        return item as? Data
    }

    private static func save(_ data: Data?, account: String) {
        Keychain.delete(query(account) as CFDictionary)
        guard let data else { return }
        var item = query(account)
        item[kSecValueData as String] = data
        item[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        Keychain.add(item as CFDictionary, nil)
    }

    public static func token() -> String? {
        data("session").flatMap { String(data: $0, encoding: .utf8) }
    }

    public static func save(_ token: String?) {
        save(token.map { Data($0.utf8) }, account: "session")
    }

    public static func telegramLogin() -> AccountService.TelegramLogin? {
        data("telegram-login").flatMap { try? JSONDecoder().decode(AccountService.TelegramLogin.self, from: $0) }
    }

    public static func saveTelegramLogin(_ login: AccountService.TelegramLogin?) {
        save(login.flatMap { try? JSONEncoder().encode($0) }, account: "telegram-login")
    }
}
