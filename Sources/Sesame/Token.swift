import CryptoKit
import Foundation

/// Payload of a license token, as signed by the API (`LicenseTokenClaims` in openapi.yaml).
public struct LicenseClaims: Codable, Sendable, Equatable {
    public let iss: String
    /// License id (`lic_…`).
    public let sub: String
    public let aud: String
    public let prd: String
    /// Machine fingerprint the token is bound to.
    public let mch: String
    public let mode: String
    public let status: String
    public let ent: [String]
    /// License expiry (epoch seconds), nil = perpetual.
    public let lxp: Int?
    /// `updates_until` (epoch seconds), nil = forever.
    public let upd: Int?
    public let trialEnd: Int?
    public let iat: Int
    /// End of offline validity (epoch seconds).
    public let exp: Int

    enum CodingKeys: String, CodingKey {
        case iss, sub, aud, prd, mch, mode, status, ent, lxp, upd, iat, exp
        case trialEnd = "trial_end"
    }
}

/// Why a token was refused offline.
public enum TokenError: Error, Equatable, Sendable {
    case malformed
    case unsupportedAlgorithm
    case unknownKey(kid: String)
    case badSignature
    case wrongProduct
    case wrongIssuer
    case wrongMachine
}

/// Verifies compact JWS license tokens (EdDSA / Ed25519) without any network access.
struct TokenVerifier: Sendable {
    static let type = "sesame-license+jwt"

    /// kid → raw 32-byte Ed25519 public key.
    let keys: [String: Data]
    let productID: String
    let issuer: String

    /// Checks signature, product, issuer and machine. Expiry is left to the caller:
    /// an expired token still identifies the license and can be refreshed online.
    func verify(_ token: String, fingerprint: String) throws -> LicenseClaims {
        let parts = token.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 3,
              let headerData = Data(base64URL: parts[0]),
              let payloadData = Data(base64URL: parts[1]),
              let signature = Data(base64URL: parts[2]),
              let header = try? JSONDecoder().decode(Header.self, from: headerData)
        else { throw TokenError.malformed }
        guard header.alg == "EdDSA", header.typ == Self.type else { throw TokenError.unsupportedAlgorithm }
        guard let kid = header.kid, let raw = keys[kid] else {
            throw TokenError.unknownKey(kid: header.kid ?? "")
        }
        guard let key = try? Curve25519.Signing.PublicKey(rawRepresentation: raw) else {
            throw TokenError.unknownKey(kid: kid)
        }
        let signingInput = Data("\(parts[0]).\(parts[1])".utf8)
        guard key.isValidSignature(signature, for: signingInput) else { throw TokenError.badSignature }
        guard let claims = try? JSONDecoder().decode(LicenseClaims.self, from: payloadData) else {
            throw TokenError.malformed
        }
        guard claims.aud == productID, claims.prd == productID else { throw TokenError.wrongProduct }
        guard claims.iss == issuer else { throw TokenError.wrongIssuer }
        guard claims.mch == fingerprint else { throw TokenError.wrongMachine }
        return claims
    }

    private struct Header: Decodable {
        let alg: String
        let typ: String?
        let kid: String?
    }
}

extension Data {
    init?(base64URL s: some StringProtocol) {
        var b = s.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        b += String(repeating: "=", count: (4 - b.count % 4) % 4)
        self.init(base64Encoded: b)
    }

    func base64URLEncoded() -> String {
        base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }
}

/// Which downloaded keys may verify licenses: the embedded ones, plus each key an embedded key
/// signed (`sesame-key-endorsement:v1:<product>:<kid>:<x>`). Without embedded keys there is nothing
/// to check against, and the fetched set is trusted as is (HTTPS).
enum KeyEndorsement {
    static func trustedKeys(
        fetched: [String: Data], endorsements: [String: [String: Data]],
        embedded: [String: Data], productID: String
    ) -> [String: Data] {
        if embedded.isEmpty { return fetched }
        var out = embedded
        for (kid, raw) in fetched where out[kid] == nil {
            let message = Data("sesame-key-endorsement:v1:\(productID):\(kid):\(raw.base64URLEncoded())".utf8)
            let vouched = (endorsements[kid] ?? [:]).contains { signer, signature in
                guard let pub = embedded[signer],
                      let key = try? Curve25519.Signing.PublicKey(rawRepresentation: pub) else { return false }
                return key.isValidSignature(signature, for: message)
            }
            if vouched { out[kid] = raw }
        }
        return out
    }
}
