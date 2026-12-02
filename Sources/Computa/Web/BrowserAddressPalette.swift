import AppKit
import SwiftUI

struct BrowserAddressBounds: PreferenceKey {
    static var defaultValue: Anchor<CGRect>? { nil }
    static func reduce(value: inout Anchor<CGRect>?, nextValue: () -> Anchor<CGRect>?) {
        value = nextValue() ?? value
    }
}

struct BrowserTitlebarAddressControls: View {
    let session: EmbeddedBrowserSession
    let tab: EmbeddedBrowserTab
    let rowHeight: CGFloat
    let edit: () -> Void
    var allowSiteInfo: () -> Bool = { true }
    @State private var hovered = false

    var body: some View {
        let scale: CGFloat = rowHeight > 36 ? BrowserChromeMetrics.topBarScale : 1
        HStack(spacing: 4) {
            BrowserHistoryButtons(session: session, selectedTab: tab, scale: scale)
            BrowserAddressPill(height: min(BrowserChromeMetrics.addressHeight, max(24, rowHeight - 4)), editing: false) {
                BrowserSiteButton(session: session, tab: tab, hovered: hovered, allowed: allowSiteInfo).id(tab.documentID)
                Button(action: edit) {
                    Text(tab.url.map { BrowserAddressPreview.text($0.absoluteString) } ?? "Search or enter a website address")
                        .lineLimit(1).truncationMode(.tail)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .frame(maxHeight: .infinity)
                        .contentShape(Rectangle())
                }
                .accessibilityLabel("Website address")
                .accessibilityValue(tab.url?.absoluteString ?? "")
                .help("Edit website address (⌘L)")
            }
            .onHover { hovered = $0 }
            .anchorPreference(key: BrowserAddressBounds.self, value: .bounds) { $0 }
        }
    }
}

struct BrowserAddressPill<Content: View>: View {
    let height: CGFloat
    let editing: Bool
    @ViewBuilder let content: () -> Content

    private var scale: CGFloat { height > BrowserChromeMetrics.verticalTabHeight ? BrowserChromeMetrics.topBarScale : 1 }

    var body: some View {
        HStack(spacing: (7 * scale).rounded()) {
            content()
        }
        .font(.system(size: height > BrowserChromeMetrics.verticalTabHeight ? BrowserChromeMetrics.textSize : NSFont.systemFontSize))
        .padding(.horizontal, (12 * scale).rounded())
        .frame(height: height)
        .background(Color.primary.opacity(0.055), in: Capsule())
        .overlay { if editing { Capsule().strokeBorder(.secondary.opacity(0.7), lineWidth: 1.5).allowsHitTesting(false) } }
        .contentShape(Capsule())
    }
}

/// Edits the address of one human browser tab. The new-tab launcher has a separate destination.
struct BrowserAddressPalette: View {
    static let requestNotification = Notification.Name("Kolmogor.EditBrowserAddress")

    static func request(in window: NSWindow?) {
        guard let window else { return }
        NotificationCenter.default.post(name: requestNotification, object: window)
    }

    let state: AppState
    let window: WorkspaceTabs
    let tab: EmbeddedBrowserTab
    let focusRequest: Int
    let titlebarHeight: CGFloat?
    let close: () -> Void
    @State private var text: String
    @State private var typedQuery = ""
    @State private var edited = false
    @State private var suppressInlineAutofill = false
    @State private var selectedIndex = 0
    @State private var error: String?
    @State private var imported = ChromeProfileLibrary.Results()
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    init(state: AppState, window: WorkspaceTabs, tab: EmbeddedBrowserTab, focusRequest: Int,
         titlebarHeight: CGFloat? = nil, close: @escaping () -> Void) {
        self.state = state
        self.window = window
        self.tab = tab
        self.focusRequest = focusRequest
        self.titlebarHeight = titlebarHeight
        self.close = close
        _text = State(initialValue: (tab.url ?? state.browserSession.webView(for: tab.id)?.url)?.absoluteString ?? "")
    }

    private enum Choice: Hashable {
        case navigate, switchTab(UUID), importedPage(URL), back, forward, reload
    }

    private struct Row: Identifiable {
        let id: Choice
        let title: String
        let symbol: String
    }

    private var matchedPlaces: [ChromeProfileLibrary.Suggestion] {
        guard !typedQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return [] }
        if imported.query == typedQuery { return imported.entries }
        return ChromeProfileLibrary.filterCached(imported.entries, for: typedQuery, limit: 6)
    }

    private var inlineCompletion: String? {
        guard edited, !suppressInlineAutofill, selectedIndex == 0 else { return nil }
        return ChromeProfileLibrary.inlineCompletion(for: typedQuery, from: matchedPlaces)
    }

    private func rows(for text: String) -> [Row] {
        let query = text.trimmingCharacters(in: .whitespacesAndNewlines)
        var rows: [Row] = []
        if !query.isEmpty {
            let url = try? EmbeddedBrowserURLPolicy.normalize(query)
            let search = url != nil && url == (try? EmbeddedBrowserURLPolicy.searchURL(for: query))
            rows.append(Row(id: .navigate, title: search ? "Search Google for “\(query)”" : "Go to \(query)",
                            symbol: search ? "magnifyingglass" : "arrow.up.right"))
        }
        func matches(_ candidate: String) -> Bool { query.isEmpty || candidate.localizedCaseInsensitiveContains(query) }
        for other in state.browserSession.workspaceBrowserTabs where other.id != tab.id && window.order.contains(.browser(other.workspaceID)) {
            let title = other.title.isEmpty ? other.url?.host ?? "New tab" : other.title
            if matches(title) || matches(other.url?.absoluteString ?? "") {
                rows.append(Row(id: .switchTab(other.workspaceID), title: "Switch to \(title)", symbol: "rectangle.on.rectangle"))
            }
            if rows.count >= 5 { break }
        }
        let places = imported.query == text ? imported.entries : ChromeProfileLibrary.filterCached(imported.entries, for: text, limit: 6)
        for place in places {
            rows.append(Row(id: .importedPage(place.url), title: place.label, symbol: place.bookmark ? "bookmark" : "clock"))
        }
        if tab.canGoBack && matches("Back") { rows.append(Row(id: .back, title: "Back", symbol: "chevron.left")) }
        if tab.canGoForward && matches("Forward") { rows.append(Row(id: .forward, title: "Forward", symbol: "chevron.right")) }
        let reload = tab.isLoading ? "Stop loading" : "Reload"
        if matches(reload) { rows.append(Row(id: .reload, title: reload, symbol: tab.isLoading ? "xmark" : "arrow.clockwise")) }
        return rows
    }

    var body: some View {
        let choices = rows(for: text)
        let field = WorkspaceCommandField(text: Binding(get: { text }, set: { value in
                text = value
                selectedIndex = 0
                error = nil
            }), placeholder: "Search or enter a website address",
                label: "Website address", identifier: "browser-address", focusRequest: focusRequest,
                typedPrefix: typedQuery,
                inlineCompletion: inlineCompletion,
                protectFocus: { state.browserSession.protectCommandField($0, on: tab.id, active: $1) },
                onUserEdit: { value, isDeletion in
                    edited = true
                    suppressInlineAutofill = isDeletion
                    typedQuery = value
                },
                onAcceptInlineCompletion: { accepted in
                    edited = true
                    suppressInlineAutofill = false
                    typedQuery = accepted
                    text = accepted
                },
                move: { selectedIndex = min(max(0, selectedIndex + $0), max(0, choices.count - 1)) },
                submit: { value in
                    if selectedIndex == 0, let completion = inlineCompletion, value == completion {
                        perform(.navigate, value)
                        return
                    }
                    let current = rows(for: value)
                    if let row = current.dropFirst(value == text ? selectedIndex : 0).first { perform(row.id, value) }
                }, cancel: close)
        let suggestions = VStack(alignment: .leading, spacing: 4) {
            ForEach(Array(choices.enumerated()), id: \.element.id) { index, row in
                WorkspaceCommandRow(title: row.title, icon: Image(systemName: row.symbol), selected: selectedIndex == index) {
                    perform(row.id, text)
                }
            }
            if let error { Text(error).foregroundStyle(.secondary).padding(.horizontal, 8) }
        }
        Group {
            if let titlebarHeight {
                VStack(spacing: 4) {
                    BrowserAddressPill(height: titlebarHeight, editing: true) { field }
                        .background(Color(nsColor: .windowBackgroundColor), in: Capsule())
                    if !choices.isEmpty || error != nil {
                        suggestions.padding(6)
                            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 11, style: .continuous))
                            .overlay {
                                RoundedRectangle(cornerRadius: 11, style: .continuous)
                                    .strokeBorder(Color(nsColor: .separatorColor).opacity(0.6), lineWidth: 1)
                                    .allowsHitTesting(false)
                            }
                            .shadow(color: .black.opacity(0.16), radius: 14, y: 6)
                            .transition(.opacity.combined(with: .scale(scale: 0.985, anchor: .top)).combined(with: .offset(y: -4)))
                    }
                }
                .animation(reduceMotion ? nil : .spring(response: 0.22, dampingFraction: 0.88), value: !choices.isEmpty || error != nil)
            } else {
                WorkspaceCommandPanel(width: 460) { field } choices: {
                    if !choices.isEmpty { Divider() }
                    suggestions
                }
            }
        }
        .task(id: text) {
            let results = await ChromeProfileLibrary.Results.search(text, in: state.browserSession.historyLibrary)
            if !Task.isCancelled { imported = results }
        }
        .onChange(of: choices.count) { _, count in selectedIndex = min(selectedIndex, max(0, count - 1)) }
    }

    private func perform(_ choice: Choice, _ input: String) {
        let session = state.browserSession
        guard !window.isClosed, state.addressableBrowserPage(in: window) == tab.workspaceID,
              !state.approvalGateBlocksInteraction, window.presentedSheet == nil else { close(); return }
        switch choice {
        case .navigate:
            do { try session.navigate(tabID: tab.id, to: EmbeddedBrowserURLPolicy.normalize(input), fromAddressBar: true) }
            catch { self.error = error.localizedDescription; return }
        case .importedPage(let url):
            do { try session.navigate(tabID: tab.id, to: url, fromAddressBar: true) }
            catch { self.error = error.localizedDescription; return }
        case .switchTab(let id): state.workspaceWindows.withWindow(window) { state.selectWorkspaceTab(.browser(id)) }
        case .back: session.goBack(tabID: tab.id)
        case .forward: session.goForward(tabID: tab.id)
        case .reload: if tab.isLoading { session.stop(tabID: tab.id) } else { session.reload(tabID: tab.id) }
        }
        close()
    }
}
