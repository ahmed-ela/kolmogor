import AuthenticationServices
import LocalAuthentication
import SafariServices
import SwiftUI
import WebKit

@main
struct KolmogorApp: App {
    var body: some Scene { WindowGroup { WorkspaceScreen() } }
}

struct WorkspaceScreen: View {
    @Environment(\.webAuthenticationSession) private var authentication
    @State private var web = makeWebView(for: UIDevice.current.userInterfaceIdiom)

    static func makeWebView(for idiom: UIUserInterfaceIdiom) -> WKWebView {
        let config = WKWebViewConfiguration()
        config.allowsInlineMediaPlayback = true
        config.mediaTypesRequiringUserActionForPlayback = []
        let phoneUI = idiom == .phone ? WorkspaceSignIn.phoneUIUserAgentToken : nil
        config.applicationNameForUserAgent = [config.applicationNameForUserAgent, "KolmogorProviderSheet/1", "KolmogorDeviceCodeShare/1", "KolmogorDeviceCodeToolbar/1", "KolmogorSavedLogin/1", phoneUI]
            .compactMap { $0 }.joined(separator: " ")
        if idiom == .phone {
            let web = PhoneWorkspaceWebView(frame: .zero, configuration: config)
            web.allowsBackForwardNavigationGestures = false
            return web
        }
        return WKWebView(frame: .zero, configuration: config)
    }
    @State private var signingIn = false
    @State private var failure: String?
    @State private var loginNotice: String?

    var body: some View {
        Group {
            if UIDevice.current.userInterfaceIdiom == .phone {
                workspace
            } else {
                NavigationStack {
                    workspace
                        .navigationTitle("Kolmogor")
                        .navigationBarTitleDisplayMode(.inline)
                        .toolbar {
                            Button("Reload workspace", systemImage: "arrow.clockwise") { loadHome() }
                                .disabled(signingIn)
                        }
                }
            }
        }
        .alert("Workspace Chrome sign-in", isPresented: Binding(get: { loginNotice != nil }, set: { if !$0 { loginNotice = nil } })) {
            Button("OK") {}
        } message: { Text(loginNotice ?? "") }
        .task {
            #if DEBUG
            try? ChromeLoginApproval.prepareEnrollment()
            #endif
        }
        .alert("Workspace unavailable", isPresented: Binding(get: { failure != nil }, set: { if !$0 { failure = nil } })) {
            Button("Try again") { loadHome() }
            Button("Cancel", role: .cancel) {}
        } message: { Text(failure ?? "") }
    }

    private var workspace: some View {
        WorkspacePage(web: web, signIn: signIn, loginResult: { loginNotice = $0 }, failed: { failure = $0 })
    }

    private func loadHome() { web.load(URLRequest(url: WorkspaceSignIn.origin)) }

    private func signIn() {
        guard !signingIn else { return }
        signingIn = true
        Task { @MainActor in
            defer { signingIn = false }
            do {
                let attempt = try WorkspaceSignIn()
                let reply = try await authentication.authenticate(using: attempt.start, callback: .customScheme(WorkspaceSignIn.scheme), additionalHeaderFields: [:])
                web.load(try attempt.redeem(reply))
            } catch ASWebAuthenticationSessionError.canceledLogin {
                // The sign-in link stays available when the system sheet is dismissed.
            } catch {
                failure = "Google sign-in could not finish. Return to your workspace and try again."
            }
        }
    }
}

private final class PhoneWorkspaceWebView: WKWebView {
    override var inputAccessoryView: UIView? { nil }
}

private struct WorkspacePage: UIViewRepresentable {
    let web: WKWebView
    let signIn: () -> Void
    let loginResult: (String) -> Void
    let failed: (String) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(self) }
    func makeUIView(context: Context) -> WKWebView {
        web.navigationDelegate = context.coordinator
        web.uiDelegate = context.coordinator
        context.coordinator.attachEdgeBackGesture(to: web)
        web.load(URLRequest(url: WorkspaceSignIn.origin))
        return web
    }
    func updateUIView(_ view: WKWebView, context: Context) { context.coordinator.page = self }

    @MainActor
    final class Coordinator: NSObject, WKNavigationDelegate, WKUIDelegate, UIGestureRecognizerDelegate, @preconcurrency SFSafariViewControllerDelegate, UIAdaptivePresentationControllerDelegate {
        private weak var codeSheet: SFSafariViewController?
        private var codeRequest: String?
        private var pairingMonitor: Task<Void, Never>?
        var approving = false
        var page: WorkspacePage
        private weak var webView: WKWebView?
        private var edgeBackGesture: UIScreenEdgePanGestureRecognizer?
        init(_ page: WorkspacePage) { self.page = page }

        func attachEdgeBackGesture(to webView: WKWebView) {
            self.webView = webView
            guard webView is PhoneWorkspaceWebView, edgeBackGesture == nil else { return }
            let gesture = UIScreenEdgePanGestureRecognizer(target: self, action: #selector(handleLeftEdgeSwipe(_:)))
            gesture.edges = .left
            gesture.cancelsTouchesInView = false
            gesture.delegate = self
            webView.addGestureRecognizer(gesture)
            edgeBackGesture = gesture
        }

        nonisolated func gestureRecognizer(
            _ gestureRecognizer: UIGestureRecognizer,
            shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer
        ) -> Bool {
            true
        }

        @objc private func handleLeftEdgeSwipe(_ recognizer: UIScreenEdgePanGestureRecognizer) {
            guard recognizer.state == .ended, let webView,
                  webView.url?.host == WorkspaceSignIn.origin.host else { return }
            let translation = recognizer.translation(in: webView)
            let velocity = recognizer.velocity(in: webView)
            guard EdgeSwipeBackPolicy.shouldTrigger(
                translation: translation,
                velocity: velocity,
                viewportWidth: webView.bounds.width
            ) else { return }
            webView.evaluateJavaScript("window.__kolmogorEdgeBack && window.__kolmogorEdgeBack()", completionHandler: nil)
        }

        func webView(
            _ webView: WKWebView,
            requestMediaCapturePermissionFor origin: WKSecurityOrigin,
            initiatedByFrame frame: WKFrameInfo,
            type: WKMediaCaptureType,
            decisionHandler: @escaping (WKPermissionDecision) -> Void
        ) {
            let allowed = type == .microphone && WorkspaceSignIn.allowsMicrophoneCapture(
                protocol: origin.protocol,
                host: origin.host,
                port: origin.port,
                isMainFrame: frame.isMainFrame
            )
            decisionHandler(allowed ? .grant : .deny)
        }

        func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction) async -> WKNavigationActionPolicy {
            guard let url = action.request.url, url.scheme == "https", url.user == nil, url.password == nil,
                  url.port == nil else { return .cancel }
            let source = action.sourceFrame.securityOrigin
            let tapped = action.navigationType == .linkActivated && action.sourceFrame.isMainFrame
                && source.protocol == "https" && source.host == WorkspaceSignIn.origin.host && source.port == 0
            if let path = ChromeLoginChallenge.actionPath(url) {
                guard tapped, !approving else { return .cancel }
                approving = true
                Task { @MainActor in
                    defer { approving = false }
                    do {
                        try await ChromeLoginApproval.perform(in: webView, path: path, context: LAContext())
                        page.loginResult("Chrome submitted your saved login. Check the original tab for Microsoft’s next step.")
                    } catch ChromeLoginFailure.uncertain {
                        page.loginResult("The submission could not be confirmed. Check the original Microsoft tab before trying again.")
                    } catch {
                        page.loginResult("No approval was sent. Check the original tab and try again when your saved login is ready.")
                    }
                }
                return .cancel
            }
            if url.host == WorkspaceSignIn.origin.host, action.targetFrame?.isMainFrame == true {
                if url.path == "/auth/google" {
                    if tapped { page.signIn() }
                    return .cancel
                }
                return .allow
            }
            let provider = ["auth.openai.com", "chatgpt.com", "claude.ai", "platform.claude.com", "console.anthropic.com"].contains(url.host)
                || (url.host == "accounts.google.com" && url.path == "/o/oauth2/auth")
            if tapped, provider { await presentProvider(url, from: webView) }
            return .cancel
        }

        private func presentProvider(_ requested: URL, from web: WKWebView) async {
            guard let host = web.window?.rootViewController, host.presentedViewController == nil else { return }
            var target = requested
            let copying = requested.fragment == "kolmogor-copy-code"
            let codePage = ProviderDeviceCode.verificationPage(requested)
            var request: String?
            var initialCode: String?
            if copying || codePage != nil {
                guard let official = codePage else { return }
                let nonce = UUID().uuidString
                let value = await ProviderDeviceCode.bind(in: web, url: requested, nonce: nonce)
                guard web.url?.host == WorkspaceSignIn.origin.host, host.presentedViewController == nil else { return }
                if let code = value {
                    request = nonce
                    initialCode = code
                    if copying { ProviderDeviceCode.copy(code) }
                } else if copying {
                    page.failed("Return to Connections and request a fresh OpenAI device code.")
                    return
                }
                target = official
            }
            let configuration = SFSafariViewController.Configuration()
            if request != nil {
                configuration.barCollapsingEnabled = false
                let image = UIImage(systemName: "doc.on.doc")!
                configuration.activityButton = SFSafariViewController.ActivityButton(templateImage: image, extensionIdentifier: DeviceCodeToolbar.extensionID)
                configuration.activityButton?.accessibilityLabel = "Copy CLI code"
            }
            let sheet = SFSafariViewController(url: target, configuration: configuration)
            sheet.dismissButtonStyle = .done
            if let request {
                codeSheet = sheet
                codeRequest = request
                sheet.delegate = self
                DeviceCodeToolbar.clear()
                DeviceCodeToolbar.write(request, to: .session)
                if let initialCode { DeviceCodeToolbar.cache(initialCode, session: request) }
                monitorPairing(request, in: web, sheet: sheet)
            }
            host.present(sheet, animated: true)
            if request != nil { sheet.presentationController?.delegate = self }
        }

        private func monitorPairing(_ session: String, in web: WKWebView, sheet: SFSafariViewController) {
            pairingMonitor?.cancel()
            pairingMonitor = Task { [weak self, weak sheet, weak web] in
                var nextStatus = Date.now
                var handled: String?
                while !Task.isCancelled {
                    guard let self, let sheet, let web, self.codeSheet === sheet, self.codeRequest == session else { return }
                    if let id = DeviceCodeToolbar.read(.request), id.hasPrefix(session + "/"), id != handled {
                        handled = id
                        let code = await ProviderDeviceCode.current(in: web, nonce: session)
                        guard !Task.isCancelled, self.codeRequest == session, DeviceCodeToolbar.read(.request) == id else { return }
                        DeviceCodeToolbar.write(code.map { id + "/" + $0 } ?? "failed/" + id, to: .result)
                    }
                    if Date.now >= nextStatus {
                        nextStatus = .now.addingTimeInterval(5)
                        let connected = await ProviderDeviceCode.connected(in: web, nonce: session)
                        guard !Task.isCancelled, self.codeRequest == session else { return }
                        if connected {
                            self.endPairing()
                            sheet.dismiss(animated: true)
                            return
                        }
                    }
                    try? await Task.sleep(for: .milliseconds(400))
                }
            }
        }

        private func endPairing() {
            pairingMonitor?.cancel()
            pairingMonitor = nil
            codeRequest = nil
            codeSheet = nil
            DeviceCodeToolbar.clear()
        }

        func presentationControllerDidDismiss(_ presentationController: UIPresentationController) {
            if presentationController.presentedViewController === codeSheet { endPairing() }
        }

        func safariViewController(_ controller: SFSafariViewController, activityItemsFor URL: URL, title: String?) -> [UIActivity] {
            guard controller === codeSheet, let request = codeRequest,
                  ProviderDeviceCode.allowsCopy(on: URL) else { return [] }
            return [CopyDeviceCodeActivity { [weak self, weak controller] in
                guard let self, let controller, self.codeSheet === controller,
                      self.codeRequest == request,
                      let web = self.webView, web.url?.host == WorkspaceSignIn.origin.host else { return false }
                let value = await ProviderDeviceCode.current(in: web, nonce: request)
                guard self.codeSheet === controller, self.codeRequest == request,
                      let code = value else { return false }
                ProviderDeviceCode.copy(code)
                return true
            }]
        }

        func safariViewControllerDidFinish(_ controller: SFSafariViewController) {
            if controller === codeSheet {
                endPairing()
            }
        }

        func webView(_ webView: WKWebView, decidePolicyFor response: WKNavigationResponse) async -> WKNavigationResponsePolicy {
            if response.isForMainFrame, let http = response.response as? HTTPURLResponse, http.statusCode >= 400 {
                page.failed("The workspace returned an error (\(http.statusCode)). Please try again.")
                return .cancel
            }
            return .allow
        }
        func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
            if (error as NSError).code != NSURLErrorCancelled { page.failed("Check your internet connection and try again.") }
        }
        func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
            page.failed("The workspace page closed. Reload it to reconnect.")
        }
    }
}

@MainActor
// UIKit exposes perform() without actor isolation. The only stored state is an immutable main-actor closure.
private final class CopyDeviceCodeActivity: UIActivity, @unchecked Sendable {
    private let copyCode: @MainActor () async -> Bool

    init(copyCode: @escaping @MainActor () async -> Bool) { self.copyCode = copyCode }

    override var activityType: UIActivity.ActivityType? { .init("com.ahmedelamin.Kolmogor.copy-device-code") }
    override var activityTitle: String? { "Copy device code" }
    override var activityImage: UIImage? { UIImage(systemName: "doc.on.doc") }
    override func canPerform(withActivityItems activityItems: [Any]) -> Bool { true }

    override func perform() {
        Task { @MainActor in
            let copied = await copyCode()
            activityDidFinish(copied)
            UIAccessibility.post(notification: .announcement, argument: copied ? "Device code copied" : "Could not copy the device code")
        }
    }
}

enum ProviderDeviceCode {
    @MainActor static func bind(in web: WKWebView, url: URL, nonce: String) async -> String? {
        let script = """
            if (location.origin !== origin) return null;
            const link = document.getElementById('authorize');
            const panel = document.getElementById('connections');
            const pairing = document.getElementById('pairing-code');
            if (!panel || panel.hidden || !pairing || pairing.hidden || !link || link.hidden ||
                link.href !== href) return null;
            const code = document.getElementById('device-code').textContent;
            globalThis.kolmogorDeviceCopy = {nonce, profile: panel.dataset.profile, link, panel,
                identity: document.getElementById('identity').textContent};
            return code;
            """
        let value = try? await web.callAsyncJavaScript(script, arguments: ["href": url.absoluteString, "nonce": nonce, "origin": WorkspaceSignIn.origin.absoluteString],
                                                      in: nil, contentWorld: .defaultClient)
        guard let code = value as? String, valid(code) else { return nil }
        return code
    }

    @MainActor static func current(in web: WKWebView, nonce: String) async -> String? {
        let script = """
            if (location.origin !== origin) return null;
            const s = globalThis.kolmogorDeviceCopy;
            const current = () => s && s.nonce === nonce && s.panel.isConnected && !s.panel.hidden &&
                s.panel.dataset.profile === s.profile && document.getElementById('identity').textContent === s.identity;
            if (!current()) return null;
            if (!s.profile) {
                return !s.link.hidden && !document.getElementById('pairing-code').hidden
                    ? document.getElementById('device-code').textContent : null;
            }
            const response = await fetch('/api/connections/codex/start?profile=' + encodeURIComponent(s.profile),
                { method: 'POST', mode: 'cors', referrerPolicy: 'same-origin', redirect: 'error' });
            if (!response.ok || !current()) return null;
            const data = await response.json();
            if (data.url !== 'https://auth.openai.com/codex/device' && data.url !== 'https://chatgpt.com/codex/device') return null;
            return current() ? data.userCode : null;
            """
        let value = try? await web.callAsyncJavaScript(script, arguments: ["nonce": nonce, "origin": WorkspaceSignIn.origin.absoluteString],
                                                      in: nil, contentWorld: .defaultClient)
        guard let code = value as? String, valid(code) else { return nil }
        return code
    }

    @MainActor static func connected(in web: WKWebView, nonce: String) async -> Bool {
        let script = """
            if (location.origin !== origin) return false;
            const s = globalThis.kolmogorDeviceCopy;
            if (!s || s.nonce !== nonce || !s.panel.isConnected || s.panel.hidden ||
                s.panel.dataset.profile !== s.profile || document.getElementById('identity').textContent !== s.identity) return false;
            s.panel.dispatchEvent(new Event('kolmogor-pairing-refresh'));
            return s.panel.dataset.codexStatus === 'connected';
            """
        let value = try? await web.callAsyncJavaScript(script, arguments: ["nonce": nonce, "origin": WorkspaceSignIn.origin.absoluteString],
                                                      in: nil, contentWorld: .defaultClient)
        return value as? Bool == true
    }

    static func allowsCopy(on url: URL) -> Bool { DeviceCodeToolbar.allowsCopy(on: url) }

    static func verificationPage(_ url: URL) -> URL? {
        if url.fragment != nil { return destination(url) }
        guard allowsCopy(on: url), URLComponents(url: url, resolvingAgainstBaseURL: false)?.percentEncodedPath == "/codex/device",
              url.query == nil else { return nil }
        return url
    }

    @MainActor static func copy(_ code: String) {
        UIPasteboard.general.setItems([["public.utf8-plain-text": code]],
                                     options: [.localOnly: true, .expirationDate: Date().addingTimeInterval(120)])
    }

    static func destination(_ url: URL) -> URL? {
        guard var parts = URLComponents(url: url, resolvingAgainstBaseURL: false),
              parts.scheme == "https", ["auth.openai.com", "chatgpt.com"].contains(parts.host),
              parts.user == nil, parts.password == nil, parts.port == nil, parts.query == nil,
              parts.percentEncodedPath == "/codex/device", parts.fragment == "kolmogor-copy-code" else { return nil }
        parts.fragment = nil
        return parts.url
    }

    static func valid(_ code: String) -> Bool {
        code.range(of: #"\A[A-Z0-9]{4,6}-[A-Z0-9]{4,6}\z"#, options: .regularExpression) != nil
    }
}

enum EdgeSwipeBackPolicy {
    static func shouldTrigger(translation: CGPoint, velocity: CGPoint, viewportWidth: CGFloat) -> Bool {
        guard translation.x > 0, abs(translation.x) > abs(translation.y) * 1.2 else { return false }
        let width = viewportWidth > 0 ? viewportWidth : 390
        let threshold = min(84, max(48, width * 0.24))
        if translation.x >= threshold { return true }
        return velocity.x >= 480 && translation.x >= 28
    }
}
