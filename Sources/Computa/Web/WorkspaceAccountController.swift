import AppKit
import AuthenticationServices
import CryptoKit
import Foundation
import Observation
import OSLog
import Security
import WebKit

struct WorkspaceAccountSnapshot: Codable, Equatable, Sendable {
    enum Status: String, Codable, Equatable, Sendable {
        case signedOut
        case signingIn
        case signedIn
    }

    var status: Status = .signedOut
    var email: String? = nil
    var error: String? = nil
}

enum WorkspaceAccountAuthError: Error, LocalizedError, Equatable {
    case cancelled
    case browserUnavailable
    case invalidCallback
    case rejected(String)
    case network(String)

    var errorDescription: String? {
        switch self {
        case .cancelled:
            return nil
        case .browserUnavailable:
            return "Google sign-in could not open. Check that a default web browser is available."
        case .invalidCallback:
            return "Google sign-in returned an invalid response. Please try again."
        case .rejected(let message):
            return message
        case .network(let message):
            return message
        }
    }
}

enum WorkspaceAccountAuthHelpers {
    static let callbackScheme = "kolmogor-account"

    static func expectedCookieName(for origin: URL) -> String {
        let host = origin.host?.lowercased() ?? ""
        let local = origin.scheme?.lowercased() == "http" && host == "127.0.0.1"
        return local ? "kg_local_session" : "__Host-kg_session"
    }

    static func base64URLEncode(_ data: Data) -> String {
        data.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    static func makePKCEPair() -> (verifier: String, challenge: String)? {
        var random = [UInt8](repeating: 0, count: 32)
        guard SecRandomCopyBytes(kSecRandomDefault, random.count, &random) == errSecSuccess else {
            return nil
        }
        let verifier = base64URLEncode(Data(random))
        let challenge = base64URLEncode(Data(SHA256.hash(data: Data(verifier.utf8))))
        return (verifier, challenge)
    }

    static func startURL(origin: URL, challenge: String) -> URL {
        origin.appending(path: "auth/google").appending(queryItems: [
            URLQueryItem(name: "challenge", value: challenge),
        ])
    }

    static func extractTicket(from callbackURL: URL) -> String? {
        guard callbackURL.scheme?.lowercased() == callbackScheme,
              callbackURL.host?.lowercased() == "complete",
              let ticket = URLComponents(url: callbackURL, resolvingAgainstBaseURL: false)?
                .queryItems?
                .first(where: { $0.name == "ticket" })?
                .value,
              ticket.wholeMatch(of: /[A-Za-z0-9_-]{43}/) != nil else {
            return nil
        }
        return ticket
    }

    /// Parses the Kolmogor session cookie explicitly so `__Host-` prefix cookies survive
    /// Foundation's `HTTPCookie` parsing quirks and bind tightly to `origin.host`.
    static func parseSessionCookie(
        fromSetCookieHeaders headers: [String],
        origin: URL,
        now: Date = Date()
    ) -> HTTPCookie? {
        guard let host = origin.host?.lowercased(), !host.isEmpty else { return nil }
        let local = origin.scheme?.lowercased() == "http" && host == "127.0.0.1"
        let expectedName = expectedCookieName(for: origin)

        for rawHeader in headers {
            // Multiple Set-Cookie values may occasionally arrive joined; parse per-header safely.
            let segments = rawHeader.split(separator: ";", omittingEmptySubsequences: false)
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            guard let first = segments.first, let eq = first.firstIndex(of: "=") else { continue }
            let name = String(first[..<eq]).trimmingCharacters(in: .whitespacesAndNewlines)
            guard name == expectedName else { continue }
            let value = String(first[first.index(after: eq)...]).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !value.isEmpty else { return nil }

            var maxAge: TimeInterval = 7 * 24 * 60 * 60
            var path = "/"
            var hasSecure = false
            for attr in segments.dropFirst() {
                let lower = attr.lowercased()
                if lower == "secure" {
                    hasSecure = true
                } else if lower.hasPrefix("max-age="), let parsed = TimeInterval(attr.dropFirst(8)) {
                    maxAge = parsed
                } else if lower.hasPrefix("path=") {
                    let parsed = String(attr.dropFirst(5)).trimmingCharacters(in: .whitespacesAndNewlines)
                    if !parsed.isEmpty { path = parsed }
                }
            }
            guard maxAge > 0 else { return nil }
            if !local && !hasSecure { return nil }

            var properties: [HTTPCookiePropertyKey: Any] = [
                .name: name,
                .value: value,
                .domain: host,
                .path: path,
                .expires: now.addingTimeInterval(maxAge),
            ]
            if !local {
                properties[.secure] = "TRUE"
            }
            return HTTPCookie(properties: properties)
        }
        return nil
    }
}

@MainActor
protocol WorkspaceAccountCookieStore: AnyObject {
    func sessionCookieHeader(for origin: URL) async -> String?
    func storeSessionCookie(_ cookie: HTTPCookie) async
    func clearSessionCookie(for origin: URL) async
}

@MainActor
final class WebKitWorkspaceAccountCookieStore: WorkspaceAccountCookieStore {
    private let storeIdentifier: UUID

    init(storeIdentifier: UUID = WorkspaceAccountWindow.dataStoreIdentifier) {
        self.storeIdentifier = storeIdentifier
    }

    func sessionCookieHeader(for origin: URL) async -> String? {
        await WorkspaceAccountWindow.sessionCookieHeader(for: origin)
    }

    func storeSessionCookie(_ cookie: HTTPCookie) async {
        let store = WKWebsiteDataStore(forIdentifier: storeIdentifier)
        await store.httpCookieStore.setCookie(cookie)
    }

    func clearSessionCookie(for origin: URL) async {
        guard let host = origin.host?.lowercased() else { return }
        let expectedName = WorkspaceAccountAuthHelpers.expectedCookieName(for: origin)
        let store = WKWebsiteDataStore(forIdentifier: storeIdentifier)
        let cookies = await store.httpCookieStore.allCookies()
        for cookie in cookies where cookie.name == expectedName && cookie.domain.lowercased() == host {
            await store.httpCookieStore.deleteCookie(cookie)
        }
    }
}

protocol WorkspaceAccountHTTPClient: Sendable {
    func fetchCurrentEmail(cookieHeader: String) async throws -> String?
    func redeem(ticket: String, verifier: String) async throws -> HTTPCookie
    func logout(cookieHeader: String) async
}

final class LiveWorkspaceAccountHTTPClient: WorkspaceAccountHTTPClient, @unchecked Sendable {
    private final class NoRedirects: NSObject, URLSessionTaskDelegate {
        func urlSession(
            _ session: URLSession,
            task: URLSessionTask,
            willPerformHTTPRedirection response: HTTPURLResponse,
            newRequest request: URLRequest,
            completionHandler: @escaping (URLRequest?) -> Void
        ) {
            completionHandler(nil)
        }
    }

    private struct MeResponse: Decodable {
        let email: String?
    }

    private struct ErrorResponse: Decodable {
        let error: String?
    }

    private let origin: URL
    private let sessionLock = NSLock()
    private var _session: URLSession?

    init(origin: URL = WorkspaceAccountWindow.defaultOrigin) {
        self.origin = origin
    }

    deinit {
        sessionLock.withLock { _session }?.invalidateAndCancel()
    }

    private func activeSession() -> URLSession {
        sessionLock.withLock {
            if let _session { return _session }
            let config = URLSessionConfiguration.ephemeral
            config.httpCookieAcceptPolicy = .never
            config.httpShouldSetCookies = false
            config.timeoutIntervalForRequest = 15
            config.timeoutIntervalForResource = 25
            let created = URLSession(configuration: config, delegate: NoRedirects(), delegateQueue: nil)
            _session = created
            return created
        }
    }

    private func originHeader() -> String {
        var components = URLComponents()
        components.scheme = origin.scheme
        components.host = origin.host
        components.port = origin.port
        return components.string ?? origin.absoluteString
    }

    func fetchCurrentEmail(cookieHeader: String) async throws -> String? {
        var request = URLRequest(url: origin.appending(path: "api/me"))
        request.httpMethod = "GET"
        request.setValue(cookieHeader, forHTTPHeaderField: "Cookie")

        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await activeSession().data(for: request)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw WorkspaceAccountAuthError.network("Couldn’t reach Kolmogor account services.")
        }

        guard let http = response as? HTTPURLResponse, http.statusCode == 200 else {
            return nil
        }
        let decoded = try? JSONDecoder().decode(MeResponse.self, from: data)
        let email = decoded?.email?.trimmingCharacters(in: .whitespacesAndNewlines)
        return email?.isEmpty == false ? email : nil
    }

    func redeem(ticket: String, verifier: String) async throws -> HTTPCookie {
        var request = URLRequest(url: origin.appending(path: "auth/redeem"))
        request.httpMethod = "POST"
        request.setValue(originHeader(), forHTTPHeaderField: "Origin")
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        request.httpBody = Data("ticket=\(ticket)&verifier=\(verifier)".utf8)

        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await activeSession().data(for: request)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw WorkspaceAccountAuthError.network("Couldn’t complete Google sign-in. Check your internet connection and try again.")
        }

        guard let http = response as? HTTPURLResponse else {
            throw WorkspaceAccountAuthError.network("Unexpected response while completing Google sign-in.")
        }

        guard (200...399).contains(http.statusCode) else {
            let wire = try? JSONDecoder().decode(ErrorResponse.self, from: data)
            throw WorkspaceAccountAuthError.rejected(
                wire?.error ?? "Google sign-in could not be completed. Please try again."
            )
        }

        let setCookieHeaders = http.allHeaderFields.compactMap { key, value -> String? in
            guard String(describing: key).lowercased() == "set-cookie" else { return nil }
            return value as? String
        }
        guard let cookie = WorkspaceAccountAuthHelpers.parseSessionCookie(
            fromSetCookieHeaders: setCookieHeaders,
            origin: origin
        ) else {
            throw WorkspaceAccountAuthError.rejected("Sign-in succeeded, but no session cookie was returned.")
        }
        return cookie
    }

    func logout(cookieHeader: String) async {
        var request = URLRequest(url: origin.appending(path: "auth/logout"))
        request.httpMethod = "POST"
        request.setValue(cookieHeader, forHTTPHeaderField: "Cookie")
        request.setValue(originHeader(), forHTTPHeaderField: "Origin")
        _ = try? await activeSession().data(for: request)
    }
}

@MainActor
protocol WorkspaceAccountBrowserAuth: AnyObject {
    func authenticate(startURL: URL, callbackScheme: String, anchor: NSWindow?) async throws -> URL
    func cancel()
}

@MainActor
final class LiveWorkspaceAccountBrowserAuth: NSObject, WorkspaceAccountBrowserAuth, ASWebAuthenticationPresentationContextProviding {
    private var activeSession: ASWebAuthenticationSession?
    private weak var anchorWindow: NSWindow?

    func presentationAnchor(for session: ASWebAuthenticationSession) -> ASPresentationAnchor {
        anchorWindow ?? NSApp.keyWindow ?? NSApp.mainWindow ?? NSWindow()
    }

    func authenticate(startURL: URL, callbackScheme: String, anchor: NSWindow?) async throws -> URL {
        cancel()
        anchorWindow = anchor

        final class OnceFlag: @unchecked Sendable {
            private let lock = NSLock()
            private var done = false
            func claim() -> Bool {
                lock.withLock {
                    if done { return false }
                    done = true
                    return true
                }
            }
        }

        let once = OnceFlag()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                // AuthenticationServices can deliver this completion off the main queue.
                let session = ASWebAuthenticationSession(url: startURL, callbackURLScheme: callbackScheme) { @Sendable [weak self] url, error in
                    Task { @MainActor in
                        self?.activeSession = nil
                        self?.anchorWindow = nil
                        guard once.claim() else { return }
                        if let url {
                            continuation.resume(returning: url)
                            return
                        }
                        if let nsError = error as NSError?,
                           nsError.domain == ASWebAuthenticationSessionErrorDomain,
                           nsError.code == ASWebAuthenticationSessionError.canceledLogin.rawValue {
                            continuation.resume(throwing: WorkspaceAccountAuthError.cancelled)
                            return
                        }
                        continuation.resume(throwing: WorkspaceAccountAuthError.browserUnavailable)
                    }
                }
                session.presentationContextProvider = self
                self.activeSession = session
                if !session.start() {
                    self.activeSession = nil
                    self.anchorWindow = nil
                    if once.claim() {
                        continuation.resume(throwing: WorkspaceAccountAuthError.browserUnavailable)
                    }
                }
            }
        } onCancel: {
            Task { @MainActor [weak self] in
                self?.cancel()
            }
        }
    }

    func cancel() {
        activeSession?.cancel()
        activeSession = nil
        anchorWindow = nil
    }
}

@MainActor
@Observable
final class WorkspaceAccountController {
    private static let log = Logger(subsystem: "com.ahmedelamin.LocalCodex", category: "WorkspaceAccount")

    private(set) var snapshot = WorkspaceAccountSnapshot()
    @ObservationIgnored private let origin: URL
    @ObservationIgnored private let cookieStore: any WorkspaceAccountCookieStore
    @ObservationIgnored private let httpClient: any WorkspaceAccountHTTPClient
    @ObservationIgnored private let browserAuth: any WorkspaceAccountBrowserAuth
    @ObservationIgnored private let onSessionMutated: @MainActor () -> Void
    @ObservationIgnored var onStatusChanged: (@MainActor (WorkspaceAccountSnapshot.Status) -> Void)?
    @ObservationIgnored private var activeTask: Task<Void, Never>?
    @ObservationIgnored private var activeGeneration = UUID()

    init(
        origin: URL = WorkspaceAccountWindow.defaultOrigin,
        cookieStore: any WorkspaceAccountCookieStore = WebKitWorkspaceAccountCookieStore(),
        httpClient: any WorkspaceAccountHTTPClient = LiveWorkspaceAccountHTTPClient(),
        browserAuth: any WorkspaceAccountBrowserAuth = LiveWorkspaceAccountBrowserAuth(),
        onSessionMutated: @escaping @MainActor () -> Void = {
            WorkspaceAccountWindow.shared.reloadIfOpen()
        }
    ) {
        self.origin = origin
        self.cookieStore = cookieStore
        self.httpClient = httpClient
        self.browserAuth = browserAuth
        self.onSessionMutated = onSessionMutated
    }

    func refresh() async {
        guard snapshot.status != .signingIn else { return }
        guard let cookie = await cookieStore.sessionCookieHeader(for: origin), !cookie.isEmpty else {
            if snapshot.status != .signingIn {
                let changed = snapshot.status != .signedOut
                snapshot.status = .signedOut
                snapshot.email = nil
                if changed { onStatusChanged?(.signedOut) }
            }
            return
        }
        do {
            if let email = try await httpClient.fetchCurrentEmail(cookieHeader: cookie) {
                guard snapshot.status != .signingIn else { return }
                let changed = snapshot.status != .signedIn
                snapshot.status = .signedIn
                snapshot.email = email
                snapshot.error = nil
                if changed { onStatusChanged?(.signedIn) }
            } else {
                await cookieStore.clearSessionCookie(for: origin)
                guard snapshot.status != .signingIn else { return }
                let changed = snapshot.status != .signedOut
                snapshot.status = .signedOut
                snapshot.email = nil
                if changed { onStatusChanged?(.signedOut) }
            }
        } catch {
            // Keep existing state if temporarily offline; don't log out on transient network errors.
            Self.log.debug("account refresh skipped due to transient network error")
        }
    }

    func signInWithGoogle(anchor: NSWindow? = nil) {
        guard snapshot.status != .signingIn else { return }
        guard let pkce = WorkspaceAccountAuthHelpers.makePKCEPair() else {
            snapshot.error = "Unable to start Google sign-in."
            return
        }

        let generation = UUID()
        activeGeneration = generation
        snapshot.status = .signingIn
        snapshot.error = nil

        let startURL = WorkspaceAccountAuthHelpers.startURL(origin: origin, challenge: pkce.challenge)
        activeTask?.cancel()
        activeTask = Task { @MainActor [weak self] in
            guard let self, self.activeGeneration == generation else { return }
            do {
                let callbackURL = try await self.browserAuth.authenticate(
                    startURL: startURL,
                    callbackScheme: WorkspaceAccountAuthHelpers.callbackScheme,
                    anchor: anchor
                )
                guard !Task.isCancelled, self.activeGeneration == generation else { return }
                guard let ticket = WorkspaceAccountAuthHelpers.extractTicket(from: callbackURL) else {
                    throw WorkspaceAccountAuthError.invalidCallback
                }

                let cookie = try await self.httpClient.redeem(ticket: ticket, verifier: pkce.verifier)
                guard !Task.isCancelled, self.activeGeneration == generation else { return }
                await self.cookieStore.storeSessionCookie(cookie)

                let cookieHeader = "\(cookie.name)=\(cookie.value)"
                let email = try? await self.httpClient.fetchCurrentEmail(cookieHeader: cookieHeader)
                guard !Task.isCancelled, self.activeGeneration == generation else { return }

                self.snapshot = WorkspaceAccountSnapshot(
                    status: .signedIn,
                    email: email,
                    error: nil
                )
                self.onSessionMutated()
                self.onStatusChanged?(.signedIn)
                Self.log.notice("google sign-in succeeded")
            } catch is CancellationError {
                guard self.activeGeneration == generation else { return }
                self.restoreNonSigningState(error: nil)
            } catch let error as WorkspaceAccountAuthError {
                guard self.activeGeneration == generation else { return }
                self.restoreNonSigningState(error: error.errorDescription)
            } catch {
                guard self.activeGeneration == generation else { return }
                self.restoreNonSigningState(error: error.localizedDescription)
            }
        }
    }

    func cancelSignIn() {
        guard snapshot.status == .signingIn else { return }
        activeGeneration = UUID()
        activeTask?.cancel()
        activeTask = nil
        browserAuth.cancel()
        restoreNonSigningState(error: nil)
    }

    func signOut() {
        activeGeneration = UUID()
        activeTask?.cancel()
        browserAuth.cancel()
        snapshot.error = nil

        let generation = activeGeneration
        activeTask = Task { @MainActor [weak self] in
            guard let self, self.activeGeneration == generation else { return }
            if let cookie = await self.cookieStore.sessionCookieHeader(for: self.origin), !cookie.isEmpty {
                await self.httpClient.logout(cookieHeader: cookie)
            }
            await self.cookieStore.clearSessionCookie(for: self.origin)
            guard self.activeGeneration == generation else { return }
            self.snapshot = WorkspaceAccountSnapshot(status: .signedOut, email: nil, error: nil)
            self.onSessionMutated()
            self.onStatusChanged?(.signedOut)
            Self.log.notice("google sign-out completed")
        }
    }

    func shutdown() {
        activeGeneration = UUID()
        activeTask?.cancel()
        activeTask = nil
        browserAuth.cancel()
    }

    private func restoreNonSigningState(error: String?) {
        if let email = snapshot.email, !email.isEmpty {
            snapshot = WorkspaceAccountSnapshot(status: .signedIn, email: email, error: error)
        } else {
            snapshot = WorkspaceAccountSnapshot(status: .signedOut, email: nil, error: error)
        }
    }
}
