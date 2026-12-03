import Foundation
import Security

/// The Claude API key in the Keychain: a generic password that stays on this device and is readable after
/// the first unlock (so a background meeting summary can use it).
///
/// Not unit-tested against the real Keychain: the command-line test runner has no entitlements. Use
/// ``InMemoryAPIKeyStore`` in tests.
public struct KeychainKeyStore: APIKeyStore {
    public static let service = "de.gruenwald.legato.claude"

    public struct KeychainError: Error, Equatable {
        public let status: OSStatus
    }

    private let serviceName: String
    private let account: String
    private let accessGroup: String?

    /// - Parameter accessGroup: the Keychain access group to share the key through (the phone app and its
    ///   extensions); `nil` keeps it private to the app.
    public init(service: String = Self.service, account: String = "api-key", accessGroup: String? = nil) {
        self.serviceName = service
        self.account = account
        self.accessGroup = accessGroup
    }

    private var identity: [String: Any] {
        var query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: serviceName,
            kSecAttrAccount as String: account,
            kSecUseDataProtectionKeychain as String: true,
        ]
        if let accessGroup { query[kSecAttrAccessGroup as String] = accessGroup }
        return query
    }

    /// Internal and debug builds only: when the UserDefaults key ``keyFileDefaults`` names for this service (also a
    /// launch argument, e.g. `-LegatoClaudeKeyFile <path>`) points to a readable file, its trimmed contents are the
    /// key, ahead of the Keychain, for an ad-hoc signed test copy that cannot use the Keychain. Release builds do not
    /// contain this.
    public func apiKey() throws -> String? {
        #if DEBUG || LEGATO_INTERNAL
        if let key = Self.keyFile(service: serviceName, UserDefaults.standard) { return key }
        #endif
        var query = identity
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let data = result as? Data else { throw KeychainError(status: status) }
        return String(data: data, encoding: .utf8)
    }

    public func save(apiKey: String) throws {
        let data = Data(apiKey.utf8)
        let update = SecItemUpdate(identity as CFDictionary, [kSecValueData as String: data] as CFDictionary)
        if update == errSecSuccess { return }
        guard update == errSecItemNotFound else { throw KeychainError(status: update) }
        var item = identity
        item[kSecValueData as String] = data
        item[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        let status = SecItemAdd(item as CFDictionary, nil)
        guard status == errSecSuccess else { throw KeychainError(status: status) }
    }

    public func deleteKey() throws {
        let status = SecItemDelete(identity as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else { throw KeychainError(status: status) }
    }

    #if DEBUG || LEGATO_INTERNAL
    /// The UserDefaults key naming a key file, per Keychain service.
    static let keyFileDefaults = [Self.service: "LegatoClaudeKeyFile", SonioxKey.service: "LegatoSonioxKeyFile"]

    /// The trimmed contents of the key file for `service`, when it is readable and not empty. Never logged.
    static func keyFile(service: String, _ defaults: UserDefaults) -> String? {
        guard let name = keyFileDefaults[service], let path = defaults.string(forKey: name), !path.isEmpty,
              let contents = try? String(contentsOfFile: (path as NSString).expandingTildeInPath, encoding: .utf8) else { return nil }
        let key = contents.trimmingCharacters(in: .whitespacesAndNewlines)
        return key.isEmpty ? nil : key
    }
    #endif
}
