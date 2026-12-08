import Foundation

/// A license as the app sees it, read from a verified token.
public struct License: Sendable, Equatable {
    public let id: String
    public let productID: String
    /// `active`, `trialing`, `past_due`, `expired`, `suspended` or `revoked`.
    public let status: String
    public let entitlements: [String]
    public let expiresAt: Date?
    public let updatesUntil: Date?
    public let trialEndsAt: Date?
    /// Past this date the app must reach the API once to keep working.
    public let validOfflineUntil: Date
    public let isTest: Bool

    /// A subscription payment failed: still usable, but the app may show a gentle banner.
    public var paymentIssue: Bool { status == "past_due" }

    public func has(_ entitlement: String) -> Bool { entitlements.contains(entitlement) }

    /// True if a release published at `date` is covered by the license's updates.
    public func coversUpdate(publishedAt date: Date) -> Bool { updatesUntil.map { date <= $0 } ?? true }

    init(_ c: LicenseClaims) {
        func date(_ s: Int?) -> Date? { s.map { Date(timeIntervalSince1970: TimeInterval($0)) } }
        id = c.sub
        productID = c.prd
        status = c.status
        entitlements = c.ent
        expiresAt = date(c.lxp)
        updatesUntil = date(c.upd)
        trialEndsAt = date(c.trialEnd)
        validOfflineUntil = Date(timeIntervalSince1970: TimeInterval(c.exp))
        isTest = c.mode == "test"
    }
}

public enum Status: Sendable, Equatable {
    case licensed(License)
    case trial(daysLeft: Int, License)
    case unlicensed(UnlicensedReason)
}

public enum UnlicensedReason: Sendable, Equatable {
    case noLicense
    case expired
    case revoked
    case suspended
    case machineDeactivated
    /// The token's offline period is over and the API could not be reached.
    case offlineTooLong
    /// The system clock went back in time: refused until it is right again.
    case clockTampered
    /// A `TEST-` license or a `pk_test_` key in a Release build.
    case testLicenseInRelease
    case invalidToken
    /// The hardware identifier could not be read.
    case noFingerprint
}

public enum SesameError: Error, Equatable, Sendable {
    /// The API refused the request. `code` is stable (see the API docs), `fix` says what to do.
    case api(status: Int, code: String, detail: String?, fix: String?)
    case network(String)
    case invalidToken(TokenError)
    case testLicenseInRelease
    case noFingerprint
    case noLicense
}

/// Entry point of the SDK.
///
/// ```swift
/// let sesame = Sesame(productID: "prod_…", publicKey: "pk_live_…")
/// switch await sesame.status() {
/// case .licensed(let lic): unlockPro(lic.entitlements)
/// case .trial(let daysLeft, _): showTrialBanner(daysLeft)
/// case .unlicensed: showLicenseWindow()
/// }
/// ```
public actor Sesame {
    public static let defaultAPI = URL(string: "https://api.sesamekeys.dev")!
    public static let isDebugBuild: Bool = {
        #if DEBUG
            true
        #else
            false
        #endif
    }()

    let productID: String
    let publicKey: String
    let apiURL: URL
    let issuer: String
    let allowTest: Bool
    let store: SesameStore
    let transport: SesameTransport
    let now: @Sendable () -> Date
    let fingerprint: String?
    /// Keys embedded in the app (recommended). When empty, they are fetched over HTTPS and cached.
    let embeddedKeys: [String: Data]
    /// How often a still-valid token is renewed online (heartbeat, status changes).
    let refreshInterval: TimeInterval
    /// Clock moves backwards beyond this are treated as tampering.
    let clockTolerance: TimeInterval = 3600

    /// - Parameters:
    ///   - productID: `prod_…`
    ///   - publicKey: the product's publishable key, `pk_live_…` or `pk_test_…`.
    ///   - verificationKeys: `kid` → base64url Ed25519 public key (the `x` of the JWKS). Embed them
    ///     to verify tokens without trusting the network; otherwise they are fetched once over HTTPS.
    ///   - allowTestLicenses: defaults to true in Debug builds only.
    public init(
        productID: String,
        publicKey: String,
        verificationKeys: [String: String] = [:],
        apiURL: URL = Sesame.defaultAPI,
        allowTestLicenses: Bool = Sesame.isDebugBuild,
        refreshInterval: TimeInterval = 24 * 3600,
        store: SesameStore? = nil,
        transport: SesameTransport = URLSessionTransport(),
        now: @escaping @Sendable () -> Date = { Date() },
        hardwareID: String? = nil
    ) {
        self.productID = productID
        self.publicKey = publicKey
        self.apiURL = apiURL
        var iss = apiURL.absoluteString
        while iss.hasSuffix("/") { iss.removeLast() }
        issuer = iss
        allowTest = allowTestLicenses
        self.refreshInterval = refreshInterval
        self.store = store ?? KeychainStore(productID: productID)
        self.transport = transport
        self.now = now
        fingerprint = Fingerprint.compute(productID: productID, hardwareID: hardwareID ?? Fingerprint.hardwareUUID())
        embeddedKeys = verificationKeys.compactMapValues { Data(base64URL: $0) }
    }

    // MARK: Status

    /// Current state. Works offline; when online, renews the token once per `refreshInterval`
    /// or when its offline period is over.
    public func status() async -> Status {
        if isTestKey, !allowTest { return .unlicensed(.testLicenseInRelease) }
        guard let fingerprint else { return .unlicensed(.noFingerprint) }
        guard let token = storedToken else { return .unlicensed(.noLicense) }

        var claims: LicenseClaims
        do {
            claims = try await verify(token, fingerprint: fingerprint)
        } catch {
            return .unlicensed(.invalidToken)
        }
        if clockWentBack(issuedAt: claims.iat) { return .unlicensed(.clockTampered) }
        recordNow()

        let t = now().timeIntervalSince1970
        let offlineValid = TimeInterval(claims.exp) > t
        if !offlineValid || t - TimeInterval(claims.iat) >= refreshInterval {
            do {
                claims = try await renew(["token": token, "fingerprint": fingerprint], path: "validate")
            } catch let SesameError.api(_, code, _, _) {
                if let reason = Self.reason(forCode: code) {
                    store.write("token", nil)
                    return .unlicensed(reason)
                }
                if !offlineValid { return .unlicensed(.offlineTooLong) }
            } catch {
                if !offlineValid { return .unlicensed(.offlineTooLong) }
            }
        }
        return map(claims)
    }

    // MARK: Actions

    /// Activates a license key on this machine and stores the token.
    @discardableResult
    public func activate(key: String) async throws -> License {
        let normalized = key.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        if (isTestKey || normalized.hasPrefix("TEST-")), !allowTest { throw SesameError.testLicenseInRelease }
        guard let fingerprint else { throw SesameError.noFingerprint }
        var body = machineInfo
        body["key"] = normalized
        body["fingerprint"] = fingerprint
        return License(try await renew(body, path: "activate"))
    }

    /// Starts (or resumes) the one trial this machine gets for this product.
    @discardableResult
    public func startTrial(email: String? = nil) async throws -> License {
        if isTestKey, !allowTest { throw SesameError.testLicenseInRelease }
        guard let fingerprint else { throw SesameError.noFingerprint }
        var body = machineInfo
        body["fingerprint"] = fingerprint
        if let email { body["email"] = email }
        return License(try await renew(body, path: "trial"))
    }

    /// Frees this machine's seat and forgets the token.
    public func deactivate() async throws {
        guard let fingerprint else { throw SesameError.noFingerprint }
        guard let token = storedToken else { throw SesameError.noLicense }
        _ = try await post("deactivate", ["token": token, "fingerprint": fingerprint])
        store.write("token", nil)
    }

    // MARK: Updates (Sparkle)

    /// Sparkle feed of this product. Return it from `SPUUpdaterDelegate.feedURLString(for:)`:
    /// ```swift
    /// func feedURLString(for updater: SPUUpdater) -> String? { sesame.appcastURL().absoluteString }
    /// ```
    public nonisolated func appcastURL(channel: String = "stable") -> URL {
        var c = URLComponents(
            url: apiURL.appendingPathComponent("v1/public/appcast/\(productID).xml"),
            resolvingAgainstBaseURL: false
        )!
        if channel != "stable" { c.queryItems = [URLQueryItem(name: "channel", value: channel)] }
        return c.url!
    }

    /// Headers Sparkle must send to read the feed: the publishable key, and the license token so the
    /// feed leaves out versions past the license's updates. Set `updater.httpHeaders` with it before
    /// each check (the token changes when it is renewed).
    public nonisolated func updateHeaders() -> [String: String] {
        var h = ["Authorization": "Bearer \(publicKey)"]
        if let token = store.read("token").flatMap({ String(data: $0, encoding: .utf8) }) {
            h["Sesame-License-Token"] = token
        }
        return h
    }

    /// Asks the JSON update feed whether a newer version exists for this license. For apps without
    /// Sparkle, or to show "1.2 is out, renew your updates" when the license no longer covers it.
    public func checkForUpdate(currentVersion: String? = nil, channel: String = "stable") async throws -> UpdateInfo {
        let current = currentVersion ?? Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String
        var c = URLComponents(
            url: apiURL.appendingPathComponent("v1/public/updates/\(productID)"),
            resolvingAgainstBaseURL: false
        )!
        c.queryItems = [URLQueryItem(name: "platform", value: "macos"), URLQueryItem(name: "channel", value: channel)]
        if let current { c.queryItems?.append(URLQueryItem(name: "current_version", value: current)) }
        var request = URLRequest(url: c.url!)
        for (k, v) in updateHeaders() { request.setValue(v, forHTTPHeaderField: k) }
        let data: Data
        let response: HTTPURLResponse
        do {
            (data, response) = try await transport.send(request)
        } catch {
            throw SesameError.network(error.localizedDescription)
        }
        guard (200 ..< 300).contains(response.statusCode) else {
            let p = try? JSONDecoder().decode(Problem.self, from: data)
            throw SesameError.api(
                status: response.statusCode, code: p?.code ?? "http_\(response.statusCode)",
                detail: p?.detail, fix: p?.fix
            )
        }
        let feed = try JSONDecoder().decode(UpdateFeed.self, from: data)
        return UpdateInfo(
            available: feed.update_available,
            latestVersion: feed.latest?.version,
            downloadURL: feed.latest.flatMap { URL(string: $0.url) },
            notesHTML: feed.latest?.notes_html,
            blockedVersion: feed.blocked_by_updates_until?.version,
            renewURL: feed.blocked_by_updates_until.flatMap { URL(string: $0.renew_url) }
        )
    }

    // MARK: Internals

    var isTestKey: Bool { publicKey.hasPrefix("pk_test_") }

    var storedToken: String? {
        store.read("token").flatMap { String(data: $0, encoding: .utf8) }
    }

    var machineInfo: [String: String] {
        var info = ["platform": "macos", "os_version": ProcessInfo.processInfo.operatingSystemVersionString]
        if let name = Host.current().localizedName { info["machine_name"] = String(name.prefix(100)) }
        if let v = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String { info["app_version"] = v }
        return info
    }

    /// Calls activate/validate/trial, verifies the returned token offline, then stores it.
    /// The token is trusted only once its signature checks out, never the JSON around it.
    private func renew(_ body: [String: String], path: String) async throws -> LicenseClaims {
        guard let fingerprint else { throw SesameError.noFingerprint }
        let data = try await post(path, body)
        guard let token = (try? JSONDecoder().decode(TokenResponse.self, from: data))?.token else {
            throw SesameError.invalidToken(.malformed)
        }
        let claims: LicenseClaims
        do {
            claims = try await verify(token, fingerprint: fingerprint)
        } catch let e as TokenError {
            throw SesameError.invalidToken(e)
        }
        if claims.mode == "test", !allowTest { throw SesameError.testLicenseInRelease }
        store.write("token", Data(token.utf8))
        recordNow()
        return claims
    }

    private func verify(_ token: String, fingerprint: String) async throws -> LicenseClaims {
        do {
            return try verifier(keys: await verificationKeys(refresh: false)).verify(token, fingerprint: fingerprint)
        } catch TokenError.unknownKey {
            // Key rotation: a build shipped before the rotation does not embed the new key. Fetch the
            // current key set once (HTTPS) and try again; it is kept for offline checks.
            return try verifier(keys: await verificationKeys(refresh: true)).verify(token, fingerprint: fingerprint)
        }
    }

    private func verifier(keys: [String: Data]) -> TokenVerifier {
        TokenVerifier(keys: keys, productID: productID, issuer: issuer)
    }

    /// Embedded keys, plus the keys of the set last fetched from the API that an embedded key
    /// signed. The cached set is checked again at each use: editing it cannot add a signing key.
    private func verificationKeys(refresh: Bool) async -> [String: Data] {
        let known = store.read("jwks").flatMap { try? trusted($0) } ?? embeddedKeys
        if !refresh, !known.isEmpty { return known }
        var request = URLRequest(url: apiURL.appending(path: "v1/public/products/\(productID)/keys"))
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        guard let (data, response) = try? await transport.send(request), response.statusCode == 200,
              let keys = try? trusted(data)
        else { return known }
        store.write("jwks", data)
        return keys
    }

    private func trusted(_ jwks: Data) throws -> [String: Data] {
        try KeyEndorsement.trustedKeys(
            fetched: Self.parseJWKS(jwks), endorsements: Self.parseEndorsements(jwks),
            embedded: embeddedKeys, productID: productID
        )
    }

    /// kid → (signer kid → signature), from the JWKS `endorsements` (absent from old servers).
    static func parseEndorsements(_ data: Data) -> [String: [String: Data]] {
        struct Set: Decodable { let endorsements: [String: [String: String]]? }
        guard let set = try? JSONDecoder().decode(Set.self, from: data) else { return [:] }
        return (set.endorsements ?? [:]).mapValues { $0.compactMapValues { Data(base64URL: $0) } }
    }

    static func parseJWKS(_ data: Data) throws -> [String: Data] {
        struct JWKS: Decodable {
            struct Key: Decodable { let kty: String; let crv: String; let x: String; let kid: String }
            let keys: [Key]
        }
        let set = try JSONDecoder().decode(JWKS.self, from: data)
        var out: [String: Data] = [:]
        for k in set.keys where k.kty == "OKP" && k.crv == "Ed25519" {
            if let raw = Data(base64URL: k.x), raw.count == 32 { out[k.kid] = raw }
        }
        return out
    }

    private func post(_ path: String, _ body: [String: String]) async throws -> Data {
        var request = URLRequest(url: apiURL.appending(path: "v1/public/\(path)"))
        request.httpMethod = "POST"
        request.setValue("Bearer \(publicKey)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONSerialization.data(withJSONObject: body)
        let data: Data
        let response: HTTPURLResponse
        do {
            (data, response) = try await transport.send(request)
        } catch {
            throw SesameError.network(error.localizedDescription)
        }
        guard (200 ..< 300).contains(response.statusCode) else {
            let p = try? JSONDecoder().decode(Problem.self, from: data)
            throw SesameError.api(
                status: response.statusCode, code: p?.code ?? "http_\(response.statusCode)",
                detail: p?.detail, fix: p?.fix
            )
        }
        return data
    }

    /// The clock is behind the last date seen (or behind the token's issue date): someone
    /// moved it back to stretch a trial or an offline period.
    private func clockWentBack(issuedAt: Int) -> Bool {
        let t = now().timeIntervalSince1970
        if t + clockTolerance < TimeInterval(issuedAt) { return true }
        if let last = lastSeen, t + clockTolerance < last { return true }
        return false
    }

    private var lastSeen: TimeInterval? {
        store.read("last_seen").flatMap { String(data: $0, encoding: .utf8) }.flatMap(TimeInterval.init)
    }

    private func recordNow() {
        let t = max(now().timeIntervalSince1970, lastSeen ?? 0)
        store.write("last_seen", Data(String(t).utf8))
    }

    private func map(_ c: LicenseClaims) -> Status {
        if c.mode == "test", !allowTest { return .unlicensed(.testLicenseInRelease) }
        let t = now().timeIntervalSince1970
        let license = License(c)
        if let lxp = c.lxp, TimeInterval(lxp) <= t { return .unlicensed(.expired) }
        switch c.status {
        case "active", "past_due":
            return .licensed(license)
        case "trialing":
            guard let end = c.trialEnd, TimeInterval(end) > t else { return .unlicensed(.expired) }
            return .trial(daysLeft: Int(((TimeInterval(end) - t) / 86400).rounded(.up)), license)
        case "suspended": return .unlicensed(.suspended)
        case "revoked": return .unlicensed(.revoked)
        default: return .unlicensed(.expired)
        }
    }

    static func reason(forCode code: String) -> UnlicensedReason? {
        switch code {
        case "license_revoked": .revoked
        case "license_suspended": .suspended
        case "license_expired", "trial_expired": .expired
        case "machine_deactivated", "machine_not_activated": .machineDeactivated
        case "license_not_found", "invalid_token": .invalidToken
        default: nil
        }
    }

    private struct TokenResponse: Decodable { let token: String }
    private struct Problem: Decodable { let code: String?; let detail: String?; let fix: String? }
}

/// Result of `checkForUpdate`.
public struct UpdateInfo: Sendable, Equatable {
    /// A newer version is available and covered by the license.
    public let available: Bool
    /// Newest version the license may install (nil when nothing is published).
    public let latestVersion: String?
    public let downloadURL: URL?
    public let notesHTML: String?
    /// Set when a newer version exists but the license's updates ended before it came out.
    public let blockedVersion: String?
    /// Where the customer renews their updates (customer portal).
    public let renewURL: URL?
}

struct UpdateFeed: Decodable {
    struct Latest: Decodable { let version: String; let url: String; let notes_html: String }
    struct Blocked: Decodable { let version: String; let renew_url: String }
    let update_available: Bool
    let latest: Latest?
    let blocked_by_updates_until: Blocked?
}
