import AppKit
import Foundation
import XCTest
@testable import Computa

final class WorkspaceAccountControllerTests: XCTestCase {
    @MainActor
    private final class MockCookieStore: WorkspaceAccountCookieStore {
        var storedCookie: HTTPCookie?
        var clearCount = 0

        func sessionCookieHeader(for origin: URL) async -> String? {
            guard let cookie = storedCookie else { return nil }
            return "\(cookie.name)=\(cookie.value)"
        }

        func storeSessionCookie(_ cookie: HTTPCookie) async {
            storedCookie = cookie
        }

        func clearSessionCookie(for origin: URL) async {
            clearCount += 1
            storedCookie = nil
        }
    }

    private final class MockHTTPClient: WorkspaceAccountHTTPClient, @unchecked Sendable {
        private let lock = NSLock()
        private let emailHandler: @Sendable (String) async throws -> String?
        private let redeemHandler: @Sendable (String, String) async throws -> HTTPCookie
        private var _logoutCookies: [String] = []
        private var _redeemCalls: [(ticket: String, verifier: String)] = []

        init(
            emailHandler: @escaping @Sendable (String) async throws -> String?,
            redeemHandler: @escaping @Sendable (String, String) async throws -> HTTPCookie
        ) {
            self.emailHandler = emailHandler
            self.redeemHandler = redeemHandler
        }

        var logoutCookies: [String] { lock.withLock { _logoutCookies } }
        var redeemCalls: [(ticket: String, verifier: String)] { lock.withLock { _redeemCalls } }

        func fetchCurrentEmail(cookieHeader: String) async throws -> String? {
            try await emailHandler(cookieHeader)
        }

        func redeem(ticket: String, verifier: String) async throws -> HTTPCookie {
            lock.withLock { _redeemCalls.append((ticket, verifier)) }
            return try await redeemHandler(ticket, verifier)
        }

        func logout(cookieHeader: String) async {
            lock.withLock { _logoutCookies.append(cookieHeader) }
        }
    }

    @MainActor
    private final class MockBrowserAuth: WorkspaceAccountBrowserAuth {
        let handler: @MainActor (URL, String) async throws -> URL
        var cancelCount = 0
        var lastStartURL: URL?

        init(handler: @escaping @MainActor (URL, String) async throws -> URL) {
            self.handler = handler
        }

        func authenticate(startURL: URL, callbackScheme: String, anchor: NSWindow?) async throws -> URL {
            lastStartURL = startURL
            return try await handler(startURL, callbackScheme)
        }

        func cancel() {
            cancelCount += 1
        }
    }

    func testPKCEAndTicketValidation() {
        let pair = WorkspaceAccountAuthHelpers.makePKCEPair()
        XCTAssertNotNil(pair)
        XCTAssertEqual(pair?.verifier.count, 43)
        XCTAssertEqual(pair?.challenge.count, 43)
        XCTAssertNotEqual(pair?.verifier, pair?.challenge)

        let validTicket = String(repeating: "a", count: 43)
        let validURL = URL(string: "kolmogor-account://complete?ticket=\(validTicket)")!
        XCTAssertEqual(WorkspaceAccountAuthHelpers.extractTicket(from: validURL), validTicket)

        XCTAssertNil(WorkspaceAccountAuthHelpers.extractTicket(from: URL(string: "https://accounts.kolmogor.com/complete?ticket=\(validTicket)")!))
        XCTAssertNil(WorkspaceAccountAuthHelpers.extractTicket(from: URL(string: "kolmogor-account://other?ticket=\(validTicket)")!))
        XCTAssertNil(WorkspaceAccountAuthHelpers.extractTicket(from: URL(string: "kolmogor-account://complete?ticket=too-short")!))
    }

    func testParseSessionCookieHandlesHostPrefixAndRejectsInsecureOrExpired() {
        let origin = URL(string: "https://accounts.kolmogor.com")!
        let header = "__Host-kg_session=tok_abc123; Path=/; HttpOnly; SameSite=Lax; Max-Age=604800; Secure"
        let cookie = WorkspaceAccountAuthHelpers.parseSessionCookie(fromSetCookieHeaders: [header], origin: origin)
        XCTAssertEqual(cookie?.name, "__Host-kg_session")
        XCTAssertEqual(cookie?.value, "tok_abc123")
        XCTAssertEqual(cookie?.domain, "accounts.kolmogor.com")
        XCTAssertEqual(cookie?.path, "/")
        XCTAssertEqual(cookie?.isSecure, true)

        // Missing Secure on HTTPS rejected.
        let insecure = "__Host-kg_session=tok_abc123; Path=/; Max-Age=604800"
        XCTAssertNil(WorkspaceAccountAuthHelpers.parseSessionCookie(fromSetCookieHeaders: [insecure], origin: origin))

        // Max-Age=0 rejected.
        let expired = "__Host-kg_session=tok_abc123; Path=/; Max-Age=0; Secure"
        XCTAssertNil(WorkspaceAccountAuthHelpers.parseSessionCookie(fromSetCookieHeaders: [expired], origin: origin))

        // Local loopback accepts kg_local_session without Secure.
        let localOrigin = URL(string: "http://127.0.0.1:8786")!
        let localHeader = "kg_local_session=local_tok; Path=/; HttpOnly; SameSite=Lax; Max-Age=3600"
        let localCookie = WorkspaceAccountAuthHelpers.parseSessionCookie(fromSetCookieHeaders: [localHeader], origin: localOrigin)
        XCTAssertEqual(localCookie?.name, "kg_local_session")
        XCTAssertEqual(localCookie?.value, "local_tok")
    }

    @MainActor
    func testOneClickGoogleSignInStoresCookieFetchesEmailAndSignsOut() async {
        let origin = URL(string: "https://accounts.kolmogor.com")!
        let ticket = String(repeating: "B", count: 43)
        let sessionCookie = HTTPCookie(properties: [
            .name: "__Host-kg_session",
            .value: "session-xyz",
            .domain: "accounts.kolmogor.com",
            .path: "/",
            .secure: "TRUE",
        ])!

        let cookieStore = MockCookieStore()
        let http = MockHTTPClient(
            emailHandler: { cookieHeader in
                XCTAssertEqual(cookieHeader, "__Host-kg_session=session-xyz")
                return "elaminahmed03@gmail.com"
            },
            redeemHandler: { receivedTicket, receivedVerifier in
                XCTAssertEqual(receivedTicket, ticket)
                XCTAssertEqual(receivedVerifier.count, 43)
                return sessionCookie
            }
        )
        let browser = MockBrowserAuth { startURL, scheme in
            XCTAssertEqual(scheme, "kolmogor-account")
            XCTAssertEqual(startURL.path, "/auth/google")
            let challenge = URLComponents(url: startURL, resolvingAgainstBaseURL: false)?
                .queryItems?.first(where: { $0.name == "challenge" })?.value
            XCTAssertEqual(challenge?.count, 43)
            return URL(string: "kolmogor-account://complete?ticket=\(ticket)")!
        }

        var mutations = 0
        let controller = WorkspaceAccountController(
            origin: origin,
            cookieStore: cookieStore,
            httpClient: http,
            browserAuth: browser,
            onSessionMutated: { mutations += 1 }
        )

        controller.signInWithGoogle()
        await waitUntil { controller.snapshot.status == .signedIn }

        XCTAssertEqual(controller.snapshot.email, "elaminahmed03@gmail.com")
        XCTAssertNil(controller.snapshot.error)
        XCTAssertEqual(cookieStore.storedCookie?.value, "session-xyz")
        XCTAssertEqual(http.redeemCalls.count, 1)
        XCTAssertEqual(mutations, 1)

        controller.signOut()
        await waitUntil { controller.snapshot.status == .signedOut }

        XCTAssertNil(controller.snapshot.email)
        XCTAssertNil(cookieStore.storedCookie)
        XCTAssertEqual(cookieStore.clearCount, 1)
        XCTAssertEqual(http.logoutCookies, ["__Host-kg_session=session-xyz"])
        XCTAssertEqual(mutations, 2)
    }

    @MainActor
    func testCancelledGoogleSignInResetsWithoutError() async {
        let cookieStore = MockCookieStore()
        let http = MockHTTPClient(
            emailHandler: { _ in nil },
            redeemHandler: { _, _ in XCTFail("Should not redeem when cancelled"); throw WorkspaceAccountAuthError.cancelled }
        )
        let browser = MockBrowserAuth { _, _ in throw WorkspaceAccountAuthError.cancelled }

        let controller = WorkspaceAccountController(
            cookieStore: cookieStore,
            httpClient: http,
            browserAuth: browser,
            onSessionMutated: {}
        )

        controller.signInWithGoogle()
        await waitUntil { controller.snapshot.status == .signedOut && browser.lastStartURL != nil }
        XCTAssertNil(controller.snapshot.error)
        XCTAssertEqual(http.redeemCalls.count, 0)
    }

    @MainActor
    func testRefreshClearsExpiredServerSessionCookie() async {
        let cookieStore = MockCookieStore()
        cookieStore.storedCookie = HTTPCookie(properties: [
            .name: "__Host-kg_session",
            .value: "expired-token",
            .domain: "accounts.kolmogor.com",
            .path: "/",
            .secure: "TRUE",
        ])!
        let http = MockHTTPClient(
            emailHandler: { _ in nil },
            redeemHandler: { _, _ in throw WorkspaceAccountAuthError.cancelled }
        )
        let browser = MockBrowserAuth { _, _ in throw WorkspaceAccountAuthError.cancelled }

        let controller = WorkspaceAccountController(
            cookieStore: cookieStore,
            httpClient: http,
            browserAuth: browser,
            onSessionMutated: {}
        )

        await controller.refresh()
        XCTAssertEqual(controller.snapshot.status, .signedOut)
        XCTAssertNil(controller.snapshot.email)
        XCTAssertEqual(cookieStore.clearCount, 1)
        XCTAssertNil(cookieStore.storedCookie)
    }

    @MainActor
    private func waitUntil(
        timeout: Duration = .seconds(2),
        condition: @MainActor () -> Bool
    ) async {
        let deadline = ContinuousClock.now + timeout
        while !condition(), ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertTrue(condition(), "Condition timed out")
    }
}
