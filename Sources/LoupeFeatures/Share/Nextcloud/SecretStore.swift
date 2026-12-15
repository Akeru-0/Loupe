import Foundation
import Security

/// Keeps one secret blob; nil removes it. Tests use `MemorySecrets`, never the real Keychain.
public protocol SecretStore: Sendable {
    func read() throws -> Data?
    func write(_ data: Data?) throws
}

struct SecretStoreError: LocalizedError {
    let status: OSStatus
    var errorDescription: String? {
        "The Keychain refused: \(SecCopyErrorMessageString(status, nil) as String? ?? "error \(status)")"
    }
}

/// A generic password in the login keychain, on this Mac only.
public struct KeychainSecrets: SecretStore {
    private var query: [CFString: Any] {
        [kSecClass: kSecClassGenericPassword, kSecAttrService: "Loupe Nextcloud", kSecAttrAccount: "Loupe"]
    }
    public init() {}

    public func read() throws -> Data? {
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query.merging([kSecReturnData: true]) { $1 } as CFDictionary, &result)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess else { throw SecretStoreError(status: status) }
        return result as? Data
    }

    public func write(_ data: Data?) throws {
        var status: OSStatus
        if let data {
            status = SecItemUpdate(query as CFDictionary, [kSecValueData: data] as CFDictionary)
            if status == errSecItemNotFound {
                status = SecItemAdd(query.merging([kSecValueData: data]) { $1 } as CFDictionary, nil)
            }
        } else {
            status = SecItemDelete(query as CFDictionary)
            if status == errSecItemNotFound { status = errSecSuccess }
        }
        guard status == errSecSuccess else { throw SecretStoreError(status: status) }
    }
}

/// Forgotten when the app quits: for tests, and for an app model that wasn't given the Keychain.
public final class MemorySecrets: SecretStore, @unchecked Sendable {
    private let lock = NSLock()
    private var stored: Data?
    private var failure: (any Error)?
    public init() {}

    var data: Data? { lock.withLock { stored } }
    /// Thrown by every write, if set.
    var error: (any Error)? { get { lock.withLock { failure } } set { lock.withLock { failure = newValue } } }

    public func read() throws -> Data? { data }
    public func write(_ data: Data?) throws {
        try lock.withLock {
            if let failure { throw failure }
            stored = data
        }
    }
}
