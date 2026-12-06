import AppKit
import Network
import SwiftUI
import WebKit
import XCTest
@testable import Computa

final class BrowserCookiePolicyTests: XCTestCase {
    @MainActor
    func testCookieRulesNormalizationAndWebKitCompilation() async throws {
        XCTAssertEqual(BrowserCookieRules.normalizedHost("  MonkeyType.COM. "), "monkeytype.com")
        XCTAssertNil(BrowserCookieRules.normalizedHost(""))
        XCTAssertNil(BrowserCookieRules.normalizedHost("evil.com/path"))
        XCTAssertNil(BrowserCookieRules.normalizedHost("user@example.com"))

        XCTAssertEqual(BrowserCookieRules.topURLPatterns(for: "monkeytype.com"), ["^https?://monkeytype\\.com[:/]"])
        XCTAssertEqual(BrowserCookieRules.topURLPatterns(for: "127.0.0.1"), ["^https?://127\\.0\\.0\\.1[:/]"])
        XCTAssertEqual(BrowserCookieRules.topURLPatterns(for: "::1"), ["^https?://\\[::1\\][:/]"])

        let cases: [[String: BrowserCookiePolicy]] = [
            [:],
            ["monkeytype.com": .blockAll],
            ["accounts.example.com": .allowAll],
            [
                "monkeytype.com": .blockAll,
                "127.0.0.1": .blockAll,
                "accounts.example.com": .allowAll,
                "::1": .allowAll
            ]
        ]

        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("KolmogorCookieRuleCompile-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let store = try XCTUnwrap(WKContentRuleListStore(url: tempDir))

        for (index, policies) in cases.enumerated() {
            let encoded = BrowserCookieRules.encodedRuleList(policies: policies)
            XCTAssertFalse(encoded.contains("|"), "WebKit DFA compiler rejects regex disjunctions: \(encoded)")
            let compiled = try await store.compileContentRuleList(forIdentifier: "case-\(index)", encodedContentRuleList: encoded)
            XCTAssertNotNil(compiled, "Expected WebKit to compile cookie rules for case \(index)")
        }
    }

    @MainActor
    func testPerSiteCookieEnforcementPersistenceIsolationClearDataAndSiteButton() async throws {
        let server = try CookieEchoHTTPServer()
        let baseURL = try await server.start()
        defer { server.stop() }

        let prefs = isolatedTestPreferences()
        let profileID = UUID()
        let session = EmbeddedBrowserSession(persistent: false, profileID: profileID, defaults: prefs)
        defer { session.shutdown() }
        await session.waitForHumanCookieRuleListCompilation()
        XCTAssertTrue(session.hasCompiledHumanCookieRuleList)

        // Verify isolation: human tabs get cookie rules; model and CLI sign-in tabs NEVER do.
        let humanID = try session.createTab(url: baseURL.appendingPathComponent("set"))
        let modelID = try session.createUnloadedModelTabForTesting()
        let signInID = try session.openCLISignIn(
            route: "test-route",
            name: "Test Sign-In",
            url: URL(string: "https://example.com/")!,
            ephemeral: true
        )
        XCTAssertTrue(session.hasHumanCookieRuleListInstalled(tabID: humanID))
        XCTAssertFalse(session.hasHumanCookieRuleListInstalled(tabID: modelID), "Model inference tabs must never have human cookie rules")
        XCTAssertFalse(session.hasHumanCookieRuleListInstalled(tabID: signInID), "Sign-in OAuth tabs must never have human cookie rules")
        session.closeTab(signInID)
        session.closeTab(modelID)

        let page = try XCTUnwrap(session.webView(for: humanID))
        let tab = try XCTUnwrap(session.humanTab(id: humanID))

        func waitSite() async throws -> BrowserSiteDocument {
            for _ in 0..<120 {
                if let site = session.siteDocument(tabID: humanID) { return site }
                try await Task.sleep(for: .milliseconds(25))
            }
            XCTFail("Timed out waiting for committed site document")
            throw CancellationError()
        }

        func iconInk(hovered: Bool) async throws -> Int {
            let view = NSHostingView(rootView: BrowserSiteButton(session: session, tab: tab, hovered: hovered)
                .frame(width: 48, height: 32).background(Color.white).environment(\.colorScheme, .light))
            let window = NSWindow(contentRect: .init(x: 0, y: 0, width: 48, height: 32), styleMask: [.borderless], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = view
            defer { window.close() }
            for _ in 0..<4 {
                view.layoutSubtreeIfNeeded()
                try await Task.sleep(for: .milliseconds(20))
            }
            let bitmap = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds))
            view.cacheDisplay(in: view.bounds, to: bitmap)
            var count = 0
            for y in 0..<bitmap.pixelsHigh {
                for x in 0..<bitmap.pixelsWide {
                    if let c = bitmap.colorAt(x: x, y: y)?.usingColorSpace(.deviceRGB),
                       c.alphaComponent > 0.5 && c.redComponent < 0.85 { count += 1 }
                }
            }
            return count
        }

        // 1. Default policy (.blockThirdParty): first-party cookies work and idle URL button stays empty.
        let initialSite = try await waitSite()
        XCTAssertEqual(session.cookiePolicy(for: initialSite.host), .blockThirdParty)
        let defaultIdleInk = try await iconInk(hovered: false)
        XCTAssertLessThanOrEqual(defaultIdleInk, 2, "Default cookie policy should keep the idle leading URL slot empty")

        try session.navigate(tabID: humanID, to: baseURL.appendingPathComponent("check"))
        let checkSite1 = try await waitSite()
        let firstPartyCookie = try await page.evaluateJavaScript("document.getElementById('cookie').textContent") as? String
        XCTAssertEqual(firstPartyCookie, "kolmogor_site=1", "Default third-party blocking must preserve first-party cookies")

        // 2. Switch site to .blockAll: persists across sessions, reveals URL icon at rest, blocks HTTP cookies after clear.
        _ = try await page.evaluateJavaScript("localStorage.setItem('k', 'v'); true")
        session.setCookiePolicy(.blockAll, for: checkSite1)
        await session.waitForHumanCookieRuleListCompilation()
        XCTAssertEqual(session.cookiePolicy(for: checkSite1.host), .blockAll)

        let customIdleInk = try await iconInk(hovered: false)
        XCTAssertGreaterThan(customIdleInk, 5, "Custom per-site cookie override should be visible at rest in the URL bar")

        // Verify persistence into a fresh session sharing profileID + defaults.
        let reopened = EmbeddedBrowserSession(persistent: false, profileID: profileID, defaults: prefs)
        defer { reopened.shutdown() }
        XCTAssertEqual(reopened.cookiePolicy(for: checkSite1.host), .blockAll)

        // Clear stored cookies + site data, then hit /set and /check under .blockAll.
        let cleared = await session.clearSiteData(for: checkSite1)
        XCTAssertTrue(cleared)
        let summaryAfterClear = await session.siteDataSummary(for: checkSite1)
        XCTAssertEqual(summaryAfterClear, [])

        try session.navigate(tabID: humanID, to: try XCTUnwrap(URL(string: baseURL.absoluteString + "/set?blocked=1")))
        _ = try await waitSite()
        try session.navigate(tabID: humanID, to: try XCTUnwrap(URL(string: baseURL.absoluteString + "/check?blocked=1")))
        let checkSite2 = try await waitSite()
        let blockedCookie = try await page.evaluateJavaScript("document.getElementById('cookie').textContent") as? String
        XCTAssertEqual(blockedCookie, "", "Block-all policy must prevent HTTP cookies from being stored or sent for this site")

        // 3. Switch site to .allowAll: first-party cookies work again, then reset back to default (.blockThirdParty).
        session.setCookiePolicy(.allowAll, for: checkSite2)
        await session.waitForHumanCookieRuleListCompilation()
        try session.navigate(tabID: humanID, to: try XCTUnwrap(URL(string: baseURL.absoluteString + "/set?allowed=1")))
        _ = try await waitSite()
        try session.navigate(tabID: humanID, to: try XCTUnwrap(URL(string: baseURL.absoluteString + "/check?allowed=1")))
        let checkSite3 = try await waitSite()
        let allowedCookie = try await page.evaluateJavaScript("document.getElementById('cookie').textContent") as? String
        XCTAssertEqual(allowedCookie, "kolmogor_site=1")

        session.setCookiePolicy(.blockThirdParty, for: checkSite3)
        await session.waitForHumanCookieRuleListCompilation()
        let resetIdleInk = try await iconInk(hovered: false)
        XCTAssertLessThanOrEqual(resetIdleInk, 2, "Resetting to default policy should return the idle URL slot to empty")
    }
}

private final class CookieEchoHTTPServer: @unchecked Sendable {
    private let listener: NWListener
    private let queue = DispatchQueue(label: "ComputaTests.CookieEchoHTTPServer")
    private let lock = NSLock()
    private var startContinuation: CheckedContinuation<URL, Error>?

    init() throws {
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = NWEndpoint.hostPort(host: .ipv4(.loopback), port: .any)
        listener = try NWListener(using: parameters)
    }

    private func finishStart(_ result: Result<URL, Error>) {
        lock.lock()
        let continuation = startContinuation
        startContinuation = nil
        lock.unlock()
        continuation?.resume(with: result)
    }

    func start() async throws -> URL {
        try await withCheckedThrowingContinuation { continuation in
            lock.lock()
            startContinuation = continuation
            lock.unlock()
            listener.stateUpdateHandler = { [weak self] state in
                guard let self else { return }
                switch state {
                case .ready:
                    if let port = self.listener.port?.rawValue, let url = URL(string: "http://127.0.0.1:\(port)") {
                        self.finishStart(.success(url))
                    } else {
                        self.finishStart(.failure(NSError(domain: "CookieEchoHTTPServer", code: 1)))
                    }
                case .failed(let error):
                    self.finishStart(.failure(error))
                default:
                    break
                }
            }
            listener.newConnectionHandler = { [weak self] connection in
                self?.handle(connection)
            }
            listener.start(queue: queue)
        }
    }

    func stop() {
        listener.cancel()
    }

    private func handle(_ connection: NWConnection) {
        connection.start(queue: queue)
        connection.receive(minimumIncompleteLength: 1, maximumLength: 16_384) { data, _, _, _ in
            guard let data, let request = String(data: data, encoding: .utf8) else {
                connection.cancel()
                return
            }
            let lines = request.components(separatedBy: "\r\n")
            let path = lines.first?.split(separator: " ").dropFirst().first.map(String.init) ?? "/"
            var cookieHeader = ""
            for line in lines.dropFirst() {
                if line.lowercased().hasPrefix("cookie:") {
                    cookieHeader = line.dropFirst("cookie:".count).trimmingCharacters(in: .whitespaces)
                    break
                }
            }
            let escapedCookie = cookieHeader
                .replacingOccurrences(of: "&", with: "&amp;")
                .replacingOccurrences(of: "<", with: "&lt;")
                .replacingOccurrences(of: ">", with: "&gt;")
            let html = "<!doctype html><html><head><title>Cookie Test</title></head><body><div id=\"cookie\">\(escapedCookie)</div></body></html>"
            let setCookie = path.hasPrefix("/set") ? "Set-Cookie: kolmogor_site=1; Path=/\r\n" : ""
            let response = "HTTP/1.1 200 OK\r\nContent-Type: text/html; charset=utf-8\r\nCache-Control: no-store\r\n\(setCookie)Content-Length: \(html.utf8.count)\r\nConnection: close\r\n\r\n\(html)"
            connection.send(content: Data(response.utf8), completion: .contentProcessed { _ in
                connection.cancel()
            })
        }
    }
}
