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
        config.applicationNameForUserAgent = [config.applicationNameForUserAgent, "KolmogorProviderSheet/1", "KolmogorSavedLogin/1", phoneUI]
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
    final class Coordinator: NSObject, WKNavigationDelegate, WKUIDelegate, UIGestureRecognizerDelegate {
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
            if requested.fragment == "kolmogor-copy-code" {
                guard let official = ProviderDeviceCode.destination(requested) else { return }
                // Read only the live link the workspace rendered. The code never travels in a URL.
                let script = """
                    const link = document.getElementById('authorize');
                    return link && !link.hidden && link.href === href ? link.dataset.deviceCode : null;
                    """
                let value = try? await web.callAsyncJavaScript(script, arguments: ["href": requested.absoluteString],
                                                               in: nil, contentWorld: .defaultClient)
                guard let code = value as? String, ProviderDeviceCode.valid(code),
                      web.url?.host == WorkspaceSignIn.origin.host, host.presentedViewController == nil else {
                    page.failed("Return to Connections and request a fresh OpenAI device code.")
                    return
                }
                UIPasteboard.general.setItems([["public.utf8-plain-text": code]],
                                              options: [.localOnly: true, .expirationDate: Date().addingTimeInterval(120)])
                target = official
            }
            let sheet = SFSafariViewController(url: target)
            sheet.dismissButtonStyle = .done
            host.present(sheet, animated: true)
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

enum ProviderDeviceCode {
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
