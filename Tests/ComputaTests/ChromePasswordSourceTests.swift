import AppKit
import CommonCrypto
import Foundation
import Security
import SQLite3
import XCTest
@testable import Computa

final class ChromePasswordSourceTests: XCTestCase {
    private let secret = Data("synthetic-safe-storage-secret".utf8)

    // MARK: Fixtures

    private func temporaryFolder() throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        return root
    }

    /// Encrypts like Chrome on macOS: tag + AES-128-CBC(PBKDF2-SHA1(secret, salt, 1003), IV of 16 spaces).
    /// Default profiles use "v10"/"saltysalt"; profiles with a custom --user-data-dir use "v11"/"pepper".
    private func chromeBlob(_ plaintext: String, secret: Data? = nil, tag: String = "v10", salt: String = "saltysalt") -> Data {
        let key = ChromePasswordSource.derivedKey(from: secret ?? self.secret, salt: Data(salt.utf8))
        let input = Data(plaintext.utf8)
        let iv = Data(repeating: 0x20, count: kCCBlockSizeAES128)
        var output = Data(count: input.count + kCCBlockSizeAES128)
        let capacity = output.count
        var moved = 0
        let status = output.withUnsafeMutableBytes { out in input.withUnsafeBytes { inp in key.withUnsafeBytes { k in iv.withUnsafeBytes { v in
            CCCrypt(CCOperation(kCCEncrypt), CCAlgorithm(kCCAlgorithmAES), CCOptions(kCCOptionPKCS7Padding),
                    k.baseAddress, key.count, v.baseAddress, inp.baseAddress, input.count, out.baseAddress, capacity, &moved)
        } } } }
        XCTAssertEqual(status, CCCryptorStatus(kCCSuccess))
        return Data(tag.utf8) + output.prefix(moved)
    }

    private struct Row {
        var url: String
        var realm: String? = nil
        var username: String
        var password: Data
        var blacklisted = 0
        var scheme = 0
        var federation = ""
    }

    /// Creates a `logins` table with the Chrome 158 (database version 43) columns Kolmogor depends on.
    private func writeLoginDatabase(_ file: URL, rows: [Row]) throws {
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open(file.path, &db), SQLITE_OK)
        defer { sqlite3_close(db) }
        let schema = """
            CREATE TABLE meta(key LONGVARCHAR NOT NULL UNIQUE PRIMARY KEY, value LONGVARCHAR);
            INSERT INTO meta VALUES('version','43'),('last_compatible_version','40');
            CREATE TABLE logins (origin_url VARCHAR NOT NULL, action_url VARCHAR, username_element VARCHAR,
              username_value VARCHAR, password_element VARCHAR, password_value BLOB, submit_element VARCHAR,
              signon_realm VARCHAR NOT NULL, date_created INTEGER NOT NULL, blacklisted_by_user INTEGER NOT NULL,
              scheme INTEGER NOT NULL, password_type INTEGER, times_used INTEGER, form_data BLOB, display_name VARCHAR,
              icon_url VARCHAR, federation_url VARCHAR, skip_zero_click INTEGER, generation_upload_status INTEGER,
              possible_username_pairs BLOB, id INTEGER PRIMARY KEY AUTOINCREMENT, date_last_used INTEGER NOT NULL DEFAULT 0,
              moving_blocked_for BLOB, date_password_modified INTEGER NOT NULL DEFAULT 0, sender_email VARCHAR,
              sender_name VARCHAR, date_received INTEGER, sharing_notification_displayed INTEGER NOT NULL DEFAULT 0,
              keychain_identifier BLOB, sender_profile_image_url VARCHAR, date_last_filled INTEGER NOT NULL DEFAULT 0,
              actor_login_approved INTEGER NOT NULL DEFAULT 0);
            """
        XCTAssertEqual(sqlite3_exec(db, schema, nil, nil, nil), SQLITE_OK)
        var insert: OpaquePointer?
        XCTAssertEqual(sqlite3_prepare_v2(db, """
            INSERT INTO logins(origin_url, signon_realm, username_value, password_value, date_created,
                               blacklisted_by_user, scheme, federation_url) VALUES(?,?,?,?,0,?,?,?)
            """, -1, &insert, nil), SQLITE_OK)
        defer { sqlite3_finalize(insert) }
        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        for row in rows {
            sqlite3_bind_text(insert, 1, row.url, -1, transient)
            sqlite3_bind_text(insert, 2, row.realm ?? row.url, -1, transient)
            sqlite3_bind_text(insert, 3, row.username, -1, transient)
            _ = row.password.withUnsafeBytes { sqlite3_bind_blob(insert, 4, $0.baseAddress, Int32(row.password.count), transient) }
            sqlite3_bind_int(insert, 5, Int32(row.blacklisted))
            sqlite3_bind_int(insert, 6, Int32(row.scheme))
            sqlite3_bind_text(insert, 7, row.federation, -1, transient)
            XCTAssertEqual(sqlite3_step(insert), SQLITE_DONE)
            sqlite3_reset(insert)
        }
    }

    private func source(counting calls: LockedCounter? = nil, secret: Data? = nil) -> ChromePasswordSource {
        let value = secret ?? self.secret
        return ChromePasswordSource(secret: { calls?.increment(); return value })
    }

    final class LockedCounter: @unchecked Sendable {
        private let lock = NSLock()
        private var count = 0
        func increment() { lock.lock(); count += 1; lock.unlock() }
        var value: Int { lock.lock(); defer { lock.unlock() }; return count }
    }

    // MARK: Reading Chrome's stores

    func testReadsAccountAndLocalStoresDecryptsAndFiltersEntries() throws {
        let profile = try temporaryFolder().appendingPathComponent("Default")
        try FileManager.default.createDirectory(at: profile, withIntermediateDirectories: true)
        let tricky = "p@ss/with\nnewline, \"quotes\" and unicode é🔒"
        try writeLoginDatabase(profile.appendingPathComponent("Login Data For Account"), rows: [
            Row(url: "https://account.example.invalid/login", username: "account-user", password: chromeBlob("Account-Secret-1")),
            Row(url: "https://shared.example.invalid/", username: "both", password: chromeBlob("Same-Everywhere")),
            Row(url: "https://never.example.invalid/", username: "", password: Data(), blacklisted: 1),
            Row(url: "https://federated.example.invalid/", username: "fed", password: Data(), federation: "https://accounts.google.com"),
            Row(url: "https://empty.example.invalid/", username: "nopass", password: Data()),
            Row(url: "https://basic-auth.example.invalid/", username: "basic", password: chromeBlob("Basic"), scheme: 1),
            Row(url: "https://future.example.invalid/", username: "future", password: Data("v99".utf8) + Data(repeating: 1, count: 16)),
        ])
        try writeLoginDatabase(profile.appendingPathComponent("Login Data"), rows: [
            Row(url: "https://local.example.invalid:8443/signin", username: "local-user", password: chromeBlob(tricky)),
            Row(url: "https://shared.example.invalid/", username: "both", password: chromeBlob("Same-Everywhere")),
            Row(url: "https://custom-dir.example.invalid/", username: "v11-user", password: chromeBlob("Custom-Dir", tag: "v11", salt: "pepper")),
            Row(url: "", realm: "https://realm-only.example.invalid/", username: "realm-user", password: chromeBlob("Realm-Secret")),
        ])
        let calls = LockedCounter()
        let result = try source(counting: calls).read(profile: profile)
        XCTAssertEqual(calls.value, 1)
        XCTAssertEqual(result.logins, [
            .init(url: "https://account.example.invalid/login", username: "account-user", password: "Account-Secret-1"),
            .init(url: "https://shared.example.invalid/", username: "both", password: "Same-Everywhere"),
            .init(url: "https://local.example.invalid:8443/signin", username: "local-user", password: tricky),
            .init(url: "https://custom-dir.example.invalid/", username: "v11-user", password: "Custom-Dir"),
            .init(url: "https://realm-only.example.invalid/", username: "realm-user", password: "Realm-Secret"),
        ])
        XCTAssertEqual(result.skipped, 3) // federated, empty, and HTTP basic-auth entries
        XCTAssertEqual(result.undecryptable, 1)
    }

    func testDoesNotAskForKeychainAccessWithoutEncryptedPasswords() throws {
        let root = try temporaryFolder()
        let missing = root.appendingPathComponent("Profile 3")
        try FileManager.default.createDirectory(at: missing, withIntermediateDirectories: true)
        let calls = LockedCounter()
        XCTAssertEqual(try source(counting: calls).read(profile: missing), .init())
        try writeLoginDatabase(missing.appendingPathComponent("Login Data"), rows: [
            Row(url: "https://never.example.invalid/", username: "", password: Data(), blacklisted: 1),
        ])
        XCTAssertEqual(try source(counting: calls).read(profile: missing), .init())
        XCTAssertEqual(calls.value, 0)
    }

    func testWrongKeyAndDeniedAccessReportFixedErrors() throws {
        let profile = try temporaryFolder()
        try writeLoginDatabase(profile.appendingPathComponent("Login Data For Account"), rows: [
            Row(url: "https://a.example.invalid/", username: "a", password: chromeBlob("Secret-A")),
            Row(url: "https://b.example.invalid/", username: "b", password: chromeBlob("Secret-B")),
        ])
        XCTAssertThrowsError(try source(secret: Data("another-mac".utf8)).read(profile: profile)) {
            XCTAssertEqual($0 as? ChromePasswordSource.Failure, .wrongKey)
        }
        let denied = ChromePasswordSource(secret: { throw ChromePasswordSource.Failure.denied })
        XCTAssertThrowsError(try denied.read(profile: profile)) {
            XCTAssertEqual($0 as? ChromePasswordSource.Failure, .denied)
            XCTAssertFalse($0.localizedDescription.contains("Secret"))
        }
    }

    /// Chrome keeps `PRAGMA locking_mode=EXCLUSIVE` connections open while it runs.
    func testReadsLoginsAndHistoryWhileChromeHoldsExclusiveLocks() throws {
        let root = try temporaryFolder()
        let profile = root.appendingPathComponent("Default")
        try FileManager.default.createDirectory(at: profile, withIntermediateDirectories: true)
        let logins = profile.appendingPathComponent("Login Data For Account")
        try writeLoginDatabase(logins, rows: [Row(url: "https://locked.example.invalid/", username: "u", password: chromeBlob("Locked-OK"))])
        let history = profile.appendingPathComponent("History")
        var setup: OpaquePointer?
        XCTAssertEqual(sqlite3_open(history.path, &setup), SQLITE_OK)
        XCTAssertEqual(sqlite3_exec(setup, """
            CREATE TABLE urls(id INTEGER PRIMARY KEY,url TEXT,title TEXT,hidden INTEGER,last_visit_time INTEGER);
            INSERT INTO urls VALUES(1,'https://locked.example.invalid/page','Locked History Page',0,13300000000000000);
            """, nil, nil, nil), SQLITE_OK)
        sqlite3_close(setup)

        var holders: [OpaquePointer?] = []
        defer { holders.forEach { sqlite3_close($0) } }
        for file in [logins, history] {
            var db: OpaquePointer?
            XCTAssertEqual(sqlite3_open(file.path, &db), SQLITE_OK)
            XCTAssertEqual(sqlite3_exec(db, "PRAGMA locking_mode=EXCLUSIVE; BEGIN EXCLUSIVE; COMMIT; SELECT count(*) FROM sqlite_master;", nil, nil, nil), SQLITE_OK)
            holders.append(db)
            var probe: OpaquePointer?
            sqlite3_open_v2(file.path, &probe, SQLITE_OPEN_READONLY, nil)
            XCTAssertNotEqual(sqlite3_exec(probe, "SELECT count(*) FROM sqlite_master", nil, nil, nil), SQLITE_OK, "fixture must be locked")
            sqlite3_close(probe)
        }

        XCTAssertEqual(try source().read(profile: profile).logins.map(\.password), ["Locked-OK"])
        let library = ChromeProfileLibrary(database: root.appendingPathComponent("destination/places.sqlite"))
        let chosen = try XCTUnwrap(ChromeProfileLibrary.profiles(in: root).first)
        XCTAssertEqual(try library.importPlaces(from: chosen, categories: .init(history: true, bookmarks: false)).history, 1)
        XCTAssertEqual(try library.matches("Locked History").first?.title, "Locked History Page")
        let staging = try ChromeDatabaseSnapshot.privateStagingDirectory()
        let attrs = try FileManager.default.attributesOfItem(atPath: staging.path)
        XCTAssertEqual((attrs[.posixPermissions] as? NSNumber)?.intValue, 0o700, "staging directory must be owner-only")
        let leftovers = try FileManager.default.contentsOfDirectory(atPath: staging.path)
            .filter { $0.hasPrefix(ChromeDatabaseSnapshot.folderPrefix) }
        XCTAssertEqual(leftovers, [], "snapshots must be removed after import")
    }

    func testSecurityHardeningRejectsSymlinksNulBytesAndOversizedFields() throws {
        let root = try temporaryFolder()
        let profile = root.appendingPathComponent("Default")
        try FileManager.default.createDirectory(at: profile, withIntermediateDirectories: true)

        // 1. Symlink Login Data is rejected.
        let realDB = root.appendingPathComponent("real-login-data")
        try writeLoginDatabase(realDB, rows: [Row(url: "https://sym.example.invalid/", username: "u", password: chromeBlob("S"))])
        let symlinkDB = profile.appendingPathComponent("Login Data")
        try FileManager.default.createSymbolicLink(at: symlinkDB, withDestinationURL: realDB)
        XCTAssertThrowsError(try source().read(profile: profile)) {
            XCTAssertEqual($0 as? ChromePasswordSource.Failure, .unreadable)
        }
        try FileManager.default.removeItem(at: symlinkDB)

        // 2. Symlink -journal sidecar is rejected and leaves no snapshot behind.
        try FileManager.default.copyItem(at: realDB, to: symlinkDB)
        let decoy = root.appendingPathComponent("decoy")
        try Data("x".utf8).write(to: decoy)
        let journalLink = profile.appendingPathComponent("Login Data-journal")
        try FileManager.default.createSymbolicLink(at: journalLink, withDestinationURL: decoy)
        XCTAssertThrowsError(try source().read(profile: profile)) {
            XCTAssertEqual($0 as? ChromePasswordSource.Failure, .unreadable)
        }
        try FileManager.default.removeItem(at: journalLink)
        let staging = try ChromeDatabaseSnapshot.privateStagingDirectory()
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: staging.path)
            .filter { $0.hasPrefix(ChromeDatabaseSnapshot.folderPrefix) }, [])

        // 3. Symlink Bookmarks and symlink CSV export are rejected.
        let realMarks = root.appendingPathComponent("real-bookmarks")
        try #"{"roots":{"bookmark_bar":{"type":"folder","children":[]}}}"#.write(to: realMarks, atomically: true, encoding: .utf8)
        let marksLink = profile.appendingPathComponent("Bookmarks")
        try FileManager.default.createSymbolicLink(at: marksLink, withDestinationURL: realMarks)
        let library = ChromeProfileLibrary(database: root.appendingPathComponent("destination/places.sqlite"))
        let chosen = try XCTUnwrap(ChromeProfileLibrary.profiles(in: root).first)
        XCTAssertThrowsError(try library.importPlaces(from: chosen, categories: .init(history: false, bookmarks: true)))
        try FileManager.default.removeItem(at: marksLink)

        let realCSV = root.appendingPathComponent("real.csv")
        try "url,username,password\nhttps://sym.example.invalid/,u,p\n".write(to: realCSV, atomically: true, encoding: .utf8)
        let csvLink = root.appendingPathComponent("link.csv")
        try FileManager.default.createSymbolicLink(at: csvLink, withDestinationURL: realCSV)
        let store = BrowserSavedLogins(servicePrefix: "test.kolmogor.sym." + UUID().uuidString + ".")
        XCTAssertThrowsError(try store.importCSV(at: csvLink)) {
            XCTAssertEqual($0 as? BrowserSavedLogins.Failure, .file)
        }

        // 4. Decrypted plaintext containing a NUL byte is rejected, and oversized fields are skipped.
        let nulBlob = chromeBlob("bad\0secret")
        let hugeURL = "https://huge.example.invalid/" + String(repeating: "a", count: ChromePasswordSource.maxURLBytes + 16)
        let hugeUser = String(repeating: "u", count: ChromePasswordSource.maxUsernameBytes + 16)
        try FileManager.default.removeItem(at: symlinkDB)
        try writeLoginDatabase(symlinkDB, rows: [
            Row(url: "https://valid.example.invalid/", username: "ok", password: chromeBlob("Good-Secret")),
            Row(url: "https://nul.example.invalid/", username: "nul", password: nulBlob),
            Row(url: hugeURL, username: "u", password: chromeBlob("Huge-URL")),
            Row(url: "https://huge-user.example.invalid/", username: hugeUser, password: chromeBlob("Huge-User")),
        ])
        let read = try source().read(profile: profile)
        XCTAssertEqual(read.logins, [.init(url: "https://valid.example.invalid/", username: "ok", password: "Good-Secret")])
        XCTAssertEqual(read.undecryptable, 1)
        XCTAssertEqual(read.skipped, 2)

        // 5. Wipe clears sensitive bytes before releasing.
        var secretBuffer = Data("top-secret-key-material".utf8)
        ChromeDatabaseSnapshot.wipe(&secretBuffer)
        XCTAssertTrue(secretBuffer.isEmpty)
    }

    @MainActor
    func testPermissionDeniedSurfacesPrivacySettingsAndFolderRecovery() async throws {
        let root = try temporaryFolder()
        let blocked = root.appendingPathComponent("BlockedChrome")
        try FileManager.default.createDirectory(at: blocked, withIntermediateDirectories: true)
        XCTAssertEqual(chmod(blocked.path, 0o000), 0)
        addTeardownBlock { _ = chmod(blocked.path, 0o700) }

        XCTAssertThrowsError(try ChromeProfileLibrary.profiles(in: blocked)) {
            XCTAssertEqual($0 as? ChromeProfileLibrary.Failure, .permissionDenied)
        }

        // Individual unreadable Login Data file preserves permissionDenied instead of generic unreadable.
        let profileWithBlockedDB = root.appendingPathComponent("ProfileBlockedDB")
        try FileManager.default.createDirectory(at: profileWithBlockedDB, withIntermediateDirectories: true)
        let blockedDB = profileWithBlockedDB.appendingPathComponent("Login Data")
        try writeLoginDatabase(blockedDB, rows: [])
        XCTAssertEqual(chmod(blockedDB.path, 0o000), 0)
        addTeardownBlock { _ = chmod(blockedDB.path, 0o600) }
        XCTAssertThrowsError(try source().stage(profile: profileWithBlockedDB)) {
            XCTAssertEqual($0 as? ChromePasswordSource.Failure, .permissionDenied)
        }

        // Settings import offers Privacy Settings when Chrome's folder is blocked.
        let session = EmbeddedBrowserSession(persistent: false)
        defer { session.shutdown() }
        let state = AppState(tasks: [], preferences: isolatedTestPreferences(), browserSession: session)
        state.presentedSheet = .settings
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 600, height: 400), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let library = ChromeProfileLibrary(database: root.appendingPathComponent("destination/places.sqlite"))
        let store = BrowserSavedLogins(servicePrefix: "test.kolmogor.perm." + UUID().uuidString + ".")
        var openedURL: URL?
        await ChromeProfileImport.run(in: window, state: state, root: blocked, library: library, vault: store,
                                     passwords: source(),
                                     requestAccess: { _, _ in .openFilesAndFolders },
                                     openSettings: { openedURL = $0; return true })
        XCTAssertEqual(openedURL, ChromeProfileImport.filesAndFoldersSettingsURL)
        XCTAssertEqual(state.chromeProfileImportStatus, ChromeProfileLibrary.Failure.permissionDenied.localizedDescription)

        // Choosing a readable Chrome folder recovers and completes the import.
        let readable = root.appendingPathComponent("ReadableChrome")
        let defaultProfile = readable.appendingPathComponent("Default")
        try FileManager.default.createDirectory(at: defaultProfile, withIntermediateDirectories: true)
        try #"{"roots":{"bookmark_bar":{"type":"folder","children":[{"type":"url","url":"https://recovered.example.invalid/","name":"Recovered"}]}}}"#
            .write(to: defaultProfile.appendingPathComponent("Bookmarks"), atomically: true, encoding: .utf8)
        await ChromeProfileImport.run(in: window, state: state, root: blocked, library: library, vault: store,
                                     passwords: source(),
                                     chooseProfile: { _, profiles in .init(profile: profiles[0], categories: .init(history: false, bookmarks: true, passwords: false)) },
                                     requestAccess: { _, _ in .chosenFolder(readable) })
        XCTAssertEqual(state.chromeProfileImportStatus, "Imported or updated 1 bookmark.")
        XCTAssertEqual(try library.matches("Recovered").first?.bookmark, true)
    }

    func testProfilesPreferChromesLastUsedProfileAndMergeAccountBookmarks() throws {
        let root = try temporaryFolder()
        for name in ["Default", "Profile 1"] {
            try FileManager.default.createDirectory(at: root.appendingPathComponent(name), withIntermediateDirectories: true)
        }
        try #"{"profile":{"last_used":"Profile 1"}}"#.write(to: root.appendingPathComponent("Local State"), atomically: true, encoding: .utf8)
        let profiles = try ChromeProfileLibrary.profiles(in: root)
        XCTAssertEqual(profiles.map(\.folder.lastPathComponent), ["Profile 1", "Default"])
        let folder = root.appendingPathComponent("Profile 1")
        try #"{"roots":{"bookmark_bar":{"type":"folder","children":[{"type":"url","url":"https://local.example.invalid/","name":"Local Mark"},{"type":"url","url":"https://both.example.invalid/","name":"Both"}]}}}"#
            .write(to: folder.appendingPathComponent("Bookmarks"), atomically: true, encoding: .utf8)
        try #"{"roots":{"bookmark_bar":{"type":"folder","children":[{"type":"url","url":"https://account.example.invalid/","name":"Account Mark"},{"type":"url","url":"https://both.example.invalid/","name":"Both"}]}}}"#
            .write(to: folder.appendingPathComponent("AccountBookmarks"), atomically: true, encoding: .utf8)
        let library = ChromeProfileLibrary(database: root.appendingPathComponent("destination/places.sqlite"))
        XCTAssertEqual(try library.importPlaces(from: profiles[0], categories: .init(history: false, bookmarks: true)).bookmarks, 3)
        XCTAssertEqual(try library.matches("Account Mark").first?.bookmark, true)
        XCTAssertEqual(try library.matches("Local Mark").first?.bookmark, true)
    }

    // MARK: Settings flow

    @MainActor
    func testSettingsDirectImportSavesLoginsThatFillOnlyTheirOrigin() async throws {
        let site = "https://direct-import.example.invalid"
        let store = BrowserSavedLogins(servicePrefix: "test.kolmogor.direct." + UUID().uuidString + ".")
        addTeardownBlock {
            for origin in [site, "https://other-direct.example.invalid"] {
                SecItemDelete([kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: store.servicePrefix + origin] as CFDictionary)
            }
        }
        let root = try temporaryFolder()
        let profile = root.appendingPathComponent("Default")
        try FileManager.default.createDirectory(at: profile, withIntermediateDirectories: true)
        try writeLoginDatabase(profile.appendingPathComponent("Login Data For Account"), rows: [
            Row(url: site + "/login", username: "direct-user", password: chromeBlob("Direct-Fixture-Secret")),
            Row(url: "https://other-direct.example.invalid/", username: "other", password: chromeBlob("Other-Secret")),
            Row(url: "http://insecure.example.invalid/", username: "plain", password: chromeBlob("Plain-HTTP")),
        ])
        let session = EmbeddedBrowserSession(persistent: false)
        defer { session.shutdown() }
        let state = AppState(tasks: [], preferences: isolatedTestPreferences(), browserSession: session)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 600, height: 400), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let library = ChromeProfileLibrary(database: root.appendingPathComponent("destination/places.sqlite"))
        let calls = LockedCounter()
        let authCalls = LockedCounter()
        func run(approve: Bool = true) async {
            await ChromeProfileImport.run(in: window, state: state, root: root, library: library, vault: store,
                                         passwords: source(counting: calls),
                                         chooseProfile: { _, profiles in
                                             .init(profile: profiles[0], categories: .init(history: false, bookmarks: false))
                                         },
                                         chooseCSV: { _ in XCTFail("Direct import must not ask for a CSV"); return nil },
                                         authenticate: { _ in authCalls.increment(); return approve })
        }
        state.presentedSheet = .settings
        await run()
        XCTAssertEqual(state.chromeProfileImportStatus, "Imported 2 saved logins. 1 missing a password or supported HTTPS address.")
        XCTAssertFalse(state.importingChromeProfile)
        XCTAssertEqual(try store.accounts(for: site), ["direct-user"])
        XCTAssertEqual(try store.password(for: "direct-user", at: site), "Direct-Fixture-Secret")
        XCTAssertEqual(try store.accounts(for: "https://insecure.example.invalid"), [])
        await run()
        XCTAssertEqual(state.chromeProfileImportStatus, "Imported 0 saved logins. 2 already saved. 1 missing a password or supported HTTPS address.")
        XCTAssertEqual(authCalls.value, 2, "each direct password import requires fresh Mac owner authentication")
        XCTAssertEqual(calls.value, 2, "each import asks macOS for approval again")

        // Canceling Mac authentication aborts before touching Chrome Safe Storage and preserves existing logins.
        await run(approve: false)
        XCTAssertEqual(authCalls.value, 3)
        XCTAssertEqual(calls.value, 2, "canceled Mac auth must not touch Keychain")
        XCTAssertEqual(state.chromeProfileImportStatus, "Passwords weren’t imported because Mac authentication wasn’t completed.")
        XCTAssertEqual(try store.accounts(for: site), ["direct-user"])

        // Closing Settings during Mac authentication must abort before decrypting or reading Keychain.
        await ChromeProfileImport.run(in: window, state: state, root: root, library: library, vault: store,
                                     passwords: source(counting: calls),
                                     chooseProfile: { _, profiles in .init(profile: profiles[0], categories: .init(history: false, bookmarks: false)) },
                                     authenticate: { _ in
                                         await MainActor.run { state.presentedSheet = nil }
                                         return true
                                     })
        XCTAssertEqual(calls.value, 2, "closing Settings during auth must abort Keychain access")
        state.presentedSheet = .settings

        let denied = ChromePasswordSource(secret: { throw ChromePasswordSource.Failure.denied })
        await ChromeProfileImport.run(in: window, state: state, root: root, library: library, vault: store, passwords: denied,
                                     chooseProfile: { _, profiles in .init(profile: profiles[0], categories: .init()) },
                                     authenticate: { _ in true })
        XCTAssertEqual(state.chromeProfileImportStatus,
                       "Imported or updated 0 history entries and 0 bookmarks. " + ChromePasswordSource.Failure.denied.localizedDescription)
        XCTAssertEqual(try store.accounts(for: site), ["direct-user"])

        let empty = try temporaryFolder()
        try FileManager.default.createDirectory(at: empty.appendingPathComponent("Default"), withIntermediateDirectories: true)
        await ChromeProfileImport.run(in: window, state: state, root: empty, library: library, vault: store,
                                     passwords: source(counting: calls),
                                     chooseProfile: { _, profiles in .init(profile: profiles[0], categories: .init(history: false, bookmarks: false)) },
                                     authenticate: { _ in XCTFail("profile without saved passwords must not trigger owner auth"); return false })
        XCTAssertEqual(state.chromeProfileImportStatus, "No saved passwords were found in this Chrome profile.")
        XCTAssertEqual(calls.value, 2, "a profile without saved passwords must not trigger the Keychain prompt")
    }

    /// Opt-in check with logins written by the installed Chrome. `--use-mock-keychain` makes Chrome use Chromium's
    /// fixed test secret instead of the real Keychain item, so no prompt appears. A custom --user-data-dir makes
    /// Chrome 158 encrypt with "v11". The profile is read while Chrome still holds its exclusive locks.
    func testDecryptsLoginsWrittenByDisposableChrome() async throws {
        let chrome = URL(fileURLWithPath: "/Applications/Google Chrome.app/Contents/MacOS/Google Chrome")
        guard ProcessInfo.processInfo.environment["KOLMOGOR_TEST_DISPOSABLE_CHROME"] == "1",
              FileManager.default.isExecutableFile(atPath: chrome.path) else {
            throw XCTSkip("Opt in with KOLMOGOR_TEST_DISPOSABLE_CHROME=1 to save logins in a separate Chrome profile")
        }
        let root = try temporaryFolder()
        let port = Int.random(in: 20_000..<40_000)
        let process = Process()
        process.executableURL = chrome
        process.arguments = ["--user-data-dir=" + root.path, "--use-mock-keychain", "--headless=new", "--no-first-run",
                             "--no-default-browser-check", "--disable-sync", "--remote-debugging-port=\(port)", "about:blank"]
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
        defer { if process.isRunning { process.terminate(); process.waitUntilExit() } }

        var socketURL: URL?
        for _ in 0..<150 where socketURL == nil {
            try await Task.sleep(for: .milliseconds(200))
            guard let (data, _) = try? await URLSession.shared.data(from: URL(string: "http://127.0.0.1:\(port)/json")!),
                  let targets = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] else { continue }
            socketURL = (targets.first { $0["type"] as? String == "page" }?["webSocketDebuggerUrl"] as? String).flatMap(URL.init(string:))
        }
        let socket = URLSession.shared.webSocketTask(with: try XCTUnwrap(socketURL, "Chrome DevTools did not start"))
        socket.resume()
        defer { socket.cancel(with: .goingAway, reason: nil) }
        func call(_ id: Int, _ method: String, _ params: [String: Any]) async throws -> [String: Any] {
            let request = try JSONSerialization.data(withJSONObject: ["id": id, "method": method, "params": params])
            try await socket.send(.string(String(decoding: request, as: UTF8.self)))
            while true {
                guard case .string(let text) = try await socket.receive(),
                      let message = try JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any] else { continue }
                if message["id"] as? Int == id { return message }
            }
        }
        _ = try await call(1, "Page.navigate", ["url": "chrome://password-manager/passwords"])
        try await Task.sleep(for: .seconds(2))
        let expected: [ChromePasswordSource.Login] = [
            .init(url: "https://chrome-written.example.invalid/login", username: "first@example.invalid", password: "Chrome-Written-1 é🔒"),
            .init(url: "https://second-chrome.example.invalid:8443/", username: "", password: "Second, \"quoted\"\npassword"),
        ]
        for (index, login) in expected.enumerated() {
            let fields = try JSONSerialization.data(withJSONObject: ["url": login.url, "username": login.username,
                                                                     "password": login.password, "note": "", "useAccountStore": false])
            let response = try await call(10 + index, "Runtime.evaluate", [
                "expression": "chrome.passwordsPrivate.addPassword(" + String(decoding: fields, as: UTF8.self) + ").then(() => true)",
                "awaitPromise": true, "returnByValue": true])
            XCTAssertEqual(((response["result"] as? [String: Any])?["result"] as? [String: Any])?["value"] as? Bool, true, "\(response)")
        }
        try await Task.sleep(for: .seconds(1))

        // Chromium's FakeKeychainV2 returns this fixed secret for --use-mock-keychain.
        let source = ChromePasswordSource(secret: { Data("mock_password".utf8) })
        let profile = root.appendingPathComponent("Default")
        let written = try Data(contentsOf: profile.appendingPathComponent("Login Data"))
        let found = try source.read(profile: profile)
        XCTAssertTrue(process.isRunning, "the profile must be read while Chrome is running")
        XCTAssertEqual(found.logins.sorted { $0.url < $1.url }, expected.sorted { $0.url < $1.url })
        XCTAssertEqual(found.undecryptable, 0)
        XCTAssertEqual(try Data(contentsOf: profile.appendingPathComponent("Login Data")), written, "Chrome's file must be untouched")

        let store = BrowserSavedLogins(servicePrefix: "test.kolmogor.chrome-written." + UUID().uuidString + ".")
        addTeardownBlock {
            for login in expected {
                guard let origin = BrowserSavedLogins.origin(for: URL(string: login.url)) else { continue }
                SecItemDelete([kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: store.servicePrefix + origin] as CFDictionary)
            }
        }
        XCTAssertEqual(store.importLogins(found.logins), .init(added: 2))
        XCTAssertEqual(try store.password(for: "first@example.invalid", at: "https://chrome-written.example.invalid"), "Chrome-Written-1 é🔒")
        XCTAssertEqual(try store.password(for: "", at: "https://second-chrome.example.invalid:8443"), "Second, \"quoted\"\npassword")
    }

    /// Opt-in check against a profile written by the installed Chrome. It reads the real "Chrome Safe Storage"
    /// Keychain item, so macOS shows its approval dialog. Run Scripts/verify-chrome-password-import.py.
    func testReadsLoginSavedByInstalledChrome() throws {
        let env = ProcessInfo.processInfo.environment
        guard env["KOLMOGOR_TEST_CHROME_KEYCHAIN"] == "1", let path = env["KOLMOGOR_TEST_CHROME_PROFILE"],
              let url = env["KOLMOGOR_TEST_CHROME_URL"], let username = env["KOLMOGOR_TEST_CHROME_USERNAME"],
              let password = env["KOLMOGOR_TEST_CHROME_PASSWORD"] else {
            throw XCTSkip("Run Scripts/verify-chrome-password-import.py to check a profile written by the installed Chrome")
        }
        let result = try ChromePasswordSource.chrome.read(profile: URL(fileURLWithPath: path))
        XCTAssertEqual(result.logins, [.init(url: url, username: username, password: password)])
        XCTAssertEqual(result.undecryptable, 0)
    }
}
