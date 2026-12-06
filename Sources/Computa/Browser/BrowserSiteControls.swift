import SwiftUI
import WebKit

/// Formatting for display only: never shorten editable text or a navigation target.
enum BrowserAddressPreview {
    static func text(_ raw: String) -> String {
        guard raw.lowercased().hasPrefix("https://"), let url = URL(string: raw),
              url.user == nil, url.password == nil, url.host?.isEmpty == false else { return raw }
        let display = String(raw.dropFirst("https://".count))
        if display.hasSuffix("/"), display.dropLast().contains("/") == false, url.query == nil, url.fragment == nil {
            return String(display.dropLast())
        }
        return display
    }
}

enum BrowserSiteConnection: String {
    case secure = "Connection is secure"
    case http = "Connection is not secure"
    case mixed = "Page includes insecure content"
    case unknown = "Connection not verified"

    static func classify(url: URL?, settled: Bool, trusted: Bool, onlySecureContent: Bool) -> Self {
        guard settled else { return .unknown }
        switch url?.scheme?.lowercased() {
        case "http": return .http
        case "https" where trusted: return onlySecureContent ? .secure : .mixed
        default: return .unknown
        }
    }

    var detail: String {
        switch self {
        case .secure: return "WebKit reports a trusted HTTPS connection and only secure content. This does not verify the site's reputation."
        case .http: return "This page uses HTTP. Its connection is not encrypted."
        case .mixed: return "The page uses HTTPS, but WebKit did not report that all content was loaded securely."
        case .unknown: return "There is not enough information to verify this connection."
        }
    }
}

struct BrowserSiteDocument: Equatable {
    let tabID: UUID
    let documentID: UUID
    let url: URL
    let host: String
    var authority: String { host + (url.port.map { ":\($0)" } ?? "") }

    init?(tabID: UUID, documentID: UUID, url: URL) {
        guard ["http","https"].contains(url.scheme?.lowercased() ?? ""), url.user == nil, url.password == nil,
              let host = url.host(percentEncoded: true)?.lowercased(), !host.isEmpty else { return nil }
        self.tabID = tabID; self.documentID = documentID; self.url = url; self.host = host
    }

    // Website data records are grouped by WebKit (often at the registrable domain).
    func includesDataGroup(_ name: String) -> Bool {
        let group = name.lowercased()
        if host == group { return true }
        guard group.contains("."), !host.contains(":"), !host.allSatisfy({ $0.isNumber || $0 == "." }) else { return false }
        return host.hasSuffix("." + group)
    }

    static let dataTypes = [
        WKWebsiteDataTypeCookies: "Cookies", WKWebsiteDataTypeLocalStorage: "Local storage",
        WKWebsiteDataTypeSessionStorage: "Session storage", WKWebsiteDataTypeIndexedDBDatabases: "Databases",
        WKWebsiteDataTypeDiskCache: "Cache", WKWebsiteDataTypeMemoryCache: "Cache",
        WKWebsiteDataTypeFetchCache: "Cache", WKWebsiteDataTypeServiceWorkerRegistrations: "Service workers"
    ]
}

enum BrowserCookiePolicy: String, CaseIterable, Sendable, Equatable, Identifiable {
    case blockThirdParty = "block_third_party"
    case blockAll = "block_all"
    case allowAll = "allow_all"

    static let defaultPolicy: Self = .blockThirdParty
    var id: String { rawValue }

    var label: String {
        switch self {
        case .blockThirdParty: return "Block third-party"
        case .blockAll: return "Block all cookies"
        case .allowAll: return "Allow all cookies"
        }
    }

    var shortStatus: String {
        switch self {
        case .blockThirdParty: return "Third-party blocked"
        case .blockAll: return "All cookies blocked"
        case .allowAll: return "All cookies allowed"
        }
    }

    var detail: String {
        switch self {
        case .blockThirdParty:
            return "Blocks cross-site tracking cookies while keeping sign-ins and site preferences working."
        case .blockAll:
            return "Blocks HTTP cookies for this site. Sign-ins and consent choices may not persist."
        case .allowAll:
            return "Allows both first-party and third-party cookies while visiting this site."
        }
    }
}

enum BrowserCookieRules {
    static let ruleListIdentifier = "com.ahmedelamin.Kolmogor.HumanCookiePolicy.v2"

    static func normalizedHost(_ raw: String) -> String? {
        var host = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        while host.hasSuffix(".") { host.removeLast() }
        guard !host.isEmpty, host.count <= 255 else { return nil }
        let forbidden = CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: "/?#@\\"))
            .union(.controlCharacters)
        guard host.rangeOfCharacter(from: forbidden) == nil else { return nil }
        return host
    }

    /// WebKit's WKContentRuleList DFA compiler rejects regex `|` disjunctions.
    /// Every pattern matches a normalized HTTP(S) top-document URL terminated by `:` or `/`.
    static func topURLPatterns(for rawHost: String) -> [String] {
        guard let host = normalizedHost(rawHost) else { return [] }
        let isIPv6 = host.contains(":")
        let bareHost: String
        if isIPv6, host.hasPrefix("["), host.hasSuffix("]"), host.count > 2 {
            bareHost = String(host.dropFirst().dropLast())
        } else {
            bareHost = host
        }
        let escaped = escapeRegex(bareHost)
        if isIPv6 {
            return ["^https?://\\[\(escaped)\\][:/]"]
        }
        return ["^https?://\(escaped)[:/]"]
    }

    static func encodedRuleList(policies: [String: BrowserCookiePolicy],
                                cookieBannerOptOutHosts: Set<String> = []) -> String {
        var allowAllHosts: [String] = []
        var blockAllHosts: [String] = []
        for (rawHost, policy) in policies {
            guard let host = normalizedHost(rawHost) else { continue }
            switch policy {
            case .blockThirdParty: break
            case .allowAll: allowAllHosts.append(host)
            case .blockAll: blockAllHosts.append(host)
            }
        }
        allowAllHosts.sort()
        blockAllHosts.sort()

        var rules: [[String: Any]] = []
        var thirdPartyTrigger: [String: Any] = [
            "url-filter": ".*",
            "load-type": ["third-party"]
        ]
        let allowPatterns = allowAllHosts.flatMap(topURLPatterns(for:))
        if !allowPatterns.isEmpty {
            thirdPartyTrigger["unless-top-url"] = allowPatterns
        }
        rules.append([
            "trigger": thirdPartyTrigger,
            "action": ["type": "block-cookies"]
        ])

        let blockPatterns = blockAllHosts.flatMap(topURLPatterns(for:))
        if !blockPatterns.isEmpty {
            rules.append([
                "trigger": [
                    "url-filter": ".*",
                    "if-top-url": blockPatterns
                ],
                "action": ["type": "block-cookies"]
            ])
        }

        let bannerOptOutPatterns = cookieBannerOptOutHosts
            .compactMap(normalizedHost)
            .sorted()
            .flatMap(topURLPatterns(for:))
        for cmpFilter in BrowserCookieConsentBlocker.thirdPartyCMPURLFilters {
            var cmpTrigger: [String: Any] = [
                "url-filter": cmpFilter,
                "load-type": ["third-party"]
            ]
            if !bannerOptOutPatterns.isEmpty {
                cmpTrigger["unless-top-url"] = bannerOptOutPatterns
            }
            rules.append([
                "trigger": cmpTrigger,
                "action": ["type": "block"]
            ])
        }

        guard let data = try? JSONSerialization.data(withJSONObject: rules, options: [.sortedKeys]),
              let encoded = String(data: data, encoding: .utf8) else {
            return "[{\"action\":{\"type\":\"block-cookies\"},\"trigger\":{\"load-type\":[\"third-party\"],\"url-filter\":\".*\"}}]"
        }
        return encoded
    }

    private static func escapeRegex(_ literal: String) -> String {
        let special: Set<Character> = ["\\", ".", "+", "*", "?", "^", "$", "(", ")", "[", "]", "{", "}", "|"]
        var escaped = ""
        escaped.reserveCapacity(literal.count + 8)
        for ch in literal {
            if special.contains(ch) { escaped.append("\\") }
            escaped.append(ch)
        }
        return escaped
    }
}

/// The slot stays fixed so a mouse entering the pill doesn't move the URL.
struct BrowserSiteButton: View {
    let session: EmbeddedBrowserSession
    let tab: EmbeddedBrowserTab
    let hovered: Bool
    var allowed: () -> Bool = { true }
    @State private var open = false
    @FocusState private var focused: Bool

    var body: some View {
        if allowed(), let site = session.siteDocument(tabID: tab.id) {
            let cookiePolicy = session.cookiePolicy(for: site.host)
            let blocksBanners = session.blocksCookieBanners(for: site.host)
            let hasCustomCookiePolicy = cookiePolicy != .defaultPolicy || !blocksBanners
            let bannerSuffix = !blocksBanners
                ? " · Cookie banners allowed"
                : (tab.dismissedCookieBannerCount > 0 ? " · Cookie banner dismissed" : "")
            Button { if allowed() { open.toggle() } } label: {
                Image(systemName: "slider.horizontal.3")
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(hasCustomCookiePolicy ? .primary : .secondary)
                    .opacity(hovered || focused || open || hasCustomCookiePolicy ? 1 : 0)
                    .frame(width: 20, height: 24).contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .focused($focused)
            .help("Site information and settings — \(cookiePolicy.shortStatus)\(bannerSuffix)")
            .accessibilityLabel("Site information for " + site.authority)
            .accessibilityIdentifier("browser-site-info")
            .popover(isPresented: $open) {
                BrowserSitePanel(session: session, tab: tab, site: site, allowed: allowed)
            }
            .onChange(of: site) { _, _ in open = false }
            .onDisappear { open = false }
        }
    }
}

struct BrowserSitePanel: View {
    let session: EmbeddedBrowserSession
    let tab: EmbeddedBrowserTab
    let site: BrowserSiteDocument
    var allowed: () -> Bool = { true }
    enum Section { case connection, data, settings }
    @State var section: Section?
    @State private var records: [String]?
    @State private var cookiePolicyChanged = false
    @State private var isClearingData = false
    @State private var clearStatusMessage: String?

    var body: some View {
        let cookiePolicy = session.cookiePolicy(for: site.host)
        let blocksBanners = session.blocksCookieBanners(for: site.host)
        VStack(alignment: .leading, spacing: 12) {
            Text(site.authority).font(.headline).lineLimit(2)
            Divider()
            if !allowed() || session.siteDocument(tabID: site.tabID) != site {
                Text("This page has changed. Reopen site information.")
            } else if let section {
                Button { self.section = nil } label: { Label("Site information", systemImage: "chevron.left") }
                switch section {
                case .connection:
                    Text(tab.siteConnection.rawValue).bold()
                    Text(tab.siteConnection.detail)
                case .data:
                    Text("Cookies and site data").bold()
                    Picker("Cookies", selection: Binding(
                        get: { session.cookiePolicy(for: site.host) },
                        set: { newPolicy in
                            guard allowed(), newPolicy != session.cookiePolicy(for: site.host) else { return }
                            session.setCookiePolicy(newPolicy, for: site)
                            cookiePolicyChanged = true
                            clearStatusMessage = nil
                        }
                    )) {
                        ForEach(BrowserCookiePolicy.allCases) { policy in
                            Text(policy.label).tag(policy)
                        }
                    }
                    .pickerStyle(.menu)
                    Text(cookiePolicy.detail).font(.caption).foregroundStyle(.secondary)
                    Toggle("Block cookie banners", isOn: Binding(
                        get: { session.blocksCookieBanners(for: site.host) },
                        set: { enabled in
                            guard allowed(), enabled != session.blocksCookieBanners(for: site.host) else { return }
                            session.setBlocksCookieBanners(enabled, for: site)
                            cookiePolicyChanged = true
                            clearStatusMessage = nil
                        }
                    ))
                    Text(blocksBanners
                         ? "Blocks and auto-rejects cookie consent popups on this site."
                         : "Cookie consent popups are allowed to show on this site.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    if tab.dismissedCookieBannerCount > 0 {
                        Label(
                            tab.dismissedCookieBannerCount == 1
                                ? "Dismissed cookie banner on this page."
                                : "Dismissed \(tab.dismissedCookieBannerCount) cookie banners on this page.",
                            systemImage: "checkmark.shield"
                        )
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    }
                    if cookiePolicyChanged {
                        Button("Reload page to apply") {
                            guard allowed() else { return }
                            session.reload(tabID: site.tabID)
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                    }
                    Divider()
                    if let loadedRecords = records {
                        Text(loadedRecords.isEmpty ? "WebKit reports no stored site data for this domain." : loadedRecords.joined(separator: "\n"))
                        Text("WebKit groups storage by domain; a group can include subdomains.").font(.caption).foregroundStyle(.secondary)
                        HStack(spacing: 8) {
                            Button(isClearingData ? "Clearing…" : "Clear cookies and site data") {
                                guard allowed(), !isClearingData else { return }
                                isClearingData = true
                                clearStatusMessage = nil
                                Task {
                                    let cleared = await session.clearSiteData(for: site)
                                    let refreshed = await session.siteDataSummary(for: site)
                                    isClearingData = false
                                    if let refreshed { self.records = refreshed }
                                    clearStatusMessage = cleared ? "Cleared stored site data." : "No stored site data to clear."
                                }
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                            .disabled(isClearingData || loadedRecords.isEmpty)
                        }
                        if let clearStatusMessage {
                            Text(clearStatusMessage).font(.caption).foregroundStyle(.secondary)
                        }
                    } else { ProgressView().controlSize(.small) }
                case .settings:
                    Text("Site settings").bold()
                    LabeledContent("Cookies", value: cookiePolicy.shortStatus)
                    LabeledContent("Cookie banners", value: blocksBanners ? "Auto-rejected" : "Allowed")
                    Button("Manage cookies and site data") { self.section = .data }
                        .buttonStyle(.link)
                        .font(.caption)
                    Divider()
                    LabeledContent("Camera and microphone", value: "Blocked")
                    Text("Kolmogor does not allow websites to use these devices.").font(.caption).foregroundStyle(.secondary)
                    if tab.siteConnection == .secure, let origin = BrowserSavedLogins.origin(for: site.url) {
                        Toggle("Offer to save passwords", isOn: Binding(
                            get: { !session.isNeverSaveOrigin(origin) },
                            set: { if allowed() { session.setSitePasswordPrompts($0, for: site) } }))
                        Text("Applies only to \(origin). Existing saved passwords are not changed.").font(.caption).foregroundStyle(.secondary)
                    } else {
                        Text("Password saving is available only on a verified HTTPS page.")
                    }
                }
            } else {
                row(tab.siteConnection.rawValue, tab.siteConnection == .secure ? "lock" : "info.circle", .connection)
                row("Cookies and site data", "externaldrive", .data, subtitle: cookiePolicy.shortStatus)
                row("Site settings", "slider.horizontal.3", .settings)
            }
        }
        .buttonStyle(.plain).padding(14).frame(width: 280, alignment: .leading)
        .fixedSize(horizontal: false, vertical: true)
        .task(id: section) {
            records = nil
            clearStatusMessage = nil
            guard section == .data, allowed() else { return }
            let summary = await session.siteDataSummary(for: site)
            if !Task.isCancelled { records = summary }
        }
    }

    private func row(_ title: String, _ symbol: String, _ target: Section, subtitle: String? = nil) -> some View {
        Button { section = target } label: {
            HStack {
                Image(systemName: symbol).frame(width: 19)
                VStack(alignment: .leading, spacing: 2) {
                    Text(title)
                    if let subtitle {
                        Text(subtitle).font(.caption).foregroundStyle(.secondary)
                    }
                }
                Spacer()
                Image(systemName: "chevron.right").foregroundStyle(.secondary)
            }
            .contentShape(Rectangle())
        }
    }
}
