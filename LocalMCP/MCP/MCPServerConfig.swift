import Foundation
import Security

/// Configuration for a remote Streamable HTTP MCP server.
public struct MCPServerConfig: Identifiable, Codable, Hashable, Sendable {
    public let id: UUID
    public var name: String
    public var endpointURL: String
    public var isEnabled: Bool
    public var customHeaders: [String: String]
    public var disabledToolNames: Set<String>
    public var hasBearerToken: Bool

    public init(
        id: UUID = UUID(),
        name: String,
        endpointURL: String,
        isEnabled: Bool = true,
        customHeaders: [String: String] = [:],
        disabledToolNames: Set<String> = [],
        hasBearerToken: Bool = false
    ) {
        self.id = id
        self.name = name
        self.endpointURL = endpointURL
        self.isEnabled = isEnabled
        self.customHeaders = customHeaders
        self.disabledToolNames = disabledToolNames
        self.hasBearerToken = hasBearerToken
    }

    public var url: URL? {
        URL(string: endpointURL.trimmingCharacters(in: .whitespacesAndNewlines))
    }
}

/// Abstraction for storing Bearer tokens securely (iOS Keychain in production, in-memory in tests).
public protocol SecretStore: Sendable {
    func saveSecret(_ secret: String, forAccount account: String) throws
    func loadSecret(forAccount account: String) -> String?
    func deleteSecret(forAccount account: String)
}

/// Keychain-backed secret store (`kSecClassGenericPassword`).
public final class KeychainSecretStore: SecretStore, Sendable {
    public let service: String

    public init(service: String = "com.example.hearthmcp.secrets") {
        self.service = service
    }

    public func saveSecret(_ secret: String, forAccount account: String) throws {
        guard let data = secret.data(using: .utf8) else { return }
        deleteSecret(forAccount: account)

        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecValueData as String: data,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
        ]
        let status = SecItemAdd(query as CFDictionary, nil)
        if status != errSecSuccess {
            throw NSError(
                domain: NSOSStatusErrorDomain,
                code: Int(status),
                userInfo: [NSLocalizedDescriptionKey: "Keychain save failed (status \(status))."]
            )
        }
    }

    public func loadSecret(forAccount account: String) -> String? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var result: AnyObject?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        guard status == errSecSuccess,
              let data = result as? Data,
              let str = String(data: data, encoding: .utf8) else {
            return nil
        }
        return str
    }

    public func deleteSecret(forAccount account: String) {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
        SecItemDelete(query as CFDictionary)
    }
}

/// Thread-safe in-memory secret store for XCTests (no Keychain entitlement needed on CLI test runner).
public final class InMemorySecretStore: SecretStore, @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [String: String] = [:]

    public init(initial: [String: String] = [:]) {
        self.storage = initial
    }

    public func saveSecret(_ secret: String, forAccount account: String) throws {
        lock.lock()
        defer { lock.unlock() }
        storage[account] = secret
    }

    public func loadSecret(forAccount account: String) -> String? {
        lock.lock()
        defer { lock.unlock() }
        return storage[account]
    }

    public func deleteSecret(forAccount account: String) {
        lock.lock()
        defer { lock.unlock() }
        storage.removeValue(forKey: account)
    }
}
