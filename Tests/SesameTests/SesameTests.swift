import CryptoKit
import Foundation
import Testing
@testable import Sesame

// MARK: - Helpers

let productID = "prod_TEST"
let api = URL(string: "https://api.sesame.test")!
let hardware = "HW-UUID-1"
let localFingerprint = Fingerprint.compute(productID: productID, hardwareID: hardware)!

/// Signs tokens like the API does (EdDSA compact JWS).
struct Signer {
    let key = Curve25519.Signing.PrivateKey()
    var kid = "k_test"
    var publicX: String { key.publicKey.rawRepresentation.base64URLEncoded() }

    func token(_ overrides: [String: Any?] = [:], header: [String: Any]? = nil, kid: String? = nil) -> String {
        let t = Int(Date().timeIntervalSince1970)
        var claims: [String: Any] = [
            "iss": "https://api.sesame.test", "sub": "lic_1", "aud": productID, "prd": productID,
            "mch": localFingerprint, "mode": "test", "status": "active", "ent": ["pro"],
            "iat": t, "exp": t + 14 * 86400,
        ]
        for (k, v) in overrides {
            if let v { claims[k] = v } else { claims.removeValue(forKey: k) }
        }
        let h = header ?? ["alg": "EdDSA", "typ": "sesame-license+jwt", "kid": kid ?? self.kid]
        let enc = { (o: Any) in try! JSONSerialization.data(withJSONObject: o).base64URLEncoded() }
        let input = "\(enc(h)).\(enc(claims))"
        let sig = try! key.signature(for: Data(input.utf8))
        return "\(input).\(sig.base64URLEncoded())"
    }

    /// This key vouching for `other` (what the API serves in the JWKS `endorsements`).
    func endorse(_ other: Signer) -> String {
        let m = "sesame-key-endorsement:v1:\(productID):\(other.kid):\(other.publicX)"
        return try! key.signature(for: Data(m.utf8)).base64URLEncoded()
    }
}

/// Answers requests from a closure and records them.
final class FakeTransport: SesameTransport, @unchecked Sendable {
    var handler: (URLRequest) throws -> (Int, Data)
    var requests: [URLRequest] = []

    init(_ handler: @escaping (URLRequest) throws -> (Int, Data)) { self.handler = handler }

    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        requests.append(request)
        let (status, data) = try handler(request)
        return (data, HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!)
    }

    static func token(_ t: String) -> (Int, Data) { (200, try! JSONSerialization.data(withJSONObject: ["token": t])) }
    static func problem(_ status: Int, _ code: String) -> (Int, Data) {
        (status, try! JSONSerialization.data(withJSONObject: ["code": code, "detail": "d", "fix": "f"]))
    }
}

final class Clock: @unchecked Sendable {
    var date = Date()
}

func body(_ r: URLRequest) -> [String: String] {
    (try? JSONSerialization.jsonObject(with: r.httpBody ?? Data())) as? [String: String] ?? [:]
}

func makeSesame(
    _ signer: Signer, store: SesameStore = MemoryStore(), transport: SesameTransport = FakeTransport { _ in throw URLError(.notConnectedToInternet) },
    clock: Clock = Clock(), allowTest: Bool = true, embedKeys: Bool = true, publicKey: String = "pk_test_x"
) -> Sesame {
    Sesame(
        productID: productID, publicKey: publicKey,
        verificationKeys: embedKeys ? [signer.kid: signer.publicX] : [:],
        apiURL: api, allowTestLicenses: allowTest, store: store, transport: transport,
        now: { clock.date }, hardwareID: hardware
    )
}

// MARK: - Offline verification

@Suite struct Verification {
    let s = Signer()
    var v: TokenVerifier { TokenVerifier(keys: [s.kid: Data(base64URL: s.publicX)!], productID: productID, issuer: "https://api.sesame.test") }

    @Test func acceptsAValidToken() throws {
        let c = try v.verify(s.token(), fingerprint: localFingerprint)
        #expect(c.sub == "lic_1")
        #expect(c.ent == ["pro"])
    }

    @Test func refusesTampering() {
        let t = s.token()
        var parts = t.split(separator: ".").map(String.init)
        // Swap the payload for one granting more, keep the signature.
        parts[1] = try! JSONSerialization.data(withJSONObject: ["sub": "lic_1", "ent": ["pro", "enterprise"]]).base64URLEncoded()
        #expect(throws: TokenError.badSignature) { try v.verify(parts.joined(separator: "."), fingerprint: localFingerprint) }
    }

    @Test func refusesAnotherSigner() {
        #expect(throws: TokenError.badSignature) { try v.verify(Signer().token(), fingerprint: localFingerprint) }
    }

    @Test func refusesAnotherProductMachineOrIssuer() {
        #expect(throws: TokenError.wrongProduct) { try v.verify(s.token(["aud": "prod_OTHER"]), fingerprint: localFingerprint) }
        #expect(throws: TokenError.wrongMachine) { try v.verify(s.token(), fingerprint: String(repeating: "0", count: 64)) }
        #expect(throws: TokenError.wrongIssuer) { try v.verify(s.token(["iss": "https://evil.test"]), fingerprint: localFingerprint) }
    }

    @Test func refusesOtherAlgorithmsAndUnknownKeys() {
        #expect(throws: TokenError.unsupportedAlgorithm) {
            try v.verify(s.token(header: ["alg": "none", "typ": "sesame-license+jwt", "kid": s.kid]), fingerprint: localFingerprint)
        }
        #expect(throws: TokenError.unknownKey(kid: "k_other")) { try v.verify(s.token(kid: "k_other"), fingerprint: localFingerprint) }
        #expect(throws: TokenError.malformed) { try v.verify("a.b", fingerprint: localFingerprint) }
    }

    @Test func fingerprintIsSaltedPerProductAndHidesTheHardwareID() {
        let a = Fingerprint.compute(productID: "prod_A", hardwareID: "same")!
        let b = Fingerprint.compute(productID: "prod_B", hardwareID: "same")!
        #expect(a != b)
        #expect(a.count == 64 && !a.contains("same"))
        #expect(Fingerprint.hardwareUUID() != nil) // runs on a real Mac
    }
}

// MARK: - Status

@Suite struct StatusFlow {
    let s = Signer()

    @Test func noTokenMeansUnlicensed() async {
        #expect(await makeSesame(s).status() == .unlicensed(.noLicense))
    }

    @Test func activateThenWorkOfflineWithEntitlements() async throws {
        let transport = FakeTransport { _ in FakeTransport.token(Signer.shared.token()) }
        let sesame = makeSesame(Signer.shared, transport: transport)
        let lic = try await sesame.activate(key: " test-ntch-7k4q-m2xd-9pra-x8gd-h3vb ")
        #expect(lic.has("pro"))
        let sent = body(transport.requests[0])
        #expect(sent["key"] == "TEST-NTCH-7K4Q-M2XD-9PRA-X8GD-H3VB")
        #expect(sent["fingerprint"] == localFingerprint)
        #expect(transport.requests[0].value(forHTTPHeaderField: "Authorization") == "Bearer pk_test_x")

        transport.handler = { _ in throw URLError(.notConnectedToInternet) }
        guard case let .licensed(l) = await sesame.status() else { Issue.record("not licensed"); return }
        #expect(l.entitlements == ["pro"])
    }

    @Test func neverTrustsAnUnsignedServerAnswer() async {
        let transport = FakeTransport { _ in FakeTransport.token(Signer().token()) } // wrong key
        let sesame = makeSesame(s, transport: transport)
        await #expect(throws: SesameError.invalidToken(.badSignature)) { try await sesame.activate(key: "TEST-A") }
        #expect(await sesame.status() == .unlicensed(.noLicense))
    }

    @Test func offlineGraceRunsOutThenRenewsOnline() async {
        let store = MemoryStore()
        let clock = Clock()
        store.write("token", Data(s.token(["exp": Int(clock.date.timeIntervalSince1970) + 3600]).utf8))
        let transport = FakeTransport { _ in throw URLError(.notConnectedToInternet) }
        let sesame = makeSesame(s, store: store, transport: transport, clock: clock)

        clock.date += 2 * 3600
        #expect(await sesame.status() == .unlicensed(.offlineTooLong))

        let fresh = s.token(["iat": Int(clock.date.timeIntervalSince1970), "exp": Int(clock.date.timeIntervalSince1970) + 86400])
        transport.handler = { _ in FakeTransport.token(fresh) }
        guard case .licensed = await sesame.status() else { Issue.record("not renewed"); return }
        #expect(body(transport.requests.last!)["token"] != nil)
    }

    @Test func revocationSeenOnlineLocksTheApp() async {
        let store = MemoryStore()
        let clock = Clock()
        store.write("token", Data(s.token(["iat": Int(clock.date.timeIntervalSince1970) - 2 * 86400]).utf8))
        let sesame = makeSesame(s, store: store, transport: FakeTransport { _ in FakeTransport.problem(403, "license_revoked") }, clock: clock)
        #expect(await sesame.status() == .unlicensed(.revoked))
        #expect(store.read("token") == nil)
    }

    @Test func networkErrorKeepsAValidToken() async {
        let store = MemoryStore()
        let clock = Clock()
        store.write("token", Data(s.token(["iat": Int(clock.date.timeIntervalSince1970) - 2 * 86400]).utf8))
        let sesame = makeSesame(s, store: store, clock: clock)
        guard case .licensed = await sesame.status() else { Issue.record("locked while offline"); return }
    }

    @Test func clockMovedBackIsRefused() async {
        let store = MemoryStore()
        let clock = Clock()
        store.write("token", Data(s.token().utf8))
        let sesame = makeSesame(s, store: store, clock: clock)
        guard case .licensed = await sesame.status() else { Issue.record("not licensed"); return }
        clock.date -= 3 * 86400 // user sets the clock back to stretch the license
        #expect(await sesame.status() == .unlicensed(.clockTampered))
        clock.date += 3 * 86400
        guard case .licensed = await sesame.status() else { Issue.record("not restored"); return }
    }

    @Test func trialCountsDaysAndEnds() async {
        let store = MemoryStore()
        let clock = Clock()
        let t = Int(clock.date.timeIntervalSince1970)
        store.write("token", Data(s.token(["status": "trialing", "trial_end": t + 3 * 86400 - 60, "exp": t + 30 * 86400]).utf8))
        let sesame = makeSesame(s, store: store, clock: clock)
        guard case let .trial(days, _) = await sesame.status() else { Issue.record("no trial"); return }
        #expect(days == 3)
        clock.date += 3 * 86400
        #expect(await sesame.status() == .unlicensed(.expired))
    }

    @Test func aLicenseThatExpiredLocksEvenWithinTheOfflinePeriod() async {
        let store = MemoryStore()
        let clock = Clock()
        let t = Int(clock.date.timeIntervalSince1970)
        store.write("token", Data(s.token(["lxp": t + 3600, "exp": t + 14 * 86400]).utf8))
        let sesame = makeSesame(s, store: store, clock: clock)
        guard case .licensed = await sesame.status() else { Issue.record("not licensed"); return }
        clock.date += 2 * 3600
        #expect(await sesame.status() == .unlicensed(.expired))
    }

    @Test func pastDueStaysUsableWithAFlag() async {
        let store = MemoryStore()
        store.write("token", Data(s.token(["status": "past_due"]).utf8))
        guard case let .licensed(l) = await makeSesame(s, store: store).status() else { Issue.record("locked"); return }
        #expect(l.paymentIssue)
    }

    @Test func testLicensesAreRefusedInRelease() async {
        let store = MemoryStore()
        store.write("token", Data(s.token().utf8))
        #expect(await makeSesame(s, store: store, allowTest: false, publicKey: "pk_live_x").status() == .unlicensed(.testLicenseInRelease))
        await #expect(throws: SesameError.testLicenseInRelease) {
            try await makeSesame(s, allowTest: false, publicKey: "pk_live_x").activate(key: "TEST-ABCD")
        }
        #expect(await makeSesame(s, allowTest: false).status() == .unlicensed(.testLicenseInRelease))
    }

    @Test func fetchesAndCachesTheKeySetWhenNotEmbedded() async throws {
        let jwks = try JSONSerialization.data(withJSONObject: ["keys": [["kty": "OKP", "crv": "Ed25519", "x": s.publicX, "kid": s.kid]]])
        let token = s.token()
        let transport = FakeTransport { r in
            r.url!.path.hasSuffix("/keys") ? (200, jwks) : FakeTransport.token(token)
        }
        let store = MemoryStore()
        let sesame = makeSesame(s, store: store, transport: transport, embedKeys: false)
        try await sesame.activate(key: "TEST-A")
        transport.handler = { _ in throw URLError(.notConnectedToInternet) }
        guard case .licensed = await sesame.status() else { Issue.record("cache not used offline"); return }
        #expect(transport.requests.filter { $0.url!.path.hasSuffix("/keys") }.count == 1)
    }

    @Test func survivesAKeyRotationWithEmbeddedKeys() async throws {
        // The app embeds the old key; the server now signs with a new one.
        let rotated = Signer(kid: "k_new")
        let jwks = try JSONSerialization.data(withJSONObject: [
            "keys": [
                ["kty": "OKP", "crv": "Ed25519", "x": s.publicX, "kid": s.kid],
                ["kty": "OKP", "crv": "Ed25519", "x": rotated.publicX, "kid": rotated.kid],
            ],
            "endorsements": [rotated.kid: [s.kid: s.endorse(rotated)]],
        ])
        let token = rotated.token()
        let transport = FakeTransport { r in
            r.url!.path.hasSuffix("/keys") ? (200, jwks) : FakeTransport.token(token)
        }
        let store = MemoryStore()
        let sesame = makeSesame(s, store: store, transport: transport)
        try await sesame.activate(key: "TEST-A")
        // Next launch, offline: the fetched key set was kept.
        transport.handler = { _ in throw URLError(.notConnectedToInternet) }
        guard case .licensed = await sesame.status() else { Issue.record("locked out after rotation"); return }
        // A key the server does not publish is still refused.
        #expect(throws: TokenError.unknownKey(kid: "k_other")) {
            try TokenVerifier(keys: try Sesame.parseJWKS(jwks), productID: productID, issuer: "https://api.sesame.test")
                .verify(Signer(kid: "k_other").token(), fingerprint: localFingerprint)
        }
    }

    @Test func refusesADownloadedOrCachedKeyNoEmbeddedKeySigned() async throws {
        let forger = Signer(kid: "k_forged")
        let jwks = try JSONSerialization.data(withJSONObject: [
            "keys": [["kty": "OKP", "crv": "Ed25519", "x": forger.publicX, "kid": forger.kid]],
            // Signed by itself, and a garbage signature claiming to be the embedded key.
            "endorsements": [forger.kid: [forger.kid: forger.endorse(forger), s.kid: forger.endorse(forger)]],
        ])
        let transport = FakeTransport { r in
            r.url!.path.hasSuffix("/keys") ? (200, jwks) : FakeTransport.token(forger.token())
        }
        await #expect(throws: (any Error).self) {
            try await makeSesame(s, transport: transport).activate(key: "TEST-A")
        }
        // The same set written into the store by hand: the forged token is still refused offline.
        let store = MemoryStore()
        store.write("jwks", jwks)
        store.write("token", Data(forger.token().utf8))
        guard case .unlicensed = await makeSesame(s, store: store).status() else {
            Issue.record("forged key accepted from the cache"); return
        }
    }

    @Test func deactivateFreesTheSeat() async throws {
        let store = MemoryStore()
        store.write("token", Data(s.token().utf8))
        let transport = FakeTransport { _ in (204, Data()) }
        let sesame = makeSesame(s, store: store, transport: transport)
        try await sesame.deactivate()
        #expect(transport.requests[0].url!.path == "/v1/public/deactivate")
        #expect(await sesame.status() == .unlicensed(.noLicense))
    }

    @Test func apiErrorsCarryTheirFix() async {
        let sesame = makeSesame(s, transport: FakeTransport { _ in FakeTransport.problem(403, "too_many_machines") })
        await #expect(throws: SesameError.api(status: 403, code: "too_many_machines", detail: "d", fix: "f")) {
            try await sesame.activate(key: "TEST-A")
        }
    }
}

extension Signer {
    static let shared = Signer()
}

@Suite struct UpdateFeedTests {
    final class MemoryStore: SesameStore, @unchecked Sendable {
        var items: [String: Data] = [:]
        func read(_ key: String) -> Data? { items[key] }
        func write(_ key: String, _ value: Data?) { items[key] = value }
    }

    @Test func buildsTheSparkleFeedURLAndHeaders() {
        let store = MemoryStore()
        let sesame = Sesame(
            productID: "prod_ABC",
            publicKey: "pk_test_123",
            apiURL: URL(string: "https://api.example.test")!,
            store: store,
            hardwareID: "hw"
        )
        #expect(sesame.appcastURL().absoluteString == "https://api.example.test/v1/public/appcast/prod_ABC.xml")
        #expect(sesame.appcastURL(channel: "beta").absoluteString.hasSuffix("prod_ABC.xml?channel=beta"))
        #expect(sesame.updateHeaders() == ["Authorization": "Bearer pk_test_123"])
        store.write("token", Data("tok".utf8))
        #expect(sesame.updateHeaders()["Sesame-License-Token"] == "tok")
    }
}


// MARK: - License window model

@MainActor @Suite struct LicenseModelTests {
    let s = Signer()

    @Test func activatesThenShowsLicensed() async throws {
        let token = s.token()
        let model = LicenseModel(sesame: makeSesame(s, transport: FakeTransport { _ in FakeTransport.token(token) }))
        await model.refresh()
        #expect(model.status == .unlicensed(.noLicense))
        model.key = "  TEST-ABCD  "
        await model.activate()
        #expect(model.message == nil)
        #expect(model.key == "")
        guard case .licensed = model.status else { Issue.record("not licensed"); return }
    }

    @Test func showsTheFixOfAnAPIError() async {
        let model = LicenseModel(sesame: makeSesame(s, transport: FakeTransport { _ in FakeTransport.problem(403, "too_many_machines") }))
        model.key = "TEST-ABCD"
        await model.activate()
        #expect(model.message == "f")
        #expect(model.key == "TEST-ABCD")
        #expect(model.status == .unlicensed(.noLicense))
    }

    @Test func explainsOfflineErrors() {
        #expect(LicenseModel.describe(SesameError.network("x")).contains("connection"))
        #expect(LicenseModel.describe(UnlicensedReason.clockTampered).contains("date"))
    }

    @Test func speaksFrenchWithTheFrenchTexts() async {
        let fr = LicenseView.Texts.french
        let model = LicenseModel(
            sesame: makeSesame(s, transport: FakeTransport { _ in FakeTransport.problem(403, "too_many_machines") }),
            texts: fr
        )
        model.key = "TEST-ABCD"
        await model.activate()
        #expect(model.message?.contains("nombre maximal de Mac") == true)
        // Unknown codes fall back to the API's fix.
        #expect(fr.error(SesameError.api(status: 400, code: "something_new", detail: nil, fix: "f")) == "f")
        #expect(fr.error(SesameError.network("x")).contains("connexion"))
        #expect(fr.unlicensed(.clockTampered).contains("date"))
        #expect(fr.trialDaysLeft(1) == "1 jour d'essai restant")
        // The English defaults are unchanged.
        #expect(LicenseView.Texts().unlicensed(.expired) == "Your license has expired.")
    }
}
