import Foundation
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
        XCTAssertEqual(try store.importPlaces(from: selected, categories: .init(history: true, bookmarks: false)), .init(history: 1))
        XCTAssertTrue(try store.matches("Favorite").isEmpty)
        let searched = try XCTUnwrap(store.matches("test search phrase").first)
        XCTAssertEqual(searched.title, "Visited Page")
        XCTAssertFalse(searched.bookmark)
        for _ in 0..<2 {
            XCTAssertEqual(try store.importPlaces(from: selected, categories: .init()), .init(history: 1, bookmarks: 2))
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
