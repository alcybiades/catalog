import Foundation
import Security

/// The Claude API key, kept in the iOS Keychain (this device only, readable
/// after the first unlock so a reply can finish in the background). Test
/// mode keeps it in memory and never touches the keychain.
@MainActor @Observable
final class APIKeyStore {
    static let service = "app.catalog.ios.claude-api"
    static let account = "default"

    private let inMemory: Bool
    private var memoryKey: String?
    /// Whether a key is stored (the key itself is read only when a turn runs).
    private(set) var isConfigured = false
    private(set) var lastError: String?

    init(inMemory: Bool) {
        self.inMemory = inMemory
        isConfigured = inMemory ? false : Self.read() != nil
    }

    /// The key, for a turn about to run. Safe to call from any thread.
    nonisolated static func read() -> String? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var item: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess, let data = item as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }

    /// A provider for the transport, which runs off the main actor.
    var provider: @Sendable () -> String? {
        if inMemory {
            let key = memoryKey
            return { key }
        }
        return { APIKeyStore.read() }
    }

    func save(_ key: String) {
        let key = key.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty else { return }
        if inMemory {
            memoryKey = key
            isConfigured = true
            return
        }
        let base: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: Self.service,
            kSecAttrAccount as String: Self.account,
        ]
        SecItemDelete(base as CFDictionary)
        var add = base
        add[kSecValueData as String] = Data(key.utf8)
        add[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        let status = SecItemAdd(add as CFDictionary, nil)
        lastError = status == errSecSuccess ? nil : "The key couldn’t be saved to the Keychain (error \(status))."
        isConfigured = status == errSecSuccess
    }

    func delete() {
        if inMemory {
            memoryKey = nil
        } else {
            SecItemDelete([
                kSecClass as String: kSecClassGenericPassword,
                kSecAttrService as String: Self.service,
                kSecAttrAccount as String: Self.account,
            ] as CFDictionary)
        }
        isConfigured = false
        lastError = nil
    }
}
