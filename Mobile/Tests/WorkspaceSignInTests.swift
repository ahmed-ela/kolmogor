import CryptoKit
import WebKit
import XCTest
@testable import Kolmogor

final class WorkspaceSignInTests: XCTestCase {
    func testSavedLoginReviewAcceptsOnlyAnExactWorkspaceAction() throws {
        let id = UUID().uuidString.lowercased()
        let path = "/api/chats/\(id)/turns/\(id)/actions/\(id)/sign-in/saved-login/"
        let url = try XCTUnwrap(URL(string: "https://accounts.kolmogor.com" + path + "review"))
        XCTAssertEqual(ChromeLoginChallenge.actionPath(url), path)
        for invalid in [
            url.absoluteString + "?other=1",
            url.absoluteString + "#other",
            url.absoluteString.replacingOccurrences(of: "accounts.kolmogor.com", with: "accounts.kolmogor.com.example.com"),
            url.absoluteString.replacingOccurrences(of: "/turns/", with: "/history/"),
        ] {
            XCTAssertNil(ChromeLoginChallenge.actionPath(try XCTUnwrap(URL(string: invalid))))
        }
    }

    func testSavedLoginReviewChecksDestinationAndExpiry() throws {
        let ticket = String(repeating: "b", count: 64), doc = String(repeating: "A", count: 32)
        let date = Date(timeIntervalSince1970: 1000)
        let challenge = ChromeLoginChallenge(
            purpose: "approve-chrome-saved-login-v1",
            origin: "https://login.microsoftonline.com",
            account: "demo@example.invalid",
            workspace: "workspace",
            tab: doc,
            document: doc,
            ticket: ticket,
            expires: 1_060_000
        )
        XCTAssertNoThrow(try challenge.validate(ticket: ticket, now: date))
        XCTAssertThrowsError(try challenge.validate(ticket: "other", now: date))
        XCTAssertThrowsError(try challenge.validate(ticket: ticket, now: date.addingTimeInterval(60)))
        let other = ChromeLoginChallenge(
            purpose: challenge.purpose,
            origin: "https://example.invalid",
            account: challenge.account,
            workspace: challenge.workspace,
            tab: doc,
            document: doc,
            ticket: ticket,
            expires: challenge.expires
        )
        XCTAssertThrowsError(try other.validate(ticket: ticket, now: date))
    }

    @MainActor
    func testWebViewEnablesInlineMediaAndPhonePresentationOnlyOnIPhone() async throws {
        for idiom: UIUserInterfaceIdiom in [.phone, .pad] {
            let web = WorkspaceScreen.makeWebView(for: idiom)
            XCTAssertTrue(web.configuration.allowsInlineMediaPlayback)
            XCTAssertEqual(web.configuration.mediaTypesRequiringUserActionForPlayback, [])
            if idiom == .phone {
                XCTAssertFalse(web.allowsBackForwardNavigationGestures)
            }
            let value = try await web.evaluateJavaScript("navigator.userAgent")
            let tokens = try XCTUnwrap(value as? String).split(separator: " ")
            XCTAssertEqual(tokens.contains("KolmogorPhoneUI/1"), idiom == .phone)
            XCTAssertTrue(tokens.contains("KolmogorProviderSheet/1"))
            XCTAssertTrue(tokens.contains("KolmogorDeviceCodeShare/1"))
            XCTAssertTrue(tokens.contains("KolmogorDeviceCodeToolbar/1"))
        }
    }

    private let ticket = String(repeating: "A", count: 43)

    func testDeviceCodeHandoffOnlyCopiesForTheOfficialVerificationPage() throws {
        let url = try XCTUnwrap(URL(string: "https://auth.openai.com/codex/device#kolmogor-copy-code"))
        XCTAssertEqual(ProviderDeviceCode.destination(url)?.absoluteString, "https://auth.openai.com/codex/device")
        for url in [
            "https://another.test/codex/device",
            "https://auth.openai.com/other",
            "https://name@auth.openai.com/codex/device",
            "https://auth.openai.com/codex/device?redirect=/",
            "http://auth.openai.com/codex/device",
            "https://auth.openai.com:444/codex/device",
        ] {
            XCTAssertNil(ProviderDeviceCode.destination(try XCTUnwrap(URL(string: url + "#kolmogor-copy-code"))))
        }
        let official = try XCTUnwrap(URL(string: "https://auth.openai.com/codex/device"))
        XCTAssertEqual(ProviderDeviceCode.verificationPage(official), official)
        XCTAssertEqual(ProviderDeviceCode.verificationPage(url), official)
        XCTAssertNil(ProviderDeviceCode.verificationPage(try XCTUnwrap(URL(string: "https://auth.openai.com/codex/device?other=1"))))
        XCTAssertFalse(ProviderDeviceCode.allowsCopy(on: try XCTUnwrap(URL(string: "https://auth.openai.com.example.org/codex/device"))))
        XCTAssertTrue(ProviderDeviceCode.valid("AB12-CD34"))
        for code in ["", "AB12-CD3", "AB12-cd34", "AB12-CD34\n", "http://example.test"] {
            XCTAssertFalse(ProviderDeviceCode.valid(code))
        }
    }

    @MainActor
    func testRecopyUsesCurrentCodeForTheOriginalProfileAfterClipboardReplacement() async throws {
        let web = WKWebView()
        let url = try XCTUnwrap(URL(string: "https://auth.openai.com/codex/device#kolmogor-copy-code"))
        web.loadHTMLString("""
            <p id="identity">owner@example.test</p><section id="connections" data-profile="work">
            <div id="pairing-code"><code id="device-code">INIT-TEST</code></div>
            <a id="authorize" href="\(url.absoluteString)">Open OpenAI</a></section>
            """, baseURL: WorkspaceSignIn.origin)
        for _ in 0..<100 {
            if (try? await web.evaluateJavaScript("Boolean(document.querySelector('#authorize'))")) as? Bool == true { break }
            try await Task.sleep(for: .milliseconds(30))
        }
        let bound = await ProviderDeviceCode.bind(in: web, url: url, nonce: "first")
        XCTAssertEqual(bound, "INIT-TEST")
        // The broker can return a fresh pairing after a long MFA round trip.
        _ = try await web.callAsyncJavaScript("""
            globalThis.fetch = async (path, opts) => ({
                ok: path === '/api/connections/codex/start?profile=work' && opts.method === 'POST',
                json: async () => ({url:'https://auth.openai.com/codex/device',userCode:'NEXT-TEST'})
            });
            """, arguments: [:], in: nil, contentWorld: .defaultClient)
        ProviderDeviceCode.copy("INIT-TEST")
        UIPasteboard.general.string = "fixture-authenticator"
        let refreshed = await ProviderDeviceCode.current(in: web, nonce: "first")
        ProviderDeviceCode.copy(try XCTUnwrap(refreshed))
        XCTAssertEqual(UIPasteboard.general.string, "NEXT-TEST")
        _ = try await web.evaluateJavaScript("document.querySelector('#connections').dataset.profile = 'other'")
        _ = try await web.evaluateJavaScript("document.querySelector('#connections').dataset.codexStatus = 'connected'")
        let wrongConnection = await ProviderDeviceCode.connected(in: web, nonce: "first")
        XCTAssertFalse(wrongConnection)
        _ = try await web.evaluateJavaScript("document.querySelector('#connections').dataset.profile = 'work'")
        let confirmed = await ProviderDeviceCode.connected(in: web, nonce: "first")
        XCTAssertTrue(confirmed)
        _ = try await web.evaluateJavaScript("document.querySelector('#connections').dataset.profile = 'other'")
        let wrongProfile = await ProviderDeviceCode.current(in: web, nonce: "first")
        XCTAssertNil(wrongProfile)
    }

    func testAttemptBindsSingleUseTicketToItsOwnVerifier() throws {
        let attempt = try WorkspaceSignIn()
        let other = try WorkspaceSignIn()
        XCTAssertNotEqual(attempt.start, other.start)
        XCTAssertEqual(attempt.start.host, "accounts.kolmogor.com")
        XCTAssertEqual(attempt.start.path, "/auth/google")
        let callback = try XCTUnwrap(URL(string: "kolmogor-account://complete?ticket=" + ticket))
        let request = try attempt.redeem(callback)
        XCTAssertEqual(request.url?.absoluteString, "https://accounts.kolmogor.com/auth/redeem")
        XCTAssertEqual(request.httpMethod, "POST")
        XCTAssertEqual(request.value(forHTTPHeaderField: "Origin"), WorkspaceSignIn.origin.absoluteString)
        let body = try XCTUnwrap(String(data: XCTUnwrap(request.httpBody), encoding: .utf8))
        let fields = try XCTUnwrap(URLComponents(string: "?" + body)?.queryItems)
        XCTAssertEqual(fields.first(where: { $0.name == "ticket" })?.value, ticket)
        let verifier = try XCTUnwrap(fields.first(where: { $0.name == "verifier" })?.value)
        XCTAssertEqual(verifier.utf8.count, 43)
        let expected = Data(SHA256.hash(data: Data(verifier.utf8))).base64EncodedString()
            .replacingOccurrences(of: "=", with: "").replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_")
        XCTAssertEqual(URLComponents(url: attempt.start, resolvingAgainstBaseURL: false)?.queryItems, [.init(name: "challenge", value: expected)])
    }

    func testEmptyFragmentOnSystemBrowserReturnRedeemsTheSameTicket() throws {
        let attempt = try WorkspaceSignIn()
        let base = "kolmogor-account://complete?ticket=" + ticket
        let plain = try attempt.redeem(XCTUnwrap(URL(string: base)))
        let fromBrowser = try attempt.redeem(XCTUnwrap(URL(string: base + "#")))
        XCTAssertEqual(fromBrowser, plain)
        XCTAssertEqual(fromBrowser.httpBody, plain.httpBody)
    }

    func testRejectsWrongOrAmbiguousCallbacks() throws {
        let attempt = try WorkspaceSignIn()
        for raw in [
            "https://complete?ticket=" + ticket,
            "kolmogor-account://other?ticket=" + ticket,
            "kolmogor-account://complete/unexpected?ticket=" + ticket,
            "kolmogor-account://complete?ticket=short",
            "kolmogor-account://complete?ticket=" + ticket + "&ticket=" + ticket,
            "kolmogor-account://complete?ticket=" + ticket + "#fragment",
            "kolmogor-account://complete?ticket=" + ticket + "#%00",
            "kolmogor-account://complete#ticket=" + ticket,
            "kolmogor-account://complete?ticket=short#",
            "kolmogor-account://user@complete?ticket=" + ticket,
        ] {
            XCTAssertThrowsError(try attempt.redeem(XCTUnwrap(URL(string: raw))))
        }
    }

    func testMicrophoneCapturePolicyAllowsOnlyMainFrameAccountsOrigin() {
        XCTAssertTrue(WorkspaceSignIn.allowsMicrophoneCapture(
            protocol: "https",
            host: "accounts.kolmogor.com",
            port: 0,
            isMainFrame: true
        ))
        XCTAssertFalse(WorkspaceSignIn.allowsMicrophoneCapture(
            protocol: "https",
            host: "accounts.kolmogor.com",
            port: 0,
            isMainFrame: false
        ))
        XCTAssertFalse(WorkspaceSignIn.allowsMicrophoneCapture(
            protocol: "http",
            host: "accounts.kolmogor.com",
            port: 0,
            isMainFrame: true
        ))
        XCTAssertFalse(WorkspaceSignIn.allowsMicrophoneCapture(
            protocol: "https",
            host: "evil.example",
            port: 0,
            isMainFrame: true
        ))
        XCTAssertFalse(WorkspaceSignIn.allowsMicrophoneCapture(
            protocol: "https",
            host: "accounts.kolmogor.com",
            port: 8443,
            isMainFrame: true
        ))
    }

    func testEdgeSwipeBackPolicyMatchesLeftEdgeGestureThresholds() {
        XCTAssertTrue(EdgeSwipeBackPolicy.shouldTrigger(
            translation: CGPoint(x: 92, y: 8),
            velocity: CGPoint(x: 120, y: 0),
            viewportWidth: 390
        ))
        XCTAssertTrue(EdgeSwipeBackPolicy.shouldTrigger(
            translation: CGPoint(x: 34, y: 4),
            velocity: CGPoint(x: 560, y: 20),
            viewportWidth: 390
        ))
        XCTAssertFalse(EdgeSwipeBackPolicy.shouldTrigger(
            translation: CGPoint(x: 34, y: 4),
            velocity: CGPoint(x: 120, y: 0),
            viewportWidth: 390
        ))
        XCTAssertFalse(EdgeSwipeBackPolicy.shouldTrigger(
            translation: CGPoint(x: 60, y: 70),
            velocity: CGPoint(x: 500, y: 500),
            viewportWidth: 390
        ))
        XCTAssertFalse(EdgeSwipeBackPolicy.shouldTrigger(
            translation: CGPoint(x: -90, y: 0),
            velocity: CGPoint(x: -600, y: 0),
            viewportWidth: 390
        ))
    }
}
