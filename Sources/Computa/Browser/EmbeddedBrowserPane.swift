import AppKit
import SwiftUI
import WebKit

@MainActor
enum BrowserPlainTextPaste {
    static func matches(_ event: NSEvent) -> Bool {
        event.type == .keyDown && event.charactersIgnoringModifiers?.lowercased() == "v"
            && event.modifierFlags.intersection([.command, .control, .option, .shift]) == [.command, .shift]
    }
}

/// Only the field currently being edited can consume the browser paste shortcut.
@MainActor
class BrowserPasteTextField: NSTextField {
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        guard BrowserPlainTextPaste.matches(event), let window, window.attachedSheet == nil,
              let editor = currentEditor() as? NSTextView, window.firstResponder === editor,
              editor.isEditable, !isHiddenOrHasHiddenAncestor else { return super.performKeyEquivalent(with: event) }
        editor.pasteAsPlainText(self)
        return true
    }
}

/// The address pill and its insets define the top bar chrome (scaled +10% to 44pt).
/// The right-side vertical browser tab rail retains its original 34pt tab sizing.
enum BrowserChromeMetrics {
    static let topBarScale: CGFloat = 1.1
    static let textSize: CGFloat = 14.5
    static let addressHeight: CGFloat = 38
    static let rowInset: CGFloat = 3
    static let rowHeight = addressHeight + 2 * rowInset
    static let horizontalTabScale = addressHeight / 26
    static let horizontalTabWidth = 160 * horizontalTabScale

    static let verticalTabHeight: CGFloat = 34
    static let tabScale = verticalTabHeight / 26
    static let railIconSize = 14 * tabScale
    static let railRadius = 7 * tabScale
    static let tabWidth = 160 * tabScale
    static let railInset: CGFloat = 4
    static let railWidth = verticalTabHeight + 2 * railInset
    static let expandedRailWidth = tabWidth + 2 * railInset
    static let tabSpacing: CGFloat = 4
    // Matches WebUI/src/styles.css (.task-row-title) trailing fade width on sidebar tabs.
    static let tabTitleFadeWidth: CGFloat = 20

    static func headerHeight(nativeInset: CGFloat, scaled: Bool = true) -> CGFloat {
        guard nativeInset > 0 else { return rowHeight }
        return scaled ? max(rowHeight, (nativeInset * topBarScale).rounded()) : nativeInset
    }

    static func verticalRailInlineHeight(tabCount: Int, showsNewTabButton: Bool, showsSearchButton: Bool = true) -> CGFloat {
        let rows = (showsSearchButton ? 1 : 0) + tabCount + (showsNewTabButton ? 1 : 0)
        guard rows > 0 else { return 0 }
        return 2 * railInset + CGFloat(rows) * verticalTabHeight + CGFloat(rows - 1) * tabSpacing
    }

    static func verticalRailPinsNewTab(tabCount: Int, showsNewTabButton: Bool, showsSearchButton: Bool = true, availableHeight: CGFloat) -> Bool {
        guard showsNewTabButton, availableHeight > 0 else { return false }
        return verticalRailInlineHeight(tabCount: tabCount, showsNewTabButton: true, showsSearchButton: showsSearchButton) > availableHeight
    }

    // Matches WebUI/src/styles.css (--surface-selected / --surface-hover) used by AI chat tabs.
    static func tabSelectedFill(for colorScheme: ColorScheme) -> Color {
        colorScheme == .dark
            ? Color(.sRGB, red: 0x30 / 255.0, green: 0x30 / 255.0, blue: 0x35 / 255.0, opacity: 1) // #303035
            : Color(.sRGB, red: 0xea / 255.0, green: 0xea / 255.0, blue: 0xed / 255.0, opacity: 1) // #eaeaed
    }

    static func tabHoverFill(for colorScheme: ColorScheme) -> Color {
        colorScheme == .dark
            ? Color(.sRGB, red: 0x29 / 255.0, green: 0x29 / 255.0, blue: 0x2d / 255.0, opacity: 1) // #29292d
            : Color(.sRGB, red: 0xf0 / 255.0, green: 0xf0 / 255.0, blue: 0xf1 / 255.0, opacity: 1) // #f0f0f1
    }

    static func tabFill(selected: Bool, hovered: Bool, colorScheme: ColorScheme) -> Color {
        if selected { return tabSelectedFill(for: colorScheme) }
        if hovered { return tabHoverFill(for: colorScheme) }
        return .clear
    }

    static func showsTabCloseButton(compact: Bool, selected: Bool, hovered: Bool) -> Bool {
        !compact && (selected || hovered)
    }

    static func showsTabSearchCloseButton(highlighted: Bool, selected: Bool, hovered: Bool) -> Bool {
        showsTabCloseButton(compact: false, selected: highlighted || selected, hovered: hovered)
    }
}

private struct InlineBrowserAddressBounds: PreferenceKey {
    static var defaultValue: Anchor<CGRect>? { nil }
    static func reduce(value: inout Anchor<CGRect>?, nextValue: () -> Anchor<CGRect>?) {
        value = nextValue() ?? value
    }
}

@MainActor
enum BrowserTabSearchMatcher {
    static func filter(_ tabs: [EmbeddedBrowserTab], query: String) -> [EmbeddedBrowserTab] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return tabs }
        let needle = trimmed.lowercased()
        let tokens = needle.split(whereSeparator: \.isWhitespace).map(String.init)
        var ranked: [(tier: Int, index: Int, tab: EmbeddedBrowserTab)] = []
        for (index, tab) in tabs.enumerated() {
            let rawTitle = tab.title.isEmpty ? "New tab" : tab.title
            let title = rawTitle.lowercased()
            let host = (tab.url?.host ?? "").lowercased()
            let bareHost = host.hasPrefix("www.") ? String(host.dropFirst(4)) : host
            let urlString = (tab.url?.absoluteString ?? "").lowercased()
            let combined = "\(title) \(urlString)"
            guard tokens.allSatisfy({ combined.contains($0) }) else { continue }
            let tier: Int
            if title.hasPrefix(needle) || host.hasPrefix(needle) || bareHost.hasPrefix(needle) {
                tier = 0
            } else if hasWordPrefix(needle, in: title) || host.contains(needle) {
                tier = 1
            } else if title.contains(needle) {
                tier = 2
            } else {
                tier = 3
            }
            ranked.append((tier, index, tab))
        }
        ranked.sort { lhs, rhs in
            lhs.tier != rhs.tier ? lhs.tier < rhs.tier : lhs.index < rhs.index
        }
        return ranked.map(\.tab)
    }

    private static func hasWordPrefix(_ needle: String, in text: String) -> Bool {
        var previousWasSeparator = true
        var index = text.startIndex
        while index < text.endIndex {
            if previousWasSeparator && text[index...].hasPrefix(needle) { return true }
            let ch = text[index]
            previousWasSeparator = !ch.isLetter && !ch.isNumber
            index = text.index(after: index)
        }
        return false
    }
}

/// A presentation-only component. The injected session owns tab lifetimes, so
/// collapsing this pane or showing Settings never closes pages or loses logins.
@MainActor
struct EmbeddedBrowserPane: View {
    let session: EmbeddedBrowserSession
    var tabRowHeight: CGFloat = BrowserChromeMetrics.rowHeight
    var usesSidebarTabs = false
    var workspacePageID: UUID?
    var workspace: (state: AppState, tabs: WorkspaceTabs)?
    var openTitlebarAddress: (() -> Void)?
    var externalAddressFocusRequest = 0
    var externalTabSearchRequest = 0
    var reservesWindowTitlebar = false
    var showsNewTabButton = true
    var titlebarLeadingInset: CGFloat = 0
    var titlebarTrailingInset: CGFloat = 0
    var leadingPeekOverflow: CGFloat = 0
    var pinnedLeadingRailWidth: CGFloat?
    var isInteractionBlocked = false
    var canLoadModels = false
    var modelSetupStatus: (String) -> WebsiteModelSetupStatus = { _ in .unchecked }
    var onLoadModels: (UUID) -> Void = { _ in }
    var canConfigureKimiProfile = false
    var onSwitchKimiProfile: (UUID) -> Void = { _ in }
    let onCloseTab: (WorkspaceTabID) -> Void
    let onClose: () -> Void

    @State private var address = ""
    @State private var addressTypedQuery = ""
    @State private var addressEdited = false
    @State private var suppressInlineAutofill = false
    @State private var acceptedAddressInput: String?
    @State private var acceptedChoice: ChromeProfileLibrary.AddressChoice?
    @State private var addressRevision = 0
    @State private var addressSuggestions = ChromeProfileLibrary.Results()
    @State private var recentHistory: [ChromeProfileLibrary.Suggestion] = []
    @State private var selectedSuggestionIndex: Int?
    @State private var hoveredSuggestionURL: URL?
    @State private var topSites: [ChromeProfileLibrary.Suggestion] = []
    @State private var topSitesRevision = 0
    @State private var addressError: String?
    @State private var addressFocused = false
    @State private var addressFocusRequest = 0
    @State private var lastExternalAddressFocusRequest = 0
    @State private var addressFocusProtectsPage = false
    @State private var addressBlurRequest = 0
    @State private var railHovered = false
    @State private var newTabHovered = false
    @State private var searchButtonHovered = false
    @State private var addressHovered = false
    @State private var tabSearchActive = false
    @State private var tabSearchQuery = ""
    @State private var selectedTabSearchIndex = 0
    @State private var tabSearchFocusRequest = 0
    @State private var lastExternalTabSearchRequest = 0
    @State private var hoveredTabSearchID: UUID?
    @State private var closingTabSearchTabID: UUID?
    @State private var autofillError: String?
    @State private var hoveredAutofillAccount: String?
    @State private var saveLoginUsername = ""
    @State private var saveLoginRevealPassword = false
    @State private var saveLoginError: String?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorScheme) private var colorScheme

    private var vertical: Bool { !usesSidebarTabs && workspace?.state.usesVerticalBrowserTabs == true }
    private var railPinnedExpanded: Bool { vertical && workspace?.state.keepsVerticalBrowserTabsExpanded == true }
    private var railExpanded: Bool { railPinnedExpanded || railHovered || tabSearchActive }

    private var tabSearchResults: [EmbeddedBrowserTab] {
        BrowserTabSearchMatcher.filter(visibleTabs, query: tabSearchQuery)
    }

    private var clampedTabSearchIndex: Int? {
        let results = tabSearchResults
        guard !results.isEmpty else { return nil }
        return min(max(0, selectedTabSearchIndex), results.count - 1)
    }

    private var visibleAddressSuggestions: [ChromeProfileLibrary.Suggestion] {
        guard addressFocused, !isInteractionBlocked, !usesSidebarTabs else { return [] }
        let trimmed = addressTypedQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        if !addressEdited || trimmed.isEmpty {
            let currentURL = selectedTab?.url
            let filtered = addressEdited ? recentHistory : recentHistory.filter { $0.url != currentURL }
            return Array(filtered.prefix(6))
        }
        if addressSuggestions.query == addressTypedQuery {
            return addressSuggestions.entries
        }
        return ChromeProfileLibrary.filterCached(addressSuggestions.entries + recentHistory + topSites,
                                                 for: addressTypedQuery, limit: 6)
    }

    private var inlineAddressCompletionMatch: ChromeProfileLibrary.InlineMatch? {
        guard addressFocused, addressEdited, acceptedAddressInput == nil, !suppressInlineAutofill, selectedSuggestionIndex == nil else { return nil }
        return ChromeProfileLibrary.inlineCompletionMatch(for: addressTypedQuery, from: visibleAddressSuggestions)
    }

    private var inlineAddressCompletion: String? {
        inlineAddressCompletionMatch?.completed
    }

    private var addressSearchKey: String {
        addressFocused && addressEdited ? addressTypedQuery : ""
    }

    private var recentHistoryLoadKey: String {
        "\(addressFocused)-\(topSitesRevision)"
    }

    private var showsEmptyPage: Bool {
        guard let tab = selectedTab else { return true }
        if tab.isChatGPTWorkspace { return false }
        return session.webView(for: tab.id) == nil || (tab.url == nil && !tab.isLoading && !tab.isPopup)
    }

    private var topSitesLoadKey: String {
        "\(showsEmptyPage)-\(selectedTab?.id.uuidString ?? "none")-\(topSitesRevision)"
    }

    private var selectedTab: EmbeddedBrowserTab? {
        if let workspace {
            return session.workspaceBrowserTabs.first { $0.workspaceID == workspace.tabs.selectedPage }
        }
        return session.humanTabs.first { $0.id == (workspacePageID ?? session.selectedTabID) }
    }

    private var passkeySheet: Binding<PhonePasskeyRequest?> {
        let presented = selectedTab?.phonePasskey.flatMap { request in
            !isInteractionBlocked && request.presentsSheet && !request.relyingParty.isEmpty ? request : nil
        }
        return Binding(get: { presented }, set: { value in
            if value == nil { presented?.cancel() }
        })
    }

    var body: some View {
        VStack(spacing: 0) {
            if reservesWindowTitlebar {
                Color.clear.frame(height: tabRowHeight)
                Divider()
            } else if openTitlebarAddress != nil || !usesSidebarTabs || showsNewTabButton {
                browserHeader
                    .padding(.leading, -leadingPeekOverflow)
                    .clipped()
                Divider()
            }
            if !usesSidebarTabs && !vertical {
                navigationBar
                    .padding(.horizontal, 10)
                    .frame(height: BrowserChromeMetrics.rowHeight)
                    .padding(.leading, -leadingPeekOverflow)
                    .clipped()
                Divider()
            }

            pageContent
                .overlay {
                    if vertical && tabSearchActive && !isInteractionBlocked {
                        Color.clear
                            .contentShape(Rectangle())
                            .onTapGesture { closeTabSearch(focusPage: true) }
                    }
                }
                .padding(.trailing, vertical ? (railPinnedExpanded ? BrowserChromeMetrics.expandedRailWidth : BrowserChromeMetrics.railWidth) : 0)
                .overlay(alignment: .trailing) {
                    if vertical { verticalRail }
                }
                .animation(reduceMotion ? nil : .easeInOut(duration: 0.14), value: railPinnedExpanded)
        }
        .background(Color(nsColor: .windowBackgroundColor))
        .overlayPreferenceValue(InlineBrowserAddressBounds.self) { anchor in
            anchoredAddressDropdown(at: anchor)
        }
        .overlay {
            if !vertical && !usesSidebarTabs && tabSearchActive && !isInteractionBlocked {
                horizontalTabSearchOverlay
            }
        }
        .accessibilityIdentifier("embedded-browser-pane")
        .sheet(item: passkeySheet) { request in
            PhonePasskeySheet(request: request)
        }
        .focusedSceneValue(\.browserZoomTabID, selectedTab?.isChatGPTWorkspace == true ? nil : selectedTab?.id)
        .focusedSceneValue(\.focusBrowserAddress, focusAddressFromCommand)
        .onAppear { synchronizeAddress() }
        .onChange(of: externalAddressFocusRequest, initial: true) { _, request in
            guard request > lastExternalAddressFocusRequest else { return }
            lastExternalAddressFocusRequest = request
            closeTabSearch(focusPage: false)
            synchronizeAddress()
            focusAddressAndSelectAll(protectPage: true)
        }
        .onChange(of: externalTabSearchRequest, initial: true) { _, request in
            guard request > lastExternalTabSearchRequest else { return }
            lastExternalTabSearchRequest = request
            openTabSearch()
        }
        .onChange(of: selectedTab?.id) { oldID, _ in
            addressError = nil
            autofillError = nil
            clearAddressSuggestions()
            if tabSearchActive {
                if let closingID = closingTabSearchTabID, closingID == oldID {
                    closingTabSearchTabID = nil
                } else {
                    closeTabSearch(focusPage: false)
                }
            } else {
                closingTabSearchTabID = nil
            }
            address = selectedTab?.url?.absoluteString ?? ""
        }
        .onChange(of: visibleTabs.isEmpty) { _, isEmpty in
            if isEmpty && tabSearchActive {
                closeTabSearch(focusPage: false)
            }
        }
        .onChange(of: session.pendingLoginSave?.id, initial: true) { _, _ in
            saveLoginUsername = session.pendingLoginSave?.username ?? ""
            saveLoginRevealPassword = false
            saveLoginError = nil
        }
        .onChange(of: session.autofillPromptTabID) { _, _ in
            autofillError = nil
            hoveredAutofillAccount = nil
        }
        .onChange(of: selectedTab?.url) { _, _ in synchronizeAddress() }
        .onChange(of: tabSearchQuery) { _, _ in
            selectedTabSearchIndex = 0
        }
        .onChange(of: addressFocused) { _, focused in
            if focused {
                if tabSearchActive { closeTabSearch(focusPage: false) }
            } else {
                addressFocusProtectsPage = false
                clearAddressSuggestions()
                synchronizeAddress()
            }
        }
        .onChange(of: isInteractionBlocked) { _, blocked in
            if blocked {
                selectedTab?.phonePasskey?.cancel()
                blurAddress()
                closeTabSearch(focusPage: false)
            }
        }
        .task(id: recentHistoryLoadKey) {
            guard addressFocused, let library = session.historyLibrary else { return }
            let places = await Task.detached(priority: .userInitiated) {
                (try? library.recentPlaces(limit: 6)) ?? []
            }.value
            if !Task.isCancelled { recentHistory = places }
        }
        .task(id: ChromeProfileLibrary.Lookup(addressSearchKey, session.historyLibrary, tab: selectedTab?.id, revision: addressRevision)) {
            guard !addressSearchKey.isEmpty else {
                addressSuggestions = .init()
                selectedSuggestionIndex = nil
                return
            }
            let results = await ChromeProfileLibrary.Results.search(addressSearchKey, in: session.historyLibrary, limit: 6)
            guard !Task.isCancelled, results.query == addressSearchKey,
                  selectedSuggestionIndex == nil, hoveredSuggestionURL == nil else { return }
            addressSuggestions = results
        }
        .task(id: topSitesLoadKey) {
            guard showsEmptyPage, let library = session.historyLibrary else {
                if !showsEmptyPage { topSites = [] }
                return
            }
            let sites = await Task.detached(priority: .userInitiated) {
                (try? library.topSites(limit: 8)) ?? []
            }.value
            if !Task.isCancelled { topSites = sites }
        }
    }

    @ViewBuilder private var pageContent: some View {
        #if KOLMOGOR_CHATGPT_BROWSER
        if let tab = selectedTab, tab.isChatGPTWorkspace {
            VStack(spacing: 0) {
                if usesSidebarTabs && !reservesWindowTitlebar && openTitlebarAddress == nil {
                    ChatGPTWorkspaceControls(browser: tab.chatGPTBrowser)
                        .frame(height: tabRowHeight).disabled(isInteractionBlocked)
                    Divider()
                }
                HStack {
                    Text("This account is separate from regular tabs.").foregroundStyle(.secondary)
                    Spacer()
                    Button("Add account to regular tabs…") { addBrowserAccount(from: tab) }
                        .disabled(isInteractionBlocked)
                }.font(.callout).padding(10)
                Divider()
                ChatGPTWorkspacePage(browser: tab.chatGPTBrowser, blocked: isInteractionBlocked || tabSearchActive)
                    .id(tab.id)
            }
        } else if let tab = selectedTab, let browser = tab.phoneVerification {
            VStack(spacing: 0) {
                HStack {
                    if usesSidebarTabs && !reservesWindowTitlebar && openTitlebarAddress == nil {
                        PhoneVerificationOrigin(browser: browser)
                    }
                    Text("Finish verification here. ChatGPT will return to this browser tab.").foregroundStyle(.secondary)
                    Spacer()
                    Button("Cancel") { session.cancelPhoneSignIn(tab) }
                }.font(.callout).padding(10)
                Divider()
                ChatGPTWorkspacePage(browser: browser, blocked: isInteractionBlocked || tabSearchActive)
                    .id(tab.id)
            }
        } else {
            webKitPage
        }
        #else
        webKitPage
        #endif
    }

    private func addBrowserAccount(from tab: EmbeddedBrowserTab) {
        guard !isInteractionBlocked, let workspace, workspace.tabs.selectedPage == tab.workspaceID else { return }
        workspace.state.workspaceWindows.withWindow(workspace.tabs) {
            workspace.state.addChatGPTBrowserAccount()
        }
    }

    private var webKitPage: some View {
        VStack(spacing: 0) {

            if let tab = selectedTab, let provider = tab.setupProvider,
               session.setupTab(for: provider)?.id == tab.id {
                let status = modelSetupStatus(provider.rawValue)
                HStack {
                    VStack(alignment: .leading, spacing: 4) {
                        switch status {
                        case .unchecked: Text("Check which models are available in your \(provider.displayName) account.")
                        case .checking:
                            HStack {
                                ProgressView().controlSize(.small)
                                Text("Checking \(provider.displayName)…")
                            }
                        case .loaded(let count): Text("\(count) options available in the model picker.")
                        case .signInRequired(let message), .failed(let message): Text(message).textSelection(.enabled)
                        }
                        if provider == .kimi {
                            Button(session.isKimiProfileTab(tab.id) ? "Use regular browser profile" : "Use separate Kimi profile") {
                                onSwitchKimiProfile(tab.id)
                            }
                            .buttonStyle(.link)
                            .disabled(!canConfigureKimiProfile || isInteractionBlocked)
                        }
                    }
                    Spacer()
                    if provider == .kimi || !status.isLoaded {
                        Button("Load models") { onLoadModels(tab.id) }
                            .disabled(!canLoadModels || status == .checking)
                    }
                    if status.isLoaded {
                        Button("Done") {
                            session.closeTab(tab.id)
                            onClose()
                        }
                    }
                }
                .font(.callout)
                .padding(10)
                Divider()
            } else if let tab = selectedTab, tab.cliSignInRoute != nil {
                HStack(spacing: 10) {
                    ProgressView().controlSize(.small)
                    Text("Sign in to \(tab.cliSignInName ?? "provider"). This tab closes automatically when finished.")
                    Spacer()
                    if let launchURL = tab.cliSignInLaunchURL {
                        Button("Open in Default Browser") {
                            NSWorkspace.shared.open(launchURL)
                        }
                        .buttonStyle(.link)
                        .disabled(isInteractionBlocked)
                    }
                    Button("Cancel") {
                        session.closeTab(tab.id)
                    }
                    .disabled(isInteractionBlocked)
                }
                .font(.callout)
                .padding(10)
                Divider()
            }

            #if KOLMOGOR_CHATGPT_BROWSER
            if let tab = selectedTab, tab.addingChatGPTAccount, !tab.isLoading,
               tab.siteConnection == .secure, ChatGPTBrowserSignIn.isAccountSwitchLanding(tab.url) {
                HStack(alignment: .top, spacing: 10) {
                    Image(systemName: "person.crop.circle.badge.plus")
                    Text("Open your ChatGPT profile, select your name, then choose “Add account”. To use your phone, choose “Use phone passkey” on the next page before “Continue with Google”.")
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer()
                    Button("Dismiss") { session.dismissChatGPTAccountGuide(tab) }
                }.font(.callout).padding(10)
                Divider()
            }
            #endif
            if let tab = selectedTab, let message = tab.phoneSignInMessage {
                HStack {
                    Text(message).fixedSize(horizontal: false, vertical: true)
                    Spacer()
                    Button("Dismiss") { session.cancelPhoneSignIn(tab) }
                }.font(.callout).padding(10)
                Divider()
            }
            if let request = selectedTab?.phonePasskey {
                if request.canStart && !request.presentsSheet {
                    PhonePasskeyOffer(request: request).disabled(isInteractionBlocked)
                }
            } else if let tab = selectedTab, tab.phoneSignInArmed {
                HStack {
                    Label("Choose Continue with Google below. Keep this tab open until sign-in finishes.", systemImage: "iphone")
                    Spacer()
                    Button("Cancel") { session.cancelPhoneSignIn(tab) }
                }.font(.callout).padding(10)
                Divider()
            } else if let tab = selectedTab, let destination = session.passkeySignIn(for: tab) {
                let canVerifyHere = session.canStartPhoneSignIn(tab)
                BrowserPasskeyNotice(destination: destination, canVerifyHere: canVerifyHere) {
                    guard !isInteractionBlocked, selectedTab === tab else { return }
                    if canVerifyHere {
                        session.armPhoneSignIn(tab)
                    } else {
                        addBrowserAccount(from: tab)
                    }
                }.id(tab.documentID).disabled(isInteractionBlocked)
            }

            if let error = addressError ?? selectedTab?.error ?? (workspacePageID == nil ? session.errorMessage : nil) {
                HStack(alignment: .top, spacing: 8) {
                    Image(systemName: "exclamationmark.circle")
                    Text(error).font(.callout).textSelection(.enabled)
                    Spacer(minLength: 0)
                }
                .foregroundStyle(.secondary)
                .padding(10)
                .background(.quaternary.opacity(0.4))
                .accessibilityIdentifier("browser-error")
                Divider()
            }

            if let tab = selectedTab, let webView = session.webView(for: tab.id) {
                let suppressesAutoFocus = addressFocused
                    || addressFocusProtectsPage
                    || tabSearchActive
                    || externalAddressFocusRequest > lastExternalAddressFocusRequest
                    || workspace?.tabs.requestedBrowserAddress == tab.workspaceID
                ZStack {
                    EmbeddedBrowserPageHost(session: session, tabID: tab.id, webView: webView,
                                            isInteractionBlocked: isInteractionBlocked,
                                            isBorrowed: tab.isBorrowedForRendering,
                                            suppressesAutoFocus: suppressesAutoFocus,
                                            leadingClipOverflow: leadingPeekOverflow,
                                            pinnedLeadingRailWidth: pinnedLeadingRailWidth)
                    if !tab.isBorrowedForRendering, tab.url == nil, !tab.isLoading, !tab.isPopup {
                        emptyPage(hasTab: true)
                            .padding(.leading, -leadingPeekOverflow)
                            .clipped()
                    }
                }
            } else {
                emptyPage(hasTab: false)
                    .padding(.leading, -leadingPeekOverflow)
                    .clipped()
            }
        }
    }

    private var verticalRail: some View {
        GeometryReader { geometry in
            let stickyNewTab = !tabSearchActive && BrowserChromeMetrics.verticalRailPinsNewTab(
                tabCount: visibleTabs.count,
                showsNewTabButton: showsNewTabButton,
                availableHeight: geometry.size.height
            )
            VStack(spacing: 0) {
                if tabSearchActive {
                    verticalTabSearchInput
                        .padding(.horizontal, BrowserChromeMetrics.railInset)
                        .padding(.vertical, BrowserChromeMetrics.railInset)
                    Divider()
                    verticalTabSearchResultsList
                        .padding(.horizontal, BrowserChromeMetrics.railInset)
                } else {
                    tabPicker(includeInlineNewTab: showsNewTabButton && !stickyNewTab, stickyNewTab: stickyNewTab)
                        .padding(.horizontal, BrowserChromeMetrics.railInset)
                    if stickyNewTab {
                        Divider()
                        verticalNewTabButton
                            .padding(.horizontal, BrowserChromeMetrics.railInset)
                            .padding(.vertical, BrowserChromeMetrics.railInset)
                    }
                }
            }
            .frame(maxHeight: .infinity, alignment: .top)
        }
        .frame(width: railExpanded ? BrowserChromeMetrics.expandedRailWidth : BrowserChromeMetrics.railWidth)
        .frame(maxHeight: .infinity, alignment: .top)
        .background(Color(nsColor: .windowBackgroundColor))
        .overlay(alignment: .leading) {
            Rectangle()
                .fill(Color(nsColor: .separatorColor))
                .frame(width: 1)
                .accessibilityHidden(true)
        }
        .contentShape(Rectangle())
        .onHover { railHovered = $0 }
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.14), value: railExpanded)
        .onDisappear { railHovered = false }
    }

    private var verticalSearchButton: some View {
        let scale = BrowserChromeMetrics.tabScale
        let compact = !railExpanded
        return Button { openTabSearch() } label: {
            HStack(spacing: 6 * scale) {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 13 * scale, weight: .medium))
                    .frame(width: 14 * scale, height: 14 * scale)
                if !compact {
                    Text("Search tabs")
                        .font(.system(size: BrowserChromeMetrics.textSize))
                        .lineLimit(1)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            .foregroundStyle(.secondary)
            .padding(.horizontal, compact ? 0 : 8 * scale)
            .frame(width: compact ? BrowserChromeMetrics.verticalTabHeight : BrowserChromeMetrics.tabWidth,
                   height: BrowserChromeMetrics.verticalTabHeight)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .background(
            BrowserChromeMetrics.tabFill(selected: false, hovered: searchButtonHovered, colorScheme: colorScheme),
            in: RoundedRectangle(cornerRadius: 7 * scale)
        )
        .contentShape(RoundedRectangle(cornerRadius: 7 * scale))
        .onHover { searchButtonHovered = $0 }
        .onDisappear { searchButtonHovered = false }
        .help("Search browser tabs (⇧⌘L)")
        .accessibilityLabel("Search browser tabs")
        .accessibilityIdentifier("browser-tab-search-button")
    }

    private var verticalTabSearchInput: some View {
        let scale = BrowserChromeMetrics.tabScale
        return HStack(spacing: 6) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(.secondary)
                .frame(width: 15)
            BrowserTabSearchField(
                text: $tabSearchQuery,
                focusRequest: tabSearchFocusRequest,
                protectedTabID: selectedTab?.id,
                placeholder: "Search tabs",
                protectFocus: { field, active in
                    if let id = selectedTab?.id {
                        session.protectCommandField(field, on: id, active: active)
                    }
                },
                onMoveSelection: moveTabSearchSelection,
                onSubmit: { commitTabSearchSelection() },
                onCancel: { closeTabSearch(focusPage: true) },
                onBlur: { closeTabSearch(focusPage: false) }
            )
            if !tabSearchQuery.isEmpty {
                Button {
                    tabSearchQuery = ""
                    tabSearchFocusRequest &+= 1
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Clear tab search")
            }
        }
        .padding(.horizontal, 8)
        .frame(width: BrowserChromeMetrics.tabWidth, height: BrowserChromeMetrics.verticalTabHeight)
        .background(.primary.opacity(0.065), in: RoundedRectangle(cornerRadius: 7 * scale))
        .overlay {
            RoundedRectangle(cornerRadius: 7 * scale)
                .strokeBorder(Color.accentColor.opacity(0.55), lineWidth: 1.25)
                .allowsHitTesting(false)
        }
    }

    private var verticalTabSearchResultsList: some View {
        let results = tabSearchResults
        let highlightedIndex = clampedTabSearchIndex
        let scale = BrowserChromeMetrics.tabScale
        return ScrollViewReader { scroll in
            ScrollView(.vertical) {
                if results.isEmpty {
                    Text("No matching tabs")
                        .font(.system(size: 13))
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 8 * scale)
                        .padding(.vertical, 10)
                } else {
                    VStack(spacing: BrowserChromeMetrics.tabSpacing) {
                        ForEach(Array(results.enumerated()), id: \.element.id) { index, tab in
                            let highlighted = highlightedIndex == index
                            let hovered = hoveredTabSearchID == tab.id
                            let isCurrent = tab.id == selectedTab?.id
                            let title = tab.title.isEmpty ? "New tab" : tab.title
                            let showsClose = BrowserChromeMetrics.showsTabSearchCloseButton(
                                highlighted: highlighted,
                                selected: isCurrent,
                                hovered: hovered
                            )
                            HStack(spacing: 4 * scale) {
                                Button { commitTabSearchSelection(tab: tab) } label: {
                                    HStack(spacing: 6 * scale) {
                                        tabSearchFavicon(for: tab)
                                            .frame(width: 14 * scale, height: 14 * scale)
                                        VStack(alignment: .leading, spacing: 1) {
                                            FadingSingleLineText(
                                                text: title,
                                                font: .system(size: 13.5, weight: highlighted || isCurrent ? .medium : .regular)
                                            )
                                            .foregroundStyle(.primary)
                                            if let host = tab.url?.host, !host.isEmpty {
                                                FadingSingleLineText(
                                                    text: host.hasPrefix("www.") ? String(host.dropFirst(4)) : host,
                                                    font: .system(size: 11)
                                                )
                                                .foregroundStyle(.secondary)
                                            }
                                        }
                                        .frame(maxWidth: .infinity, alignment: .leading)
                                        if isCurrent {
                                            Circle()
                                                .fill(Color.accentColor)
                                                .frame(width: 5, height: 5)
                                        }
                                    }
                                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
                                    .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)
                                .background {
                                    AddressFieldClickTarget(identifier: "browser-tab-search-result-\(index)") {
                                        commitTabSearchSelection(tab: tab)
                                    }
                                }
                                .accessibilityIdentifier("browser-tab-search-result-\(index)")

                                if showsClose {
                                    Button { closeTabFromSearch(tab) } label: {
                                        Image(systemName: "xmark")
                                            .font(.system(size: 9 * scale, weight: .semibold))
                                            .frame(width: 18 * scale, height: 24 * scale)
                                            .contentShape(Rectangle())
                                    }
                                    .buttonStyle(.plain)
                                    .background {
                                        AddressFieldClickTarget(
                                            identifier: "browser-tab-search-close-\(index)",
                                            toolTip: "Close tab"
                                        ) {
                                            closeTabFromSearch(tab)
                                        }
                                    }
                                    .help("Close tab")
                                    .accessibilityLabel("Close " + title)
                                    .accessibilityIdentifier("browser-tab-search-close-\(index)")
                                }
                            }
                            .padding(.horizontal, 8 * scale)
                            .frame(width: BrowserChromeMetrics.tabWidth, height: max(BrowserChromeMetrics.verticalTabHeight, 38))
                            .background(
                                tabSearchRowFill(highlighted: highlighted, hovered: hovered),
                                in: RoundedRectangle(cornerRadius: 7 * scale)
                            )
                            .contentShape(RoundedRectangle(cornerRadius: 7 * scale))
                            .onHover { hoveredTabSearchID = $0 ? tab.id : (hoveredTabSearchID == tab.id ? nil : hoveredTabSearchID) }
                            .contextMenu {
                                Button("Close Tab") { closeTabFromSearch(tab) }
                            }
                            .id(tab.id)
                        }
                    }
                    .onHover { inside in
                        if !inside { hoveredTabSearchID = nil }
                    }
                    .padding(.vertical, BrowserChromeMetrics.railInset)
                }
            }
            .scrollIndicators(.hidden)
            .onChange(of: highlightedIndex) { _, idx in
                if let idx, results.indices.contains(idx) {
                    scroll.scrollTo(results[idx].id)
                }
            }
        }
    }

    private var horizontalTabSearchOverlay: some View {
        let results = tabSearchResults
        let highlightedIndex = clampedTabSearchIndex
        return GeometryReader { geometry in
            let width = min(340, max(240, geometry.size.width - 24))
            ZStack(alignment: .topTrailing) {
                Color.clear
                    .contentShape(Rectangle())
                    .onTapGesture { closeTabSearch(focusPage: true) }
                VStack(spacing: 0) {
                    HStack(spacing: 8) {
                        Image(systemName: "magnifyingglass")
                            .font(.system(size: 13.5, weight: .medium))
                            .foregroundStyle(.secondary)
                        BrowserTabSearchField(
                            text: $tabSearchQuery,
                            focusRequest: tabSearchFocusRequest,
                            protectedTabID: selectedTab?.id,
                            placeholder: "Search tabs",
                            protectFocus: { field, active in
                                if let id = selectedTab?.id {
                                    session.protectCommandField(field, on: id, active: active)
                                }
                            },
                            onMoveSelection: moveTabSearchSelection,
                            onSubmit: { commitTabSearchSelection() },
                            onCancel: { closeTabSearch(focusPage: true) },
                            onBlur: { closeTabSearch(focusPage: false) }
                        )
                        if !tabSearchQuery.isEmpty {
                            Button {
                                tabSearchQuery = ""
                                tabSearchFocusRequest &+= 1
                            } label: {
                                Image(systemName: "xmark.circle.fill")
                                    .font(.system(size: 12.5))
                                    .foregroundStyle(.secondary)
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel("Clear tab search")
                        }
                    }
                    .padding(.horizontal, 12)
                    .frame(height: 38)
                    Divider()
                    ScrollViewReader { scroll in
                        ScrollView(.vertical) {
                            if results.isEmpty {
                                Text("No matching tabs")
                                    .font(.system(size: 13))
                                    .foregroundStyle(.secondary)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .padding(.horizontal, 12)
                                    .padding(.vertical, 12)
                            } else {
                                VStack(alignment: .leading, spacing: 2) {
                                    ForEach(Array(results.enumerated()), id: \.element.id) { index, tab in
                                        let highlighted = highlightedIndex == index
                                        let hovered = hoveredTabSearchID == tab.id
                                        let isCurrent = tab.id == selectedTab?.id
                                        let title = tab.title.isEmpty ? "New tab" : tab.title
                                        let showsClose = BrowserChromeMetrics.showsTabSearchCloseButton(
                                            highlighted: highlighted,
                                            selected: isCurrent,
                                            hovered: hovered
                                        )
                                        HStack(spacing: 6) {
                                            Button { commitTabSearchSelection(tab: tab) } label: {
                                                HStack(spacing: 8) {
                                                    tabSearchFavicon(for: tab)
                                                        .frame(width: 15, height: 15)
                                                    VStack(alignment: .leading, spacing: 1) {
                                                        FadingSingleLineText(
                                                            text: title,
                                                            font: .system(size: 13.5, weight: highlighted || isCurrent ? .medium : .regular)
                                                        )
                                                        .foregroundStyle(.primary)
                                                        if let url = tab.url?.absoluteString, !url.isEmpty {
                                                            Text(url)
                                                                .font(.system(size: 11.5))
                                                                .lineLimit(1)
                                                                .truncationMode(.middle)
                                                                .foregroundStyle(.secondary)
                                                        }
                                                    }
                                                    .frame(maxWidth: .infinity, alignment: .leading)
                                                    if isCurrent {
                                                        Circle()
                                                            .fill(Color.accentColor)
                                                            .frame(width: 6, height: 6)
                                                    }
                                                }
                                                .frame(maxWidth: .infinity, alignment: .leading)
                                                .contentShape(Rectangle())
                                            }
                                            .buttonStyle(.plain)
                                            .background {
                                                AddressFieldClickTarget(identifier: "browser-tab-search-result-\(index)") {
                                                    commitTabSearchSelection(tab: tab)
                                                }
                                            }
                                            .accessibilityIdentifier("browser-tab-search-result-\(index)")

                                            if showsClose {
                                                Button { closeTabFromSearch(tab) } label: {
                                                    Image(systemName: "xmark")
                                                        .font(.system(size: 10, weight: .semibold))
                                                        .frame(width: 22, height: 22)
                                                        .contentShape(Rectangle())
                                                }
                                                .buttonStyle(.plain)
                                                .background {
                                                    AddressFieldClickTarget(
                                                        identifier: "browser-tab-search-close-\(index)",
                                                        toolTip: "Close tab"
                                                    ) {
                                                        closeTabFromSearch(tab)
                                                    }
                                                }
                                                .help("Close tab")
                                                .accessibilityLabel("Close " + title)
                                                .accessibilityIdentifier("browser-tab-search-close-\(index)")
                                            }
                                        }
                                        .padding(.horizontal, 10)
                                        .padding(.vertical, 6)
                                        .background(
                                            tabSearchRowFill(highlighted: highlighted, hovered: hovered),
                                            in: RoundedRectangle(cornerRadius: 7, style: .continuous)
                                        )
                                        .contentShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
                                        .onHover { hoveredTabSearchID = $0 ? tab.id : (hoveredTabSearchID == tab.id ? nil : hoveredTabSearchID) }
                                        .contextMenu {
                                            Button("Close Tab") { closeTabFromSearch(tab) }
                                        }
                                        .id(tab.id)
                                    }
                                }
                                .onHover { inside in
                                    if !inside { hoveredTabSearchID = nil }
                                }
                                .padding(6)
                            }
                        }
                        .scrollIndicators(.hidden)
                        .frame(maxHeight: min(320, max(120, geometry.size.height - tabRowHeight - 60)))
                        .onChange(of: highlightedIndex) { _, idx in
                            if let idx, results.indices.contains(idx) {
                                scroll.scrollTo(results[idx].id)
                            }
                        }
                    }
                }
                .frame(width: width)
                .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                .overlay {
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .strokeBorder(Color(nsColor: .separatorColor).opacity(0.75), lineWidth: 1)
                }
                .shadow(color: .black.opacity(colorScheme == .dark ? 0.36 : 0.14), radius: 16, y: 8)
                .padding(.top, tabRowHeight + 4)
                .padding(.trailing, 10)
            }
        }
    }

    @ViewBuilder
    private func tabSearchFavicon(for tab: EmbeddedBrowserTab) -> some View {
        if tab.isFaviconLoading {
            LoadingFavicon()
        } else if let data = tab.favicon, let image = NSImage(data: data) {
            Image(nsImage: image).resizable().scaledToFit()
        } else {
            Image(systemName: tab.requestsMobileSite ? "iphone" : "globe")
                .font(.system(size: 12))
                .foregroundStyle(.secondary)
        }
    }

    private func tabSearchRowFill(highlighted: Bool, hovered: Bool) -> Color {
        if highlighted { return Color.accentColor.opacity(colorScheme == .dark ? 0.28 : 0.16) }
        if hovered { return BrowserChromeMetrics.tabHoverFill(for: colorScheme) }
        return .clear
    }

    private var verticalNewTabButton: some View {
        let scale = BrowserChromeMetrics.tabScale
        let compact = !railExpanded
        return Button { createTab() } label: {
            HStack(spacing: 6 * scale) {
                Image(systemName: "plus")
                    .font(.system(size: 13 * scale, weight: .medium))
                    .frame(width: 14 * scale, height: 14 * scale)
                if !compact {
                    Text("New tab")
                        .font(.system(size: BrowserChromeMetrics.textSize))
                        .lineLimit(1)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            .foregroundStyle(.secondary)
            .padding(.horizontal, compact ? 0 : 8 * scale)
            .frame(width: compact ? BrowserChromeMetrics.verticalTabHeight : BrowserChromeMetrics.tabWidth,
                   height: BrowserChromeMetrics.verticalTabHeight)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .background(
            BrowserChromeMetrics.tabFill(selected: false, hovered: newTabHovered, colorScheme: colorScheme),
            in: RoundedRectangle(cornerRadius: 7 * scale)
        )
        .contentShape(RoundedRectangle(cornerRadius: 7 * scale))
        .onHover { newTabHovered = $0 }
        .onDisappear { newTabHovered = false }
        .contextMenu {
            Button("New Mobile Tab") { createTab(requestsMobileSite: true) }
        }
        .help("New browser tab. Control-click for a mobile tab.")
        .accessibilityLabel("New browser tab")
        .accessibilityIdentifier("browser-new-tab")
    }

    private var browserHeader: some View {
        HStack(spacing: 4) {
            if vertical { navigationBar }
            else if !usesSidebarTabs { tabPicker(includeInlineNewTab: false, stickyNewTab: false) }
            if let openTitlebarAddress, let tab = selectedTab {
                BrowserTitlebarAddressControls(session: session, tab: tab, rowHeight: tabRowHeight, edit: openTitlebarAddress,
                                              allowSiteInfo: { siteControlsAllowed(for: tab.id) })
            }
            if usesSidebarTabs {
                BrowserDownloadsButton(downloads: session.downloads, isInteractionBlocked: isInteractionBlocked)
            }

            if showsNewTabButton && !vertical {
                Button { createTab() } label: {
                    Image(systemName: "plus")
                        .font(.system(size: 17.5, weight: .medium))
                        .frame(width: 26, height: 26)
                        .contentShape(Rectangle())
                }
                .contextMenu {
                    Button("New Mobile Tab") { createTab(requestsMobileSite: true) }
                }
                .help("New browser tab. Control-click for a mobile tab.")
                .accessibilityLabel("New browser tab")
                .accessibilityIdentifier("browser-new-tab")
            }
            if !usesSidebarTabs && !vertical && !visibleTabs.isEmpty {
                Button { openTabSearch() } label: {
                    Image(systemName: "magnifyingglass")
                        .font(.system(size: 14, weight: .medium))
                        .frame(width: 26, height: 26)
                        .contentShape(Rectangle())
                }
                .help("Search browser tabs (⇧⌘L)")
                .accessibilityLabel("Search browser tabs")
                .accessibilityIdentifier("browser-tab-search-button")
            }
        }
        .buttonStyle(.plain)
        .padding(.horizontal, 9)
        .padding(.leading, titlebarLeadingInset)
        // The globe is a native accessory at the trailing edge of this row.
        .padding(.trailing, titlebarTrailingInset)
        .frame(height: tabRowHeight)
    }

    private var visibleTabs: [EmbeddedBrowserTab] {
        guard let workspace else { return session.workspaceBrowserTabs }
        return workspace.state.workspaceWindows.withWindow(workspace.tabs) { workspace.state.windowBrowserTabs }
    }

    private func tabPicker(includeInlineNewTab: Bool, stickyNewTab: Bool) -> some View {
        ScrollViewReader { scroll in
            ScrollView(vertical ? .vertical : .horizontal) {
                let layout = vertical
                    ? AnyLayout(VStackLayout(spacing: BrowserChromeMetrics.tabSpacing))
                    : AnyLayout(HStackLayout(spacing: BrowserChromeMetrics.tabSpacing))
                layout {
                    if vertical {
                        verticalSearchButton
                    }
                    ForEach(visibleTabs) { tab in
                        let ref = WorkspaceTabID.browser(tab.workspaceID)
                        let pinned = workspace?.tabs.pinnedTabs.contains(ref) == true
                        EmbeddedBrowserTabButton(
                            tab: tab,
                            selected: tab.id == selectedTab?.id,
                            compact: vertical && !railExpanded,
                            vertical: vertical,
                            pinned: pinned,
                            isKimiProfile: session.isKimiProfileTab(tab.id),
                            onSelect: { session.selectTab(tab.id, focusPage: true) },
                            onClose: { onCloseTab(.browser(tab.workspaceID)) }
                        )
                        .contextMenu {
                            if let workspace {
                                Button(pinned ? "Unpin Tab" : (tab.pinIsTemporary ? "Pin Tab for This Session" : "Pin Tab")) {
                                    workspace.state.workspaceWindows.withWindow(workspace.tabs) {
                                        workspace.state.setWorkspaceTabPinned(ref, pinned: !pinned)
                                    }
                                }
                                if workspace.tabs.spacesEnabled && workspace.tabs.spaces.count > 1 {
                                    Menu("Move to Space") {
                                        ForEach(workspace.tabs.spaces.filter { $0.id != workspace.tabs.activeSpace.id }) { space in
                                            Button(space.name) {
                                                workspace.state.workspaceWindows.withWindow(workspace.tabs) {
                                                    workspace.state.moveTab(ref, toSpace: space.id)
                                                }
                                            }
                                        }
                                    }
                                }
                            }
                            if vertical { Button("Close Tab") { onCloseTab(ref) } }
                        }
                        .background {
                            if let workspace {
                                BrowserTabDropAnchor(hosting: workspace.state.windowHosting, tabs: workspace.tabs, tab: ref, vertical: vertical)
                                    .allowsHitTesting(false)
                            }
                        }
                        .simultaneousGesture(DragGesture(minimumDistance: 5).onChanged { _ in
                            if let workspace { workspace.state.windowHosting.beginBrowserTabDrag(ref, from: workspace.tabs) }
                        })
                        .id(tab.id)
                    }
                    if includeInlineNewTab {
                        verticalNewTabButton
                    }
                }
                .padding(.vertical, vertical ? BrowserChromeMetrics.railInset : 0)
            }
            .scrollIndicators(.hidden)
            .onChange(of: selectedTab?.id) { _, id in
                if let id { scroll.scrollTo(id, anchor: vertical ? nil : .trailing) }
            }
            .onChange(of: visibleTabs.map(\.id)) { _, _ in
                if let id = selectedTab?.id { scroll.scrollTo(id, anchor: vertical ? nil : .trailing) }
            }
            .onChange(of: stickyNewTab) { _, _ in
                if vertical, let id = selectedTab?.id { scroll.scrollTo(id) }
            }
            .onAppear {
                if let id = selectedTab?.id { scroll.scrollTo(id, anchor: vertical ? nil : .trailing) }
            }
        }
    }

    @ViewBuilder private var navigationBar: some View {
        #if KOLMOGOR_CHATGPT_BROWSER
        if let phone = selectedTab?.phoneVerification {
            PhoneVerificationOrigin(browser: phone)
        } else if let tab = selectedTab, tab.isChatGPTWorkspace {
            ChatGPTWorkspaceControls(browser: tab.chatGPTBrowser).disabled(isInteractionBlocked)
        } else {
            webKitNavigationBar
        }
        #else
        webKitNavigationBar
        #endif
    }

    private var webKitNavigationBar: some View {
        HStack(spacing: 9) {
            BrowserHistoryButtons(session: session, selectedTab: selectedTab, scale: BrowserChromeMetrics.topBarScale)

            HStack(spacing: 8) {
                HStack(spacing: 8) {
                    if let tab = selectedTab, !isInteractionBlocked {
                        BrowserSiteButton(session: session, tab: tab, hovered: addressHovered, allowed: { siteControlsAllowed(for: tab.id) })
                            .id(tab.documentID)
                            .opacity(addressFocused ? 0 : 1)
                            .disabled(addressFocused)
                            .accessibilityHidden(addressFocused)
                    }
                    EmbeddedBrowserAddressField(
                        text: $address,
                        isFocused: $addressFocused,
                        focusRequest: addressFocusRequest,
                        protectOnFocusRequest: addressFocusProtectsPage,
                        blurRequest: addressBlurRequest,
                        placeholder: "Search or enter a website address",
                        typedPrefix: addressTypedQuery,
                        inlineCompletion: inlineAddressCompletion,
                        selectedCompletion: {
                            let items = visibleAddressSuggestions
                            guard let index = selectedSuggestionIndex, items.indices.contains(index) else { return nil }
                            return items[index].url.absoluteString
                        },
                        protectFocus: { field, active in
                            if let id = selectedTab?.id {
                                session.protectCommandField(field, on: id, active: active)
                            }
                        },
                        onUserEdit: { value, isDeletion in
                            addressRevision &+= 1
                            hoveredSuggestionURL = nil
                            acceptedChoice = nil
                            acceptedAddressInput = nil
                            addressEdited = true
                            selectedSuggestionIndex = nil
                            suppressInlineAutofill = isDeletion
                            addressTypedQuery = value
                        },
                        onAcceptInlineCompletion: { accepted in
                            let match = inlineAddressCompletionMatch
                            acceptedChoice = nil
                            let items = visibleAddressSuggestions
                            if let i = selectedSuggestionIndex, items.indices.contains(i), items[i].url.absoluteString == accepted {
                                acceptedChoice = .init(addressTypedQuery, picking: items[i])
                            }
                            acceptedAddressInput = match?.completed == accepted ? match?.navigationText : accepted
                            addressEdited = true
                            selectedSuggestionIndex = nil
                            suppressInlineAutofill = true
                            addressTypedQuery = accepted
                            address = accepted
                        },
                        onMoveSelection: moveSuggestionSelection,
                        onSubmit: submitAddress,
                        onCancel: { blurAddress(focusPage: true) }
                    )
                    .frame(maxHeight: .infinity)
                    .background {
                        AddressFieldClickTarget {
                            focusAddressAndSelectAll(protectPage: false)
                        }
                    }
                }
                .frame(maxHeight: .infinity)
                let hasSavedLogins = !(selectedTab?.savedLoginAccounts.isEmpty ?? true)
                let hasPendingSave = selectedTab != nil && session.pendingLoginSave?.tabID == selectedTab?.id
                let showsLoginKey = !addressFocused && !usesSidebarTabs && (hasSavedLogins || hasPendingSave)
                let loginKeyActive = hasPendingSave || (selectedTab != nil && session.autofillPromptTabID == selectedTab?.id)
                ZStack {
                    Button { submitAddress(address) } label: {
                        Image(systemName: "arrow.right")
                            .font(.system(size: 14.5))
                    }
                        .disabled(!addressFocused || address.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                        .opacity(addressFocused ? 1 : 0)
                        .allowsHitTesting(addressFocused)
                        .accessibilityHidden(!addressFocused)
                        .help("Go to address")
                        .accessibilityLabel("Go to address")
                    Button {
                        guard let tabID = selectedTab?.id else { return }
                        if hasPendingSave {
                            // Keep save popover visible when clicking the active key badge.
                        } else if session.autofillPromptTabID == tabID {
                            session.dismissAutofillPrompt(for: tabID, suppressForDocument: false)
                        } else {
                            autofillError = nil
                            session.requestAutofillPrompt(for: tabID)
                        }
                    } label: {
                        Image(systemName: "key.fill")
                            .font(.system(size: 13.5, weight: .medium))
                            .foregroundStyle(loginKeyActive ? Color.accentColor : Color.secondary)
                    }
                        .opacity(showsLoginKey ? 1 : 0)
                        .allowsHitTesting(showsLoginKey)
                        .accessibilityHidden(!showsLoginKey)
                        .help(hasPendingSave ? "Save login for this site" : "Autofill saved login")
                        .accessibilityLabel(hasPendingSave ? "Save login for this site" : "Autofill saved login")
                        .accessibilityIdentifier("browser-login-key")
                }
                .frame(width: 22, height: 22)
            }
            .padding(.horizontal, 13)
            .frame(height: BrowserChromeMetrics.addressHeight)
            .background(.primary.opacity(0.055), in: Capsule())
            .onHover { addressHovered = $0 }
            .overlay { Capsule().strokeBorder(Color.secondary.opacity(addressFocused ? 0.7 : 0), lineWidth: 1.5).allowsHitTesting(false) }
            .anchorPreference(key: InlineBrowserAddressBounds.self, value: .bounds) { $0 }

            BrowserDownloadsButton(downloads: session.downloads, isInteractionBlocked: isInteractionBlocked)
        }
        .buttonStyle(.borderless)
    }

    @ViewBuilder
    private func anchoredAddressDropdown(at anchor: Anchor<CGRect>?) -> some View {
        let items = visibleAddressSuggestions
        let active = addressFocused && !isInteractionBlocked && !usesSidebarTabs
        let showsDropdown = active && acceptedAddressInput == nil && !items.isEmpty
        let pendingSave = (!active && !tabSearchActive && !isInteractionBlocked && !usesSidebarTabs
            && session.pendingLoginSave?.tabID == selectedTab?.id) ? session.pendingLoginSave : nil
        let autofillTab = (!active && !tabSearchActive && !isInteractionBlocked && !usesSidebarTabs && pendingSave == nil
            && session.autofillPromptTabID == selectedTab?.id) ? selectedTab : nil
        let showsAutofill = autofillTab.map { !$0.savedLoginAccounts.isEmpty } == true
        if let anchor {
            GeometryReader { geometry in
                let rect = geometry[anchor]
                let maxAvailableWidth = max(200, geometry.size.width - 16)
                let dropdownWidth = min(max(rect.width, min(320, maxAvailableWidth)), maxAvailableWidth)
                let dropdownX = min(max(8, rect.minX), max(8, geometry.size.width - dropdownWidth - 8))
                let railReservedWidth: CGFloat = vertical
                    ? (railPinnedExpanded ? BrowserChromeMetrics.expandedRailWidth : BrowserChromeMetrics.railWidth)
                    : 0
                let loginPopoverWidth = min(310, max(240, geometry.size.width - railReservedWidth - 16))
                let loginPopoverX = max(8, min(rect.maxX - loginPopoverWidth, geometry.size.width - railReservedWidth - loginPopoverWidth - 8))
                ZStack(alignment: .topLeading) {
                    if active && addressFocusProtectsPage {
                        Color.clear
                            .contentShape(Rectangle())
                            .frame(width: max(0, geometry.size.width - railReservedWidth),
                                   height: max(0, geometry.size.height - rect.maxY))
                            .offset(y: rect.maxY)
                            .onTapGesture { blurAddress(focusPage: true) }
                    }
                    if showsDropdown {
                        addressSuggestionsDropdown(items: items, width: dropdownWidth)
                            .offset(x: dropdownX, y: rect.maxY + 4)
                            .transition(
                                .opacity
                                    .combined(with: .scale(scale: 0.985, anchor: .top))
                                    .combined(with: .offset(y: -4))
                            )
                    } else if let pendingSave {
                        saveLoginPopover(pendingSave, width: loginPopoverWidth)
                            .offset(x: loginPopoverX, y: rect.maxY + 4)
                            .transition(
                                .opacity
                                    .combined(with: .scale(scale: 0.985, anchor: .top))
                                    .combined(with: .offset(y: -4))
                            )
                    } else if showsAutofill, let autofillTab {
                        autofillLoginPopover(for: autofillTab, width: loginPopoverWidth)
                            .offset(x: loginPopoverX, y: rect.maxY + 4)
                            .transition(
                                .opacity
                                    .combined(with: .scale(scale: 0.985, anchor: .top))
                                    .combined(with: .offset(y: -4))
                            )
                    }
                }
                .animation(reduceMotion ? nil : .spring(response: 0.22, dampingFraction: 0.88), value: showsDropdown)
                .animation(reduceMotion ? nil : .spring(response: 0.22, dampingFraction: 0.88), value: pendingSave?.id)
                .animation(reduceMotion ? nil : .spring(response: 0.22, dampingFraction: 0.88), value: showsAutofill)
            }
        }
    }

    private func autofillLoginPopover(for tab: EmbeddedBrowserTab, width: CGFloat) -> some View {
        let host = tab.savedLoginOrigin.map(BrowserSavedLogins.displayHost(for:)) ?? (tab.url?.host ?? "this site")
        return VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Image(systemName: "key.fill")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(Color.accentColor)
                Text("Autofill · \(host)")
                    .font(.system(size: 12.5, weight: .semibold))
                    .lineLimit(1)
                Spacer(minLength: 4)
                Button {
                    session.dismissAutofillPrompt(for: tab.id, suppressForDocument: true)
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 10.5, weight: .semibold))
                        .foregroundStyle(.secondary)
                        .frame(width: 20, height: 20)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Dismiss autofill")
                .accessibilityIdentifier("browser-autofill-dismiss")
            }
            .padding(.horizontal, 6)
            .padding(.top, 2)

            VStack(alignment: .leading, spacing: 2) {
                ForEach(Array(tab.savedLoginAccounts.enumerated()), id: \.offset) { index, account in
                    let hovered = hoveredAutofillAccount == account
                    Button {
                        autofillError = nil
                        Task { @MainActor in
                            if let error = await session.fillSavedLogin(account: account, in: tab.id) {
                                autofillError = error
                            }
                        }
                    } label: {
                        HStack(spacing: 8) {
                            Image(systemName: "person.circle.fill")
                                .font(.system(size: 16))
                                .foregroundStyle(.secondary)
                            VStack(alignment: .leading, spacing: 1) {
                                Text(account.isEmpty ? "(No username)" : account)
                                    .font(.system(size: 13, weight: .medium))
                                    .lineLimit(1)
                                    .foregroundStyle(.primary)
                                Text("••••••••")
                                    .font(.system(size: 11))
                                    .foregroundStyle(.secondary)
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                            Text("Fill")
                                .font(.system(size: 11.5, weight: .medium))
                                .foregroundStyle(Color.accentColor)
                        }
                        .padding(.horizontal, 8)
                        .padding(.vertical, 6)
                        .background(
                            hovered ? BrowserChromeMetrics.tabHoverFill(for: colorScheme) : Color.clear,
                            in: RoundedRectangle(cornerRadius: 7, style: .continuous)
                        )
                        .contentShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
                    }
                    .buttonStyle(.plain)
                    .onHover { hoveredAutofillAccount = $0 ? account : (hoveredAutofillAccount == account ? nil : hoveredAutofillAccount) }
                    .accessibilityIdentifier("browser-autofill-account-\(index)")
                }
            }

            if let autofillError {
                Text(autofillError)
                    .font(.system(size: 11.5))
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 8)
                    .padding(.bottom, 2)
            }
        }
        .padding(8)
        .frame(width: width, alignment: .leading)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(Color(nsColor: .separatorColor).opacity(0.75), lineWidth: 1)
        }
        .shadow(color: .black.opacity(colorScheme == .dark ? 0.36 : 0.14), radius: 16, y: 8)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("browser-autofill-popover")
    }

    private func saveLoginPopover(_ pending: EmbeddedBrowserSession.PendingLoginSave, width: CGFloat) -> some View {
        let host = BrowserSavedLogins.displayHost(for: pending.origin)
        let title = pending.isUpdate ? "Update password for \(host)?" : "Save login for \(host)?"
        return VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 6) {
                Image(systemName: "key.fill")
                    .font(.system(size: 12.5, weight: .semibold))
                    .foregroundStyle(Color.accentColor)
                Text(title)
                    .font(.system(size: 13, weight: .semibold))
                    .lineLimit(1)
                Spacer(minLength: 4)
                Button {
                    session.dismissPendingLoginSave()
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 10.5, weight: .semibold))
                        .foregroundStyle(.secondary)
                        .frame(width: 20, height: 20)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Close save login prompt")
            }

            VStack(alignment: .leading, spacing: 6) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Username")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(.secondary)
                    TextField("Username or email", text: $saveLoginUsername)
                        .textFieldStyle(.roundedBorder)
                        .font(.system(size: 12.5))
                        .accessibilityIdentifier("browser-save-login-username")
                }

                VStack(alignment: .leading, spacing: 2) {
                    Text("Password")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(.secondary)
                    HStack(spacing: 6) {
                        Text(saveLoginRevealPassword ? pending.password : String(repeating: "•", count: min(max(8, pending.password.count), 16)))
                            .font(.system(size: 12.5, design: saveLoginRevealPassword ? .monospaced : .default))
                            .lineLimit(1)
                            .truncationMode(.tail)
                            .frame(maxWidth: .infinity, alignment: .leading)
                        Button {
                            saveLoginRevealPassword.toggle()
                        } label: {
                            Image(systemName: saveLoginRevealPassword ? "eye.slash" : "eye")
                                .font(.system(size: 12))
                                .foregroundStyle(.secondary)
                                .frame(width: 20, height: 20)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel(saveLoginRevealPassword ? "Hide password" : "Show password")
                    }
                    .padding(.horizontal, 8)
                    .padding(.vertical, 5)
                    .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                }
            }

            if let saveLoginError {
                Text(saveLoginError)
                    .font(.system(size: 11.5))
                    .foregroundStyle(.red)
            }

            HStack(spacing: 8) {
                if !pending.isUpdate {
                    Button("Never") {
                        session.neverSavePendingLoginOrigin()
                    }
                    .buttonStyle(.plain)
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                    .help("Never ask to save logins for \(host)")
                    .accessibilityIdentifier("browser-save-login-never")
                }
                Spacer(minLength: 4)
                Button("Not Now") {
                    session.dismissPendingLoginSave()
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .accessibilityIdentifier("browser-save-login-dismiss")

                Button(pending.isUpdate ? "Update" : "Save") {
                    if let error = session.savePendingLogin(username: saveLoginUsername) {
                        saveLoginError = error
                    }
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
                .accessibilityIdentifier("browser-save-login-confirm")
            }
        }
        .padding(12)
        .frame(width: width, alignment: .leading)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(Color(nsColor: .separatorColor).opacity(0.75), lineWidth: 1)
        }
        .shadow(color: .black.opacity(colorScheme == .dark ? 0.36 : 0.14), radius: 16, y: 8)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("browser-save-login-popover")
    }

    private func addressSuggestionsDropdown(items: [ChromeProfileLibrary.Suggestion], width: CGFloat) -> some View {
        let inlineURL = inlineAddressCompletionMatch?.suggestion.url
        return VStack(alignment: .leading, spacing: 2) {
            ForEach(Array(items.enumerated()), id: \.element.id) { index, suggestion in
                let selected = selectedSuggestionIndex == index
                let isInlineTarget = selectedSuggestionIndex == nil && inlineURL == suggestion.url
                let hovered = hoveredSuggestionURL == suggestion.url
                HStack(spacing: 8) {
                    Button { chooseAddress(suggestion) } label: {
                        HStack(spacing: 8) {
                            cachedSiteIcon(for: suggestion, size: 15)
                            VStack(alignment: .leading, spacing: 1) {
                                Text(suggestion.displayTitle(for: addressTypedQuery))
                                    .font(.system(size: 12.5, weight: (selected || isInlineTarget) ? .medium : .regular))
                                    .lineLimit(1)
                                if let host = suggestion.url.host, host != suggestion.title {
                                    Text(displaySubtitle(for: suggestion.url))
                                        .font(.system(size: 11))
                                        .foregroundStyle(.secondary)
                                        .lineLimit(1)
                                }
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                            if isInlineTarget {
                                Text("Tab")
                                    .font(.system(size: 10, weight: .medium))
                                    .foregroundStyle(.secondary)
                                    .padding(.horizontal, 5)
                                    .padding(.vertical, 2)
                                    .background(Color.primary.opacity(0.07), in: RoundedRectangle(cornerRadius: 4))
                            } else if selected {
                                Image(systemName: "return")
                                    .font(.system(size: 10.5, weight: .medium))
                                    .foregroundStyle(.secondary)
                            }
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .background {
                        AddressFieldClickTarget {
                            navigate(to: suggestion.url)
                        }
                    }
                    .contextMenu {
                        if let prefix = suggestion.preferredPrefix {
                            Button("Forget preference") {
                                selectedSuggestionIndex = nil
                                hoveredSuggestionURL = nil
                                suppressInlineAutofill = true
                                addressSuggestions = .init()
                                address = addressTypedQuery
                                Task {
                                    await session.historyLibrary?.forgetFromAddressBar(prefix)
                                    addressRevision &+= 1
                                }
                            }
                        }
                    }
                    .accessibilityLabel(suggestion.label(for: addressTypedQuery))
                    .accessibilityAddTraits((selected || isInlineTarget) ? .isSelected : [])
                    if !suggestion.bookmark, hovered || selected {
                        Button { removeHistoryEntry(suggestion.url) } label: {
                            Image(systemName: "xmark")
                                .font(.system(size: 10, weight: .semibold))
                                .foregroundStyle(.secondary)
                                .frame(width: 20, height: 20)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .background {
                            AddressFieldClickTarget {
                                removeHistoryEntry(suggestion.url)
                            }
                        }
                        .help("Remove from history")
                        .accessibilityLabel("Remove \(suggestion.title) from history")
                    }
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .background(
                    isInlineTarget
                        ? Color.accentColor.opacity(colorScheme == .dark ? 0.20 : 0.12)
                        : BrowserChromeMetrics.tabFill(selected: selected, hovered: hovered, colorScheme: colorScheme),
                    in: RoundedRectangle(cornerRadius: 7)
                )
                .onHover { inside in
                    if inside { hoveredSuggestionURL = suggestion.url }
                    else if hoveredSuggestionURL == suggestion.url { hoveredSuggestionURL = nil }
                }
            }
            if addressEdited, !addressTypedQuery.isEmpty,
               let search = try? EmbeddedBrowserURLPolicy.searchURL(for: addressTypedQuery) {
                Button { navigate(to: search) } label: {
                    Label("Search Google for “\(addressTypedQuery)”", systemImage: "magnifyingglass")
                        .lineLimit(1).padding(8).frame(maxWidth: .infinity, alignment: .leading)
                }.buttonStyle(.plain)
            }
        }
        .padding(6)
        .frame(width: width, alignment: .leading)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 11, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 11, style: .continuous)
                .strokeBorder(Color(nsColor: .separatorColor).opacity(0.6), lineWidth: 1)
                .allowsHitTesting(false)
        }
        .shadow(color: .black.opacity(0.16), radius: 14, y: 6)
        .accessibilityIdentifier("browser-address-suggestions")
    }

    @ViewBuilder
    private func cachedSiteIcon(for suggestion: ChromeProfileLibrary.Suggestion, size: CGFloat) -> some View {
        if let data = session.cachedFavicon(for: suggestion.url), let image = NSImage(data: data) {
            Image(nsImage: image)
                .resizable()
                .scaledToFit()
                .frame(width: size, height: size)
                .clipShape(RoundedRectangle(cornerRadius: 3))
        } else {
            Image(systemName: suggestion.bookmark ? "bookmark" : "globe")
                .font(.system(size: size * 0.8))
                .foregroundStyle(.secondary)
                .frame(width: size, height: size)
        }
    }

    private func displaySubtitle(for url: URL) -> String {
        let raw = url.absoluteString
        if raw.lowercased().hasPrefix("https://") { return String(raw.dropFirst(8)) }
        if raw.lowercased().hasPrefix("http://") { return String(raw.dropFirst(7)) }
        return raw
    }

    private func topSiteLabel(for site: ChromeProfileLibrary.Suggestion) -> String {
        let title = site.title.trimmingCharacters(in: .whitespacesAndNewlines)
        if !title.isEmpty, title != site.url.absoluteString { return title }
        let host = site.url.host ?? site.url.absoluteString
        return host.lowercased().hasPrefix("www.") ? String(host.dropFirst(4)) : host
    }

    private func emptyPage(hasTab: Bool) -> some View {
        VStack(spacing: 14) {
            VStack(spacing: 10) {
                Image(systemName: "globe").font(.system(size: 32, weight: .light))
                    .foregroundStyle(.secondary)
                Text(hasTab ? (selectedTab?.requestsMobileSite == true ? "New mobile tab" : "New tab") : "Your browser, inside Kolmogor")
                    .font(.headline)
                Text("Search or enter a website address to get started.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                if !hasTab {
                    Button("New browser tab") { createTab() }
                        .buttonStyle(.bordered)
                        .padding(.top, 4)
                }
            }
            if !topSites.isEmpty {
                VStack(alignment: .leading, spacing: 10) {
                    Text("Frequently Visited")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(.secondary)
                    LazyVGrid(columns: Array(repeating: GridItem(.flexible(minimum: 72, maximum: 112), spacing: 10), count: min(4, max(1, topSites.count))), spacing: 10) {
                        ForEach(Array(topSites.enumerated()), id: \.element.id) { index, site in
                            Button { navigate(to: site.url) } label: {
                                VStack(spacing: 6) {
                                    ZStack {
                                        RoundedRectangle(cornerRadius: 10)
                                            .fill(BrowserChromeMetrics.tabHoverFill(for: colorScheme))
                                            .frame(width: 40, height: 40)
                                        cachedSiteIcon(for: site, size: 20)
                                    }
                                    Text(topSiteLabel(for: site))
                                        .font(.system(size: 11))
                                        .foregroundStyle(.primary)
                                        .lineLimit(1)
                                }
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 6)
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .help(site.url.absoluteString)
                            .accessibilityIdentifier("browser-top-site-\(index)")
                            .contextMenu {
                                if !site.bookmark {
                                    Button("Remove from Frequently Visited") {
                                        removeHistoryEntry(site.url)
                                    }
                                }
                            }
                        }
                    }
                }
                .frame(maxWidth: 420)
                .padding(.top, 8)
                .accessibilityIdentifier("browser-top-sites")
            }
        }
        .padding(24)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color(nsColor: .textBackgroundColor))
    }

    private func siteControlsAllowed(for tabID: UUID) -> Bool {
        !isInteractionBlocked && selectedTab?.id == tabID && workspace?.state.approvalGateBlocksInteraction != true
            && workspace?.tabs.presentedSheet == nil && workspace?.tabs.isClosed != true
    }

    private func clearAddressSuggestions() {
        acceptedChoice = nil
        addressRevision &+= 1
        acceptedAddressInput = nil
        addressEdited = false
        addressTypedQuery = ""
        suppressInlineAutofill = false
        addressSuggestions = .init()
        selectedSuggestionIndex = nil
        hoveredSuggestionURL = nil
    }

    private func moveSuggestionSelection(_ delta: Int) -> Bool {
        acceptedChoice = nil
        acceptedAddressInput = nil
        let items = visibleAddressSuggestions
        let count = items.count
        guard count > 0 else { return false }
        if let current = selectedSuggestionIndex {
            let next = current + delta
            selectedSuggestionIndex = (0..<count).contains(next) ? next : nil
        } else {
            selectedSuggestionIndex = delta > 0 ? 0 : count - 1
        }
        if let selected = selectedSuggestionIndex, items.indices.contains(selected) {
            address = items[selected].url.absoluteString
        } else {
            address = addressEdited ? addressTypedQuery : (selectedTab?.url?.absoluteString ?? "")
        }
        return true
    }

    private func removeHistoryEntry(_ url: URL) {
        addressSuggestions.entries.removeAll { $0.url == url }
        recentHistory.removeAll { $0.url == url }
        topSites.removeAll { $0.url == url }
        addressRevision &+= 1
        selectedSuggestionIndex = nil
        hoveredSuggestionURL = nil
        address = addressTypedQuery
        suppressInlineAutofill = true
        guard let library = session.historyLibrary else { return }
        Task { @MainActor in
            await Task.detached(priority: .utility) {
                try? library.remove(url: url)
            }.value
            addressRevision &+= 1
            topSitesRevision &+= 1
        }
    }

    private func openTabSearch() {
        guard !isInteractionBlocked, !usesSidebarTabs, !visibleTabs.isEmpty else { return }
        if addressFocused { blurAddress(focusPage: false) }
        if !tabSearchActive {
            tabSearchQuery = ""
            selectedTabSearchIndex = 0
            hoveredTabSearchID = nil
            closingTabSearchTabID = nil
            tabSearchActive = true
        }
        tabSearchFocusRequest &+= 1
    }

    private func closeTabSearch(focusPage: Bool = false) {
        guard tabSearchActive || !tabSearchQuery.isEmpty else { return }
        tabSearchActive = false
        tabSearchQuery = ""
        selectedTabSearchIndex = 0
        hoveredTabSearchID = nil
        closingTabSearchTabID = nil
        if focusPage, let id = selectedTab?.id {
            session.focusPageAfterEditing(id)
        }
    }

    private func closeTabFromSearch(_ tab: EmbeddedBrowserTab) {
        guard !isInteractionBlocked,
              visibleTabs.contains(where: { $0.id == tab.id }) else { return }
        let resultsBefore = tabSearchResults
        let closedResultIndex = resultsBefore.firstIndex(where: { $0.id == tab.id })
        let wasHovered = hoveredTabSearchID == tab.id
        let remainingTabs = visibleTabs.count - 1
        let closingSelectedTab = tab.id == selectedTab?.id
        if closingSelectedTab && remainingTabs > 0 {
            closingTabSearchTabID = tab.id
        } else {
            closingTabSearchTabID = nil
        }

        onCloseTab(.browser(tab.workspaceID))

        if selectedTab?.id == tab.id {
            closingTabSearchTabID = nil
        }
        if visibleTabs.isEmpty {
            closingTabSearchTabID = nil
            closeTabSearch(focusPage: false)
            return
        }
        let resultsAfter = tabSearchResults
        if wasHovered {
            if let closedResultIndex, resultsAfter.indices.contains(closedResultIndex) {
                hoveredTabSearchID = resultsAfter[closedResultIndex].id
            } else {
                hoveredTabSearchID = nil
            }
        }
        if resultsAfter.isEmpty {
            selectedTabSearchIndex = 0
        } else if let closedResultIndex, closedResultIndex < selectedTabSearchIndex {
            selectedTabSearchIndex = max(0, selectedTabSearchIndex - 1)
        } else {
            selectedTabSearchIndex = min(max(0, selectedTabSearchIndex), resultsAfter.count - 1)
        }
    }

    private func moveTabSearchSelection(_ delta: Int) {
        let count = tabSearchResults.count
        guard count > 0 else { return }
        let current = min(max(0, selectedTabSearchIndex), count - 1)
        selectedTabSearchIndex = (current + delta + count) % count
    }

    private func commitTabSearchSelection(tab explicit: EmbeddedBrowserTab? = nil) {
        let target: EmbeddedBrowserTab?
        if let explicit {
            target = explicit
        } else {
            let results = tabSearchResults
            let index = min(max(0, selectedTabSearchIndex), max(0, results.count - 1))
            target = results.indices.contains(index) ? results[index] : nil
        }
        guard let target else { return }
        closeTabSearch(focusPage: false)
        session.selectTab(target.id, focusPage: true)
    }

    private func focusAddressFromCommand() {
        focusAddressAndSelectAll(protectPage: true)
    }

    private func focusAddressAndSelectAll(protectPage: Bool = false) {
        guard !isInteractionBlocked else { return }
        if protectPage { addressFocusProtectsPage = true }
        addressFocusRequest &+= 1
    }

    private func blurAddress(focusPage: Bool = false) {
        let shouldRestorePage = focusPage || addressFocusProtectsPage
        addressFocusProtectsPage = false
        addressBlurRequest &+= 1
        addressFocused = false
        clearAddressSuggestions()
        if shouldRestorePage, let id = selectedTab?.id {
            session.focusPageAfterEditing(id)
        }
    }

    private func synchronizeAddress() {
        guard !addressFocused else { return }
        // WebKit may not publish the provisional URL immediately. Keep the
        // explicitly submitted address visible until that observation arrives.
        guard selectedTab?.isLoading != true || selectedTab?.url != nil else { return }
        address = selectedTab?.url?.absoluteString ?? ""
    }

    private func createTab(requestsMobileSite: Bool = false) {
        guard !isInteractionBlocked else { return }
        do {
            _ = try session.createTab(url: EmbeddedBrowserURLPolicy.newTabURL, requestsMobileSite: requestsMobileSite)
            addressError = nil
            address = EmbeddedBrowserURLPolicy.newTabURL.absoluteString
            // Only an explicit human new-tab action changes editor focus.
            addressFocusProtectsPage = true
            addressFocusRequest &+= 1
        } catch { addressError = error.localizedDescription }
    }

    private func submitAddress(_ rawInput: String) {
        guard !isInteractionBlocked else { return }
        if let index = selectedSuggestionIndex, visibleAddressSuggestions.indices.contains(index) {
            chooseAddress(visibleAddressSuggestions[index])
            return
        }
        let input: String
        if let match = inlineAddressCompletionMatch, rawInput == match.completed {
            input = match.navigationText
        } else {
            input = rawInput == addressTypedQuery ? acceptedAddressInput ?? rawInput : rawInput
        }
        do {
            let url = try EmbeddedBrowserURLPolicy.normalize(input)
            navigate(to: url, choice: rawInput == addressTypedQuery ? acceptedChoice : nil)
        } catch { addressError = error.localizedDescription }
    }

    private func chooseAddress(_ row: ChromeProfileLibrary.Suggestion) {
        navigate(to: row.url, choice: .init(addressTypedQuery, picking: row))
    }

    private func navigate(to url: URL, choice: ChromeProfileLibrary.AddressChoice? = nil) {
        guard !isInteractionBlocked else { return }
        do {
            if let id = selectedTab?.id {
                try session.navigate(tabID: id, to: url, fromAddressBar: true, choice: choice)
            } else {
                let id = try session.createTab(url: nil)
                try session.navigate(tabID: id, to: url, fromAddressBar: true, choice: choice)
            }
            addressError = nil
            address = url.absoluteString
            blurAddress(focusPage: true)
        } catch { addressError = error.localizedDescription }
    }
}

@MainActor
func tabIconAsset(_ name: String, fallback: String) -> Image {
    guard let url = WebUIResourceLocator.indexURL?.deletingLastPathComponent().appendingPathComponent("icons/\(name).svg"),
          let image = NSImage(contentsOf: url) else { return Image(systemName: fallback) }
    return Image(nsImage: image)
}

private struct LoadingFavicon: View {
    private static let icon = tabIconAsset("favicon-loading", fallback: "circle.dashed")
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var visible = false

    var body: some View {
        let rotate = visible && !reduceMotion
        Self.icon.renderingMode(.template).resizable().foregroundStyle(.secondary)
            .rotationEffect(.degrees(rotate ? 360 : 0))
            .animation(rotate ? .linear(duration: 1).repeatForever(autoreverses: false) : nil, value: rotate)
            .onAppear { visible = true }
            .accessibilityHidden(true)
    }
}

/// Single-line text that stays crisp when it fits and clips with a smooth
/// trailing alpha fade instead of an ellipsis when it overflows.
@MainActor
struct FadingSingleLineText: View {
    let text: String
    let font: Font
    var fadeWidth: CGFloat = BrowserChromeMetrics.tabTitleFadeWidth

    var body: some View {
        ViewThatFits(in: .horizontal) {
            Text(text)
                .font(font)
                .lineLimit(1)
                .fixedSize(horizontal: true, vertical: false)
            fadingBody
        }
        .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
    }

    private var fadingBody: some View {
        Text(text)
            .font(font)
            .lineLimit(1)
            .hidden()
            .accessibilityHidden(true)
            .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
            .overlay(alignment: .leading) {
                Text(text)
                    .font(font)
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
            }
            .clipped()
            .mask {
                GeometryReader { proxy in
                    let fade = min(fadeWidth, proxy.size.width)
                    HStack(spacing: 0) {
                        Color.black
                        LinearGradient(
                            colors: [.black, .clear],
                            startPoint: .leading,
                            endPoint: .trailing
                        )
                        .frame(width: fade)
                    }
                }
            }
    }
}

@MainActor
private struct EmbeddedBrowserTabButton: View {
    let tab: EmbeddedBrowserTab
    let selected: Bool
    let compact: Bool
    let vertical: Bool
    let pinned: Bool
    let isKimiProfile: Bool
    let onSelect: () -> Void
    let onClose: () -> Void

    private var pageTitle: String { tab.title.isEmpty ? "New tab" : tab.title }
    private var displayTitle: String { isKimiProfile ? "Kimi sign-in" : pageTitle }
    private var tabIcon: String {
        if tab.requestsMobileSite { return "iphone" }
        return isKimiProfile ? "person.crop.circle" : "globe"
    }
    private var tabDescription: String {
        if tab.requestsMobileSite { return "Mobile tab, " + pageTitle }
        return isKimiProfile ? "Kimi sign-in, " + pageTitle : pageTitle
    }

    private var tabHeight: CGFloat { vertical ? BrowserChromeMetrics.verticalTabHeight : BrowserChromeMetrics.addressHeight }
    private var tabWidth: CGFloat {
        if compact { return tabHeight }
        return vertical ? BrowserChromeMetrics.tabWidth : BrowserChromeMetrics.horizontalTabWidth
    }
    private var scale: CGFloat { vertical ? BrowserChromeMetrics.tabScale : BrowserChromeMetrics.horizontalTabScale }
    @State private var hovered = false
    @Environment(\.colorScheme) private var colorScheme

    @ViewBuilder private var favicon: some View {
        if tab.isFaviconLoading {
            LoadingFavicon()
        } else if let data = tab.favicon, let image = NSImage(data: data) {
            Image(nsImage: image).resizable().scaledToFit()
        } else {
            Image(systemName: tabIcon).font(.system(size: 11 * scale)).foregroundStyle(.secondary)
        }
    }

    var body: some View {
        HStack(spacing: 4 * scale) {
            Button(action: onSelect) {
                HStack(spacing: 6 * scale) {
                    favicon.frame(width: vertical ? BrowserChromeMetrics.railIconSize : 14 * scale,
                                  height: vertical ? BrowserChromeMetrics.railIconSize : 14 * scale)
                    if !compact {
                        if pinned { Image(systemName: "pin.fill").font(.system(size: 10 * scale)).accessibilityLabel("Pinned") }
                        FadingSingleLineText(
                            text: displayTitle,
                            font: .system(size: BrowserChromeMetrics.textSize, weight: selected ? .medium : .regular)
                        )
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .contentShape(Rectangle())
            }
            .help(tabDescription)
            .accessibilityLabel(tabDescription)
            .accessibilityValue([selected ? "Selected" : nil, pinned ? "Pinned" : nil].compactMap { $0 }.joined(separator: ", "))

            if BrowserChromeMetrics.showsTabCloseButton(compact: compact, selected: selected, hovered: hovered) {
                Button(action: onClose) {
                    Image(systemName: "xmark").font(.system(size: 9 * scale, weight: .semibold))
                        .frame(width: 18 * scale, height: 24 * scale)
                        .contentShape(Rectangle())
                }
                .help("Close tab")
                .accessibilityLabel("Close " + displayTitle)
            }
        }
        .buttonStyle(.plain)
        .padding(.horizontal, compact ? 0 : 8 * scale)
        .frame(width: tabWidth, height: tabHeight)
        .background(
            BrowserChromeMetrics.tabFill(selected: selected, hovered: hovered, colorScheme: colorScheme),
            in: RoundedRectangle(cornerRadius: vertical ? BrowserChromeMetrics.railRadius : 7 * scale)
        )
        .contentShape(RoundedRectangle(cornerRadius: 7 * scale))
        .onHover { hovered = $0 }
        .onDisappear { hovered = false }
        .accessibilityIdentifier("browser-tab-\(tab.id.uuidString)")
    }
}

/// Mount an existing tab without recreating its configuration or borrowing the
/// privileged UI's message handlers. The session, not this view, owns teardown.
@MainActor
private struct EmbeddedBrowserPageHost: NSViewRepresentable {
    let session: EmbeddedBrowserSession
    let tabID: UUID
    let webView: WKWebView
    let isInteractionBlocked: Bool
    let isBorrowed: Bool
    let suppressesAutoFocus: Bool
    var leadingClipOverflow: CGFloat = 0
    var pinnedLeadingRailWidth: CGFloat?

    func makeNSView(context: Context) -> EmbeddedBrowserPageContainer {
        let view = EmbeddedBrowserPageContainer()
        // AppKit can include the surrounding split pane in a child's visibleRect
        // unless the page host clips at its own bounds.
        view.clipsToBounds = true
        updateNSView(view, context: context)
        return view
    }

    func updateNSView(_ view: EmbeddedBrowserPageContainer, context: Context) {
        view.update(session: session, tabID: tabID, webView: webView,
                    interactionBlocked: isInteractionBlocked,
                    suppressesAutoFocus: suppressesAutoFocus,
                    leadingClipOverflow: leadingClipOverflow,
                    pinnedLeadingRailWidth: pinnedLeadingRailWidth)
        view.showBorrowedStatus(isBorrowed)
    }

    static func dismantleNSView(_ view: EmbeddedBrowserPageContainer, coordinator: ()) {
        view.detach()
    }
}

@MainActor
final class EmbeddedBrowserPageContainer: NSView {
    private weak var session: EmbeddedBrowserSession?
    private var mountedTabID: UUID?
    private weak var mountedWebView: WKWebView?
    private(set) var interactionBlocked = false
    private var suppressesAutoFocus = false
    private var leadingClipOverflow: CGFloat = 0
    private var pinnedLeadingRailWidth: CGFloat?
    private var findBar: PageFindBar?
    private var pageURL: URL?
    private var borrowedStatus: NSTextField?

    /// When a collapsed left rail peeks over an expanded browser, anchor the
    /// mounted page to the collapsed rail's edge using live container geometry
    /// so split-view rounding never causes intermediate WKWebView resizes.
    private var liveLeadingOverflow: CGFloat {
        if let pinnedLeadingRailWidth, window != nil {
            var ancestor = superview
            while let view = ancestor {
                if let split = view as? NSSplitView, split.isVertical {
                    let minX = convert(bounds, to: split).minX
                    return max(0, minX - (pinnedLeadingRailWidth + split.dividerThickness))
                }
                ancestor = view.superview
            }
            let minX = convert(bounds, to: nil).minX
            return max(0, minX - pinnedLeadingRailWidth)
        }
        return max(0, leadingClipOverflow)
    }

    var presentedWebViewFrame: NSRect {
        let overflow = liveLeadingOverflow
        return NSRect(x: -overflow, y: 0, width: bounds.width + overflow, height: bounds.height)
    }

    private func applyMountedWebViewFrame() {
        guard let webView = mountedWebView, webView.superview === self else { return }
        if !webView.autoresizingMask.isEmpty { webView.autoresizingMask = [] }
        let target = presentedWebViewFrame
        if webView.frame != target { webView.frame = target }
    }

    override func layout() {
        super.layout()
        applyMountedWebViewFrame()
    }

    override func resizeSubviews(withOldSize oldSize: NSSize) {
        super.resizeSubviews(withOldSize: oldSize)
        applyMountedWebViewFrame()
    }

    override func didAddSubview(_ subview: NSView) {
        super.didAddSubview(subview)
        if subview === mountedWebView { applyMountedWebViewFrame() }
    }

    func showBorrowedStatus(_ show: Bool) {
        guard show else {
            borrowedStatus?.removeFromSuperview()
            borrowedStatus = nil
            return
        }
        guard borrowedStatus == nil else { return }
        let label = NSTextField(wrappingLabelWithString: "An agent is using this tab. The page will return here when it finishes.")
        label.identifier = .init("browser-borrowed-page-status")
        label.alignment = .center
        label.textColor = .secondaryLabelColor
        label.translatesAutoresizingMaskIntoConstraints = false
        addSubview(label)
        NSLayoutConstraint.activate([
            label.centerXAnchor.constraint(equalTo: centerXAnchor),
            label.centerYAnchor.constraint(equalTo: centerYAnchor),
            label.widthAnchor.constraint(lessThanOrEqualTo: widthAnchor, multiplier: 0.9),
            label.widthAnchor.constraint(lessThanOrEqualToConstant: 360)
        ])
        borrowedStatus = label
    }

    func ownsFindChrome(_ view: NSView) -> Bool {
        guard let bar = findBar else { return false }
        return view === bar || view.isDescendant(of: bar)
    }

    @discardableResult
    func showPageFind() -> Bool {
        guard !interactionBlocked, let web = mountedWebView, web.superview === self, let window else { return false }
        if findBar == nil {
            let bar = PageFindBar(web: web) { [weak self] in self?.closePageFind(restoreFocus: true) }
            findBar = bar
            addSubview(bar, positioned: .above, relativeTo: web)
            bar.translatesAutoresizingMaskIntoConstraints = false
            NSLayoutConstraint.activate([
                bar.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -4),
                bar.topAnchor.constraint(equalTo: topAnchor, constant: 4),
                bar.leadingAnchor.constraint(greaterThanOrEqualTo: leadingAnchor, constant: 4)
            ])
        }
        guard let field = findBar?.field else { return false }
        window.makeFirstResponder(field)
        field.selectText(nil)
        return true
    }

    func closePageFind(restoreFocus: Bool = false) {
        guard let bar = findBar else { return }
        bar.dismiss()
        bar.removeFromSuperview()
        findBar = nil
        if restoreFocus, let web = mountedWebView, web.superview === self { window?.makeFirstResponder(web) }
    }

    private var isPageFocused: Bool {
        guard let responder = window?.firstResponder as? NSView else { return false }
        return responder === mountedWebView || responder.isDescendant(of: self)
    }

    @discardableResult
    func focusPageIfAllowed(webView: WKWebView, session: EmbeddedBrowserSession, tabID: UUID, clearCommandFocus: Bool = false) -> Bool {
        guard !interactionBlocked,
              let window,
              !isHiddenOrHasHiddenAncestor,
              webView === mountedWebView,
              webView.superview === self,
              window.attachedSheet == nil,
              window.sheetParent == nil else { return false }
        if clearCommandFocus {
            session.clearCommandFocusForTabSwitch(tabID)
        }
        guard webView.acceptsFirstResponder else { return false }
        return window.makeFirstResponder(webView)
    }

    private func applyPendingOrPreservedFocus(for tabID: UUID, webView: WKWebView,
                                              session: EmbeddedBrowserSession, hadPageFocus: Bool) {
        guard !interactionBlocked, window != nil, webView.superview === self else { return }
        let requestedFocus = session.consumePendingHumanFocus(for: tabID)
        guard requestedFocus || (hadPageFocus && !suppressesAutoFocus) else { return }
        _ = focusPageIfAllowed(webView: webView, session: session, tabID: tabID, clearCommandFocus: requestedFocus)
    }

    func update(session: EmbeddedBrowserSession, tabID: UUID, webView: WKWebView,
                interactionBlocked: Bool, suppressesAutoFocus: Bool,
                leadingClipOverflow: CGFloat = 0, pinnedLeadingRailWidth: CGFloat? = nil) {
        self.interactionBlocked = interactionBlocked
        self.suppressesAutoFocus = suppressesAutoFocus
        let overflowChanged = self.leadingClipOverflow != leadingClipOverflow
            || self.pinnedLeadingRailWidth != pinnedLeadingRailWidth
        self.leadingClipOverflow = leadingClipOverflow
        self.pinnedLeadingRailWidth = pinnedLeadingRailWidth
        if mountedWebView !== webView {
            let hadPageFocus = isPageFocused
            detach()
            self.session = session
            mountedTabID = tabID
            mountedWebView = webView
            if window != nil {
                try? session.presentTab(tabID, in: self)
                applyMountedWebViewFrame()
                applyPendingOrPreservedFocus(for: tabID, webView: webView, session: session, hadPageFocus: hadPageFocus)
            }
        } else if window != nil {
            if overflowChanged { applyMountedWebViewFrame() }
            applyPendingOrPreservedFocus(for: tabID, webView: webView, session: session, hadPageFocus: false)
        }
        if interactionBlocked || pageURL != webView.url || webView.superview !== self { closePageFind() }
        pageURL = webView.url
        if interactionBlocked { relinquishPageFocus() }
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        guard let session, let mountedTabID else { return }
        // SwiftUI can update the outgoing split item after its replacement has
        // mounted the same tab. A detached item must never take that page back.
        if window == nil {
            session.detachPresentedTab(mountedTabID, from: self)
        } else {
            try? session.presentTab(mountedTabID, in: self)
            applyMountedWebViewFrame()
            if let webView = mountedWebView {
                applyPendingOrPreservedFocus(for: mountedTabID, webView: webView, session: session, hadPageFocus: false)
            }
        }
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        guard let hit = super.hitTest(point) else { return nil }
        return interactionBlocked ? self : hit
    }

    override func keyDown(with event: NSEvent) {
        if !interactionBlocked { super.keyDown(with: event) }
    }

    override func keyUp(with event: NSEvent) {
        if !interactionBlocked { super.keyUp(with: event) }
    }

    func detach() {
        showBorrowedStatus(false)
        closePageFind()
        relinquishPageFocus()
        if let mountedTabID { session?.detachPresentedTab(mountedTabID, from: self) }
        mountedWebView = nil
        mountedTabID = nil
        session = nil
    }

    private func relinquishPageFocus() {
        guard let responder = window?.firstResponder as? NSView,
              responder === mountedWebView || responder.isDescendant(of: self) else { return }
        // Approval settlement and human hide/switch can relinquish focus, but
        // ordinary browser rendering must not acquire it.
        window?.makeFirstResponder(nil)
    }
}

/// Search with WebKit's native engine (including frames). The visual indicator
/// follows its selection without making the webpage first responder.
@MainActor
private final class PageFindBar: NSStackView, NSTextFieldDelegate {
    let field = NSTextField()
    private let status = NSTextField(labelWithString: "")
    private weak var web: WKWebView?
    private let highlight: EmbeddedBrowserFindHighlight
    private let close: () -> Void
    private var revision = 0
    private var pending: Task<Void, Never>?

    init(web: WKWebView, close: @escaping () -> Void) {
        self.web = web
        highlight = EmbeddedBrowserFindHighlight(web)
        self.close = close
        super.init(frame: .zero)
        orientation = .horizontal
        spacing = 4
        edgeInsets = NSEdgeInsets(top: 5, left: 7, bottom: 5, right: 7)
        wantsLayer = true
        layer?.cornerRadius = 7
        field.identifier = .init("browser-page-find")
        field.placeholderString = "Find on page"
        field.setAccessibilityLabel("Find on page")
        field.usesSingleLineMode = true
        field.delegate = self
        addArrangedSubview(field)
        let width = field.widthAnchor.constraint(equalToConstant: 144)
        width.priority = .defaultHigh
        width.isActive = true
        status.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        status.identifier = .init("browser-page-find-status")
        addArrangedSubview(status)
        for (symbol, title, action) in [("chevron.up", "Previous match", #selector(previousMatch)),
                                        ("chevron.down", "Next match", #selector(nextMatch)),
                                        ("xmark", "Close Find", #selector(closeFind))] {
            let button = NSButton(title: title, target: self, action: action)
            if let image = NSImage(systemSymbolName: symbol, accessibilityDescription: title) {
                button.image = image
                button.imagePosition = .imageOnly
            }
            button.bezelStyle = .accessoryBarAction
            button.toolTip = title
            button.setAccessibilityLabel(title)
            addArrangedSubview(button)
        }
    }
    required init?(coder: NSCoder) { nil }
    override func updateLayer() {
        super.updateLayer()
        layer?.backgroundColor = NSColor.windowBackgroundColor.cgColor
        layer?.borderWidth = 1
        layer?.borderColor = NSColor.separatorColor.cgColor
    }
    override var wantsUpdateLayer: Bool { true }
    func controlTextDidChange(_ notification: Notification) {
        pending?.cancel()
        highlight.show(nil)
        revision += 1
        status.stringValue = ""
        pending = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(80))
            guard !Task.isCancelled else { return }
            self?.search(backwards: false)
        }
    }
    func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
        if selector == #selector(NSResponder.cancelOperation(_:)) { close(); return true }
        if selector == #selector(NSResponder.insertNewline(_:)) || selector == #selector(NSResponder.insertLineBreak(_:))
            || selector == #selector(NSResponder.insertNewlineIgnoringFieldEditor(_:)) {
            search(backwards: NSApp.currentEvent?.modifierFlags.contains(.shift) == true)
            return true
        }
        return false
    }
    @objc private func nextMatch() { search(backwards: false) }
    @objc private func previousMatch() { search(backwards: true) }
    @objc private func closeFind() { close() }
    private func search(backwards: Bool) {
        pending?.cancel()
        guard let web, web.superview === superview, superview != nil else { return }
        revision += 1
        let expected = revision, text = field.stringValue
        let options = WKFindConfiguration()
        options.backwards = backwards
        options.caseSensitive = false
        options.wraps = true
        web.find(text, configuration: options) { [weak self] result in
            guard let self, revision == expected else { return }
            highlight.show(result.matchFound && !text.isEmpty ? text : nil)
            status.stringValue = text.isEmpty ? "" : result.matchFound ? "Found" : "No matches"
        }
    }
    func dismiss() {
        pending?.cancel()
        revision += 1
        highlight.dismiss()
        if let web, web.superview === superview { web.find("") { _ in } }
    }
}

/// Nonhidden, fixed-size model pages remain in the application's existing
/// window behind the opaque workspace. No window creation or activation occurs.
@MainActor
struct EmbeddedModelRenderHost: NSViewRepresentable {
    let session: EmbeddedBrowserSession

    func makeNSView(context: Context) -> EmbeddedModelRenderContainer {
        let view = EmbeddedModelRenderContainer(session: session)
        session.installModelRenderHost(view)
        return view
    }

    func updateNSView(_ view: EmbeddedModelRenderContainer, context: Context) {
        session.installModelRenderHost(view)
    }

    static func dismantleNSView(_ view: EmbeddedModelRenderContainer, coordinator: ()) {
        view.detach()
    }
}

@MainActor
final class EmbeddedModelRenderContainer: NSView {
    private weak var session: EmbeddedBrowserSession?

    init(session: EmbeddedBrowserSession) {
        self.session = session
        super.init(frame: .zero)
        clipsToBounds = true
        setAccessibilityElement(false)
        setAccessibilityChildren([])
    }

    required init?(coder: NSCoder) { return nil }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    func detach() { session?.removeModelRenderHost(self) }
}

@MainActor
struct EmbeddedBrowserAddressField: NSViewRepresentable {
    @Binding var text: String
    @Binding var isFocused: Bool
    let focusRequest: Int
    let protectOnFocusRequest: Bool
    let blurRequest: Int
    let placeholder: String
    let typedPrefix: String
    let inlineCompletion: String?
    let selectedCompletion: () -> String?
    var protectFocus: ((NSTextField, Bool) -> Void)?
    let onUserEdit: (String, Bool) -> Void
    let onAcceptInlineCompletion: (String) -> Void
    let onMoveSelection: (Int) -> Bool
    let onSubmit: (String) -> Void
    let onCancel: () -> Void

    final class Field: BrowserPasteTextField {
        var fullAddress = ""
        var lastFocusRequest = 0
        var pendingFocusRequest = 0
        var pendingProtectFocus = false
        var lastBlurRequest = 0
        var onFocusChange: ((Bool) -> Void)?
        var protectFocus: ((NSTextField, Bool) -> Void)?
        private var selectAllAfterFirstMouseDown = false
        private var protectionActive = false

        override func becomeFirstResponder() -> Bool {
            // Restore before AppKit constructs/selects the field editor. The
            // abbreviated display string must never be copied or submitted as the URL.
            let idle = stringValue
            if currentEditor() == nil { stringValue = fullAddress }
            let accepted = super.becomeFirstResponder()
            guard accepted else { stringValue = idle; return false }
            selectAllAfterFirstMouseDown = true
            RunLoop.main.perform(inModes: [.default, .modalPanel]) { [weak self] in
                MainActor.assumeIsolated { self?.selectAllAfterFirstMouseDown = false }
            }
            onFocusChange?(true)
            return true
        }

        override func mouseDown(with event: NSEvent) {
            let isFirstClick = selectAllAfterFirstMouseDown
            selectAllAfterFirstMouseDown = false
            super.mouseDown(with: event)
            // Select the full URL after AppKit finishes mouse tracking for an unmodified
            // first click, while preserving drag selections, double-clicks, and restored focus.
            guard isFirstClick,
                  event.clickCount == 1,
                  event.modifierFlags.isDisjoint(with: [.shift, .command, .option, .control]),
                  let editor = currentEditor() as? NSTextView,
                  window?.firstResponder === editor,
                  editor.selectedRange().length == 0,
                  !editor.hasMarkedText() else { return }
            editor.selectAll(nil)
        }

        override func selectText(_ sender: Any?) {
            if currentEditor() == nil { stringValue = fullAddress }
            super.selectText(sender)
            selectAllAfterFirstMouseDown = false
            if let editor = currentEditor(), window?.firstResponder === editor {
                onFocusChange?(true)
            }
        }

        override func textDidEndEditing(_ notification: Notification) {
            selectAllAfterFirstMouseDown = false
            super.textDidEndEditing(notification)
            // Defer releasing page-focus protection until NSWindow.makeFirstResponder finishes:
            // when a loading page (e.g. Google's autofocus search box) tries to take focus,
            // resignFirstResponder fires textDidEndEditing BEFORE webView.becomeFirstResponder
            // runs its protection check and synchronously restores focus to this field.
            let currentField = self
            DispatchQueue.main.async { [weak currentField] in
                guard let currentField else { return }
                let active = currentField.currentEditor() != nil
                    && currentField.window?.firstResponder === currentField.currentEditor()
                if !active {
                    currentField.releaseProtection()
                }
            }
            onFocusChange?(false)
        }

        override func viewWillMove(toWindow newWindow: NSWindow?) {
            if window !== newWindow { releaseProtection() }
            super.viewWillMove(toWindow: newWindow)
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            applyPendingFocusIfAttached()
        }

        func applyPendingFocusIfAttached() {
            guard window != nil, pendingFocusRequest != lastFocusRequest else { return }
            lastFocusRequest = pendingFocusRequest
            focusAndSelect(protectPage: pendingProtectFocus)
        }

        func focusAndSelect(protectPage: Bool) {
            guard let window else { return }
            if let editor = currentEditor() as? NSTextView, window.firstResponder === editor {
                if !editor.hasMarkedText() { editor.selectAll(nil) }
            } else {
                window.makeFirstResponder(self)
                selectText(nil)
            }
            if protectPage {
                activateProtectionIfFocused()
            }
        }

        func activateProtectionIfFocused() {
            guard let window, let editor = currentEditor(), window.firstResponder === editor else { return }
            protectionActive = true
            protectFocus?(self, true)
        }

        func releaseProtection() {
            guard protectionActive else { return }
            protectionActive = false
            protectFocus?(self, false)
        }

        func blurIfFocused() {
            releaseProtection()
            guard let window, let editor = currentEditor(), window.firstResponder === editor else { return }
            window.makeFirstResponder(nil)
        }
    }

    @MainActor
    final class Coordinator: NSObject, NSTextFieldDelegate {
        var parent: EmbeddedBrowserAddressField
        var lastPublishedText: String
        var lastTypedPrefix: String
        var activeInlineCompletion: String?
        var pendingDeletion = false

        init(_ parent: EmbeddedBrowserAddressField) {
            self.parent = parent
            self.lastPublishedText = parent.text
            self.lastTypedPrefix = parent.typedPrefix
        }

        func controlTextDidChange(_ notification: Notification) {
            guard let sender = notification.object as? NSTextField else { return }
            let editor = sender.currentEditor() as? NSTextView
            if editor?.hasMarkedText() == true { return }
            let value = sender.stringValue
            let isDeletion = pendingDeletion ||
                (editor as? BrowserAddressEditor)?.isPasting == true
            pendingDeletion = false
            activeInlineCompletion = nil
            lastTypedPrefix = value
            lastPublishedText = value
            parent.text = value
            parent.onUserEdit(value, isDeletion)
        }

        private func hasActiveInlineSelection(in textView: NSTextView) -> String? {
            guard let completion = parent.inlineCompletion ?? activeInlineCompletion,
                  !parent.typedPrefix.isEmpty,
                  completion.hasPrefix(parent.typedPrefix),
                  textView.string == completion else { return nil }
            let selected = textView.selectedRange()
            let typedLength = parent.typedPrefix.utf16.count
            guard selected.location == typedLength,
                  selected.length == completion.utf16.count - typedLength,
                  selected.length > 0 else { return nil }
            return completion
        }

        private func acceptInlineCompletion(_ completion: String, in textView: NSTextView) {
            if textView.string != completion { textView.string = completion }
            textView.selectedRange = NSRange(location: completion.utf16.count, length: 0)
            activeInlineCompletion = nil
            lastTypedPrefix = completion
            lastPublishedText = completion
            parent.text = completion
            parent.onAcceptInlineCompletion(completion)
        }

        func control(_ control: NSControl, textView: NSTextView, doCommandBy command: Selector) -> Bool {
            guard !textView.hasMarkedText() else { return false }
            switch command {
            case #selector(NSResponder.deleteBackward(_:)),
                 #selector(NSResponder.deleteForward(_:)),
                 #selector(NSResponder.deleteWordBackward(_:)),
                 #selector(NSResponder.deleteWordForward(_:)),
                 #selector(NSResponder.deleteToBeginningOfLine(_:)),
                 #selector(NSResponder.deleteToEndOfLine(_:)):
                pendingDeletion = true
                return false
            case #selector(NSResponder.insertTab(_:)):
                guard let completion = parent.selectedCompletion() ?? hasActiveInlineSelection(in: textView) else { return false }
                acceptInlineCompletion(completion, in: textView)
                return true
            case #selector(NSResponder.insertBacktab(_:)):
                return parent.onMoveSelection(-1)
            case #selector(NSResponder.moveRight(_:)):
                if let completion = hasActiveInlineSelection(in: textView) {
                    acceptInlineCompletion(completion, in: textView)
                    return true
                }
                return false
            case #selector(NSResponder.moveDown(_:)):
                return parent.onMoveSelection(1)
            case #selector(NSResponder.moveUp(_:)):
                return parent.onMoveSelection(-1)
            case #selector(NSResponder.insertNewline(_:)):
                let submitted = textView.string
                activeInlineCompletion = nil
                lastTypedPrefix = submitted
                lastPublishedText = submitted
                parent.text = submitted
                parent.onSubmit(submitted)
                return true
            case #selector(NSResponder.cancelOperation(_:)):
                activeInlineCompletion = nil
                parent.onCancel()
                return true
            default:
                return false
            }
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> Field {
        let field = Field()
        field.cell = BrowserAddressCell(textCell: "")
        field.isEditable = true
        field.isSelectable = true
        field.isBordered = false
        field.drawsBackground = false
        field.focusRingType = .none
        field.usesSingleLineMode = true
        field.cell?.isScrollable = true
        field.cell?.wraps = false
        field.lineBreakMode = .byClipping
        field.font = .systemFont(ofSize: BrowserChromeMetrics.textSize)
        field.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        field.setContentHuggingPriority(.defaultLow, for: .horizontal)
        field.setContentHuggingPriority(.required, for: .vertical)
        field.placeholderString = placeholder
        field.setAccessibilityLabel("Website address")
        field.setAccessibilityIdentifier("browser-address")
        field.identifier = NSUserInterfaceItemIdentifier("browser-address")
        field.fullAddress = text
        field.stringValue = BrowserAddressPreview.text(text)
        field.lastFocusRequest = 0
        field.pendingFocusRequest = focusRequest
        field.pendingProtectFocus = protectOnFocusRequest
        field.lastBlurRequest = blurRequest
        field.protectFocus = protectFocus
        field.delegate = context.coordinator
        field.onFocusChange = { [weak field] focused in
            DispatchQueue.main.async {
                guard let field else { return }
                let active = field.currentEditor() != nil && field.window?.firstResponder === field.currentEditor()
                if active == focused { context.coordinator.parent.isFocused = focused }
            }
        }
        return field
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: Field, context: Context) -> CGSize? {
        let height = nsView.intrinsicContentSize.height
        return CGSize(width: proposal.width ?? nsView.intrinsicContentSize.width, height: height)
    }

    func updateNSView(_ field: Field, context: Context) {
        context.coordinator.parent = self
        field.protectFocus = protectFocus
        field.fullAddress = text
        if text != context.coordinator.lastPublishedText {
            context.coordinator.lastPublishedText = text
            context.coordinator.lastTypedPrefix = typedPrefix
            context.coordinator.activeInlineCompletion = nil
            if field.stringValue != text {
                field.stringValue = text
                if let editor = field.currentEditor() as? NSTextView, editor.string != text {
                    editor.string = text
                    editor.selectedRange = NSRange(location: text.utf16.count, length: 0)
                }
            }
        }
        if field.currentEditor() == nil, !isFocused {
            let preview = BrowserAddressPreview.text(text)
            if field.stringValue != preview { field.stringValue = preview }
        }
        BrowserAddressCell.withdrawStaleCompletion(in: field, typed: typedPrefix, candidate: inlineCompletion,
                                                   active: &context.coordinator.activeInlineCompletion)
        if let completion = inlineCompletion,
           BrowserAddressCell.canDisplay(completion, in: field),
           !typedPrefix.isEmpty,
           completion.hasPrefix(typedPrefix),
           completion.count > typedPrefix.count,
           let editor = field.currentEditor() as? NSTextView,
           field.window?.firstResponder === editor,
           !editor.hasMarkedText() {
            let typedLength = typedPrefix.utf16.count
            let isCaretAtEndOfTyped = editor.string == typedPrefix
                && editor.selectedRange() == NSRange(location: typedLength, length: 0)
            let isReplacingPreviousInline = context.coordinator.activeInlineCompletion.map { prev in
                editor.string == prev
                    && prev != completion
                    && editor.selectedRange() == NSRange(location: typedLength, length: prev.utf16.count - typedLength)
            } ?? false
            if isCaretAtEndOfTyped || isReplacingPreviousInline {
                editor.string = completion
                editor.selectedRange = NSRange(
                    location: typedLength,
                    length: completion.utf16.count - typedLength
                )
                context.coordinator.activeInlineCompletion = completion
                context.coordinator.lastTypedPrefix = typedPrefix
            }
        }
        field.pendingFocusRequest = focusRequest
        field.pendingProtectFocus = protectOnFocusRequest
        field.applyPendingFocusIfAttached()
        if field.lastBlurRequest != blurRequest {
            field.lastBlurRequest = blurRequest
            field.blurIfFocused()
        }
    }
}

@MainActor
private struct AddressFieldClickTarget: NSViewRepresentable {
    var identifier: String? = nil
    var toolTip: String? = nil
    let onPress: () -> Void

    final class ClickView: NSView {
        var onPress: (() -> Void)?

        override init(frame frameRect: NSRect) {
            super.init(frame: frameRect)
            setAccessibilityElement(false)
        }

        required init?(coder: NSCoder) { return nil }

        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

        override func mouseDown(with event: NSEvent) {
            guard event.clickCount == 1,
                  event.modifierFlags.isDisjoint(with: [.shift, .command, .option, .control]) else {
                super.mouseDown(with: event)
                return
            }
            onPress?()
        }
    }

    func makeNSView(context: Context) -> ClickView {
        let view = ClickView()
        view.identifier = identifier.map { NSUserInterfaceItemIdentifier($0) }
        view.toolTip = toolTip
        view.onPress = onPress
        return view
    }

    func updateNSView(_ view: ClickView, context: Context) {
        view.identifier = identifier.map { NSUserInterfaceItemIdentifier($0) }
        view.toolTip = toolTip
        view.onPress = onPress
    }
}

@MainActor
private struct BrowserTabSearchField: NSViewRepresentable {
    @Binding var text: String
    let focusRequest: Int
    let protectedTabID: UUID?
    let placeholder: String
    let protectFocus: (NSTextField, Bool) -> Void
    let onMoveSelection: (Int) -> Void
    let onSubmit: () -> Void
    let onCancel: () -> Void
    let onBlur: () -> Void

    @MainActor
    final class Field: BrowserPasteTextField {
        var lastFocusRequest = 0
        var pendingFocusRequest = 0
        var lastProtectedTabID: UUID?
        var protectFocus: ((NSTextField, Bool) -> Void)?
        var onBlur: (() -> Void)?
        private var protectionActive = false

        override func viewWillMove(toWindow newWindow: NSWindow?) {
            if window !== newWindow { releaseProtection() }
            super.viewWillMove(toWindow: newWindow)
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            applyPendingFocusIfAttached()
        }

        func applyPendingFocusIfAttached() {
            guard window != nil, pendingFocusRequest != lastFocusRequest else { return }
            lastFocusRequest = pendingFocusRequest
            focusAndSelect()
        }

        func focusAndSelect() {
            guard let window else { return }
            if let editor = currentEditor() as? NSTextView, window.firstResponder === editor {
                if !editor.hasMarkedText() { editor.selectAll(nil) }
            } else {
                window.makeFirstResponder(self)
                selectText(nil)
            }
            if let editor = currentEditor(), window.firstResponder === editor {
                protectionActive = true
                protectFocus?(self, true)
            }
        }

        func refreshProtectionIfFocused() {
            guard let window, let editor = currentEditor(), window.firstResponder === editor else { return }
            protectionActive = true
            protectFocus?(self, true)
        }

        func releaseProtection() {
            guard protectionActive else { return }
            protectionActive = false
            protectFocus?(self, false)
        }

        override func textDidEndEditing(_ notification: Notification) {
            super.textDidEndEditing(notification)
            let currentField = self
            DispatchQueue.main.async { [weak currentField] in
                guard let currentField else { return }
                let active = currentField.currentEditor() != nil
                    && currentField.window?.firstResponder === currentField.currentEditor()
                if !active {
                    currentField.releaseProtection()
                    currentField.onBlur?()
                }
            }
        }
    }

    @MainActor
    final class Coordinator: NSObject, NSTextFieldDelegate {
        var parent: BrowserTabSearchField
        var lastPublishedText: String

        init(_ parent: BrowserTabSearchField) {
            self.parent = parent
            self.lastPublishedText = parent.text
        }

        func controlTextDidChange(_ notification: Notification) {
            guard let sender = notification.object as? NSTextField else { return }
            let editor = sender.currentEditor() as? NSTextView
            if editor?.hasMarkedText() == true { return }
            let value = sender.stringValue
            lastPublishedText = value
            parent.text = value
        }

        func control(_ control: NSControl, textView: NSTextView, doCommandBy command: Selector) -> Bool {
            guard !textView.hasMarkedText() else { return false }
            switch command {
            case #selector(NSResponder.moveDown(_:)), #selector(NSResponder.insertTab(_:)):
                parent.onMoveSelection(1)
                return true
            case #selector(NSResponder.moveUp(_:)), #selector(NSResponder.insertBacktab(_:)):
                parent.onMoveSelection(-1)
                return true
            case #selector(NSResponder.insertNewline(_:)):
                parent.onSubmit()
                return true
            case #selector(NSResponder.cancelOperation(_:)):
                parent.onCancel()
                return true
            default:
                return false
            }
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> Field {
        let field = Field()
        field.isBordered = false
        field.drawsBackground = false
        field.focusRingType = .none
        field.usesSingleLineMode = true
        field.cell?.isScrollable = true
        field.cell?.wraps = false
        field.lineBreakMode = .byClipping
        field.font = .systemFont(ofSize: 13.5)
        field.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        field.setContentHuggingPriority(.defaultLow, for: .horizontal)
        field.setContentHuggingPriority(.required, for: .vertical)
        field.placeholderString = placeholder
        field.setAccessibilityLabel("Search browser tabs")
        field.setAccessibilityIdentifier("browser-tab-search")
        field.identifier = NSUserInterfaceItemIdentifier("browser-tab-search")
        field.stringValue = text
        field.lastFocusRequest = 0
        field.pendingFocusRequest = focusRequest
        field.lastProtectedTabID = protectedTabID
        field.protectFocus = protectFocus
        field.onBlur = onBlur
        field.delegate = context.coordinator
        return field
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: Field, context: Context) -> CGSize? {
        let height = nsView.intrinsicContentSize.height
        return CGSize(width: proposal.width ?? nsView.intrinsicContentSize.width, height: height)
    }

    func updateNSView(_ field: Field, context: Context) {
        context.coordinator.parent = self
        field.protectFocus = protectFocus
        field.onBlur = onBlur
        if text != context.coordinator.lastPublishedText {
            context.coordinator.lastPublishedText = text
            if field.stringValue != text {
                field.stringValue = text
                if let editor = field.currentEditor() as? NSTextView, editor.string != text {
                    editor.string = text
                    editor.selectedRange = NSRange(location: text.utf16.count, length: 0)
                }
            }
        }
        field.pendingFocusRequest = focusRequest
        field.applyPendingFocusIfAttached()
        if field.lastProtectedTabID != protectedTabID {
            field.lastProtectedTabID = protectedTabID
            field.refreshProtectionIfFocused()
        }
    }
}
