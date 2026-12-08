import Foundation
import Testing
@testable import Sesame

/// Runs against a real API (tokens signed by Node `jose`, verified by CryptoKit).
/// Skipped unless the variables below point to a Sésame API and a test license.
let e2e = ProcessInfo.processInfo.environment

@Suite(.enabled(if: e2e["SESAME_E2E_API"] != nil), .serialized)
struct EndToEnd {
    let api = URL(string: e2e["SESAME_E2E_API"] ?? "http://127.0.0.1")!
    let product = e2e["SESAME_E2E_PRODUCT"] ?? ""
    let pk = e2e["SESAME_E2E_PK"] ?? ""
    let key = e2e["SESAME_E2E_KEY"] ?? ""

    func sesame(store: SesameStore, refresh: TimeInterval = 24 * 3600, transport: SesameTransport = URLSessionTransport()) -> Sesame {
        // No embedded keys: also exercises the JWKS endpoint.
        Sesame(productID: product, publicKey: pk, apiURL: api, allowTestLicenses: true,
               refreshInterval: refresh, store: store, transport: transport)
    }

    @Test func activateValidateDeactivate() async throws {
        let store = MemoryStore()
        let s = sesame(store: store)

        let lic = try await s.activate(key: key.lowercased())
        #expect(lic.has("pro"))
        #expect(lic.isTest)
        guard case let .licensed(l) = await s.status() else { Issue.record("not licensed"); return }
        #expect(l.id == lic.id)

        // Forced online renewal (validate with the current token).
        let counting = Counting()
        guard case .licensed = await sesame(store: store, refresh: 0, transport: counting).status() else {
            Issue.record("validate failed"); return
        }
        #expect(counting.paths.contains("/v1/public/validate"))

        try await s.deactivate()
        #expect(await s.status() == .unlicensed(.noLicense))
    }

    @Test func errorsComeBackWithTheirCode() async {
        let s = sesame(store: MemoryStore())
        do {
            try await s.activate(key: "TEST-NOPE-2222-2222-2222-2222-2222")
            Issue.record("activated an unknown key")
        } catch let SesameError.api(status, code, _, fix) {
            #expect(status == 400 || status == 403 || status == 404)
            #expect(!code.isEmpty)
            #expect(fix != nil)
        } catch {
            Issue.record("unexpected \(error)")
        }
    }

    @Test func keychainStoreRoundTrip() {
        let store = KeychainStore(productID: "prod_e2e_\(UUID().uuidString)")
        store.write("token", Data("abc".utf8))
        #expect(store.read("token") == Data("abc".utf8))
        store.write("token", nil)
        #expect(store.read("token") == nil)
    }
}

/// Real network, but remembers which paths were called.
final class Counting: SesameTransport, @unchecked Sendable {
    let inner = URLSessionTransport()
    var paths: [String] = []
    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        paths.append(request.url!.path)
        return try await inner.send(request)
    }
}

/// Path 8 (updates): the harness publishes 1.0.0, then 1.1.0 after the limited license's updates end.
@Suite(.enabled(if: ProcessInfo.processInfo.environment["SESAME_E2E_LIMITED_KEY"] != nil), .serialized)
struct UpdatesEndToEnd {
    let e2e = ProcessInfo.processInfo.environment
    func sesame() -> Sesame {
        Sesame(productID: e2e["SESAME_E2E_PRODUCT"]!, publicKey: e2e["SESAME_E2E_PK"]!,
               apiURL: URL(string: e2e["SESAME_E2E_API"]!)!, allowTestLicenses: true, store: EphemeralStore())
    }

    final class EphemeralStore: SesameStore, @unchecked Sendable {
        var items: [String: Data] = [:]
        func read(_ key: String) -> Data? { items[key] }
        func write(_ key: String, _ value: Data?) { items[key] = value }
    }

    @Test func coveredLicenseGetsTheUpdate() async throws {
        let s = sesame()
        _ = try await s.activate(key: e2e["SESAME_E2E_KEY"]!)
        let u = try await s.checkForUpdate(currentVersion: "1.0.0")
        #expect(u.available)
        #expect(u.latestVersion == "1.1.0")
        #expect(u.blockedVersion == nil)
        #expect(u.downloadURL?.path.hasSuffix("/download") == true)
        // No deactivate: the EndToEnd suite shares this key and machine, and runs in parallel.
    }

    @Test func expiredUpdatesHideTheNewVersion() async throws {
        let s = sesame()
        _ = try await s.activate(key: e2e["SESAME_E2E_LIMITED_KEY"]!)
        let u = try await s.checkForUpdate(currentVersion: "1.0.0")
        #expect(!u.available)
        #expect(u.latestVersion == "1.0.0")
        #expect(u.blockedVersion == "1.1.0")
        #expect(u.renewURL != nil)
        // Sparkle gets the same cut: the appcast for this license has no 1.1.0.
        var request = URLRequest(url: s.appcastURL())
        for (k, v) in s.updateHeaders() { request.setValue(v, forHTTPHeaderField: k) }
        let (data, _) = try await URLSession.shared.data(for: request)
        let xml = String(decoding: data, as: UTF8.self)
        #expect(xml.contains("<sparkle:version>100</sparkle:version>"))
        #expect(!xml.contains("<sparkle:version>110</sparkle:version>"))
        try await s.deactivate()
    }
}
