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
            Button { if allowed() { open.toggle() } } label: {
                Image(systemName: "slider.horizontal.3")
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(.secondary)
                    .opacity(hovered || focused || open ? 1 : 0)
                    .frame(width: 20, height: 24).contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .focused($focused)
            .help("Site information and settings")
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

    var body: some View {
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
                    if let records {
                        Text(records.isEmpty ? "WebKit reports no stored site data for this domain." : records.joined(separator: "\n"))
                        Text("WebKit groups storage by domain; a group can include subdomains.").font(.caption).foregroundStyle(.secondary)
                    } else { ProgressView().controlSize(.small) }
                case .settings:
                    Text("Site settings").bold()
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
                row("Cookies and site data", "externaldrive", .data)
                row("Site settings", "slider.horizontal.3", .settings)
            }
        }
        .buttonStyle(.plain).padding(14).frame(width: 280, alignment: .leading)
        .fixedSize(horizontal: false, vertical: true)
        .task(id: section) {
            records = nil
            guard section == .data, allowed() else { return }
            let summary = await session.siteDataSummary(for: site)
            if !Task.isCancelled { records = summary }
        }
    }

    private func row(_ title: String, _ symbol: String, _ target: Section) -> some View {
        Button { section = target } label: {
            HStack { Image(systemName: symbol).frame(width: 19); Text(title); Spacer(); Image(systemName: "chevron.right").foregroundStyle(.secondary) }
                .contentShape(Rectangle())
        }
    }
}
