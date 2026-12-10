import Foundation
import Security

// The Safari action receives a fresh code from a short-lived record scoped to the active pairing session.
enum DeviceCodeToolbar {
    static let extensionID = "com.ahmedelamin.Kolmogor.DeviceCodeAction"
    enum Slot: String, CaseIterable { case session, cached, request, result }

    static func allowsCopy(on url: URL) -> Bool {
        url.scheme == "https" && ["auth.openai.com", "chatgpt.com"].contains(url.host)
            && url.user == nil && url.password == nil && url.port == nil
    }

    private static func query(_ slot: Slot) -> [String: Any]? {
        guard let group = Bundle.main.object(forInfoDictionaryKey: "DeviceCodeGroup") as? String else { return nil }
        return [kSecClass as String: kSecClassGenericPassword, kSecAttrAccessGroup as String: group,
                kSecAttrService as String: extensionID, kSecAttrAccount as String: slot.rawValue]
    }

    static func read(_ slot: Slot) -> String? {
        guard var query = query(slot) else { return nil }
        query[kSecReturnData as String] = true
        var result: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess,
              let data = result as? Data else { return nil }
        return String(decoding: data, as: UTF8.self)
    }

    @discardableResult static func write(_ value: String, to slot: Slot) -> Bool {
        guard var query = query(slot) else { return false }
        let data = Data(value.utf8)
        let status = SecItemUpdate(query as CFDictionary, [kSecValueData: data] as CFDictionary)
        if status == errSecSuccess { return true }
        guard status == errSecItemNotFound else { return false }
        query[kSecValueData as String] = data
        query[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        return SecItemAdd(query as CFDictionary, nil) == errSecSuccess
    }

    static func cache(_ code: String, session: String) {
        // Keep the fast path brief. Longer MFA round trips request a live code from the broker.
        let expires = Int(Date.now.timeIntervalSince1970) + 90
        write("\(session)/\(expires)/\(code)", to: .cached)
    }

    static func cachedCode(session: String, now: Date = .now) -> String? {
        guard let record = read(.cached) else { return nil }
        let fields = record.split(separator: "/")
        guard fields.count == 3, fields[0] == session,
              let expiry = TimeInterval(fields[1]), now.timeIntervalSince1970 < expiry,
              fields[2].range(of: #"\A[A-Z0-9]{4,6}-[A-Z0-9]{4,6}\z"#, options: .regularExpression) != nil else { return nil }
        return String(fields[2])
    }

    static func clear() {
        for slot in Slot.allCases {
            if let query = query(slot) { SecItemDelete(query as CFDictionary) }
        }
    }
}
