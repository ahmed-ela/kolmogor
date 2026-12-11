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
        #if KOLMOGOR_CHATGPT_BROWSER
        if let phone = tab.phoneVerification {
            PhoneVerificationOrigin(browser: phone)
        } else if tab.isChatGPTWorkspace {
            ChatGPTWorkspaceControls(browser: tab.chatGPTBrowser)
        } else {
            webKitControls
        }
        #else
        webKitControls
        #endif
    }

    @ViewBuilder private var webKitControls: some View {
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
    @State private var acceptedAddressInput: String?
    @State private var acceptedChoice: ChromeProfileLibrary.AddressChoice?
    @State private var editRevision = 0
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
        case navigate, search, switchTab(UUID), importedPage(URL), back, forward, reload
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

    private var inlineMatch: ChromeProfileLibrary.InlineMatch? {
        guard edited, acceptedAddressInput == nil, !suppressInlineAutofill, selectedIndex == 0 else { return nil }
        return ChromeProfileLibrary.inlineCompletionMatch(for: typedQuery, from: matchedPlaces)
    }

    private func rows(for text: String) -> [Row] {
        let query = text.trimmingCharacters(in: .whitespacesAndNewlines)
        var rows: [Row] = []
        var offerSearch = false
        if !query.isEmpty {
            let displayed = inlineMatch?.completed ?? query
            let url = try? EmbeddedBrowserURLPolicy.normalize(displayed)
            let search = url != nil && url == (try? EmbeddedBrowserURLPolicy.searchURL(for: query))
            offerSearch = !search && url != nil
            rows.append(Row(id: .navigate, title: search ? "Search Google for “\(query)”" : "Go to \(displayed)",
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
            rows.append(Row(id: .importedPage(place.url), title: place.label(for: text), symbol: place.bookmark ? "bookmark" : "clock"))
        }
        if offerSearch {
            rows.append(Row(id: .search, title: "Search Google for “\(query)”", symbol: "magnifyingglass"))
        }
        if tab.canGoBack && matches("Back") { rows.append(Row(id: .back, title: "Back", symbol: "chevron.left")) }
        if tab.canGoForward && matches("Forward") { rows.append(Row(id: .forward, title: "Forward", symbol: "chevron.right")) }
        let reload = tab.isLoading ? "Stop loading" : "Reload"
        if matches(reload) { rows.append(Row(id: .reload, title: reload, symbol: tab.isLoading ? "xmark" : "arrow.clockwise")) }
        return rows
    }

    var body: some View {
        let displayedQuery = text
        let choices = acceptedAddressInput == nil ? rows(for: displayedQuery) : []
        let field = WorkspaceCommandField(text: Binding(get: { text }, set: { value in
                text = value
                selectedIndex = 0
                error = nil
            }), placeholder: "Search or enter a website address",
                label: "Website address", identifier: "browser-address", focusRequest: focusRequest,
                typedPrefix: typedQuery,
                inlineCompletion: inlineMatch?.completed,
                selectedURLCompletion: {
                    guard text == displayedQuery, choices.indices.contains(selectedIndex) else { return nil }
                    switch choices[selectedIndex].id {
                    case .importedPage(let url): return url.absoluteString
                    case .switchTab(let id):
                        return state.browserSession.workspaceBrowserTabs.first { $0.workspaceID == id }?.url?.absoluteString
                    default: return nil
                    }
                },
                protectFocus: { state.browserSession.protectCommandField($0, on: tab.id, active: $1) },
                onUserEdit: { value, isDeletion in
                    editRevision &+= 1
                    acceptedChoice = nil
                    acceptedAddressInput = nil
                    edited = true
                    suppressInlineAutofill = isDeletion
                    typedQuery = value
                },
                onAcceptInlineCompletion: { accepted in
                    let match = inlineMatch
                    acceptedChoice = nil
                    if choices.indices.contains(selectedIndex), case .importedPage(let url) = choices[selectedIndex].id,
                       let picked = matchedPlaces.first(where: { $0.url == url }) {
                        acceptedChoice = .init(typedQuery, picking: picked)
                    }
                    acceptedAddressInput = match?.completed == accepted ? match?.navigationText : accepted
                    edited = true
                    typedQuery = accepted
                    text = accepted
                },
                move: { delta in
                    acceptedAddressInput = nil
                    acceptedChoice = nil
                    selectedIndex = min(max(0, selectedIndex + delta), max(0, rows(for: text).count - 1))
                },
                submit: { value in
                    if let acceptedAddressInput, value == typedQuery {
                        perform(.navigate, acceptedAddressInput)
                    } else if text == displayedQuery, value == displayedQuery || selectedIndex > 0,
                              choices.indices.contains(selectedIndex), choices[selectedIndex].id != .navigate {
                        perform(choices[selectedIndex].id, value)
                    } else if let match = inlineMatch, value == match.completed {
                        perform(.navigate, match.navigationText)
                    } else if !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        perform(.navigate, value)
                    }
                }, cancel: close)
        let suggestions = VStack(alignment: .leading, spacing: 4) {
            ForEach(Array(choices.enumerated()), id: \.element.id) { index, row in
                WorkspaceCommandRow(title: row.title, icon: Image(systemName: row.symbol), selected: selectedIndex == index) {
                    perform(row.id, row.id == .navigate ? inlineMatch?.navigationText ?? text : text)
                }
                .contextMenu {
                    if case .importedPage(let url) = row.id,
                       let prefix = matchedPlaces.first(where: { $0.url == url })?.preferredPrefix {
                        Button("Forget preference") {
                            selectedIndex = 0
                            imported = .init()
                            suppressInlineAutofill = true
                            Task {
                                await state.browserSession.historyLibrary?.forgetFromAddressBar(prefix)
                                editRevision &+= 1
                            }
                        }
                    }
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
        .task(id: ChromeProfileLibrary.Lookup(text, state.browserSession.historyLibrary, tab: tab.id, revision: editRevision)) {
            let results = await ChromeProfileLibrary.Results.search(text, in: state.browserSession.historyLibrary)
            guard !Task.isCancelled, text == results.query, selectedIndex == 0 else { return }
            imported = results
        }
        .onChange(of: choices.count) { _, count in selectedIndex = min(selectedIndex, max(0, count - 1)) }
    }

    private func perform(_ choice: Choice, _ input: String) {
        let session = state.browserSession
        guard !window.isClosed, state.addressableBrowserPage(in: window) == tab.workspaceID,
              !state.approvalGateBlocksInteraction, window.presentedSheet == nil else { close(); return }
        switch choice {
        case .navigate:
            do {
                let url = try EmbeddedBrowserURLPolicy.normalize(input)
                try session.navigate(tabID: tab.id, to: url, fromAddressBar: true,
                                     choice: acceptedChoice?.url == url ? acceptedChoice : nil)
            }
            catch { self.error = error.localizedDescription; return }
        case .search:
            do { try session.navigate(tabID: tab.id, to: EmbeddedBrowserURLPolicy.searchURL(for: typedQuery), fromAddressBar: true) }
            catch { self.error = error.localizedDescription; return }
        case .importedPage(let url):
            let picked = matchedPlaces.first(where: { $0.url == url })
            let selection = picked.flatMap { ChromeProfileLibrary.AddressChoice(typedQuery, picking: $0) }
            do { try session.navigate(tabID: tab.id, to: url, fromAddressBar: true, choice: selection) }
            catch { self.error = error.localizedDescription; return }
        case .switchTab(let id): state.workspaceWindows.withWindow(window) { state.selectWorkspaceTab(.browser(id)) }
        case .back: session.goBack(tabID: tab.id)
        case .forward: session.goForward(tabID: tab.id)
        case .reload: if tab.isLoading { session.stop(tabID: tab.id) } else { session.reload(tabID: tab.id) }
        }
        close()
    }
}
