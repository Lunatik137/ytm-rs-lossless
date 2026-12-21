import Foundation
#if canImport(Security)
import Security
#endif

enum LoginFailure: LocalizedError {
    case expired

    var errorDescription: String? { "Phiên đã hết hạn. Vui lòng đăng nhập lại." }
}

enum LoginProvider: String, CaseIterable {
    case spotify = "spotify_sp_dc"
    case youtube = "ytm_cookie"

    var domains: [String] {
        self == .spotify ? ["spotify.com"] : ["youtube.com", "google.com"]
    }

    func owns(_ domain: String) -> Bool {
        let host = domain.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "."))
        return domains.contains { host == $0 || host.hasSuffix("." + $0) }
    }

    var pendingDeletion: String { "logout_pending_" + rawValue }
}

protocol LoginSecretStorage {
    func read(_ provider: LoginProvider) throws -> String?
    func write(_ value: String, for provider: LoginProvider) throws
    func delete(_ provider: LoginProvider) throws
}

struct LoginCredentials {
    let defaults: UserDefaults
    let storage: LoginSecretStorage

    func restore(_ provider: LoginProvider) throws -> String? {
        if defaults.bool(forKey: provider.pendingDeletion) {
            try remove(provider)
            return nil
        }
        if let saved = try storage.read(provider) {
            defaults.removeObject(forKey: provider.rawValue)
            return saved
        }
        guard let legacy = defaults.string(forKey: provider.rawValue)?
            .trimmingCharacters(in: .whitespacesAndNewlines), !legacy.isEmpty else { return nil }
        try save(legacy, for: provider)
        return legacy
    }

    func save(_ value: String, for provider: LoginProvider) throws {
        guard !value.isEmpty else { throw CocoaError(.fileWriteUnknown) }
        try storage.write(value, for: provider)
        guard try storage.read(provider) == value else { throw CocoaError(.fileWriteUnknown) }
        defaults.removeObject(forKey: provider.rawValue)
        defaults.removeObject(forKey: provider.pendingDeletion)
    }

    func remove(_ provider: LoginProvider) throws {
        // A locked Keychain must never resurrect a signed-out account on the next launch.
        defaults.set(true, forKey: provider.pendingDeletion)
        defaults.removeObject(forKey: provider.rawValue)
        try storage.delete(provider)
        defaults.removeObject(forKey: provider.pendingDeletion)
    }
}

#if canImport(Security)
struct KeychainLoginStorage: LoginSecretStorage {
    private func query(_ provider: LoginProvider) -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: (Bundle.main.bundleIdentifier ?? "com.ytmrs.lossless") + ".login",
            kSecAttrAccount as String: provider.rawValue,
            kSecAttrSynchronizable as String: false
        ]
    }

    private func check(_ status: OSStatus) throws {
        if status != errSecSuccess {
            throw NSError(domain: NSOSStatusErrorDomain, code: Int(status))
        }
    }

    func read(_ provider: LoginProvider) throws -> String? {
        var request = query(provider)
        request[kSecReturnData as String] = true
        request[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        let status = SecItemCopyMatching(request as CFDictionary, &result)
        if status == errSecItemNotFound { return nil }
        try check(status)
        guard let data = result as? Data, let value = String(data: data, encoding: .utf8),
              !value.isEmpty else { throw CocoaError(.fileReadCorruptFile) }
        return value
    }

    func write(_ value: String, for provider: LoginProvider) throws {
        let key = query(provider)
        let attributes: [String: Any] = [
            kSecValueData as String: Data(value.utf8),
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        ]
        let status = SecItemUpdate(key as CFDictionary, attributes as CFDictionary)
        if status == errSecItemNotFound {
            try check(SecItemAdd(key.merging(attributes) { _, new in new } as CFDictionary, nil))
        } else {
            try check(status)
        }
    }

    func delete(_ provider: LoginProvider) throws {
        let status = SecItemDelete(query(provider) as CFDictionary)
        if status != errSecItemNotFound { try check(status) }
    }
}
#endif
