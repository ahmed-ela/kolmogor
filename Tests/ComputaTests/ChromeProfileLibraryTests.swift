import SwiftUI
import SQLite3
import XCTest
@testable import Computa

final class ChromeProfileLibraryTests: XCTestCase {
    @MainActor
    func testImportsVisitWrittenByDisposableChrome() async throws {
        let chrome = URL(fileURLWithPath: "/Applications/Google Chrome.app/Contents/MacOS/Google Chrome")
        guard ProcessInfo.processInfo.environment["KOLMOGOR_TEST_DISPOSABLE_CHROME"] == "1",
              FileManager.default.isExecutableFile(atPath: chrome.path) else {
            throw XCTSkip("Opt in with KOLMOGOR_TEST_DISPOSABLE_CHROME=1 to run a separate Chrome profile on localhost")
        }
        let site = try InitialRequestHTTPFixture(finalStatus: 200, finalHTML: "<title>Profile import test visit</title>")
        let url = try await site.start().appendingPathComponent("human/final")
        defer { site.stop() }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let source = root.appendingPathComponent("Chrome")
        try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let exit = try await Task.detached {
            let process = Process()
            process.executableURL = chrome
            process.arguments = ["--user-data-dir=" + source.path, "--headless", "--disable-background-networking",
                                 "--disable-sync", "--no-first-run", "--no-default-browser-check", "--dump-dom", url.absoluteString]
            process.standardOutput = FileHandle.nullDevice
            process.standardError = FileHandle.nullDevice
            try process.run()
            let deadline = ContinuousClock.now + .seconds(30)
            while process.isRunning && ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(100)) }
            if process.isRunning { process.terminate(); process.waitUntilExit(); return Int32(-1) }
            return process.terminationStatus
        }.value
        XCTAssertEqual(exit, 0)
        let profile = try XCTUnwrap(ChromeProfileLibrary.profiles(in: source).first)
        let store = ChromeProfileLibrary(database: root.appendingPathComponent("destination/places.sqlite"))
        XCTAssertGreaterThanOrEqual(try store.importPlaces(from: profile, categories: .init()).history, 1)
        XCTAssertEqual(try store.matches("Profile import test visit").first?.url, url)
    }

    func testSelectedProfileImportsHistorySearchTermsAndNestedBookmarksAcrossReopen() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let chrome = root.appendingPathComponent("Chrome")
        let folder = chrome.appendingPathComponent("Profile 2")
        for name in ["Default","Profile 2","Guest Profile"] {
            try FileManager.default.createDirectory(at: chrome.appendingPathComponent(name), withIntermediateDirectories: true)
        }
        try #"{"profile":{"name":"Imported fixture"}}"#.write(to: folder.appendingPathComponent("Preferences"), atomically: true, encoding: .utf8)
        let profiles = try ChromeProfileLibrary.profiles(in: chrome)
        XCTAssertEqual(profiles.map(\.name), ["Default","Imported fixture (Profile 2)"])
        let selected = profiles[1]
        let historyFile = folder.appendingPathComponent("History")
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open(historyFile.path,&db), SQLITE_OK)
        let sql = """
            CREATE TABLE urls(id INTEGER PRIMARY KEY,url TEXT,title TEXT,hidden INTEGER,last_visit_time INTEGER);
            CREATE TABLE keyword_search_terms(url_id INTEGER,term TEXT);
            INSERT INTO urls VALUES(1,'https://library.example.invalid/item','Visited Page',0,12),
            (2,'https://library.example.invalid/hidden','Hidden Page',1,13),
            (3,'https://library.example.invalid/cb?code=unused&state=unused','Callback Page',0,15);
            INSERT INTO keyword_search_terms VALUES(1,'test search phrase');
            """
        XCTAssertEqual(sqlite3_exec(db,sql,nil,nil,nil),SQLITE_OK)
        sqlite3_close(db)
        let bookmarks = folder.appendingPathComponent("Bookmarks")
        try #"{"roots":{"bookmark_bar":{"type":"folder","children":[{"type":"folder","name":"Saved research","children":[{"type":"url","url":"https://library.example.invalid/item","name":"Favorite Article"},{"type":"url","url":"https://library.example.invalid/another","name":"Second Favorite"}]}]}}}"#.write(to: bookmarks, atomically: true, encoding: .utf8)
        let store = ChromeProfileLibrary(database: root.appendingPathComponent("destination/places.sqlite"))
        let sourceBytes = try Data(contentsOf: historyFile)
        XCTAssertEqual(try store.importPlaces(from: profiles[0], categories: .init()), .init())
        XCTAssertTrue(try store.matches("library").isEmpty)
        XCTAssertEqual(try store.importPlaces(from: selected, categories: .init(history: true, bookmarks: false)), .init(history: 1, historyWithSearchTerms: 1))
        XCTAssertTrue(try store.matches("Favorite").isEmpty)
        let searched = try XCTUnwrap(store.matches("test search phrase").first)
        XCTAssertEqual(searched.title, "Visited Page")
        XCTAssertFalse(searched.bookmark)
        let partial = "TeSt se"
        let cached = ChromeProfileLibrary.filterCached([searched], for: partial)
        let match = try XCTUnwrap(ChromeProfileLibrary.inlineCompletionMatch(for: partial, from: cached))
        XCTAssertEqual(match.completed, "TeSt search phrase")
        XCTAssertEqual(match.destination(for: match.completed), searched.url)
        XCTAssertNil(match.destination(for: partial + " edited"))
        XCTAssertEqual(searched.displayTitle(for: partial), "test search phrase")
        for _ in 0..<2 {
            XCTAssertEqual(try store.importPlaces(from: selected, categories: .init()), .init(history: 1, bookmarks: 2, historyWithSearchTerms: 1))
        }
        let reopened = ChromeProfileLibrary(database: store.database)
        XCTAssertEqual(try reopened.matches("Favorite").map(\.title),["Favorite Article","Second Favorite"])
        XCTAssertEqual(try reopened.matches("test search").first?.bookmark, true)
        XCTAssertEqual(try reopened.matches("Saved research").count, 2)
        XCTAssertTrue(try reopened.matches("hidden").isEmpty)
        XCTAssertTrue(try reopened.matches("Callback").isEmpty)
        XCTAssertTrue(try reopened.matches("%").isEmpty)
        XCTAssertEqual(try Data(contentsOf: historyFile), sourceBytes)
        try "malformed".write(to: bookmarks, atomically: true, encoding: .utf8)
        let other = ChromeProfileLibrary(database: root.appendingPathComponent("other/places.sqlite"))
        XCTAssertThrowsError(try other.importPlaces(from: selected, categories: .init()))
        XCTAssertEqual(try reopened.matches("Favorite").count, 2)
        try reopened.remove(url: searched.url)
        XCTAssertNil(try reopened.matches("test search phrase").first)
        XCTAssertEqual(try reopened.matches("Favorite").count, 2)
    }

    func testChromeOmniboxShortcutsAndAccountBookmarksRespectCategoriesAndClearing() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let folder = root.appendingPathComponent("Default")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let shortcuts = folder.appendingPathComponent("Shortcuts")
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open(shortcuts.path, &db), SQLITE_OK)
        let sql = """
            CREATE TABLE omni_box_shortcuts(url,fill_into_edit,keyword,type,last_access_time,number_of_hits);
            INSERT INTO omni_box_shortcuts VALUES
            ('https://www.saved.test/path','saved.test/path','',1,10,4),
            ('https://find.test/r?id=1','café 技術 notes','engine',7,20,3),
            ('https://find.test/r?id=2','café 技術 notes','engine',7,15,1),
            ('https://auth.test/cb?code=x&state=y','unsafe search','engine',7,50,9),
            ('file:///tmp/private','unsafe file','engine',7,50,9),
            ('https://unknown.test/','unknown command','',4,50,9);
            """
        XCTAssertEqual(sqlite3_exec(db, sql, nil, nil, nil), SQLITE_OK)
        sqlite3_close(db)
        let original = try Data(contentsOf: shortcuts)
        try #"{"roots":{"other":{"type":"folder","children":[{"type":"url","url":"https://find.test/r?id=1","name":"Saved result"}]}}}"#.write(to: folder.appendingPathComponent("AccountBookmarks"), atomically: true, encoding: .utf8)
        let profile = try XCTUnwrap(ChromeProfileLibrary.profile(at: folder))
        let store = ChromeProfileLibrary(database: root.appendingPathComponent("destination/places.sqlite"))
        let bookmarksOnly = ChromeProfileLibrary.Categories(history: false, bookmarks: true, passwords: false)
        XCTAssertEqual(try store.importPlaces(from: profile, categories: bookmarksOnly), .init(bookmarks: 1))
        XCTAssertTrue(try store.matches("café").isEmpty)
        XCTAssertTrue(try store.matches("saved.test").isEmpty)
        for _ in 0..<2 {
            XCTAssertEqual(try store.importPlaces(from: profile, categories: .init()), .init(bookmarks: 1, shortcuts: 3))
        }
        let found = try store.matches("café 技")
        XCTAssertEqual(found.count, 1, "Identical search phrases are shown only once")
        XCTAssertEqual(ChromeProfileLibrary.inlineCompletion(for: "café 技", from: found), "café 技術 notes")
        XCTAssertEqual(ChromeProfileLibrary.inlineCompletion(for: "saved.test/p", from: try store.matches("saved.test/p")), "saved.test/path")
        XCTAssertTrue(try store.matches("unsafe").isEmpty)
        XCTAssertTrue(try store.matches("unknown").isEmpty)
        XCTAssertEqual(original, try Data(contentsOf: shortcuts))
        try store.clearHistory()
        XCTAssertTrue(try store.matches("café").isEmpty)
        XCTAssertTrue(try store.matches("saved.test").isEmpty)
        XCTAssertEqual(try store.matches("Saved result").first?.bookmark, true)
        try Data("not SQLite".utf8).write(to: shortcuts)
        XCTAssertEqual(try store.importPlaces(from: profile, categories: .init()), .init(bookmarks: 1, skippedShortcuts: true))
    }

    @MainActor
    private func tabAccepts(_ match: ChromeProfileLibrary.InlineMatch, prefix: String) -> Bool {
        // The real command-field delegate with an unattached field/editor: no key events,
        // focus changes, network requests or frontmost window needed.
        var value = prefix
        var accepted = false
        var movedOrSubmitted = false
        let field = WorkspaceCommandField(text: Binding(get: { value }, set: { value = $0 }),
            placeholder: "", label: "test", identifier: "test", typedPrefix: prefix, inlineCompletion: match.completed,
            onAcceptInlineCompletion: { accepted = $0 == match.completed }, move: { _ in movedOrSubmitted = true },
            submit: { _ in movedOrSubmitted = true }, cancel: {})
        let editor = NSTextView()
        editor.string = match.completed
        editor.setSelectedRange(NSRange(location: prefix.utf16.count, length: match.completed.utf16.count - prefix.utf16.count))
        let handled = field.makeCoordinator().control(NSTextField(), textView: editor, doCommandBy: #selector(NSResponder.insertTab(_:)))
        let end = NSRange(location: match.completed.utf16.count, length: 0)
        guard handled, accepted, !movedOrSubmitted, value == match.completed, editor.selectedRange() == end else { return false }
        accepted = false
        value = prefix
        let pane = EmbeddedBrowserAddressField(text: Binding(get: { value }, set: { value = $0 }),
            isFocused: .constant(true), focusRequest: 0, protectOnFocusRequest: false, blurRequest: 0,
            placeholder: "", typedPrefix: prefix, inlineCompletion: match.completed, selectedCompletion: { nil }, onUserEdit: { _, _ in },
            onAcceptInlineCompletion: { accepted = $0 == match.completed },
            onMoveSelection: { _ in movedOrSubmitted = true; return true }, onSubmit: { _ in movedOrSubmitted = true }, onCancel: {})
        editor.setSelectedRange(NSRange(location: prefix.utf16.count, length: match.completed.utf16.count - prefix.utf16.count))
        let paneHandled = pane.makeCoordinator().control(NSTextField(), textView: editor, doCommandBy: #selector(NSResponder.insertTab(_:)))
        return paneHandled && accepted && !movedOrSubmitted && value == match.completed && editor.selectedRange() == end
    }

    @MainActor
    func testTabAcceptsImportedSearchAndURLWithoutOpeningEither() throws {
        let url = try XCTUnwrap(URL(string: "https://example.test/articles/15"))
        let item = ChromeProfileLibrary.Suggestion(url: url, title: "Research", bookmark: true, searchTerm: "design 📚 guides")
        for prefix in ["ExAm", "example.test/art", "design 📚 "] {
            let match = try XCTUnwrap(ChromeProfileLibrary.inlineCompletionMatch(for: prefix, from: [item]))
            XCTAssertTrue(tabAccepts(match, prefix: prefix))
        }
    }

    func testStrongCompletionsAreNotLostBehindTwoHundredFiftyIncidentalHits() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let folder = root.appendingPathComponent("Default")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open(folder.appendingPathComponent("History").path, &db), SQLITE_OK)
        let sql = """
            CREATE TABLE urls(id INTEGER PRIMARY KEY,url TEXT,title TEXT,hidden INTEGER,last_visit_time INTEGER);
            CREATE TABLE keyword_search_terms(url_id INTEGER,term TEXT);
            WITH RECURSIVE n(i) AS (VALUES(1) UNION ALL SELECT i+1 FROM n WHERE i<400)
            INSERT INTO urls SELECT i,'https://random.test/item/'||i,'Page mentions target',0,i FROM n;
            INSERT INTO urls VALUES(401,'https://search.test/results','Result',0,401),
                                   (402,'https://target.test/docs','Homepage',0,402);
            INSERT INTO keyword_search_terms VALUES(401,'target phrase');
            """
        XCTAssertEqual(sqlite3_exec(db, sql, nil, nil, nil), SQLITE_OK)
        sqlite3_close(db)
        let library = ChromeProfileLibrary(database: root.appendingPathComponent("dest/places.sqlite"))
        _ = try library.importPlaces(from: XCTUnwrap(ChromeProfileLibrary.profile(at: folder)), categories: .init())
        let rows = try library.matches("target", limit: 2)
        XCTAssertEqual(rows.first?.url.host, "target.test")
        XCTAssertEqual(rows.last?.searchTerm, "target phrase")
        XCTAssertEqual(ChromeProfileLibrary.inlineCompletion(for: "target p", from: rows), "target phrase")
    }

    /// Explicit opt-in only; never prints source values, opens websites or touches real saved logins.
    @MainActor
    func testOptInSelectedChromeProfileThroughSettingsAndTabCompletion() async throws {
        guard let path = ProcessInfo.processInfo.environment["KOLMOGOR_TEST_CHROME_PLACES_PROFILE"] else {
            throw XCTSkip("Set the explicitly authorized Chrome profile folder for local import qualification")
        }
        let selected = try XCTUnwrap(ChromeProfileLibrary.profile(at: URL(fileURLWithPath: path, isDirectory: true)))
        let fm = FileManager.default
        let destination = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try fm.createDirectory(at: destination, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? fm.removeItem(at: destination) }
        let library = ChromeProfileLibrary(database: destination.appendingPathComponent("places.sqlite"))
        let session = EmbeddedBrowserSession(persistent: false)
        defer { session.shutdown() }
        let state = AppState(tasks: [], preferences: isolatedTestPreferences(), browserSession: session)
        state.presentedSheet = .settings
        let window = NSWindow(contentRect: .zero, styleMask: .borderless, backing: .buffered, defer: true)
        await ChromeProfileImport.run(in: window, state: state, root: selected.folder.deletingLastPathComponent(),
            library: library, vault: .forProfile(UUID()), chooseProfile: { _, available in
                guard available.contains(selected) else { return nil }
                return .init(profile: selected, categories: .init(passwords: false))
            }, authenticate: { _ in XCTFail("Places import requested authentication"); return false },
            requestAccess: { _, _ in XCTFail("Folder access required"); return .cancel })
        let receipt = state.chromeProfileImportStatus ?? ""
        guard receipt.hasPrefix("Imported or updated"), !receipt.contains("could not be read") else {
            XCTFail("Settings import did not report success for every selected category"); return
        }
        print("Chrome places qualification: \(receipt)")
        func read(_ file: URL, sql: String) throws -> [[String]] {
            var db: OpaquePointer?
            // Both inputs are private test snapshots; /var is a system symlink on macOS.
            // Canonicalize the parent just like the production connection, never the leaf.
            guard let parent = realpath(file.deletingLastPathComponent().path, nil) else { throw ChromeProfileLibrary.Failure.read }
            defer { free(parent) }
            let path = String(cString: parent) + "/" + file.lastPathComponent
            let opened = sqlite3_open_v2(path, &db, SQLITE_OPEN_READONLY | SQLITE_OPEN_NOFOLLOW, nil)
            guard opened == SQLITE_OK else {
                print("Test snapshot reader: SQLite open status \(opened), extended \(sqlite3_extended_errcode(db)).")
                sqlite3_close(db); throw ChromeProfileLibrary.Failure.read
            }
            defer { sqlite3_close(db) }
            guard ChromeDatabaseSnapshot.harden(db, readOnlyQueries: true) else { throw ChromeProfileLibrary.Failure.database }
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { throw ChromeProfileLibrary.Failure.database }
            defer { sqlite3_finalize(stmt) }
            var rows = [[String]]()
            while true {
                let rc = sqlite3_step(stmt)
                if rc == SQLITE_DONE { return rows }
                guard rc == SQLITE_ROW else { throw ChromeProfileLibrary.Failure.database }
                rows.append((0..<sqlite3_column_count(stmt)).map { sqlite3_column_text(stmt, $0).map { String(cString: $0) } ?? "" })
            }
        }
        let history = try ChromeDatabaseSnapshot.make(of: selected.folder.appendingPathComponent("History"),
                                                      maxBytes: ChromeDatabaseSnapshot.maxHistoryDatabaseBytes)
        defer { history.remove() }
        let sourceTerms = try read(history.database, sql: """
            SELECT DISTINCT term FROM keyword_search_terms JOIN urls ON urls.id=url_id
            WHERE hidden=0 AND length(term)>5 ORDER BY last_visit_time DESC LIMIT 30
            """)
        let sourceVisits = try read(history.database, sql: """
            SELECT url FROM urls WHERE hidden=0 AND typed_count>0 ORDER BY last_visit_time DESC LIMIT 30
            """)
        var termSamples = 0, visitSamples = 0, bookmarkSamples = 0
        for row in sourceTerms {
            let term = row[0].trimmingCharacters(in: .whitespacesAndNewlines), prefix = String(term.dropLast(2))
            let results = await ChromeProfileLibrary.Results.search(prefix, in: library)
            if results.entries.contains(where: { item in
                guard let match = ChromeProfileLibrary.inlineCompletionMatch(for: prefix, from: [item]) else { return false }
                return match.isSearch && match.completed == term && match.destination(for: term) == item.url && tabAccepts(match, prefix: prefix)
            }) { termSamples += 1 }
        }
        func urlMatches(_ raw: String, requireBookmark: Bool) throws -> Bool {
            guard let url = URL(string: raw), let host = url.host, host.count > 2,
                  EmbeddedBrowserURLPolicy.workspaceAddress(url) != nil else { return false }
            guard try library.matches(raw).contains(where: { $0.url == url && (!requireBookmark || $0.bookmark) }) else { return false }
            let rootOnly = (url.path.isEmpty || url.path == "/") && url.query == nil && url.fragment == nil
            let prefix = rootOnly ? String(host.dropLast()) : String(raw.dropLast(2))
            let choices = try library.matches(prefix)
            guard let match = ChromeProfileLibrary.inlineCompletionMatch(for: prefix, from: choices),
                  let target = match.destination(for: match.completed), !match.isSearch else { return false }
            return tabAccepts(match, prefix: prefix) && (rootOnly ? target.host == host : target == url)
        }
        for row in sourceVisits where try urlMatches(row[0], requireBookmark: false) { visitSamples += 1 }
        var bookmarkTotal = 0
        for name in ["Bookmarks", "AccountBookmarks"] {
            guard let file = try ChromeDatabaseSnapshot.existing(name, in: selected.folder, maxBytes: ChromeDatabaseSnapshot.maxJSONBytes) else { continue }
            let data = try ChromeDatabaseSnapshot.readRegularFile(file, maxBytes: ChromeDatabaseSnapshot.maxJSONBytes)
            let parsed = try JSONSerialization.jsonObject(with: data) as? [String: Any]
            var nodes = Array((parsed?["roots"] as? [String: [String: Any]] ?? [:]).values)
            while let node = nodes.popLast(), bookmarkTotal < 30 {
                if let children = node["children"] as? [[String: Any]] { nodes.append(contentsOf: children) }
                if let raw = node["url"] as? String {
                    bookmarkTotal += 1
                    if try urlMatches(raw, requireBookmark: true) { bookmarkSamples += 1 }
                }
            }
        }
        let totals = try read(library.database, sql: "SELECT count(*),sum(term!=''),sum(bookmark IS NOT NULL) FROM places")
        print("Unique places / places with search text / bookmarked URLs: \(totals.first ?? []).")
        print("Source-verified Tab samples: searches \(termSamples)/\(sourceTerms.count), visits \(visitSamples)/\(sourceVisits.count), bookmarks \(bookmarkSamples)/\(bookmarkTotal).")
        if let file = try ChromeDatabaseSnapshot.existing("Shortcuts", in: selected.folder, maxBytes: ChromeDatabaseSnapshot.maxJSONBytes) {
            let shortcuts = try ChromeDatabaseSnapshot.make(of: file, maxBytes: ChromeDatabaseSnapshot.maxJSONBytes)
            defer { shortcuts.remove() }
            let urls = try read(shortcuts.database, sql: "SELECT url FROM omni_box_shortcuts WHERE keyword='' AND type=1 ORDER BY last_access_time DESC LIMIT 20")
            let phrases = try read(shortcuts.database, sql: "SELECT fill_into_edit FROM omni_box_shortcuts WHERE keyword!='' AND type=7 AND length(fill_into_edit)>3 ORDER BY last_access_time DESC LIMIT 20")
            var urlHits = 0, phraseHits = 0
            for row in urls where try urlMatches(row[0], requireBookmark: false) { urlHits += 1 }
            for row in phrases {
                let phrase = row[0].trimmingCharacters(in: .whitespacesAndNewlines), prefix = String(phrase.dropLast())
                let entries = try library.matches(prefix)
                if entries.contains(where: { item in
                    guard let match = ChromeProfileLibrary.inlineCompletionMatch(for: prefix, from: [item]) else { return false }
                    return match.isSearch && match.completed == phrase && tabAccepts(match, prefix: prefix)
                }) { phraseHits += 1 }
            }
            print("Chrome shortcut Tab samples: URLs \(urlHits)/\(urls.count), searches \(phraseHits)/\(phrases.count).")
            if !urls.isEmpty { XCTAssertGreaterThan(urlHits, 0) }
            if !phrases.isEmpty { XCTAssertGreaterThan(phraseHits, 0) }
        }
        XCTAssertGreaterThanOrEqual(termSamples, 1)
        XCTAssertGreaterThanOrEqual(visitSamples, 1)
        XCTAssertGreaterThanOrEqual(bookmarkSamples, 1)
    }

    func testFrecencyRecordingPrefixRankingTopSitesInlineCompletionAndPruning() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let dbURL = root.appendingPathComponent("places.sqlite")

        // Seed a legacy schema (pre-frecency columns) to verify seamless migration.
        var rawDB: OpaquePointer?
        XCTAssertEqual(sqlite3_open(dbURL.path, &rawDB), SQLITE_OK)
        let legacySQL = """
            CREATE TABLE places(url TEXT PRIMARY KEY, title TEXT NOT NULL, bookmark TEXT, term TEXT NOT NULL DEFAULT '', visited INTEGER NOT NULL DEFAULT 0);
            CREATE TABLE bookmark_locations(url TEXT NOT NULL, folder TEXT NOT NULL, title TEXT NOT NULL, PRIMARY KEY(url,folder,title));
            INSERT INTO places VALUES('https://saved.example/guide', 'Saved Guide', 'Saved Guide', '', 0);
            """
        XCTAssertEqual(sqlite3_exec(rawDB, legacySQL, nil, nil, nil), SQLITE_OK)
        sqlite3_close(rawDB)

        let library = ChromeProfileLibrary(database: dbURL)
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let ninetyDaysAgo = now.addingTimeInterval(-90 * 86_400)

        let githubRoot = URL(string: "https://github.com/")!
        let githubRepo = URL(string: "https://github.com/ahmed-ela/kolmogor")!
        let gitGuide = URL(string: "https://docs.example.com/git-guide")!
        let linearApp = URL(string: "https://linear.app/team/inbox")!
        let staleSite = URL(string: "https://stale.example.com/old")!

        // Unsafe / sign-in / credential URLs are ignored.
        try library.recordVisit(url: URL(string: "file:///etc/hosts")!, title: "Hosts", at: now)
        try library.recordVisit(url: URL(string: "about:blank")!, title: "Blank", at: now)
        try library.recordVisit(url: URL(string: "https://user:secret@example.com/")!, title: "Creds", at: now)
        try library.recordVisit(url: URL(string: "https://auth.example.com/login?code=abc&state=123")!, title: "OAuth", at: now)
        XCTAssertTrue(try library.matches("hosts").isEmpty)
        XCTAssertTrue(try library.matches("OAuth").isEmpty)

        // Record visits: stale site (5 old visits), gitGuide (8 recent link clicks), githubRepo (2 typed visits), githubRoot (1 typed visit), linearApp (1 typed visit).
        for _ in 0..<5 { try library.recordVisit(url: staleSite, title: "Stale Site", typed: false, at: ninetyDaysAgo) }
        for _ in 0..<8 { try library.recordVisit(url: gitGuide, title: "Git Guide", typed: false, at: now) }
        try library.recordVisit(url: githubRepo, title: "Kolmogor Repo", typed: true, at: now)
        try library.recordVisit(url: githubRepo, title: "Kolmogor Repo", typed: true, at: now)
        try library.recordVisit(url: githubRoot, title: "GitHub", typed: true, at: now)
        try library.recordVisit(url: linearApp, title: "Linear Inbox", typed: true, at: now)

        // Updating a title does not clobber with empty/host and refreshes stored title.
        try library.updateTitle("Kolmogor on GitHub", for: githubRepo)
        try library.recordVisit(url: githubRepo, title: "github.com", typed: false, at: now)
        let repoMatch = try XCTUnwrap(library.matches("ahmed-ela", now: now).first)
        XCTAssertEqual(repoMatch.title, "Kolmogor on GitHub")

        // Prefix-first ranking: typing "git" ranks github.com host prefix above docs.example.com/git-guide despite more raw visits.
        let gitMatches = try library.matches("git", limit: 5, now: now)
        XCTAssertEqual(gitMatches.first?.url.host, "github.com")
        XCTAssertEqual(gitMatches.first?.url, githubRepo)
        XCTAssertTrue(gitMatches.contains { $0.url == gitGuide })

        // Typed + recent outranks stale visits.
        let recentVsStale = try library.matches("example.com", limit: 5, now: now)
        XCTAssertEqual(recentVsStale.first?.url, gitGuide)

        // Inline autofill completes host prefix, path prefix, and scheme prefix, and skips whitespace queries.
        XCTAssertEqual(ChromeProfileLibrary.inlineCompletion(for: "git", from: gitMatches), "github.com")
        XCTAssertEqual(ChromeProfileLibrary.inlineCompletion(for: "Git", from: gitMatches), "Github.com")
        XCTAssertEqual(ChromeProfileLibrary.inlineCompletion(for: "github.com/ah", from: gitMatches), "github.com/ahmed-ela/kolmogor")
        XCTAssertEqual(ChromeProfileLibrary.inlineCompletion(for: "https://git", from: gitMatches), "https://github.com")
        XCTAssertNil(ChromeProfileLibrary.inlineCompletion(for: "git guide", from: gitMatches))
        XCTAssertEqual(ChromeProfileLibrary.inlineCompletionMatch(for: "git", from: gitMatches)?.suggestion.url, githubRepo)
        XCTAssertEqual(ChromeProfileLibrary.filterCached(gitMatches, for: "git").first?.url, githubRepo)
        XCTAssertFalse(try library.recentPlaces(limit: 6).isEmpty)

        // Top sites aggregates by distinct origin (no duplicate github.com tiles) and orders by combined origin frecency.
        let sites = try library.topSites(limit: 8, now: now)
        XCTAssertEqual(sites.filter { $0.url.host == "github.com" }.count, 1)
        XCTAssertEqual(sites.first?.url.host, "github.com")
        XCTAssertTrue(sites.contains { $0.url == linearApp })

        // Removing a single URL removes it from history; removing a bookmark preserves the bookmark while clearing visits.
        try library.remove(url: linearApp)
        XCTAssertTrue(try library.matches("linear", now: now).isEmpty)
        try library.recordVisit(url: URL(string: "https://saved.example/guide")!, title: "Saved Guide", typed: true, at: now)
        try library.remove(url: URL(string: "https://saved.example/guide")!)
        XCTAssertEqual(try library.matches("Saved Guide", now: now).first?.bookmark, true)

        // Pruning respects maxHistoryRows for non-bookmarked rows while keeping bookmarks forever.
        for i in 0..<5 {
            try library.recordVisit(url: URL(string: "https://prune-\(i).example/")!, title: "Prune \(i)",
                                    at: now.addingTimeInterval(Double(i + 10)), maxHistoryRows: 3)
        }
        XCTAssertEqual(try library.matches("Saved Guide", now: now).count, 1)
        XCTAssertTrue(try library.matches("prune-0", now: now).isEmpty)
        XCTAssertEqual(try library.matches("prune-4", now: now).count, 1)

        // clearHistory removes non-bookmarked visits while keeping bookmarks.
        try library.clearHistory()
        XCTAssertTrue(try library.topSites(limit: 8, now: now).isEmpty)
        XCTAssertEqual(try library.matches("Saved Guide", now: now).count, 1)
    }
}
