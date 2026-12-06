import Foundation
import Security

// The real SecretStore: one generic-password item in the login Keychain
// (docs/plans/bellhop-phone-relay.md section 3.3). Thin by design; unit tests use an in-memory
// store and never touch a Keychain.

enum KeychainError: Error, Equatable {
    case status(OSStatus)
}

struct KeychainSecretStore: SecretStore {
    var service = "dev.bellhop.app.relay"
    var account = "pairing"

    private var identity: [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: service,
         kSecAttrAccount as String: account,
         kSecAttrSynchronizable as String: false]
    }

    func load() throws -> Data? {
        var query = identity
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var out: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &out)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess else { throw KeychainError.status(status) }
        return out as? Data
    }

    func save(_ data: Data) throws {
        let update = updateValue(data)
        if update == errSecSuccess { return }
        guard update == errSecItemNotFound else { throw KeychainError.status(update) }
        var add = identity
        add[kSecValueData as String] = data
        add[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        let status = SecItemAdd(add as CFDictionary, nil)
        if status == errSecSuccess { return }
        // Another writer added the item between our update and add; update it once more.
        guard status == errSecDuplicateItem else { throw KeychainError.status(status) }
        let retry = updateValue(data)
        guard retry == errSecSuccess else { throw KeychainError.status(retry) }
    }

    private func updateValue(_ data: Data) -> OSStatus {
        SecItemUpdate(identity as CFDictionary, [kSecValueData as String: data] as CFDictionary)
    }

    func delete() throws {
        let status = SecItemDelete(identity as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else { throw KeychainError.status(status) }
    }
}
