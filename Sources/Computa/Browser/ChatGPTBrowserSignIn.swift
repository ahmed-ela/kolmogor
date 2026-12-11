import Foundation

/// One browser-initiated ChatGPT authorization. WebKit keeps the verifier and
/// receives the redirect. The phone view never redeems the code or reads cookies.
struct ChatGPTBrowserSignIn {
    static let addAccount = URL(string: "https://chatgpt.com/auth/login?next=%2F%3Faccount_switch%3DTrue%26account_switch_login%3Dadd_account")!
    static let callback = "https://chatgpt.com/api/auth/callback/openai"
    private static let authorize = "https://auth.openai.com/oauth/authorize"
    private let state: String
    let tabID: UUID
    let documentID: UUID
    let generation: UUID
    let expires: ContinuousClock.Instant
    private var used = false

    static func isCallback(_ url: URL?) -> Bool {
        url?.host?.lowercased() == "chatgpt.com" && url?.path == "/api/auth/callback/openai"
    }

    static func isLogin(_ url: URL?) -> Bool {
        guard let url, let parts = URLComponents(url: url, resolvingAgainstBaseURL: false),
              parts.scheme == "https", parts.host == "chatgpt.com",
              parts.user == nil, parts.password == nil, parts.port == nil else { return false }
        return parts.percentEncodedPath == "/auth/login"
    }

    // With an existing account, ChatGPT can redirect this exact login request
    // to its home page until the user selects Add account in the profile menu.
    static func isAccountSwitchLanding(_ url: URL?) -> Bool {
        guard let url, let parts = URLComponents(url: url, resolvingAgainstBaseURL: false),
              parts.scheme == "https", parts.host == "chatgpt.com", parts.port == nil,
              parts.user == nil, parts.password == nil, parts.percentEncodedPath == "/",
              parts.fragment == nil, let items = parts.queryItems, items.count == 2 else { return false }
        return items.contains(URLQueryItem(name: "account_switch", value: "True"))
            && items.contains(URLQueryItem(name: "account_switch_login", value: "add_account"))
    }

    private static func fields(_ url: URL, endpoint: String) -> [String: String]? {
        let raw = url.absoluteString
        guard raw.utf8.count <= 8192, raw.hasPrefix(endpoint + "?"), !raw.contains("#"),
              !raw.contains(";"), !raw.contains("\\"), let parts = URLComponents(string: raw),
              let items = parts.queryItems, items.count <= 24 else { return nil }
        var result: [String: String] = [:]
        for item in items {
            guard let value = item.value, !value.isEmpty, result[item.name] == nil,
                  value.unicodeScalars.allSatisfy({ (32...126).contains($0.value) }) else { return nil }
            result[item.name] = value
        }
        return result
    }

    private static func base64URL(_ text: String) -> Bool {
        text.utf8.count == 43 && text.utf8.allSatisfy {
            (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) || $0 == 45 || $0 == 95
        }
    }

    init?(request: URLRequest, source: URL, tabID: UUID, documentID: UUID, generation: UUID,
          now: ContinuousClock.Instant = .now) {
        guard Self.isLogin(source), request.httpMethod == "GET", request.httpBody == nil, request.httpBodyStream == nil,
              let url = request.url, let items = Self.fields(url, endpoint: Self.authorize),
              items["response_type"] == "code", items["redirect_uri"] == Self.callback,
              items["client_id"] == "app_X8zY6vW2pQ9tR3dE7nK1jL5gH",
              items["audience"] == "https://api.openai.com/v1",
              items["connection"] == "google-oauth2", items["code_challenge_method"] == "S256",
              let challenge = items["code_challenge"], Self.base64URL(challenge),
              let state = items["state"], Self.base64URL(state), state != challenge,
              Set(items.keys).isSubset(of: ["client_id", "scope", "response_type", "redirect_uri", "audience",
                "device_id", "prompt", "screen_hint", "auth_session_logging_id", "connection", "ccaps",
                "state", "code_challenge", "code_challenge_method", "nonce", "login_hint", "ui_locales"])
        else { return nil }
        self.state = state
        self.tabID = tabID
        self.documentID = documentID
        self.generation = generation
        expires = now.advanced(by: .seconds(600))
    }

    /// Any terminal response consumes the attempt, even if malformed. Only the
    /// fixed site callback can be loaded, once, into the live original document.
    mutating func accept(_ url: URL, tabID: UUID, documentID: UUID, generation: UUID,
                         now: ContinuousClock.Instant = .now) -> Bool {
        guard !used else { return false }
        used = true
        guard now < expires, tabID == self.tabID, documentID == self.documentID, generation == self.generation,
              let items = Self.fields(url, endpoint: Self.callback),
              Set(items.keys).isSubset(of: ["code", "state", "scope", "iss", "session_state"]),
              items["state"] == state, let code = items["code"], code.utf8.count <= 4096,
              code.utf8.allSatisfy({ $0 > 32 && $0 < 127 && ![35, 37, 38, 59, 92].contains($0) }),
              items["iss"].map({ $0 == "https://auth.openai.com" || $0 == "https://auth.openai.com/" }) ?? true
        else { return false }
        return true
    }
}
