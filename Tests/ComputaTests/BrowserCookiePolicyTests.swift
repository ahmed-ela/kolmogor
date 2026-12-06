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

        let cases: [([String: BrowserCookiePolicy], Set<String>)] = [
            ([:], []),
            (["monkeytype.com": .blockAll], []),
            (["accounts.example.com": .allowAll], ["monkeytype.com"]),
            (
                [
                    "monkeytype.com": .blockAll,
                    "127.0.0.1": .blockAll,
                    "accounts.example.com": .allowAll,
                    "::1": .allowAll
                ],
                ["monkeytype.com", "127.0.0.1", "::1"]
            )
        ]

        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("KolmogorCookieRuleCompile-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let store = try XCTUnwrap(WKContentRuleListStore(url: tempDir))

        for (index, (policies, bannerOptOuts)) in cases.enumerated() {
            let encoded = BrowserCookieRules.encodedRuleList(policies: policies, cookieBannerOptOutHosts: bannerOptOuts)
            XCTAssertFalse(encoded.contains("|"), "WebKit DFA compiler rejects regex disjunctions: \(encoded)")
            XCTAssertTrue(encoded.contains("consentmanager"), "Expected ConsentManager third-party CMP rule in case \(index)")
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
        XCTAssertTrue(session.hasCookieBannerScriptInstalled(tabID: humanID))
        XCTAssertFalse(session.hasHumanCookieRuleListInstalled(tabID: modelID), "Model inference tabs must never have human cookie rules")
        XCTAssertFalse(session.hasCookieBannerScriptInstalled(tabID: modelID), "Model inference tabs must never have cookie banner scripts")
        XCTAssertFalse(session.hasHumanCookieRuleListInstalled(tabID: signInID), "Sign-in OAuth tabs must never have human cookie rules")
        XCTAssertFalse(session.hasCookieBannerScriptInstalled(tabID: signInID), "Sign-in OAuth tabs must never have cookie banner scripts")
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

    @MainActor
    func testCookieBannerAutoRejectShadowDOMConsentManagerGenericSafetyAndPerSiteOptOut() async throws {
        let server = try CookieEchoHTTPServer()
        let baseURL = try await server.start()
        defer { server.stop() }

        let prefs = isolatedTestPreferences()
        let profileID = UUID()
        let session = EmbeddedBrowserSession(persistent: false, profileID: profileID, defaults: prefs)
        defer { session.shutdown() }
        await session.waitForHumanCookieRuleListCompilation()

        // 1. ConsentManager Shadow DOM wall (like monkeytype.com) is automatically rejected, scroll unlocked, and counted.
        let tabID = try session.createTab(url: baseURL.appendingPathComponent("cmp-shadow"))
        let page = try XCTUnwrap(session.webView(for: tabID))
        let tab = try XCTUnwrap(session.humanTab(id: tabID))

        // Mount into an offscreen window so getBoundingClientRect() reports non-zero dimensions.
        let hostWindow = NSWindow(contentRect: .init(x: 0, y: 0, width: 800, height: 600), styleMask: [.borderless], backing: .buffered, defer: false)
        hostWindow.isReleasedWhenClosed = false
        hostWindow.contentView = page
        defer { hostWindow.close() }

        func waitState(_ expected: String) async throws -> String? {
            for _ in 0..<120 {
                if let val = try? await page.evaluateJavaScript("window.__consentState") as? String, val == expected {
                    return val
                }
                try await Task.sleep(for: .milliseconds(30))
            }
            return try? await page.evaluateJavaScript("window.__consentState") as? String
        }

        let shadowState = try await waitState("rejected")
        XCTAssertEqual(shadowState, "rejected", "Expected ConsentManager Shadow DOM modal to be auto-rejected")
        // Allow post-click scroll unlock and Swift message delivery.
        for _ in 0..<40 {
            if tab.dismissedCookieBannerCount > 0 { break }
            try await Task.sleep(for: .milliseconds(25))
        }
        XCTAssertGreaterThanOrEqual(tab.dismissedCookieBannerCount, 1)
        var bodyOverflow: String?
        for _ in 0..<40 {
            bodyOverflow = try await page.evaluateJavaScript("getComputedStyle(document.body).overflow") as? String
            if bodyOverflow != "hidden" { break }
            try await Task.sleep(for: .milliseconds(25))
        }
        XCTAssertNotEqual(bodyOverflow, "hidden", "Auto-reject should restore scrolling when CMP leaves overflow:hidden")

        // 2. Generic cookie dialog is auto-rejected while a password sign-in dialog on the same page is untouched.
        try session.navigate(tabID: tabID, to: baseURL.appendingPathComponent("generic-and-login"))
        let genericState = try await waitState("generic-rejected")
        XCTAssertEqual(genericState, "generic-rejected")
        let loginTouched = try await page.evaluateJavaScript("window.__loginDialogTouched === true") as? Bool
        XCTAssertEqual(loginTouched, false, "Cookie banner blocker must never click buttons inside a password login dialog")

        // 3. Per-site opt-out disables auto-reject for this host and persists across sessions.
        let site = try XCTUnwrap(session.siteDocument(tabID: tabID))
        XCTAssertTrue(session.blocksCookieBanners(for: site.host))
        session.setBlocksCookieBanners(false, for: site)
        await session.waitForHumanCookieRuleListCompilation()
        XCTAssertFalse(session.blocksCookieBanners(for: site.host))

        let reopened = EmbeddedBrowserSession(persistent: false, profileID: profileID, defaults: prefs)
        defer { reopened.shutdown() }
        XCTAssertFalse(reopened.blocksCookieBanners(for: site.host), "Per-site cookie-banner opt-out should persist")

        try session.navigate(tabID: tabID, to: baseURL.appendingPathComponent("cmp-shadow?optout=1"))
        try await Task.sleep(for: .milliseconds(450))
        let optOutState = try await page.evaluateJavaScript("window.__consentState") as? String
        XCTAssertEqual(optOutState, "shown", "Opted-out site must not auto-reject its consent banner")
        XCTAssertEqual(tab.dismissedCookieBannerCount, 0)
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
            let html: String
            if path.hasPrefix("/cmp-shadow") {
                html = """
                <!doctype html><html><head><title>CMP Test</title></head><body>
                <main style="height:2000px">Typing test content</main>
                <script>
                  window.__consentState = 'shown';
                  document.body.style.overflow = 'hidden';
                  setTimeout(() => {
                    const host = document.createElement('div');
                    host.id = 'cmpwrapper';
                    host.style.cssText = 'position:fixed;inset:0;z-index:999999;background:rgba(0,0,0,0.4)';
                    const shadow = host.attachShadow({ mode: 'open' });
                    shadow.innerHTML = `
                      <div id="cmpbox" class="cmpbox" style="width:600px;height:400px;background:#fff;padding:16px">
                        <h2>Opt out from selling your personal information</h2>
                        <p>Store and/or access information on a device</p>
                        <div style="display:flex;gap:8px">
                          <a class="cmpboxbtn cmpboxbtnsave" href="#">Save + Exit</a>
                          <a class="cmpboxbtn cmpboxbtnyes" href="#">&#10003; Accept all</a>
                          <a class="cmpboxbtn cmpboxbtnno" id="rejectBtn" href="#">&#10005; Reject all</a>
                        </div>
                      </div>`;
                    shadow.getElementById('rejectBtn').addEventListener('click', (e) => {
                      e.preventDefault();
                      window.__consentState = 'rejected';
                      host.remove();
                    });
                    document.body.appendChild(host);
                  }, 40);
                </script>
                </body></html>
                """
            } else if path.hasPrefix("/generic-and-login") {
                html = """
                <!doctype html><html><head><title>Generic + Login Test</title></head><body>
                <div role="dialog" aria-modal="true" id="login-modal" style="position:fixed;top:10px;left:10px;width:300px;height:200px">
                  <p>Sign in with your cookies enabled</p>
                  <input type="password" value="" />
                  <button id="login-decline" onclick="window.__loginDialogTouched=true">Decline</button>
                </div>
                <div role="dialog" aria-modal="true" class="cookie-banner" style="position:fixed;bottom:0;left:0;width:500px;height:140px">
                  <p>We use cookies to personalize content and ads.</p>
                  <button onclick="window.__consentState='accepted'">Accept all</button>
                  <button onclick="window.__consentState='generic-rejected';this.closest('.cookie-banner').remove()">Reject all</button>
                </div>
                <script>window.__consentState='shown';window.__loginDialogTouched=false;</script>
                </body></html>
                """
            } else {
                html = "<!doctype html><html><head><title>Cookie Test</title></head><body><div id=\"cookie\">\(escapedCookie)</div></body></html>"
            }
            let setCookie = path.hasPrefix("/set") ? "Set-Cookie: kolmogor_site=1; Path=/\r\n" : ""
            let response = "HTTP/1.1 200 OK\r\nContent-Type: text/html; charset=utf-8\r\nCache-Control: no-store\r\n\(setCookie)Content-Length: \(html.utf8.count)\r\nConnection: close\r\n\r\n\(html)"
            connection.send(content: Data(response.utf8), completion: .contentProcessed { _ in
                connection.cancel()
            })
        }
    }
}
