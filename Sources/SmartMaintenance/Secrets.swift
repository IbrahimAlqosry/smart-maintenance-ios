// Where the installation id and token live: the Keychain on Apple platforms, never logs or events.
import Foundation
#if canImport(Security)
import Security
#endif

public protocol SmSecrets: AnyObject {
    func read(_ key: String) -> String?
    func write(_ key: String, _ value: String)
    func delete(_ key: String)
}

/// For tests, and for servers where the token should only live while the process runs.
public final class SmMemorySecrets: SmSecrets {
    private var values: [String: String] = [:]
    private let lock = NSLock()

    public init() {}

    public func read(_ key: String) -> String? { lock.lock(); defer { lock.unlock() }; return values[key] }
    public func write(_ key: String, _ value: String) { lock.lock(); values[key] = value; lock.unlock() }
    public func delete(_ key: String) { lock.lock(); values[key] = nil; lock.unlock() }
}

#if canImport(Security) && !os(Linux)
/// The Keychain, readable after the first unlock (so background work can send), never synced to iCloud or other devices.
public final class SmKeychainSecrets: SmSecrets {
    private let service: String

    public init(service: String = "smart_maintenance") { self.service = service }

    private func base(_ key: String) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service, kSecAttrAccount as String: key]
    }

    public func read(_ key: String) -> String? {
        var q = base(key)
        q[kSecReturnData as String] = true
        q[kSecMatchLimit as String] = kSecMatchLimitOne
        var out: AnyObject?
        guard SecItemCopyMatching(q as CFDictionary, &out) == errSecSuccess, let d = out as? Data else { return nil }
        return String(data: d, encoding: .utf8)
    }

    public func write(_ key: String, _ value: String) {
        let data = Data(value.utf8)
        let attrs: [String: Any] = [kSecValueData as String: data,
                                    kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly]
        if SecItemUpdate(base(key) as CFDictionary, attrs as CFDictionary) == errSecItemNotFound {
            var q = base(key)
            attrs.forEach { q[$0] = $1 }
            SecItemAdd(q as CFDictionary, nil)
        }
    }

    public func delete(_ key: String) { SecItemDelete(base(key) as CFDictionary) }
}
#endif

/// The platform default: the Keychain on Apple platforms, memory elsewhere.
func defaultSecrets() -> SmSecrets {
    #if canImport(Security) && !os(Linux)
    return SmKeychainSecrets()
    #else
    return SmMemorySecrets()
    #endif
}
