import AppKit
import AuthenticationServices
import Security
import SwiftUI

/// Use native WebKit credentials when the app is entitled. The phone path uses its own authenticator.
/// Never relay WebAuthn challenges, passkeys or site cookies to another renderer or an agent.
@MainActor
enum BrowserPasskeys {
    static let entitlement = "com.apple.developer.web-browser.public-key-credential"
    typealias Manager = ASAuthorizationWebBrowserPublicKeyCredentialManager
    enum Access: Equatable {
        case missingEntitlement, needsPermission, denied, unconfigured, ready, unavailable

        var description: String {
            switch self {
            case .missingEntitlement: "This build doesn’t have Apple’s browser permission for passkeys."
            case .needsPermission: "Allow Kolmogor to use passkeys on websites, then retry on the page."
            case .denied: "Passkey access is off for Kolmogor. Check passkey permissions in System Settings."
            case .unconfigured: "Set up a passkey provider on this Mac, then try again."
            case .ready: "Passkey access is on. Choose the passkey option on the website and follow the macOS prompt."
            case .unavailable: "Passkey access is unavailable on this Mac."
            }
        }
    }

    static func status(entitled: Bool, authorization: @autoclosure () -> Manager.AuthorizationState,
                       configured: @autoclosure () -> Bool) -> Access {
        guard entitled else { return .missingEntitlement }
        switch authorization() {
        case .notDetermined: return .needsPermission
        case .denied: return .denied
        case .authorized: return configured() ? .ready : .unconfigured
        @unknown default: return .unavailable
        }
    }

    static let hasEntitlement: Bool = {
        guard let task = SecTaskCreateFromSelf(nil) else { return false }
        return SecTaskCopyValueForEntitlement(task, entitlement as CFString, nil) as? Bool == true
    }()

    static var access: Access {
        status(entitled: hasEntitlement, authorization: Manager().authorizationStateForPlatformCredentials,
               configured: deviceConfigured)
    }

    private static var deviceConfigured: Bool {
        if #available(macOS 26.2, *) { return Manager.isDeviceConfiguredForPasskeys }
        return true
    }

    static func requestAccess() async -> Access {
        guard access == .needsPermission else { return access }
        let manager = Manager()
        let result = await manager.requestAuthorizationForPublicKeyCredentials()
        return status(entitled: hasEntitlement, authorization: result, configured: deviceConfigured)
    }

    static func showStatus() {
        let current = access
        let alert = NSAlert()
        alert.messageText = "Website passkeys"
        alert.informativeText = PhonePasskey.helper == nil ? current.description :
            "On compatible websites, choose the passkey option, then Use phone. Scan the QR code with a nearby phone with Bluetooth on. Passkeys stored directly on this Mac require Apple’s browser permission."
        if current == .needsPermission { alert.addButton(withTitle: "Allow Passkeys…") }
        alert.addButton(withTitle: current == .needsPermission ? "Cancel" : "OK")
        if alert.runModal() == .alertFirstButtonReturn && current == .needsPermission {
            Task { _ = await requestAccess() }
        }
    }
}

enum PasskeySignIn: Equatable {
    case chatGPT, google

    // Only fixed entry points can cross profiles. In particular never copy a Google
    // challenge, a provider callback, a query parameter or a web-supplied return URL.
    var startURL: URL {
        switch self {
        case .chatGPT: URL(string: "https://chatgpt.com/auth/login")!
        case .google: URL(string: "https://accounts.google.com/")!
        }
    }

    var name: String { self == .chatGPT ? "ChatGPT" : "Google" }

    private static func trustedHost(_ url: URL) -> String? {
        guard url.scheme?.lowercased() == "https", url.port == nil || url.port == 443,
              url.user == nil, url.password == nil else { return nil }
        return url.host?.lowercased()
    }

    /// History is newest first, including a popup's opener when present. Never infer
    /// the initiating service from a redirect parameter or an unrelated older tab.
    static func destination(for url: URL, chatGPTSetup: Bool, history: @autoclosure () -> [URL]) -> Self? {
        let path = url.path.lowercased().split(separator: "/")
        let passkey = path.contains { $0.split(separator: "-").contains("passkey") || $0 == "passkeys" }
        switch trustedHost(url) {
        case "chatgpt.com" where path.starts(with: ["auth", "login"]) || (path.first == "auth" && passkey):
            return .chatGPT
        case "auth.openai.com" where passkey || path.contains("log-in") || path.contains("login") || path.contains("mfa"):
            return .chatGPT
        case "accounts.google.com" where path.contains("challenge") || passkey:
            if chatGPTSetup { return .chatGPT }
            for previous in history() {
                switch trustedHost(previous) {
                case "accounts.google.com": continue
                case "chatgpt.com", "auth.openai.com": return .chatGPT
                default: return .google
                }
            }
            return .google
        default: return nil
        }
    }

    @MainActor
    func open(in browserID: String) async throws {
        guard ["com.apple.Safari", "com.google.Chrome"].contains(browserID),
              let browser = NSWorkspace.shared.urlForApplication(withBundleIdentifier: browserID) else {
            throw CocoaError(.fileNoSuchFile)
        }
        _ = try await NSWorkspace.shared.open([startURL], withApplicationAt: browser, configuration: .init())
    }
}

struct BrowserPasskeyNotice: View {
    let destination: PasskeySignIn
    let canVerifyHere: Bool
    let openChatGPT: () -> Void
    @State private var access = BrowserPasskeys.access
    @State private var requesting = false
    @State private var grantedHere = false
    @State private var dismissed = false
    @State private var failed = false

    var body: some View {
        if !dismissed && access == .ready && grantedHere {
            HStack {
                Text("Passkeys are on. Retry the passkey option on the page.")
                Spacer()
                Button("Done") { dismissed = true }
            }.font(.callout).padding(10)
            Divider()
        } else if !dismissed && access != .ready {
            HStack(alignment: .top, spacing: 10) {
                Image(systemName: "person.badge.key").foregroundStyle(.secondary)
                VStack(alignment: .leading, spacing: 5) {
                    Text(heading).fontWeight(.medium)
                    Text(explanation)
                        .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    ViewThatFits(in: .horizontal) {
                        HStack { actions }
                        VStack(alignment: .leading) { actions }
                    }.disabled(requesting)
                    if failed { Text("Couldn’t open the browser. Try another sign-in method here.").foregroundStyle(.red) }
                }
                Spacer(minLength: 0)
                Button { dismissed = true } label: { Image(systemName: "xmark") }
                    .buttonStyle(.plain).accessibilityLabel("Dismiss passkey help")
            }
            .font(.callout).padding(10)
            .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
                if !requesting { access = BrowserPasskeys.access }
            }
            Divider()
        }
    }

    private var heading: String {
        #if KOLMOGOR_CHATGPT_BROWSER
        if destination == .chatGPT && access == .missingEntitlement {
            return canVerifyHere ? "Sign in to ChatGPT in regular tabs" : "Need a phone passkey for ChatGPT?"
        }
        #endif
        return access.description
    }

    private var explanation: String {
        #if KOLMOGOR_CHATGPT_BROWSER
        if destination == .chatGPT {
            if canVerifyHere {
                return "For a phone passkey, start here and then choose Continue with Google below. After verification, ChatGPT signs in to your regular browser profile. Authorized browser tools can use this profile."
            }
            return "Choose another method on this page, or start a fresh Google sign-in in a regular tab to use a phone passkey."
        }
        #endif
        return "To stay here, choose another sign-in method on the page. Opening \(destination.name) elsewhere starts a separate session and won’t sign you in here."
    }

    @ViewBuilder private var actions: some View {
        #if KOLMOGOR_CHATGPT_BROWSER
        if destination == .chatGPT {
            Button(canVerifyHere ? "Use phone passkey" : "Add account in regular tabs…", action: openChatGPT)
        }
        #elseif KOLMOGOR_PHONE_PASSKEYS
        if destination == .chatGPT {
            Button("Use phone in Kolmogor") { PhonePasskeyTabsRequest.open() }
                .help("Starts a separate ChatGPT session inside Kolmogor. Your current tab stays here.")
        }
        #endif
        if access == .needsPermission {
            Button("Allow Passkeys…") {
                requesting = true
                Task {
                    access = await BrowserPasskeys.requestAccess()
                    grantedHere = access == .ready
                    requesting = false
                }
            }
        }
        Menu("Open \(destination.name) in…") {
            Button("Safari") { open("com.apple.Safari") }
            if NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.google.Chrome") != nil {
                Button("Google Chrome") { open("com.google.Chrome") }
            }
        }.fixedSize()
    }

    private func open(_ id: String) {
        Task {
            do { try await destination.open(in: id); failed = false }
            catch { failed = true }
        }
    }
}
