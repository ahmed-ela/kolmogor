import Foundation
import Security
import TabularData

/// Each exact HTTPS origin has a separate, local-only Keychain service. A password is never part of a UI snapshot.
struct BrowserSavedLogins: Sendable {
    static func forProfile(_ id: UUID) -> Self {
        Self(servicePrefix: "com.ahmedelamin.LocalCodex.browser-passwords.v1." + id.uuidString + ".")
    }
    let servicePrefix: String

    enum Failure: LocalizedError {
        case file, tooLarge, keychain, site, form, changed

        var errorDescription: String? {
            switch self {
            case .file: "Choose a Chrome password export with URL, username, and password columns."
            case .tooLarge: "Choose a CSV file under 16 MB with at most 10,000 logins."
            case .keychain: "Couldn’t access the local Keychain. Unlock it and try again."
            case .site: "There are no saved logins for this HTTPS site."
            case .form: "Open the site’s sign-in form and try again."
            case .changed: "The selected page changed. Use Fill Saved Login again on the intended page."
            }
        }
    }

    static func origin(for url: URL?) -> String? {
        guard let url, url.scheme?.lowercased() == "https",
              (try? EmbeddedBrowserURLPolicy.validate(url)) != nil,
              let host = url.host(percentEncoded: true)?.lowercased(), !host.isEmpty else { return nil }
        let port = url.port.flatMap { $0 == 443 ? nil : ":\($0)" } ?? ""
        return "https://" + host + port
    }

    static func displayHost(for origin: String) -> String {
        guard let url = URL(string: origin), let host = url.host(percentEncoded: false), !host.isEmpty else {
            return origin
        }
        let bare = host.hasPrefix("www.") ? String(host.dropFirst(4)) : host
        if let port = url.port, port != 443 { return "\(bare):\(port)" }
        return bare
    }

    enum CredentialChange: Equatable, Sendable {
        case new
        case updated
        case unchanged
    }

    enum SaveOutcome: Equatable, Sendable {
        case saved
        case updated
        case unchanged
    }

    struct ImportResult: Equatable, Sendable {
        var added = 0
        var existing = 0
        var skipped = 0
        var keychainFailure = false
        var undecryptable = 0

        var summary: String {
            var parts = ["Imported \(added) saved \(added == 1 ? "login" : "logins")."]
            if existing > 0 { parts.append("\(existing) already saved.") }
            if skipped > 0 { parts.append("\(skipped) missing a password or supported HTTPS address.") }
            if undecryptable > 0 { parts.append("\(undecryptable) couldn’t be decrypted.") }
            if keychainFailure { parts.append("Import stopped at a Keychain error. Unlock the Keychain and retry.") }
            return parts.joined(separator: " ")
        }
    }

    func importCSV(at file: URL) throws -> ImportResult {
        let limit = 16 * 1024 * 1024
        let frame: DataFrame
        do {
            let data: Data
            do {
                data = try ChromeDatabaseSnapshot.readRegularFile(file, maxBytes: limit, requireOwnership: false)
            } catch let error as CocoaError where error.code == .fileReadTooLarge {
                throw Failure.tooLarge
            } catch {
                throw Failure.file
            }
            let columns = ["url", "username", "password"]
            frame = try DataFrame(csvData: data, columns: columns, types: Dictionary(uniqueKeysWithValues: columns.map { ($0, CSVType.string) }),
                                  options: CSVReadingOptions(nilEncodings: []))
            guard Set(frame.columns.map(\.name)) == Set(columns) else { throw Failure.file }
            guard frame.rows.count <= 10_000 else { throw Failure.tooLarge }
        } catch let error as Failure { throw error }
        catch { throw Failure.file } // Parser errors can include cell contents.

        return importLogins(frame.rows.map {
            ChromePasswordSource.Login(url: $0["url"] as? String ?? "", username: $0["username"] as? String ?? "",
                                       password: $0["password"] as? String ?? "")
        })
    }

    /// Saves logins read from a CSV export or directly from Chrome. Existing logins for the same origin and
    /// username are preserved.
    func importLogins(_ logins: [ChromePasswordSource.Login]) -> ImportResult {
        var result = ImportResult()
        for login in logins.prefix(ChromePasswordSource.maxLogins) {
            guard let origin = Self.origin(for: URL(string: login.url)),
                  !login.password.isEmpty,
                  !login.password.utf8.contains(0),
                  login.username.utf8.count <= ChromePasswordSource.maxUsernameBytes,
                  login.password.utf8.count <= ChromePasswordSource.maxBlobBytes else {
                result.skipped += 1
                continue
            }
            var secretData = Data(login.password.utf8)
            defer { ChromeDatabaseSnapshot.wipe(&secretData) }
            var item = query(origin)
            item[kSecAttrAccount as String] = login.username
            item[kSecValueData as String] = secretData
            item[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
            item[kSecAttrLabel as String] = "Kolmogor · " + origin
            switch SecItemAdd(item as CFDictionary, nil) {
            case errSecSuccess: result.added += 1
            case errSecDuplicateItem: result.existing += 1
            default: result.keychainFailure = true; return result
            }
        }
        return result
    }

    func accounts(for origin: String) throws -> [String] {
        var item = query(origin)
        item[kSecMatchLimit as String] = kSecMatchLimitAll
        item[kSecReturnAttributes as String] = true
        var value: CFTypeRef?
        let status = SecItemCopyMatching(item as CFDictionary, &value)
        if status == errSecItemNotFound { return [] }
        guard status == errSecSuccess, let values = value as? [[String: Any]] else { throw Failure.keychain }
        return values.compactMap { $0[kSecAttrAccount as String] as? String }.sorted()
    }

    func password(for account: String, at origin: String) throws -> String {
        var item = query(origin)
        item[kSecAttrAccount as String] = account
        item[kSecReturnData as String] = true
        var value: CFTypeRef?
        guard SecItemCopyMatching(item as CFDictionary, &value) == errSecSuccess,
              var data = value as? Data else { throw Failure.keychain }
        defer { ChromeDatabaseSnapshot.wipe(&data) }
        guard let password = String(data: data, encoding: .utf8) else { throw Failure.keychain }
        return password
    }

    /// Compares a submitted credential against the local Keychain without mutating it.
    func classify(username: String, password: String, for origin: String) throws -> CredentialChange {
        guard Self.origin(for: URL(string: origin)) == origin,
              !password.isEmpty,
              !password.utf8.contains(0),
              username.utf8.count <= ChromePasswordSource.maxUsernameBytes,
              password.utf8.count <= ChromePasswordSource.maxBlobBytes else {
            throw Failure.site
        }
        var item = query(origin)
        item[kSecAttrAccount as String] = username
        item[kSecReturnData as String] = true
        var value: CFTypeRef?
        let status = SecItemCopyMatching(item as CFDictionary, &value)
        if status == errSecItemNotFound { return .new }
        guard status == errSecSuccess, var existingData = value as? Data else { throw Failure.keychain }
        defer { ChromeDatabaseSnapshot.wipe(&existingData) }
        guard let existingPassword = String(data: existingData, encoding: .utf8) else { return .updated }
        return existingPassword == password ? .unchanged : .updated
    }

    /// Saves a new login or updates the password of an existing login for an exact HTTPS origin.
    @discardableResult
    func saveLogin(username: String, password: String, for origin: String) throws -> SaveOutcome {
        guard Self.origin(for: URL(string: origin)) == origin,
              !password.isEmpty,
              !password.utf8.contains(0),
              username.utf8.count <= ChromePasswordSource.maxUsernameBytes,
              password.utf8.count <= ChromePasswordSource.maxBlobBytes else {
            throw Failure.site
        }
        var secretData = Data(password.utf8)
        defer { ChromeDatabaseSnapshot.wipe(&secretData) }
        var addItem = query(origin)
        addItem[kSecAttrAccount as String] = username
        addItem[kSecValueData as String] = secretData
        addItem[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        addItem[kSecAttrLabel as String] = "Kolmogor · " + origin
        switch SecItemAdd(addItem as CFDictionary, nil) {
        case errSecSuccess:
            return .saved
        case errSecDuplicateItem:
            let existing = try? self.password(for: username, at: origin)
            if existing == password { return .unchanged }
            var matchQuery = query(origin)
            matchQuery[kSecAttrAccount as String] = username
            let updateFields: [String: Any] = [
                kSecValueData as String: secretData,
                kSecAttrLabel as String: "Kolmogor · " + origin,
            ]
            guard SecItemUpdate(matchQuery as CFDictionary, updateFields as CFDictionary) == errSecSuccess else {
                throw Failure.keychain
            }
            return .updated
        default:
            throw Failure.keychain
        }
    }

    private func query(_ origin: String) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: servicePrefix + origin,
         kSecAttrSynchronizable as String: false]
    }
}
