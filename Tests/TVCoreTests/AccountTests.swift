import CryptoKit
import Foundation
import Testing
@testable import TVCore

private func base64URL(_ data: Data) -> String {
    data.base64EncodedString().replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
}

private func signed(_ json: String, by key: Curve25519.Signing.PrivateKey) throws -> Account.Entitlement {
    let payload = Data(json.utf8)
    return Account.Entitlement(payload: base64URL(payload), signature: base64URL(try key.signature(for: payload)))
}

@Test func entitlementOfTheServerSaysWhenProEnds() throws {
    let key = Curve25519.Signing.PrivateKey()
    let publicKey = key.publicKey.rawRepresentation.base64EncodedString()
    let entitlement = try signed(#"{"v":1,"user":"u_ABC","until":1900000000,"issued":1800000000}"#, by: key)
    #expect(ProEntitlement.until(entitlement, user: "u_ABC", key: publicKey) == Date(timeIntervalSince1970: 1_900_000_000))
    // Someone else's, or never Pro.
    #expect(ProEntitlement.until(entitlement, user: "u_OTHER", key: publicKey) == nil)
    let none = try signed(#"{"v":1,"user":"u_ABC","until":0,"issued":1800000000}"#, by: key)
    #expect(ProEntitlement.until(none, user: "u_ABC", key: publicKey) == nil)
}

@Test func entitlementNotSignedByTheServerIsIgnored() throws {
    let server = Curve25519.Signing.PrivateKey()
    let forger = Curve25519.Signing.PrivateKey()
    let publicKey = server.publicKey.rawRepresentation.base64EncodedString()
    let forged = try signed(#"{"v":1,"user":"u_ABC","until":1900000000,"issued":1800000000}"#, by: forger)
    #expect(ProEntitlement.until(forged, user: "u_ABC", key: publicKey) == nil)
    // A real signature over a changed payload.
    var edited = try signed(#"{"v":1,"user":"u_ABC","until":1900000000,"issued":1800000000}"#, by: server)
    edited.payload = base64URL(Data(#"{"v":1,"user":"u_ABC","until":4000000000,"issued":1800000000}"#.utf8))
    #expect(ProEntitlement.until(edited, user: "u_ABC", key: publicKey) == nil)
    // The app's own key is a valid Ed25519 key.
    #expect(try Curve25519.Signing.PublicKey(rawRepresentation: Data(base64Encoded: ProEntitlement.publicKey)!).rawRepresentation.count == 32)
}

@Test func accountDecodesWhatTheServerSends() throws {
    // As the server sends it, still carrying the fields this build no longer reads (points, feedback, audiences,
    // supporters, leaderboards, pull requests): they are ignored, not a decode failure, so an old saved copy or a
    // server that still sends them signs in as before.
    let json = #"""
    {"id":"u_4H90N92HX5RCQ8Z568P5","name":"Ann","identities":[{"provider":"apple","label":"a@privaterelay.appleid.com","created":1795239984},
    {"provider":"telegram","label":"@ann","created":1795239990,"subject":"777"}],"pro":{"active":true,"until":1797831984,"lifetime":false},
    "entitlement":{"payload":"eyJ2IjoxfQ","signature":"c2ln"},"skus":["ifdian-pro-2"],
    "feedback":{"sent":3,"adopted":2,"declined":1,"points":23,"rewardDays":0,"issues":[]},
    "points":{"total":1601,"days":0,"sent":1,"adopted":1,"pullRequests":3,"adjusted":0,"rules":{"daily":1,"sent":1,"sentPerDay":3,"adopted":100,"pullRequest":500}},
    "pullRequests":[{"number":1290,"title":"Sleep timer","merged":1795239984}],
    "supporter":{"paid":true,"shown":true},"leaderboard":{"shown":true},
    "social":{"id":"e44444444444444444444444","avatar":null,"sharing":true,"history":true},"telegramBot":"YingxiaBot"}
    """#
    let account = try JSONDecoder().decode(Account.self, from: Data(json.utf8))
    #expect(account.displayName == "Ann")
    #expect(account.has("telegram") && account.has("apple"))
    #expect(account.telegramAvatar?.absoluteString == "https://t.me/i/userpic/320/ann.jpg")
    #expect(account.skus == ["ifdian-pro-2"] && account.pro?.active == true)
    let noUsername = try JSONDecoder().decode(Account.self, from: Data(
        json.replacingOccurrences(of: #""label":"@ann""#, with: #""label":"Ann""#).utf8))
    #expect(noUsername.telegramAvatar == nil)
    let signedOut = try JSONDecoder().decode(Account.self, from: Data(json.replacingOccurrences(of: #""entitlement":{"payload":"eyJ2IjoxfQ","signature":"c2ln"}"#, with: #""entitlement":null"#).utf8))
    #expect(signedOut.entitlement == nil)
    // Without `pro` at all (a server that stopped sending it) the account still decodes.
    let noPro = try JSONDecoder().decode(Account.self, from: Data(
        #"{"id":"u_1","name":"","identities":[]}"#.utf8))
    #expect(noPro.pro == nil && noPro.displayName.isEmpty)
}
