import Foundation
import Security

/// The parent's session token lives in the Keychain — NEVER in UserDefaults.
/// A token in UserDefaults is readable by anyone with the device backup;
/// the Keychain keeps it behind the device lock. (Phase 4.)
enum KeychainStore {
    private static let service = "com.sompyakurel.Ghar"
    private static let sessionAccount = "session-token"
    private static let appAccountTokenAccount = "app-account-token"

    // MARK: - Session token

    @discardableResult
    static func saveSessionToken(_ token: String) -> Bool {
        save(string: token, account: sessionAccount)
    }

    static func loadSessionToken() -> String? {
        load(account: sessionAccount)
    }

    static func deleteSessionToken() {
        delete(account: sessionAccount)
    }

    // MARK: - StoreKit appAccountToken

    /// One stable UUID per device, passed as
    /// `Product.PurchaseOption.appAccountToken(...)` at every purchase so
    /// Apple — and our server, which records it on claim — can tie the
    /// transaction to this family. Generated once, kept in the Keychain.
    /// The server's cross-family guard is the original transaction id,
    /// not this token, so a fresh UUID on a second device still claims
    /// fine; this one just keeps the family's purchases tidy.
    static func appAccountToken() -> UUID {
        if let saved = load(account: appAccountTokenAccount),
           let uuid = UUID(uuidString: saved) {
            return uuid
        }
        let fresh = UUID()
        save(string: fresh.uuidString, account: appAccountTokenAccount)
        return fresh
    }

    static func deleteAppAccountToken() {
        delete(account: appAccountTokenAccount)
    }

    // MARK: - Keychain plumbing

    // The Bool is informational (the one caller that surfaces it,
    // saveSessionToken, is itself @discardableResult). A failed write
    // here just means the next call generates a fresh UUID — the
    // purchase still works; the server guards on the original
    // transaction id, not this token.
    @discardableResult
    private static func save(string: String, account: String) -> Bool {
        guard let data = string.data(using: .utf8) else { return false }
        // The search query identifies the item (class + service +
        // account) and must NOT carry the value: the stored value is
        // the OLD one, so matching on the new value never hits and the
        // update silently fails — the token then looks saved but isn't,
        // and the next launch signs the parent out. (Fixed 2026-12-02:
        // a re-sign-in after the first one never persisted.)
        let search: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
        let attributes: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecValueData as String: data,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
        ]
        var status = SecItemAdd(attributes as CFDictionary, nil)
        if status == errSecDuplicateItem {
            let update: [String: Any] = [kSecValueData as String: data]
            status = SecItemUpdate(
                search as CFDictionary,
                update as CFDictionary
            )
        }
        return status == errSecSuccess
    }

    private static func load(account: String) -> String? {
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
              let string = String(data: data, encoding: .utf8) else {
            return nil
        }
        return string
    }

    private static func delete(account: String) {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
        SecItemDelete(query as CFDictionary)
    }
}
