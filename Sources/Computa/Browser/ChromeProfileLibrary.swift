import Darwin
import Foundation
import SQLite3

/// Read-only Chrome sources and a separate destination for each persistent WebKit profile.
struct ChromeProfileLibrary: Sendable {
    struct Profile: Identifiable, Hashable, Sendable {
        let folder: URL
        let name: String
        var id: URL { folder }
    }
    struct Categories: Sendable {
        enum PasswordSource: Sendable, Hashable {
            /// Read Chrome's saved logins directly after the person approves Keychain access.
            case chrome
            /// Import a CSV file exported from Chrome Password Manager.
            case csv
        }
        var history = true
        var bookmarks = true
        var passwords = true
        var passwordSource = PasswordSource.chrome
    }
    struct Suggestion: Identifiable, Equatable, Sendable {
        let url: URL
        let title: String
        let bookmark: Bool
        var searchTerm: String? = nil
        var source: HistorySource?
        var preferredPrefix: String?
        var id: URL { url }
        func displayTitle(for prefix: String) -> String {
            if let searchTerm, !prefix.isEmpty, searchTerm.localizedCaseInsensitiveContains(prefix) { return searchTerm }
            return title
        }
        func label(for prefix: String) -> String {
            if preferredPrefix == prefix.lowercased() { return url.absoluteString }
            let display = displayTitle(for: prefix)
            return url.host.map { display + " · " + $0 } ?? display
        }
        var label: String { label(for: "") }
    }
    struct HistorySource: Equatable, Sendable {
        let database: URL
        let revision: Int64
    }

    /// Only an explicit row choice carries provenance from a profile's history read.
    /// A URL alone, including an accepted default completion, cannot teach a shortcut.
    struct AddressChoice: Equatable, Sendable {
        let prefix: String
        let url: URL
        let source: HistorySource

        init?(_ input: String, picking row: Suggestion) {
            guard let source = row.source, row.searchTerm == nil,
                  let prefix = ChromeProfileLibrary.eligiblePrefix(input, for: row.url) else { return nil }
            self.prefix = prefix
            self.url = row.url
            self.source = source
        }
    }

    private static let preferenceLifetime: Double = 14 * 86_400
    private static let privateComponents: Set<String> = [
        "account", "accounts", "auth", "authentication", "login", "signin", "sign-in", "log-in", "logout",
        "oauth", "oauth2", "saml", "sso", "authorize", "callback", "redirect", "token", "session", "sessions",
        "reset", "password", "passkey", "passwords", "verify", "verification", "mfa", "challenge", "invite",
        "recovery", "secret", "secrets", "credentials", "apikey", "api-key", "keys", "payment", "billing",
        "search", "checkout", "magic-link", "access_token", "auth_challenge", "accountchooser", "servicelogin"
    ]

    private static func eligiblePrefix(_ input: String, for url: URL) -> String? {
        guard (2...32).contains(input.utf8.count), input.utf8.allSatisfy({
            (65...90).contains($0) || (97...122).contains($0) || (48...57).contains($0) || $0 == 45
        }), url.scheme == "https", url.user == nil, url.password == nil, url.port == nil,
           url.query == nil, url.fragment == nil, let host = url.host?.lowercased(),
           host.contains("."), host.hasPrefix(input.lowercased()), host.count > input.count,
           !host.contains("xn--"), !host.hasSuffix(".local"), !host.hasSuffix(".localhost"),
           host.last?.isLetter == true, recordableURL(url) != nil else { return nil }
        let address = String(url.absoluteString.dropFirst(8))
        let parts = address.split(separator: "/", omittingEmptySubsequences: false)
        guard address.utf8.count <= 512, parts.first?.lowercased() == host, !address.contains("//"),
              host.split(separator: ".", omittingEmptySubsequences: false).allSatisfy({
                  !$0.isEmpty && $0.first != "-" && $0.last != "-" && !$0.contains("_")
                    && !privateComponents.contains(String($0))
              }),
              address.utf8.allSatisfy({ (65...90).contains($0) || (97...122).contains($0) ||
                  (48...57).contains($0) || [45,46,47,95,126].contains($0) }),
              parts.dropFirst().allSatisfy({ part in
                  part != "." && part != ".." && !privateComponents.contains(part.lowercased()) &&
                  part.count <= 64 && part.range(of: #"[A-Za-z0-9_]{32,}"#, options: .regularExpression) == nil
              }) else { return nil }
        return input.lowercased()
    }

    struct Counts: Equatable {
        var history = 0
        var bookmarks = 0
        var shortcuts = 0
        var skippedShortcuts = false
        var historyWithSearchTerms = 0
        func summary(for categories: Categories) -> String {
            var parts: [String] = []
            if categories.history {
                let detail = historyWithSearchTerms > 0 ? " (\(historyWithSearchTerms) with search text)" : ""
                parts.append("\(history) history " + (history == 1 ? "entry" : "entries") + detail)
            }
            if categories.bookmarks { parts.append("\(bookmarks) " + (bookmarks == 1 ? "bookmark" : "bookmarks")) }
            if shortcuts > 0 { parts.append("\(shortcuts) address-bar " + (shortcuts == 1 ? "shortcut" : "shortcuts")) }
            return "Imported or updated " + parts.joined(separator: " and ") + "." +
                (skippedShortcuts ? " Chrome’s optional address-bar shortcuts could not be read." : "")
        }
    }
    enum Failure: LocalizedError {
        case read, database, profile, permissionDenied
        var errorDescription: String? {
            switch self {
            case .read: "Couldn’t read the selected Chrome data. Check file access and try again."
            case .database: "Couldn’t finish importing browsing data. Close Chrome if it is busy and retry."
            case .profile: "Choose an available Chrome profile."
            case .permissionDenied: "macOS blocked access to Google Chrome’s folder. Allow Kolmogor under System Settings → Privacy & Security → Files & Folders (or Full Disk Access), then try again."
            }
        }
    }

    static let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
    static let chromeRoot = support.appendingPathComponent("Google/Chrome", isDirectory: true)
    static let maxHistoryRows = 10_000
    private static let chromeEpochOffsetSeconds: Double = 11_644_473_600
    let database: URL
    init(database: URL) { self.database = database }
    init?(profile: UUID?) {
        guard let profile else { return nil }
        database = Self.support.appendingPathComponent("LocalCodex/BrowserLibrary/" + profile.uuidString + "/places.sqlite")
    }

    static func profiles(in root: URL) throws -> [Profile] {
        let fm = FileManager.default
        if !fm.fileExists(atPath: root.path) { return [] }
        let folders: [URL]
        do {
            folders = try fm.contentsOfDirectory(at: root, includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey], options: [.skipsHiddenFiles])
        } catch {
            if ChromeDatabaseSnapshot.isPermissionError(error) { throw Failure.permissionDenied }
            throw Failure.read
        }
        let profiles: [Profile] = folders.compactMap(Self.profile(at:))
            .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        // Chrome's last-used profile is only a hint for ordering among directories verified above, never a path.
        guard let file = try? source("Local State", in: root),
              let data = try? ChromeDatabaseSnapshot.readRegularFile(file, maxBytes: ChromeDatabaseSnapshot.maxJSONBytes),
              let state = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let preferences = state["profile"] as? [String: Any], let lastUsed = preferences["last_used"] as? String,
              let preferred = profiles.first(where: { $0.folder.lastPathComponent == lastUsed }) else { return profiles }
        return [preferred] + profiles.filter { $0 != preferred }
    }

    /// Validates a single Chrome profile folder (`Default` or `Profile N`) and reads its display label if available.
    static func profile(at folder: URL) -> Profile? {
        let id = folder.lastPathComponent
        guard id == "Default" || (id.hasPrefix("Profile ") && Int(id.dropFirst(8)) != nil),
              let attrs = try? folder.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey]),
              attrs.isDirectory == true, attrs.isSymbolicLink != true else { return nil }
        var label = id
        if let file = try? source("Preferences", in: folder),
           let data = try? ChromeDatabaseSnapshot.readRegularFile(file, maxBytes: ChromeDatabaseSnapshot.maxJSONBytes),
           let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let profile = object["profile"] as? [String: Any], let name = profile["name"] as? String, !name.isEmpty {
            label = name == id ? id : "\(name) (\(id))"
        }
        return Profile(folder: folder, name: label)
    }

    private static func source(_ name: String, in folder: URL) throws -> URL? {
        let limit = name == "History" ? ChromeDatabaseSnapshot.maxHistoryDatabaseBytes : ChromeDatabaseSnapshot.maxJSONBytes
        do {
            return try ChromeDatabaseSnapshot.existing(name, in: folder, maxBytes: limit)
        } catch {
            if ChromeDatabaseSnapshot.isPermissionError(error) { throw Failure.permissionDenied }
            throw Failure.read
        }
    }

    private static func safeURL(_ string: String) -> URL? {
        guard string.utf8.count <= 8192, let url = URL(string: string),
              ["http", "https"].contains(url.scheme?.lowercased()), EmbeddedBrowserURLPolicy.workspaceAddress(url) != nil else { return nil }
        return url
    }

    private static func recordableURL(_ url: URL) -> URL? {
        guard let safe = safeURL(url.absoluteString), !EmbeddedBrowserURLPolicy.isSignInAddress(safe) else { return nil }
        return safe
    }

    private static func usableTerm(_ raw: String) -> String? {
        let term = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !term.isEmpty, term.utf8.count <= 2048,
              !term.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) else { return nil }
        return term
    }

    private static func sanitizedTitle(_ raw: String?, for url: URL) -> String {
        guard let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines),
              !trimmed.isEmpty, trimmed != "New tab", trimmed != url.host else { return "" }
        return String(trimmed.prefix(512))
    }

    private static func chromeTimestamp(fromUnix seconds: Double) -> Int64 {
        guard seconds.isFinite, seconds > 0 else { return 0 }
        return Int64((seconds + chromeEpochOffsetSeconds) * 1_000_000)
    }

    private static func unixTimestamp(fromChrome microseconds: Int64) -> Double {
        guard microseconds > 0 else { return 0 }
        let seconds = (Double(microseconds) / 1_000_000.0) - chromeEpochOffsetSeconds
        return seconds > 0 ? seconds : 0
    }

    private static func ensureSchema(in target: Connection) throws {
        try target.execute("""
            CREATE TABLE IF NOT EXISTS places(
                url TEXT PRIMARY KEY,
                title TEXT NOT NULL,
                bookmark TEXT,
                term TEXT NOT NULL DEFAULT '',
                visited INTEGER NOT NULL DEFAULT 0,
                visit_count INTEGER NOT NULL DEFAULT 0,
                typed_count INTEGER NOT NULL DEFAULT 0,
                last_visit_at REAL NOT NULL DEFAULT 0
            );
            CREATE TABLE IF NOT EXISTS bookmark_locations(
                url TEXT NOT NULL, folder TEXT NOT NULL, title TEXT NOT NULL, PRIMARY KEY(url,folder,title)
            )
            """)
        let columns = try tableColumns("places", in: target)
        if !columns.contains("visit_count") {
            try target.execute("ALTER TABLE places ADD COLUMN visit_count INTEGER NOT NULL DEFAULT 0")
        }
        if !columns.contains("typed_count") {
            try target.execute("ALTER TABLE places ADD COLUMN typed_count INTEGER NOT NULL DEFAULT 0")
        }
        if !columns.contains("last_visit_at") {
            try target.execute("ALTER TABLE places ADD COLUMN last_visit_at REAL NOT NULL DEFAULT 0")
        }
    }

    private static func tableColumns(_ table: String, in connection: Connection) throws -> Set<String> {
        let info = try connection.statement("PRAGMA table_info(\(table))")
        var columns = Set<String>()
        while try info.next() {
            let name = info.text(1)
            if !name.isEmpty { columns.insert(name) }
        }
        return columns
    }

    func importPlaces(from profile: Profile, categories: Categories) throws -> Counts {
        var counts = Counts()
        guard categories.bookmarks || categories.history else { return counts }
        try FileManager.default.createDirectory(at: database.deletingLastPathComponent(), withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        let target = try Connection(database, readOnly: false)
        try target.execute("BEGIN IMMEDIATE")
        defer { try? target.execute("ROLLBACK") }
        try Self.ensureSchema(in: target)
        if categories.history, let file = try Self.source("History", in: profile.folder) {
            // Chrome holds an exclusive lock on History while it runs, so read a private copy instead.
            let snapshot: ChromeDatabaseSnapshot
            do {
                snapshot = try ChromeDatabaseSnapshot.make(of: file, maxBytes: ChromeDatabaseSnapshot.maxHistoryDatabaseBytes)
            } catch {
                if ChromeDatabaseSnapshot.isPermissionError(error) { throw Failure.permissionDenied }
                throw Failure.read
            }
            defer { snapshot.remove() }
            let source = try Connection(snapshot.database, readOnly: false, tuneJournal: false)
            try source.execute("PRAGMA query_only=ON")
            let urlColumns = try Self.tableColumns("urls", in: source)
            let visitCountExpr = urlColumns.contains("visit_count") ? "MAX(1, COALESCE(visit_count, 1))" : "1"
            let typedCountExpr = urlColumns.contains("typed_count") ? "MAX(0, COALESCE(typed_count, 0))" : "0"
            let hasTerms = try source.statement("SELECT 1 FROM sqlite_master WHERE type='table' AND name='keyword_search_terms'")
            let term = try hasTerms.next() ? "COALESCE((SELECT term FROM keyword_search_terms WHERE url_id=urls.id LIMIT 1),'')" : "''"
            let rows = try source.statement("SELECT url,title,last_visit_time," + term + "," + visitCountExpr + "," + typedCountExpr + " FROM urls WHERE hidden=0")
            let save = try target.statement("""
                INSERT INTO places(url,title,visited,term,visit_count,typed_count,last_visit_at) VALUES(?,?,?,?,?,?,?)
                ON CONFLICT(url) DO UPDATE SET
                    title = CASE WHEN excluded.visited >= places.visited AND excluded.title != '' THEN excluded.title ELSE places.title END,
                    visited = MAX(places.visited, excluded.visited),
                    term = CASE WHEN excluded.term != '' THEN excluded.term ELSE places.term END,
                    visit_count = MAX(places.visit_count, excluded.visit_count),
                    typed_count = MAX(places.typed_count, excluded.typed_count),
                    last_visit_at = MAX(places.last_visit_at, excluded.last_visit_at)
                """)
            while try rows.next() {
                guard let url = Self.safeURL(rows.text(0)) else { continue }
                let visitedChrome = sqlite3_column_int64(rows.handle, 2)
                let visitCount = max(1, sqlite3_column_int64(rows.handle, 4))
                let typedCount = max(0, sqlite3_column_int64(rows.handle, 5))
                try save.bind(url.absoluteString, 1)
                try save.bind(String(rows.text(1).prefix(2048)), 2)
                try save.bindInt64(visitedChrome, 3)
                let search = Self.usableTerm(rows.text(3))
                let term = search != nil && !EmbeddedBrowserURLPolicy.isSignInAddress(url) ? search : nil
                try save.bind(term ?? "", 4)
                try save.bindInt64(visitCount, 5)
                try save.bindInt64(typedCount, 6)
                try save.bindDouble(Self.unixTimestamp(fromChrome: visitedChrome), 7)
                try save.write()
                counts.history += 1
                if term != nil { counts.historyWithSearchTerms += 1 }
            }
        }
        if categories.history {
            // Some choices remembered by Chrome's address bar are not present in History.
            // An absent/older/busy optional database must not discard a successful places import.
            try target.execute("SAVEPOINT chrome_shortcuts")
            do {
                counts.shortcuts = try Self.importShortcuts(from: profile.folder, into: target)
            } catch {
                try target.execute("ROLLBACK TO chrome_shortcuts")
                counts.skippedShortcuts = true
            }
            try target.execute("RELEASE chrome_shortcuts")
        }
        if categories.bookmarks {
            // Profiles signed in to Chrome keep synced bookmarks in AccountBookmarks and local ones in Bookmarks.
            var seen = Set<[String]>()
            for name in ["Bookmarks", "AccountBookmarks"] {
                guard let file = try Self.source(name, in: profile.folder) else { continue }
                let data: Data
                do {
                    data = try ChromeDatabaseSnapshot.readRegularFile(file, maxBytes: ChromeDatabaseSnapshot.maxJSONBytes)
                } catch {
                    if ChromeDatabaseSnapshot.isPermissionError(error) { throw Failure.permissionDenied }
                    throw Failure.read
                }
                let json = try JSONSerialization.jsonObject(with: data)
                guard let object = json as? [String: Any], let roots = object["roots"] as? [String: Any] else { throw Failure.read }
                let save = try target.statement("""
                    INSERT INTO places(url,title,bookmark) VALUES(?,'',?)
                    ON CONFLICT(url) DO UPDATE SET bookmark=excluded.bookmark
                    """)
                let saveLocation = try target.statement("INSERT OR IGNORE INTO bookmark_locations(url,folder,title) VALUES(?,?,?)")
                var nodes = roots.values.compactMap { ($0 as? [String: Any]).map { (node: $0, path: [String]()) } }
                while let (node, path) = nodes.popLast() {
                    if node["type"] as? String == "folder" {
                        let name = node["name"] as? String ?? ""
                        let next = name.isEmpty ? path : path + [name]
                        nodes.append(contentsOf: (node["children"] as? [[String: Any]] ?? []).map { (node: $0, path: next) })
                    } else if node["type"] as? String == "url", let raw = node["url"] as? String, let url = Self.safeURL(raw) {
                        let title = String((node["name"] as? String ?? "").prefix(2048))
                        let folder = path.joined(separator: " / ")
                        guard seen.insert([url.absoluteString, folder, title]).inserted else { continue }
                        try save.bind(url.absoluteString, 1)
                        try save.bind(title, 2)
                        try save.write()
                        try saveLocation.bind(url.absoluteString, 1)
                        try saveLocation.bind(folder, 2)
                        try saveLocation.bind(title, 3)
                        try saveLocation.write()
                    }
                }
            }
            counts.bookmarks = seen.count
        }
        try target.execute("COMMIT")
        return counts
    }

    private static func importShortcuts(from folder: URL, into target: Connection) throws -> Int {
        guard let file = try source("Shortcuts", in: folder) else { return 0 }
        let snapshot = try ChromeDatabaseSnapshot.make(of: file, maxBytes: ChromeDatabaseSnapshot.maxJSONBytes)
        defer { snapshot.remove() }
        let db = try Connection(snapshot.database, readOnly: false, tuneJournal: false)
        try db.execute("PRAGMA query_only=ON")
        let rows = try db.statement("""
            SELECT url,fill_into_edit,keyword,type,last_access_time,number_of_hits FROM omni_box_shortcuts
            ORDER BY last_access_time DESC LIMIT 5000
            """)
        let save = try target.statement("""
            INSERT INTO places(url,title,term,visited,typed_count,last_visit_at) VALUES(?,'',?,?,?,?)
            ON CONFLICT(url) DO UPDATE SET
                term = CASE WHEN places.term = '' THEN excluded.term ELSE places.term END,
                visited = MAX(places.visited,excluded.visited),
                typed_count = MAX(places.typed_count,excluded.typed_count),
                last_visit_at = MAX(places.last_visit_at,excluded.last_visit_at)
            """)
        var count = 0
        while try rows.next() {
            guard let url = safeURL(rows.text(0)), !EmbeddedBrowserURLPolicy.isSignInAddress(url),
                  let fill = usableTerm(rows.text(1)) else { continue }
            // Chrome's serialized SEARCH_HISTORY match type is 7. Don't treat arbitrary
            // actions, extension inputs, or keyword-mode commands as past searches.
            let isSearch = sqlite3_column_int(rows.handle, 3) == 7 && !rows.text(2).isEmpty
            if !isSearch {
                let bare = strippedDisplayURL(url)
                let variants = [url.absoluteString, bare, bare.hasPrefix("www.") ? String(bare.dropFirst(4)) : bare]
                guard variants.contains(where: { $0 == fill || $0 == fill + "/" }) else { continue }
            }
            let visited = max(0, sqlite3_column_int64(rows.handle, 4))
            try save.bind(url.absoluteString, 1)
            try save.bind(isSearch ? fill : "", 2)
            try save.bindInt64(visited, 3)
            try save.bindInt64(min(10_000, max(1, sqlite3_column_int64(rows.handle, 5))), 4)
            try save.bindDouble(unixTimestamp(fromChrome: visited), 5)
            try save.write()
            count += 1
        }
        return count
    }

    /// Record a committed human browser visit with frecency metadata (`visit_count`, `typed_count`, `last_visit_at`).
    func recordVisit(url: URL, title: String? = nil, typed: Bool = false, choice: AddressChoice? = nil, at now: Date = Date(), maxHistoryRows: Int = ChromeProfileLibrary.maxHistoryRows) throws {
        guard let safe = Self.recordableURL(url) else { return }
        try FileManager.default.createDirectory(at: database.deletingLastPathComponent(), withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        let target = try Connection(database, readOnly: false)
        try target.execute("BEGIN IMMEDIATE")
        defer { try? target.execute("ROLLBACK") }
        try Self.ensureSchema(in: target)
        let unix = now.timeIntervalSince1970
        let chrome = Self.chromeTimestamp(fromUnix: unix)
        let cleanedTitle = Self.sanitizedTitle(title, for: safe)
        let save = try target.statement("""
            INSERT INTO places(url,title,visited,visit_count,typed_count,last_visit_at) VALUES(?,?,?,1,?,?)
            ON CONFLICT(url) DO UPDATE SET
                title = CASE WHEN excluded.title != '' THEN excluded.title ELSE places.title END,
                visited = MAX(places.visited, excluded.visited),
                visit_count = places.visit_count + 1,
                typed_count = places.typed_count + excluded.typed_count,
                last_visit_at = MAX(places.last_visit_at, excluded.last_visit_at)
            """)
        try save.bind(safe.absoluteString, 1)
        try save.bind(cleanedTitle, 2)
        try save.bindInt64(chrome, 3)
        try save.bindInt64(typed ? 1 : 0, 4)
        try save.bindDouble(unix, 5)
        try save.write()
        if let choice, typed, choice.url == safe {
            // A malformed optional index must not disable normal visit recording.
            try target.execute("SAVEPOINT learn_choice")
            do { try remember(choice, at: unix, in: target) }
            catch { try target.execute("ROLLBACK TO learn_choice") }
            try target.execute("RELEASE learn_choice")
        }
        try Self.pruneHistoryIfNeeded(in: target, maxHistoryRows: max(1, maxHistoryRows))
        try target.execute("COMMIT")
    }

    // Readers of pre-upgrade profiles never create a table or change the file.
    private static func revision(in db: Connection) throws -> Int64 {
        let exists = try db.statement("SELECT 1 FROM sqlite_master WHERE type='table' AND name='address_revision'")
        guard try exists.next() else { return 0 }
        let row = try db.statement("SELECT revision FROM address_revision WHERE id=1")
        guard try row.next() else { throw Failure.database }
        return sqlite3_column_int64(row.handle, 0)
    }

    private static func invalidateChoices(in db: Connection) throws {
        try db.execute("""
            CREATE TABLE IF NOT EXISTS address_revision(id INTEGER PRIMARY KEY, revision INTEGER NOT NULL);
            INSERT INTO address_revision VALUES(1,1) ON CONFLICT(id) DO UPDATE SET revision=revision+1
            """)
    }

    private static func hasChoices(_ db: Connection) throws -> Bool {
        try db.statement("SELECT 1 FROM sqlite_master WHERE type='table' AND name='address_choices'").next()
    }

    private func remember(_ choice: AddressChoice, at now: Double, in db: Connection) throws {
        guard choice.source.database == database, try Self.revision(in: db) == choice.source.revision else { return }
        try db.execute("""
            CREATE TABLE IF NOT EXISTS address_choices(
                prefix TEXT PRIMARY KEY, url TEXT NOT NULL, previous REAL, latest REAL NOT NULL
            )
            """)
        let cutoff = now - Self.preferenceLifetime
        let expire = try db.statement("DELETE FROM address_choices WHERE latest < ? OR latest > ?")
        try expire.bindDouble(cutoff, 1)
        try expire.bindDouble(now, 2)
        try expire.write()
        let pick = try db.statement("""
            INSERT INTO address_choices(prefix,url,latest) SELECT ?,url,? FROM places WHERE url=? AND term=''
            ON CONFLICT(prefix) DO UPDATE SET
                previous=CASE WHEN url=excluded.url THEN latest END,
                url=excluded.url, latest=excluded.latest
            """)
        try pick.bind(choice.prefix, 1)
        try pick.bindDouble(now, 2)
        try pick.bind(choice.url.absoluteString, 3)
        try pick.write()
        try db.execute("""
            DELETE FROM address_choices WHERE prefix IN (
                SELECT prefix FROM address_choices ORDER BY latest DESC, rowid DESC LIMIT -1 OFFSET 1000
            )
            """)
    }

    func forgetPreference(for prefix: String) throws {
        guard FileManager.default.fileExists(atPath: database.path) else { return }
        let db = try Connection(database, readOnly: false)
        try db.execute("BEGIN IMMEDIATE")
        defer { try? db.execute("ROLLBACK") }
        try Self.invalidateChoices(in: db)
        if try Self.hasChoices(db) {
            let forget = try db.statement("DELETE FROM address_choices WHERE prefix=?")
            try forget.bind(prefix.lowercased(), 1)
            try forget.write()
        }
        try db.execute("COMMIT")
    }

    private func preferred(_ prefix: String, now: Double, source: HistorySource, in db: Connection) throws -> Suggestion? {
        guard (2...32).contains(prefix.utf8.count), try Self.hasChoices(db) else { return nil }
        let row = try db.statement("""
            SELECT p.url, COALESCE(NULLIF(p.bookmark,''),NULLIF(p.title,''),p.url), p.bookmark IS NOT NULL
            FROM address_choices c JOIN places p ON p.url=c.url
            WHERE c.prefix=? AND c.previous>=? AND c.latest>=c.previous AND c.latest<=?
              AND p.visit_count>0 AND p.term=''
            """)
        try row.bind(prefix, 1)
        try row.bindDouble(now - Self.preferenceLifetime, 2)
        try row.bindDouble(now, 3)
        guard try row.next(), let url = Self.safeURL(row.text(0)), Self.eligiblePrefix(prefix, for: url) == prefix else { return nil }
        return Suggestion(url: url, title: row.text(1), bookmark: sqlite3_column_int(row.handle, 2) != 0,
                          source: source, preferredPrefix: prefix)
    }

    /// Update the stored title for an already-recorded visit (e.g., when a SPA sets `document.title` post-load).
    func updateTitle(_ title: String, for url: URL) throws {
        guard let safe = Self.recordableURL(url), FileManager.default.fileExists(atPath: database.path) else { return }
        let cleaned = Self.sanitizedTitle(title, for: safe)
        guard !cleaned.isEmpty else { return }
        let target = try Connection(database, readOnly: false)
        try target.execute("BEGIN IMMEDIATE")
        defer { try? target.execute("ROLLBACK") }
        try Self.ensureSchema(in: target)
        let update = try target.statement("UPDATE places SET title = ? WHERE url = ?")
        try update.bind(cleaned, 1)
        try update.bind(safe.absoluteString, 2)
        try update.write()
        try target.execute("COMMIT")
    }

    /// Remove a single URL from browsing history (preserves bookmarks by clearing only visit counters if bookmarked).
    func remove(url: URL) throws {
        guard let safe = Self.safeURL(url.absoluteString), FileManager.default.fileExists(atPath: database.path) else { return }
        let target = try Connection(database, readOnly: false)
        try target.execute("BEGIN IMMEDIATE")
        defer { try? target.execute("ROLLBACK") }
        try Self.ensureSchema(in: target)
        try Self.invalidateChoices(in: target)
        if try Self.hasChoices(target) {
            let forget = try target.statement("DELETE FROM address_choices WHERE url=?")
            try forget.bind(safe.absoluteString, 1)
            try forget.write()
        }
        let deleteHistory = try target.statement("DELETE FROM places WHERE url = ? AND bookmark IS NULL")
        try deleteHistory.bind(safe.absoluteString, 1)
        try deleteHistory.write()
        let clearBookmarkVisits = try target.statement("UPDATE places SET term = '', visited = 0, visit_count = 0, typed_count = 0, last_visit_at = 0 WHERE url = ? AND bookmark IS NOT NULL")
        try clearBookmarkVisits.bind(safe.absoluteString, 1)
        try clearBookmarkVisits.write()
        try target.execute("COMMIT")
    }

    /// Remove all non-bookmarked browsing history and reset visit counters on bookmarks.
    func clearHistory() throws {
        guard FileManager.default.fileExists(atPath: database.path) else { return }
        let target = try Connection(database, readOnly: false)
        try target.execute("BEGIN IMMEDIATE")
        defer { try? target.execute("ROLLBACK") }
        try Self.ensureSchema(in: target)
        try Self.invalidateChoices(in: target)
        try target.execute("DROP TABLE IF EXISTS address_choices")
        try target.execute("DELETE FROM places WHERE bookmark IS NULL")
        try target.execute("UPDATE places SET term = '', visited = 0, visit_count = 0, typed_count = 0, last_visit_at = 0 WHERE bookmark IS NOT NULL")
        try target.execute("COMMIT")
    }

    private static func pruneHistoryIfNeeded(in target: Connection, maxHistoryRows: Int) throws {
        let counter = try target.statement("SELECT COUNT(*) FROM places WHERE bookmark IS NULL")
        guard try counter.next() else { return }
        let total = Int(sqlite3_column_int64(counter.handle, 0))
        guard total > maxHistoryRows else { return }
        let prune = try target.statement("""
            DELETE FROM places WHERE bookmark IS NULL AND url NOT IN (
                SELECT url FROM places WHERE bookmark IS NULL
                ORDER BY last_visit_at DESC, visit_count DESC, visited DESC, url ASC
                LIMIT ?
            )
            """)
        try prune.bindInt64(Int64(maxHistoryRows), 1)
        try prune.write()
        if try Self.hasChoices(target) {
            try target.execute("DELETE FROM address_choices WHERE url NOT IN (SELECT url FROM places)")
            if sqlite3_changes(target.handle) > 0 { try Self.invalidateChoices(in: target) }
        }
    }

    static func frecencyScore(visitCount: Int, typedCount: Int, lastVisitAt: Double, visitedChrome: Int64, bookmark: Bool, now: Double) -> Double {
        let effectiveLastVisit = lastVisitAt > 0 ? lastVisitAt : unixTimestamp(fromChrome: visitedChrome)
        let totalVisits = max(visitCount, visitedChrome > 0 ? 1 : 0)
        let weightedVisits = Double(totalVisits) + 4.0 * Double(max(0, typedCount))
        let recency: Double
        if effectiveLastVisit > 0 {
            let ageDays = max(0, (now - effectiveLastVisit) / 86_400.0)
            recency = pow(0.5, ageDays / 14.0)
        } else {
            recency = 0.15
        }
        let historyScore = weightedVisits * (0.2 + 0.8 * recency)
        return historyScore + (bookmark ? 20.0 : 0.0)
    }

    private static func matchTier(queryLower: String, url: URL, title: String) -> Int {
        let host = (url.host ?? "").lowercased()
        let bareHost = host.hasPrefix("www.") ? String(host.dropFirst(4)) : host
        if host.hasPrefix(queryLower) || bareHost.hasPrefix(queryLower) { return 3 }
        let strippedURL = strippedDisplayURL(url).lowercased()
        let bareURL = strippedURL.hasPrefix("www.") ? String(strippedURL.dropFirst(4)) : strippedURL
        if strippedURL.hasPrefix(queryLower) || bareURL.hasPrefix(queryLower) || url.absoluteString.lowercased().hasPrefix(queryLower) {
            return 2
        }
        let lowerTitle = title.lowercased()
        if lowerTitle.hasPrefix(queryLower) || lowerTitle.contains(" " + queryLower) || host.contains(queryLower) {
            return 1
        }
        return 0
    }

    private static func strippedDisplayURL(_ url: URL) -> String {
        let raw = url.absoluteString
        if raw.lowercased().hasPrefix("https://") { return String(raw.dropFirst(8)) }
        if raw.lowercased().hasPrefix("http://") { return String(raw.dropFirst(7)) }
        return raw
    }

    struct InlineMatch {
        let completed: String
        let suggestion: Suggestion
        let isSearch: Bool

        // Navigate to the address shown, not a hidden path from the history row.
        // Keep the original protocol when the field omits it (including after Tab).
        var navigationText: String {
            if isSearch { return suggestion.url.absoluteString }
            if completed.lowercased().hasPrefix("http://") || completed.lowercased().hasPrefix("https://") { return completed }
            return (suggestion.url.scheme ?? "https") + "://" + completed
        }

        /// Tab only edits the field. Only a later, unchanged submission may use this destination.
        func destination(for input: String) -> URL? {
            guard completed == input else { return nil }
            return try? EmbeddedBrowserURLPolicy.normalize(navigationText)
        }
    }

    static func inlineCompletionMatch(for query: String, from suggestions: [Suggestion]) -> InlineMatch? {
        guard !query.isEmpty, query.first?.isWhitespace == false,
              !query.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) else { return nil }
        let lowerQuery = query.lowercased()
        let wantsScheme = lowerQuery.hasPrefix("https://") || lowerQuery.hasPrefix("http://")
        let wantsPath = wantsScheme
            ? lowerQuery.dropFirst(lowerQuery.hasPrefix("https://") ? 8 : 7).contains("/")
            : lowerQuery.contains("/")

        // An exact destination or host always wins, even if a longer sibling ranks higher.
        if suggestions.contains(where: { row in
            let address = strippedDisplayURL(row.url)
            let host = row.url.host?.lowercased() ?? ""
            let origin = (row.url.scheme ?? "") + "://" + host
            return host == lowerQuery || host + "/" == lowerQuery || address == query || row.url.absoluteString == query
                || origin == lowerQuery || origin + "/" == lowerQuery
        }) { return nil }
        for suggestion in suggestions {
            let url = suggestion.url
            if suggestion.preferredPrefix == lowerQuery, eligiblePrefix(query, for: url) != nil {
                let shown = strippedDisplayURL(url)
                return InlineMatch(completed: query + shown.dropFirst(query.count), suggestion: suggestion, isSearch: false)
            }
            if let term = suggestion.searchTerm, let range = term.range(of: query, options: [.anchored, .caseInsensitive]),
               range.upperBound < term.endIndex {
                return InlineMatch(completed: query + term[range.upperBound...], suggestion: suggestion, isSearch: true)
            }
            guard !query.contains(where: \.isWhitespace) else { continue }
            guard let host = url.host, !host.isEmpty else { continue }
            let scheme = (url.scheme ?? "https").lowercased()
            let defaultPort = scheme == "http" ? 80 : 443
            let portSuffix = url.port.flatMap { $0 == defaultPort ? nil : ":\($0)" } ?? ""
            let hostWithPort = host + portSuffix
            let bareHostWithPort = hostWithPort.lowercased().hasPrefix("www.") ? String(hostWithPort.dropFirst(4)) : hostWithPort

            let candidates: [String]
            if wantsScheme {
                let full = url.absoluteString
                let origin = "\(scheme)://\(hostWithPort)"
                candidates = wantsPath ? [full] : [origin, full]
            } else if wantsPath {
                let stripped = strippedDisplayURL(url)
                let bareStripped = stripped.lowercased().hasPrefix("www.") ? String(stripped.dropFirst(4)) : stripped
                candidates = [bareStripped, stripped]
            } else {
                candidates = [bareHostWithPort, hostWithPort]
            }

            for candidate in candidates {
                if let range = candidate.range(of: query, options: [.anchored, .caseInsensitive]), range.upperBound < candidate.endIndex {
                    return InlineMatch(completed: query + candidate[range.upperBound...], suggestion: suggestion, isSearch: false)
                }
            }
        }
        return nil
    }

    /// Compute Safari/Chrome-style inline host/path autofill for an address bar prefix.
    /// Returns the full completed string (starting with the user's exact typed prefix), or `nil`.
    static func inlineCompletion(for query: String, from suggestions: [Suggestion]) -> String? {
        inlineCompletionMatch(for: query, from: suggestions)?.completed
    }

    /// Synchronously filter already-loaded suggestions for an in-progress prefix so inline
    /// autocomplete and the dropdown stay flicker-free while the SQLite search runs.
    static func filterCached(_ suggestions: [Suggestion], for query: String, limit: Int = 6) -> [Suggestion] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, limit > 0 else { return [] }
        let lowerQuery = trimmed.lowercased()
        var seen = Set<URL>()
        let filtered = suggestions.compactMap { suggestion -> (Suggestion, Int)? in
            guard seen.insert(suggestion.url).inserted else { return nil }
            let haystack = (suggestion.url.absoluteString + " " + suggestion.title + " " + (suggestion.searchTerm ?? "")).lowercased()
            guard haystack.contains(lowerQuery) else { return nil }
            var cached = suggestion
            cached.preferredPrefix = nil
            return (cached, max(matchTier(queryLower: lowerQuery, url: suggestion.url, title: suggestion.title),
                                    suggestion.searchTerm?.lowercased().hasPrefix(lowerQuery) == true ? 2 : 0))
        }
        return filtered
            .sorted { lhs, rhs in
                if lhs.1 != rhs.1 { return lhs.1 > rhs.1 }
                return false
            }
            .prefix(limit)
            .map(\.0)
    }

    func matches(_ query: String, limit: Int = 5, now: Date = Date()) throws -> [Suggestion] {
        let query = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty, limit > 0, FileManager.default.fileExists(atPath: database.path) else { return [] }
        let db = try Connection(database, readOnly: true)
        let columns = try Self.tableColumns("places", in: db)
        let visitCol = columns.contains("visit_count") ? "visit_count" : "0"
        let typedCol = columns.contains("typed_count") ? "typed_count" : "0"
        let lastVisitCol = columns.contains("last_visit_at") ? "last_visit_at" : "0.0"
        try db.execute("BEGIN")
        defer { try? db.execute("ROLLBACK") }
        let source = (try? Self.revision(in: db)).map { HistorySource(database: database, revision: $0) }
        let winner = source.flatMap { try? preferred(query.lowercased(), now: now.timeIntervalSince1970, source: $0, in: db) }
        let rows = try db.statement("""
            SELECT url,COALESCE(NULLIF(bookmark,''),NULLIF(title,''),url),bookmark IS NOT NULL,visited,\(visitCol),\(typedCol),\(lastVisitCol),term FROM places
            WHERE instr(lower(url || ' ' || COALESCE(bookmark,'') || ' ' || title || ' ' || term),lower(?)) > 0
            OR url IN (SELECT url FROM bookmark_locations WHERE instr(lower(folder || ' ' || title), lower(?1)) > 0)
            ORDER BY CASE WHEN instr(lower(url),lower(?1))=1 OR
                instr(lower(url),'://' || lower(?1))>0 OR instr(lower(url),'://www.' || lower(?1))>0 THEN 3
                WHEN term != '' AND instr(lower(term),lower(?1))=1 THEN 2
                WHEN bookmark IS NOT NULL THEN 1 ELSE 0 END DESC, 6 DESC, visited DESC, url
            LIMIT 250
            """)
        try rows.bind(query, 1)
        let lowerQuery = query.lowercased()
        let nowSeconds = now.timeIntervalSince1970
        struct Ranked {
            let suggestion: Suggestion
            let tier: Int
            let score: Double
            let visited: Int64
        }
        var ranked: [Ranked] = []
        while try rows.next() {
            guard let url = Self.safeURL(rows.text(0)) else { continue }
            let title = rows.text(1)
            let isBookmark = sqlite3_column_int(rows.handle, 2) != 0
            let visited = sqlite3_column_int64(rows.handle, 3)
            let visitCount = Int(sqlite3_column_int64(rows.handle, 4))
            let typedCount = Int(sqlite3_column_int64(rows.handle, 5))
            let lastVisitAt = sqlite3_column_double(rows.handle, 6)
            let storedTerm = Self.usableTerm(rows.text(7))
            let term = storedTerm != nil && !EmbeddedBrowserURLPolicy.isSignInAddress(url) ? storedTerm : nil
            let suggestion = Suggestion(url: url, title: title, bookmark: isBookmark, searchTerm: term, source: source)
            let tier = max(Self.matchTier(queryLower: lowerQuery, url: url, title: title),
                           term?.lowercased().hasPrefix(lowerQuery) == true ? 2 : 0)
            let score = Self.frecencyScore(visitCount: visitCount, typedCount: typedCount,
                                           lastVisitAt: lastVisitAt, visitedChrome: visited,
                                           bookmark: isBookmark, now: nowSeconds)
            ranked.append(Ranked(suggestion: suggestion, tier: tier, score: score, visited: visited))
        }
        ranked.sort { lhs, rhs in
            if lhs.tier != rhs.tier { return lhs.tier > rhs.tier }
            if abs(lhs.score - rhs.score) > 0.0001 { return lhs.score > rhs.score }
            if lhs.visited != rhs.visited { return lhs.visited > rhs.visited }
            return lhs.suggestion.url.absoluteString < rhs.suggestion.url.absoluteString
        }
        var shownTerms = Set<String>()
        var result: [Suggestion] = []
        if let winner { result.append(winner) }
        for row in ranked {
            if result.count >= limit { break }
            if row.suggestion.url == winner?.url { continue }
            if let term = row.suggestion.searchTerm?.lowercased(), term.hasPrefix(lowerQuery),
               !shownTerms.insert(term).inserted { continue }
            result.append(row.suggestion)
            if result.count == limit { break }
        }
        return result
    }

    /// Return the top frequently visited distinct origins (for New Tab / empty state shortcuts).
    func topSites(limit: Int = 8, now: Date = Date()) throws -> [Suggestion] {
        guard limit > 0, FileManager.default.fileExists(atPath: database.path) else { return [] }
        let db = try Connection(database, readOnly: true)
        let columns = try Self.tableColumns("places", in: db)
        let visitCol = columns.contains("visit_count") ? "visit_count" : "0"
        let typedCol = columns.contains("typed_count") ? "typed_count" : "0"
        let lastVisitCol = columns.contains("last_visit_at") ? "last_visit_at" : "0.0"
        let rows = try db.statement("""
            SELECT url,COALESCE(NULLIF(bookmark,''),NULLIF(title,''),url),bookmark IS NOT NULL,visited,\(visitCol),\(typedCol),\(lastVisitCol)
            FROM places
            WHERE visited > 0 OR \(visitCol) > 0
            ORDER BY \(lastVisitCol) DESC, \(visitCol) DESC, visited DESC
            LIMIT 300
            """)
        let nowSeconds = now.timeIntervalSince1970
        struct Bucket {
            var totalScore: Double
            var bestSuggestion: Suggestion
            var bestRowScore: Double
            var bestIsRoot: Bool
        }
        var byOrigin: [String: Bucket] = [:]
        while try rows.next() {
            guard let url = Self.safeURL(rows.text(0)),
                  !EmbeddedBrowserURLPolicy.isSignInAddress(url),
                  let origin = Self.originIdentifier(for: url) else { continue }
            let title = rows.text(1)
            let isBookmark = sqlite3_column_int(rows.handle, 2) != 0
            let visited = sqlite3_column_int64(rows.handle, 3)
            let visitCount = Int(sqlite3_column_int64(rows.handle, 4))
            let typedCount = Int(sqlite3_column_int64(rows.handle, 5))
            let lastVisitAt = sqlite3_column_double(rows.handle, 6)
            let score = Self.frecencyScore(visitCount: visitCount, typedCount: typedCount,
                                           lastVisitAt: lastVisitAt, visitedChrome: visited,
                                           bookmark: isBookmark, now: nowSeconds)
            let suggestion = Suggestion(url: url, title: title, bookmark: isBookmark)
            let isRoot = (url.path.isEmpty || url.path == "/") && url.query == nil
            if var existing = byOrigin[origin] {
                existing.totalScore += score
                let preferThis = (isRoot && !existing.bestIsRoot && score >= existing.bestRowScore * 0.5)
                    || (isRoot == existing.bestIsRoot && score > existing.bestRowScore)
                    || (!existing.bestIsRoot && !isRoot && score > existing.bestRowScore)
                if preferThis {
                    existing.bestSuggestion = suggestion
                    existing.bestRowScore = score
                    existing.bestIsRoot = isRoot
                }
                byOrigin[origin] = existing
            } else {
                byOrigin[origin] = Bucket(totalScore: score, bestSuggestion: suggestion, bestRowScore: score, bestIsRoot: isRoot)
            }
        }
        return byOrigin.values
            .sorted { lhs, rhs in
                if abs(lhs.totalScore - rhs.totalScore) > 0.0001 { return lhs.totalScore > rhs.totalScore }
                return lhs.bestSuggestion.url.absoluteString < rhs.bestSuggestion.url.absoluteString
            }
            .prefix(limit)
            .map(\.bestSuggestion)
    }

    private static func originIdentifier(for url: URL) -> String? {
        guard let parts = URLComponents(url: url, resolvingAgainstBaseURL: false),
              let scheme = parts.scheme?.lowercased(), ["http", "https"].contains(scheme),
              let host = parts.host?.lowercased(), !host.isEmpty else { return nil }
        let defaultPort = scheme == "http" ? 80 : 443
        let portSuffix = parts.port.flatMap { $0 == defaultPort ? nil : ":\($0)" } ?? ""
        return "\(scheme)://\(host)\(portSuffix)"
    }

    /// Return recent browsing history and bookmarks (for the empty/freshly-focused URL bar dropdown).
    func recentPlaces(limit: Int = 6) throws -> [Suggestion] {
        guard limit > 0, FileManager.default.fileExists(atPath: database.path) else { return [] }
        let db = try Connection(database, readOnly: true)
        try db.execute("BEGIN")
        defer { try? db.execute("ROLLBACK") }
        let source = (try? Self.revision(in: db)).map { HistorySource(database: database, revision: $0) }
        let columns = try Self.tableColumns("places", in: db)
        let lastVisitCol = columns.contains("last_visit_at") ? "last_visit_at" : "0.0"
        let visitCol = columns.contains("visit_count") ? "visit_count" : "0"
        let rows = try db.statement("""
            SELECT url,COALESCE(NULLIF(bookmark,''),NULLIF(title,''),url),bookmark IS NOT NULL
            FROM places
            ORDER BY \(lastVisitCol) DESC, visited DESC, bookmark IS NOT NULL DESC, \(visitCol) DESC, url ASC
            LIMIT ?
            """)
        guard sqlite3_bind_int(rows.handle, 1, Int32(limit * 2)) == SQLITE_OK else { throw Failure.database }
        var result: [Suggestion] = []
        while try rows.next(), result.count < limit {
            guard let url = Self.safeURL(rows.text(0)),
                  !EmbeddedBrowserURLPolicy.isSignInAddress(url) else { continue }
            result.append(.init(url: url, title: rows.text(1), bookmark: sqlite3_column_int(rows.handle, 2) != 0,
                                source: source))
        }
        return result
    }

    struct Lookup: Hashable {
        let text: String
        let database: URL?
        let tab: UUID?
        let revision: Int

        init(_ text: String, _ library: ChromeProfileLibrary?, tab: UUID? = nil, revision: Int) {
            self.text = text
            self.database = library?.database
            self.tab = tab
            self.revision = revision
        }
    }

    func forgetFromAddressBar(_ prefix: String) async {
        await Task.detached(priority: .userInitiated) { try? forgetPreference(for: prefix) }.value
    }

    struct Results: Equatable {
        var query = ""
        var entries: [Suggestion] = []
        static func search(_ text: String, in library: ChromeProfileLibrary?, limit: Int = 5) async -> Results {
            let query = text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !query.isEmpty, let library else { return Results() }
            do { try await Task.sleep(for: .milliseconds(15)) } catch { return Results() }
            let entries = await Task.detached(priority: .userInitiated) { (try? library.matches(query, limit: limit)) ?? [] }.value
            return Results(query: text, entries: entries)
        }
    }

    private final class Connection {
        let handle: OpaquePointer
        init(_ url: URL, readOnly: Bool, tuneJournal: Bool = true) throws {
            var raw: OpaquePointer?
            let mode = readOnly ? SQLITE_OPEN_READONLY : SQLITE_OPEN_CREATE | SQLITE_OPEN_READWRITE
            // macOS hands out temporary roots under /var, a symlink to /private/var.
            guard let parent = realpath(url.deletingLastPathComponent().path, nil) else { throw Failure.database }
            defer { free(parent) }
            let path = String(cString: parent) + "/" + url.lastPathComponent
            guard sqlite3_open_v2(path, &raw, mode | SQLITE_OPEN_NOFOLLOW, nil) == SQLITE_OK, let raw else {
                sqlite3_close(raw); throw Failure.database
            }
            handle = raw
            sqlite3_busy_timeout(raw, readOnly ? 80 : 1500)
            guard ChromeDatabaseSnapshot.harden(raw) else { throw Failure.database }
            if !readOnly && tuneJournal {
                _ = chmod(path, 0o600)
                try? execute("PRAGMA journal_mode=WAL")
                try? execute("PRAGMA synchronous=NORMAL")
            }
        }
        deinit { sqlite3_close_v2(handle) }
        func execute(_ sql: String) throws {
            guard sqlite3_exec(handle, sql, nil, nil, nil) == SQLITE_OK else { throw Failure.database }
        }
        func statement(_ sql: String) throws -> Statement { try Statement(self, sql) }
    }

    private final class Statement {
        let handle: OpaquePointer
        let connection: Connection
        init(_ db: Connection, _ sql: String) throws {
            connection = db
            var raw: OpaquePointer?
            guard sqlite3_prepare_v2(db.handle, sql, -1, &raw, nil) == SQLITE_OK, let raw else { throw Failure.database }
            handle = raw
        }
        deinit { sqlite3_finalize(handle) }
        func text(_ index: Int32) -> String { sqlite3_column_text(handle, index).map { String(cString: $0) } ?? "" }
        func bind(_ value: String, _ index: Int32) throws {
            guard sqlite3_bind_text(handle, index, value, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self)) == SQLITE_OK else { throw Failure.database }
        }
        func bindInt64(_ value: Int64, _ index: Int32) throws {
            guard sqlite3_bind_int64(handle, index, value) == SQLITE_OK else { throw Failure.database }
        }
        func bindDouble(_ value: Double, _ index: Int32) throws {
            guard sqlite3_bind_double(handle, index, value) == SQLITE_OK else { throw Failure.database }
        }
        func next() throws -> Bool {
            switch sqlite3_step(handle) {
            case SQLITE_ROW: true
            case SQLITE_DONE: false
            default: throw Failure.database
            }
        }
        func write() throws {
            guard try !next(), sqlite3_reset(handle) == SQLITE_OK else { throw Failure.database }
        }
    }
}
