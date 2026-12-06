import CryptoKit
import Foundation
import LocalAuthentication
import Security
import UIKit
import WebKit

struct ChromeLoginChallenge: Decodable {
    let purpose, origin, account, workspace, tab, document, ticket: String
    let expires: Int64

    func validate(ticket expected: String, now: Date = .now) throws {
        let milliseconds = Int64(now.timeIntervalSince1970 * 1000)
        guard purpose == "approve-chrome-saved-login-v1", origin == "https://login.microsoftonline.com",
              ticket == expected, ticket.range(of: #"^[0-9a-f]{64}$"#, options: .regularExpression) != nil,
              expires > milliseconds, expires - milliseconds <= 90_000,
              [tab, document].allSatisfy({ $0.range(of: #"^[A-F0-9]{32}$"#, options: .regularExpression) != nil }),
              !workspace.isEmpty, workspace.utf8.count <= 80,
              account.utf8.count <= 254,
              account.range(of: #"^[A-Za-z0-9._%+\-]+@[A-Za-z0-9.\-]+\.[A-Za-z]{2,63}$"#, options: .regularExpression) != nil else {
            throw ChromeLoginFailure.changed
        }
    }

    static func actionPath(_ url: URL) -> String? {
        guard let parts = URLComponents(url: url, resolvingAgainstBaseURL: false),
              parts.scheme == "https", parts.host == "accounts.kolmogor.com", parts.port == nil,
              parts.user == nil, parts.password == nil, parts.query == nil, parts.fragment == nil else { return nil }
        let path = parts.percentEncodedPath
        let uuid = "[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}"
        guard path.range(of: "^/api/chats/\(uuid)/turns/\(uuid)/actions/\(uuid)/sign-in/saved-login/review$", options: .regularExpression) != nil else { return nil }
        return String(path.dropLast("review".count))
    }
}

enum ChromeLoginFailure: Error { case unavailable, changed, uncertain }

@MainActor
enum ChromeLoginApproval {
    private static let item: [String: Any] = [kSecClass as String: kSecClassGenericPassword,
        kSecAttrService as String: "Kolmogor.WorkspaceChromeApproval", kSecAttrAccount as String: "device-v1"]

    private static func key(using context: LAContext) throws -> SecureEnclave.P256.Signing.PrivateKey {
        let query = item.merging([kSecReturnData as String: true]) { _, new in new }
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecSuccess, let data = result as? Data {
            return try .init(dataRepresentation: data, authenticationContext: context)
        }
        guard status == errSecItemNotFound, SecureEnclave.isAvailable,
              let acl = SecAccessControlCreateWithFlags(nil, kSecAttrAccessibleWhenPasscodeSetThisDeviceOnly,
                  [.privateKeyUsage, .biometryCurrentSet], nil) else { throw ChromeLoginFailure.unavailable }
        let key = try SecureEnclave.P256.Signing.PrivateKey(accessControl: acl, authenticationContext: context)
        let add = item.merging([kSecValueData as String: key.dataRepresentation,
                                kSecAttrAccessible as String: kSecAttrAccessibleWhenPasscodeSetThisDeviceOnly]) { _, new in new }
        guard SecItemAdd(add as CFDictionary, nil) == errSecSuccess else { throw ChromeLoginFailure.unavailable }
        return key
    }

    #if DEBUG
    // Development enrollment pins only the public key, over an independently paired USB device.
    static func prepareEnrollment() throws {
        let context = LAContext()
        defer { context.invalidate() }
        let publicKey = try key(using: context).publicKey.x963Representation
        try publicKey.write(to: FileManager.default.temporaryDirectory.appendingPathComponent("workspace-login-public-key"),
                            options: [.atomic, .completeFileProtection])
    }
    #endif

    static func perform(in web: WKWebView, path: String, context: LAContext) async throws {
        context.localizedFallbackTitle = ""
        context.touchIDAuthenticationAllowableReuseDuration = 0
        guard UIApplication.shared.applicationState != .background else { throw ChromeLoginFailure.changed }
        let background = NotificationCenter.default.addObserver(forName: UIApplication.didEnterBackgroundNotification,
                                                               object: nil, queue: .main) { _ in context.invalidate() }
        defer { NotificationCenter.default.removeObserver(background); context.invalidate() }
        guard context.canEvaluatePolicy(.deviceOwnerAuthenticationWithBiometrics, error: nil),
              context.biometryType == .faceID else { throw ChromeLoginFailure.unavailable }
        let submit = """
            if (location.origin !== 'https://accounts.kolmogor.com' || window !== top ||
                !document.getElementById('chat-sign-in')?.open ||
                document.getElementById('chat-provider-handoff')?.getAttribute('href') !== base + 'review') return null;
            const r = await fetch(base + method, {method:'POST', credentials:'same-origin', redirect:'error',
                body:new URLSearchParams(parameters)});
            return r.ok ? await r.json() : null;
            """
        func post(_ method: String, _ parameters: [String: String]) async throws -> [String: Any]? {
            try await web.callAsyncJavaScript(submit, arguments: ["base": path, "method": method, "parameters": parameters],
                                              in: nil, contentWorld: .defaultClient) as? [String: Any]
        }
        guard let offer = try await post("prepare", [:]), let ticket = offer["ticket"] as? String,
              let payload = offer["payload"] as? String, payload.utf8.count <= 2400,
              let data = Data(base64Encoded: payload), data.base64EncodedString() == payload else { throw ChromeLoginFailure.changed }
        let challenge = try JSONDecoder().decode(ChromeLoginChallenge.self, from: data)
        try challenge.validate(ticket: ticket)
        let key = try key(using: context)
        guard try await context.evaluatePolicy(.deviceOwnerAuthenticationWithBiometrics,
            localizedReason: "Use workspace Chrome’s saved login for \(challenge.account) at login.microsoftonline.com.") else { throw ChromeLoginFailure.unavailable }
        try Task.checkCancellation()
        try challenge.validate(ticket: ticket)
        var bytes = Data("Kolmogor workspace Chrome saved login v1\0".utf8)
        bytes.append(data)
        let signature = try key.signature(for: bytes).derRepresentation.base64EncodedString()
        try challenge.validate(ticket: ticket)
        do {
            guard let result = try await post("confirm", ["ticket": ticket, "signature": signature]),
                  result["submitted"] as? Bool == true else { throw ChromeLoginFailure.uncertain }
        } catch { throw ChromeLoginFailure.uncertain }
    }
}
