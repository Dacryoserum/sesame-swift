import CryptoKit
import Foundation
import IOKit
import Security

// MARK: - Fingerprint

enum Fingerprint {
    /// SHA-256 (hex) of the hardware UUID salted with the product id.
    /// The raw identifier never leaves the machine, and two products see different values.
    static func compute(productID: String, hardwareID: String? = hardwareUUID()) -> String? {
        guard let id = hardwareID, !id.isEmpty else { return nil }
        let digest = SHA256.hash(data: Data("sesame:\(productID):\(id)".utf8))
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    /// `IOPlatformUUID`: stable across reinstalls of the OS and of the app.
    static func hardwareUUID() -> String? {
        let service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("IOPlatformExpertDevice"))
        guard service != 0 else { return nil }
        defer { IOObjectRelease(service) }
        let value = IORegistryEntryCreateCFProperty(service, "IOPlatformUUID" as CFString, kCFAllocatorDefault, 0)
        return value?.takeRetainedValue() as? String
    }
}

// MARK: - Storage

/// Where the SDK keeps its token and the last time it saw. Keychain by default.
public protocol SesameStore: Sendable {
    func read(_ name: String) -> Data?
    func write(_ name: String, _ value: Data?)
}

/// Generic-password items in the user's Keychain, one service per product.
public struct KeychainStore: SesameStore {
    let service: String

    public init(productID: String) {
        service = "dev.sesamekeys.\(productID)"
    }

    public func read(_ name: String) -> Data? {
        var out: AnyObject?
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: name,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        guard SecItemCopyMatching(query as CFDictionary, &out) == errSecSuccess else { return nil }
        return out as? Data
    }

    public func write(_ name: String, _ value: Data?) {
        let base: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: name,
        ]
        SecItemDelete(base as CFDictionary)
        guard let value else { return }
        var item = base
        item[kSecValueData as String] = value
        item[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlock
        SecItemAdd(item as CFDictionary, nil)
    }
}

/// In-memory store, for tests and previews.
public final class MemoryStore: SesameStore, @unchecked Sendable {
    private var items: [String: Data] = [:]
    private let lock = NSLock()

    public init() {}

    public func read(_ name: String) -> Data? {
        lock.withLock { items[name] }
    }

    public func write(_ name: String, _ value: Data?) {
        lock.withLock { items[name] = value }
    }
}

// MARK: - Transport

/// Sends HTTP requests. URLSession by default; replaceable in tests.
public protocol SesameTransport: Sendable {
    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse)
}

public struct URLSessionTransport: SesameTransport {
    let session: URLSession

    public init(timeout: TimeInterval = 10) {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = timeout
        config.urlCache = nil
        session = URLSession(configuration: config)
    }

    public func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else { throw URLError(.badServerResponse) }
        return (data, http)
    }
}
