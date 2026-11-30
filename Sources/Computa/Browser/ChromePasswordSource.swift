import CommonCrypto
import Foundation
import Security
import SQLite3

/// Kolmogor's direct importer for logins saved in Chrome on the same Mac, comparable to the
/// "Import directly from browser" option in desktop password managers.
///
/// Chrome stores saved logins in `Login Data For Account` (profiles signed in to Chrome) and `Login Data`
/// (local-only profiles). Each password is AES-128-CBC encrypted (version tags "v10" and "v11") under a key derived from the
/// `Chrome Safe Storage` item in the person's login Keychain. Reading that item makes macOS show its own
/// approval dialog, paired with Kolmogor's local owner authentication in `ChromeProfileImport`. All temporary
/// SQLite snapshots are deleted before authentication runs, and secret/key buffers are zeroed with `memset_s`
/// after decryption. Secrets never reach the UI snapshot or logs.
struct ChromePasswordSource: Sendable {
    struct Login: Equatable, Sendable {
        let url: String
        let username: String
        let password: String
    }

    struct Result: Equatable, Sendable {
        var logins: [Login] = []
        /// Entries without a usable password, such as federated sign-ins or empty values.
        var skipped = 0
        /// Entries Kolmogor could not decrypt, for example an unsupported encryption version.
        var undecryptable = 0
    }

    /// Encrypted rows staged from private SQLite snapshots. Snapshots are removed before this value is returned.
    struct Staged: Sendable {
        fileprivate struct Row: Sendable {
            let url: String
            let username: String
            let blob: Data
        }
        fileprivate var rows: [Row] = []
        var skipped = 0
        var hasEncryptedPasswords: Bool { !rows.isEmpty }
        var isEmpty: Bool { rows.isEmpty && skipped == 0 }
    }

    enum Failure: LocalizedError, Equatable {
        case denied, missingKey, unreadable, wrongKey, tooMany, permissionDenied

        var errorDescription: String? {
            switch self {
            case .denied: "Passwords weren’t imported because Keychain access wasn’t allowed. Import again and choose Allow when macOS asks about “Chrome Safe Storage”."
            case .missingKey: "Couldn’t find Chrome’s password key in your Keychain. Open Chrome once on this Mac and try again."
            case .unreadable: "Couldn’t read Chrome’s saved passwords for this profile. Try again in a moment."
            case .wrongKey: "Chrome’s saved passwords for this profile couldn’t be unlocked with this Mac’s Keychain."
            case .tooMany: "This Chrome profile contains more than 10,000 saved passwords. Export a smaller CSV from Chrome Password Manager instead."
            case .permissionDenied: ChromeProfileLibrary.Failure.permissionDenied.localizedDescription
            }
        }
    }

    static let databases = ["Login Data For Account", "Login Data"]
    static let safeStorageService = "Chrome Safe Storage"
    static let safeStorageAccount = "Chrome"
    static let maxLogins = 10_000
    static let maxURLBytes = 8_192
    static let maxUsernameBytes = 4_096
    static let maxBlobBytes = 16_384
    /// Chrome's macOS encryption versions. Both use the Safe Storage secret; profiles run with a non-default
    /// `--user-data-dir` use "v11" with a different PBKDF2 salt (Chromium 158 `browser_process_impl.cc`).
    static let versions: [(tag: Data, salt: Data)] = [(Data("v10".utf8), Data("saltysalt".utf8)),
                                                       (Data("v11".utf8), Data("pepper".utf8))]
    private static let iterations: UInt32 = 1003

    /// Returns Chrome's Safe Storage secret. Each call can show the macOS Keychain approval dialog.
    let secret: @Sendable () throws -> Data

    static let chrome = ChromePasswordSource(secret: { try keychainSecret(service: safeStorageService, account: safeStorageAccount) })

    static func keychainSecret(service: String, account: String? = nil) throws -> Data {
        func lookup(account: String?) throws -> Data {
            var query: [String: Any] = [kSecClass as String: kSecClassGenericPassword,
                                        kSecAttrService as String: service,
                                        kSecAttrSynchronizable as String: false,
                                        kSecReturnData as String: true,
                                        kSecMatchLimit as String: kSecMatchLimitOne]
            if let account { query[kSecAttrAccount as String] = account }
            var value: CFTypeRef?
            switch SecItemCopyMatching(query as CFDictionary, &value) {
            case errSecSuccess:
                guard let data = value as? Data, !data.isEmpty else { throw Failure.missingKey }
                return data
            case errSecItemNotFound:
                throw Failure.missingKey
            default:
                // Includes errSecUserCanceled, errSecAuthFailed and errSecInteractionNotAllowed.
                throw Failure.denied
            }
        }
        do {
            return try lookup(account: account)
        } catch Failure.missingKey where account != nil {
            return try lookup(account: nil)
        }
    }

    /// Reads encrypted rows from the profile's SQLite databases without touching the Keychain.
    /// Temporary database snapshots are deleted before this method returns.
    func stage(profile folder: URL) throws -> Staged {
        var staged = Staged()
        for name in Self.databases {
            let file: URL?
            do {
                file = try ChromeDatabaseSnapshot.existing(name, in: folder, maxBytes: ChromeDatabaseSnapshot.maxLoginDatabaseBytes)
            } catch {
                if ChromeDatabaseSnapshot.isPermissionError(error) { throw Failure.permissionDenied }
                throw Failure.unreadable
            }
            guard let file else { continue }
            let snapshot: ChromeDatabaseSnapshot
            do {
                snapshot = try ChromeDatabaseSnapshot.make(of: file, maxBytes: ChromeDatabaseSnapshot.maxLoginDatabaseBytes)
            } catch {
                if ChromeDatabaseSnapshot.isPermissionError(error) { throw Failure.permissionDenied }
                throw Failure.unreadable
            }
            defer { snapshot.remove() }
            try Self.collect(from: snapshot.database, into: &staged)
        }
        return staged
    }

    /// Decrypts staged rows using Chrome's Keychain secret and scrubs all key/plaintext byte buffers before returning.
    func decrypt(_ staged: Staged) throws -> Result {
        var result = Result(skipped: staged.skipped)
        guard !staged.rows.isEmpty else { return result }
        var rawSecret = try secret()
        var keys = Self.keys(from: rawSecret)
        ChromeDatabaseSnapshot.wipe(&rawSecret)
        defer {
            for tag in Array(keys.keys) {
                if var key = keys.removeValue(forKey: tag) { ChromeDatabaseSnapshot.wipe(&key) }
            }
        }
        var seen = Set<[String]>()
        for row in staged.rows {
            guard let password = Self.decrypt(row.blob, keys: keys) else { result.undecryptable += 1; continue }
            guard !password.isEmpty else { result.skipped += 1; continue }
            if seen.insert([row.url, row.username, password]).inserted {
                result.logins.append(Login(url: row.url, username: row.username, password: password))
            }
        }
        // Every row failing to decrypt means the Keychain secret does not belong to this profile.
        if result.logins.isEmpty, result.undecryptable == staged.rows.count { throw Failure.wrongKey }
        return result
    }

    /// Reads and decrypts every saved login for one Chrome profile folder. The Keychain is consulted only when
    /// the profile contains at least one encrypted password.
    func read(profile folder: URL) throws -> Result {
        try decrypt(try stage(profile: folder))
    }

    private static func collect(from database: URL, into staged: inout Staged) throws {
        var db: OpaquePointer?
        defer { sqlite3_close_v2(db) }
        guard sqlite3_open_v2(database.path, &db, SQLITE_OPEN_READWRITE | SQLITE_OPEN_NOFOLLOW, nil) == SQLITE_OK else {
            throw Failure.unreadable
        }
        guard ChromeDatabaseSnapshot.harden(db, readOnlyQueries: true) else { throw Failure.unreadable }
        var columns = Set<String>()
        var info: OpaquePointer?
        guard sqlite3_prepare_v2(db, "PRAGMA table_info(logins)", -1, &info, nil) == SQLITE_OK else { throw Failure.unreadable }
        while sqlite3_step(info) == SQLITE_ROW {
            if let name = sqlite3_column_text(info, 1) { columns.insert(String(cString: name)) }
        }
        sqlite3_finalize(info)
        // A profile that never saved a password can lack the table entirely.
        guard !columns.isEmpty else { return }
        guard columns.isSuperset(of: ["origin_url", "username_value", "password_value", "blacklisted_by_user"]) else {
            throw Failure.unreadable
        }
        let address = columns.contains("signon_realm") ? "COALESCE(NULLIF(origin_url,''), signon_realm)" : "origin_url"
        let scheme = columns.contains("scheme") ? "scheme" : "0"
        let federation = columns.contains("federation_url") ? "COALESCE(federation_url,'')" : "''"
        let sql = "SELECT \(address), username_value, password_value, \(scheme), \(federation) FROM logins WHERE blacklisted_by_user = 0"
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else { throw Failure.unreadable }
        defer { sqlite3_finalize(statement) }
        while true {
            let step = sqlite3_step(statement)
            if step == SQLITE_DONE { break }
            guard step == SQLITE_ROW else { throw Failure.unreadable }
            let urlBytes = Int(sqlite3_column_bytes(statement, 0))
            let usernameBytes = Int(sqlite3_column_bytes(statement, 1))
            let blobBytes = Int(sqlite3_column_bytes(statement, 2))
            let isHTMLForm = sqlite3_column_int(statement, 3) == 0
            let federated = sqlite3_column_text(statement, 4).map { String(cString: $0) }?.isEmpty == false
            guard isHTMLForm, !federated, blobBytes > 0,
                  urlBytes <= maxURLBytes, usernameBytes <= maxUsernameBytes, blobBytes <= maxBlobBytes else {
                staged.skipped += 1
                continue
            }
            if staged.rows.count >= maxLogins { throw Failure.tooMany }
            let url = sqlite3_column_text(statement, 0).map { String(cString: $0) } ?? ""
            let username = sqlite3_column_text(statement, 1).map { String(cString: $0) } ?? ""
            let blob = sqlite3_column_blob(statement, 2).map { Data(bytes: $0, count: blobBytes) } ?? Data()
            staged.rows.append(.init(url: url, username: username, blob: blob))
        }
    }

    /// Derives the AES key for each supported version tag.
    static func keys(from secret: Data) -> [Data: Data] {
        Dictionary(uniqueKeysWithValues: versions.map { ($0.tag, derivedKey(from: secret, salt: $0.salt)) })
    }

    static func derivedKey(from secret: Data, salt: Data = versions[0].salt) -> Data {
        var key = Data(count: kCCKeySizeAES128)
        let status = key.withUnsafeMutableBytes { keyBytes in
            secret.withUnsafeBytes { secretBytes in
                salt.withUnsafeBytes { saltBytes in
                    CCKeyDerivationPBKDF(CCPBKDFAlgorithm(kCCPBKDF2),
                                         secretBytes.baseAddress?.assumingMemoryBound(to: CChar.self), secret.count,
                                         saltBytes.baseAddress?.assumingMemoryBound(to: UInt8.self), salt.count,
                                         CCPseudoRandomAlgorithm(kCCPRFHmacAlgSHA1), iterations,
                                         keyBytes.baseAddress?.assumingMemoryBound(to: UInt8.self), kCCKeySizeAES128)
                }
            }
        }
        precondition(status == kCCSuccess, "PBKDF2 with fixed parameters cannot fail")
        return key
    }

    static func decrypt(_ blob: Data, keys: [Data: Data]) -> String? {
        guard blob.count > 3, let key = keys[Data(blob.prefix(3))] else { return nil }
        let cipher = Data(blob.dropFirst(3))
        guard !cipher.isEmpty, cipher.count % kCCBlockSizeAES128 == 0 else { return nil }
        let iv = Data(repeating: 0x20, count: kCCBlockSizeAES128)
        var output = Data(count: cipher.count + kCCBlockSizeAES128)
        defer { ChromeDatabaseSnapshot.wipe(&output) }
        let capacity = output.count
        var moved = 0
        let status = output.withUnsafeMutableBytes { out in
            cipher.withUnsafeBytes { input in
                key.withUnsafeBytes { keyBytes in
                    iv.withUnsafeBytes { ivBytes in
                        CCCrypt(CCOperation(kCCDecrypt), CCAlgorithm(kCCAlgorithmAES), CCOptions(kCCOptionPKCS7Padding),
                                keyBytes.baseAddress, key.count, ivBytes.baseAddress,
                                input.baseAddress, cipher.count, out.baseAddress, capacity, &moved)
                    }
                }
            }
        }
        guard status == kCCSuccess else { return nil }
        let plaintext = output.prefix(moved)
        guard !plaintext.contains(0) else { return nil }
        return String(data: plaintext, encoding: .utf8)
    }
}
