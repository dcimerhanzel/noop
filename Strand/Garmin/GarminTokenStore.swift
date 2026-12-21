import Foundation
import Security

/// Persisted Garmin Connect OAuth1 (long-lived, ~1 yr) + OAuth2 Bearer token + user displayName.
struct GarminTokens: Codable, Equatable, Sendable {
    var oauth1Token: String
    var oauth1Secret: String
    var accessToken: String
    var expiresAt: Date
    var displayName: String?

    var isAccessTokenExpired: Bool {
        Date().addingTimeInterval(120) >= expiresAt
    }
}

/// Keychain-backed storage for Garmin Connect tokens (mirrors `OuraTokenStore`).
final class GarminTokenStore: @unchecked Sendable {
    private let service: String
    private let account = "garmin-connect-tokens"

    init(service: String = "com.noop.garmin") {
        self.service = service
    }

    func load() -> GarminTokens? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var out: AnyObject?
        let status = SecItemCopyMatching(query as CFDictionary, &out)
        guard status == errSecSuccess, let data = out as? Data else { return nil }
        return try? JSONDecoder().decode(GarminTokens.self, from: data)
    }

    func save(_ tokens: GarminTokens) throws {
        let data = try JSONEncoder().encode(tokens)
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
        let attrs: [String: Any] = [
            kSecValueData as String: data,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
        ]
        let updated = SecItemUpdate(query as CFDictionary, attrs as CFDictionary)
        if updated == errSecItemNotFound {
            var addQuery = query
            addQuery[kSecValueData as String] = data
            addQuery[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
            let added = SecItemAdd(addQuery as CFDictionary, nil)
            guard added == errSecSuccess else {
                throw GarminError.tokenExchangeFailed("Keychain save failed (\(added))")
            }
        } else if updated != errSecSuccess {
            throw GarminError.tokenExchangeFailed("Keychain update failed (\(updated))")
        }
    }

    func clear() {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
        SecItemDelete(query as CFDictionary)
    }
}
