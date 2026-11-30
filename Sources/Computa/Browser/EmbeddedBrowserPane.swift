import AppKit
import SwiftUI
import WebKit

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
    static let tabWidth = 160 * tabScale
    static let railInset: CGFloat = 4
    static let railWidth = verticalTabHeight + 2 * railInset
    static let expandedRailWidth = tabWidth + 2 * railInset
    static let tabSpacing: CGFloat = 4

    static func headerHeight(nativeInset: CGFloat, scaled: Bool = true) -> CGFloat {
        guard nativeInset > 0 else { return rowHeight }
        return scaled ? max(rowHeight, (nativeInset * topBarScale).rounded()) : nativeInset
    }

    static func verticalRailInlineHeight(tabCount: Int, showsNewTabButton: Bool) -> CGFloat {
        let rows = tabCount + (showsNewTabButton ? 1 : 0)
        guard rows > 0 else { return 0 }
        return 2 * railInset + CGFloat(rows) * verticalTabHeight + CGFloat(rows - 1) * tabSpacing
    }

    static func verticalRailPinsNewTab(tabCount: Int, showsNewTabButton: Bool, availableHeight: CGFloat) -> Bool {
        guard showsNewTabButton, availableHeight > 0 else { return false }
        return verticalRailInlineHeight(tabCount: tabCount, showsNewTabButton: true) > availableHeight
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
    var reservesWindowTitlebar = false
    var showsNewTabButton = true
    var titlebarLeadingInset: CGFloat = 0
    var titlebarTrailingInset: CGFloat = 0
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
    @State private var addressSuggestions = ChromeProfileLibrary.Results()
    @State private var selectedSuggestionIndex: Int?
    @State private var hoveredSuggestionURL: URL?
    @State private var topSites: [ChromeProfileLibrary.Suggestion] = []
    @State private var topSitesRevision = 0
    @State private var addressError: String?
    @State private var addressFocused = false
    @State private var addressFocusRequest = 0
    @State private var addressBlurRequest = 0
    @State private var railHovered = false
    @State private var newTabHovered = false
    @State private var expandButtonHovered = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorScheme) private var colorScheme

    private var vertical: Bool { !usesSidebarTabs && workspace?.state.usesVerticalBrowserTabs == true }
    private var railPinnedExpanded: Bool { vertical && workspace?.state.keepsVerticalBrowserTabsExpanded == true }
    private var railExpanded: Bool { railPinnedExpanded || railHovered }

    private var visibleAddressSuggestions: [ChromeProfileLibrary.Suggestion] {
        guard addressFocused, addressEdited,
              !addressTypedQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              addressSuggestions.query == addressTypedQuery else { return [] }
        return addressSuggestions.entries
    }

    private var inlineAddressCompletion: String? {
        guard addressFocused, addressEdited, !suppressInlineAutofill, selectedSuggestionIndex == nil else { return nil }
        return ChromeProfileLibrary.inlineCompletion(for: addressTypedQuery, from: visibleAddressSuggestions)
    }

    private var addressSearchKey: String {
        addressFocused && addressEdited ? addressTypedQuery : ""
    }

    private var showsEmptyPage: Bool {
        guard let tab = selectedTab else { return true }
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

    var body: some View {
        VStack(spacing: 0) {
            if reservesWindowTitlebar {
                Color.clear.frame(height: tabRowHeight)
                Divider()
            } else if openTitlebarAddress != nil || !usesSidebarTabs || showsNewTabButton {
                browserHeader
                Divider()
            }
            if !usesSidebarTabs && !vertical {
                navigationBar
                    .padding(.horizontal, 10)
                    .frame(height: BrowserChromeMetrics.rowHeight)
                Divider()
            }

            pageContent
                .padding(.trailing, vertical ? (railPinnedExpanded ? BrowserChromeMetrics.expandedRailWidth : BrowserChromeMetrics.railWidth) : 0)
                .overlay(alignment: .trailing) {
                    if vertical { verticalRail }
                }
                .overlay(alignment: .top) {
                    if !visibleAddressSuggestions.isEmpty {
                        addressSuggestionsDropdown
                    }
                }
                .animation(reduceMotion ? nil : .easeInOut(duration: 0.14), value: railPinnedExpanded)
        }
        .background(Color(nsColor: .windowBackgroundColor))
        .accessibilityIdentifier("embedded-browser-pane")
        .focusedSceneValue(\.browserZoomTabID, selectedTab?.id)
        .focusedValue(\.browserPaneFocused, true)
        .focusedSceneValue(\.focusBrowserAddress, focusAddressAndSelectAll)
        .onAppear { synchronizeAddress() }
        .onChange(of: selectedTab?.id) { _, _ in
            addressError = nil
            clearAddressSuggestions()
            address = selectedTab?.url?.absoluteString ?? ""
        }
        .onChange(of: selectedTab?.url) { _, _ in synchronizeAddress() }
        .onChange(of: addressFocused) { _, focused in
            if !focused {
                clearAddressSuggestions()
                synchronizeAddress()
            }
        }
        .onChange(of: isInteractionBlocked) { _, blocked in
            if blocked { blurAddress() }
        }
        .task(id: addressSearchKey) {
            guard !addressSearchKey.isEmpty else {
                addressSuggestions = .init()
                selectedSuggestionIndex = nil
                return
            }
            let results = await ChromeProfileLibrary.Results.search(addressSearchKey, in: session.historyLibrary, limit: 6)
            if !Task.isCancelled {
                addressSuggestions = results
                if let selected = selectedSuggestionIndex, selected >= results.entries.count {
                    selectedSuggestionIndex = nil
                }
            }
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

    private var pageContent: some View {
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
                ZStack {
                    EmbeddedBrowserPageHost(session: session, tabID: tab.id, webView: webView,
                                            isInteractionBlocked: isInteractionBlocked)
                    if tab.url == nil, !tab.isLoading, !tab.isPopup {
                        emptyPage(hasTab: true)
                    }
                }
            } else {
                emptyPage(hasTab: false)
            }
        }
    }

    private var verticalRail: some View {
        GeometryReader { geometry in
            let stickyNewTab = BrowserChromeMetrics.verticalRailPinsNewTab(
                tabCount: visibleTabs.count,
                showsNewTabButton: showsNewTabButton,
                availableHeight: geometry.size.height
            )
            VStack(spacing: 0) {
                tabPicker(includeInlineNewTab: showsNewTabButton && !stickyNewTab, stickyNewTab: stickyNewTab)
                    .padding(.horizontal, BrowserChromeMetrics.railInset)
                if stickyNewTab {
                    Divider()
                    verticalNewTabButton
                        .padding(.horizontal, BrowserChromeMetrics.railInset)
                        .padding(.vertical, BrowserChromeMetrics.railInset)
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
                BrowserTitlebarAddressControls(session: session, tab: tab, rowHeight: tabRowHeight, edit: openTitlebarAddress)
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
                            onSelect: { session.selectTab(tab.id) },
                            onClose: { onCloseTab(.browser(tab.workspaceID)) }
                        )
                        .contextMenu {
                            if let workspace {
                                Button(pinned ? "Unpin Tab" : (tab.pinIsTemporary ? "Pin Tab for This Session" : "Pin Tab")) {
                                    workspace.state.workspaceWindows.withWindow(workspace.tabs) {
                                        workspace.state.setWorkspaceTabPinned(ref, pinned: !pinned)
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
            .onChange(of: stickyNewTab) { _, _ in
                if vertical, let id = selectedTab?.id { scroll.scrollTo(id) }
            }
            .onAppear {
                if let id = selectedTab?.id { scroll.scrollTo(id, anchor: vertical ? nil : .trailing) }
            }
        }
    }

    private var navigationBar: some View {
        HStack(spacing: 9) {
            BrowserHistoryButtons(session: session, selectedTab: selectedTab, scale: BrowserChromeMetrics.topBarScale)

            HStack(spacing: 8) {
                HStack(spacing: 8) {
                    Image(systemName: addressFocused || address.isEmpty ? "magnifyingglass" : "globe")
                        .font(.system(size: 14.5))
                        .frame(width: 18)
                        .foregroundStyle(.secondary)
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                    EmbeddedBrowserAddressField(
                        text: $address,
                        isFocused: $addressFocused,
                        focusRequest: addressFocusRequest,
                        blurRequest: addressBlurRequest,
                        placeholder: "Search or enter a website address",
                        typedPrefix: addressTypedQuery,
                        inlineCompletion: inlineAddressCompletion,
                        onUserEdit: { value, isDeletion in
                            addressEdited = true
                            selectedSuggestionIndex = nil
                            suppressInlineAutofill = isDeletion
                            addressTypedQuery = value
                        },
                        onMoveSelection: moveSuggestionSelection,
                        onSubmit: submitAddress,
                        onCancel: blurAddress
                    )
                }
                .frame(maxHeight: .infinity)
                .background {
                    AddressFieldClickTarget {
                        focusAddressAndSelectAll()
                    }
                }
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
            }
            .padding(.horizontal, 13)
            .frame(height: BrowserChromeMetrics.addressHeight)
            .background(.primary.opacity(0.055), in: Capsule())
            .overlay { Capsule().strokeBorder(Color.secondary.opacity(addressFocused ? 0.7 : 0), lineWidth: 1.5).allowsHitTesting(false) }
            if let workspace, !usesSidebarTabs {
                Button { workspace.state.usesVerticalBrowserTabs.toggle() } label: {
                    Image(systemName: vertical ? "rectangle.topthird.inset.filled" : "sidebar.trailing")
                        .font(.system(size: 14.5))
                        .frame(width: 26, height: 26)
                        .contentShape(Rectangle())
                }
                .accessibilityLabel(vertical ? "Use horizontal browser tabs" : "Use vertical browser tabs")
                .accessibilityIdentifier("browser-tab-layout")
                .help(vertical ? "Use horizontal browser tabs" : "Use vertical browser tabs")
            }
            if vertical, let workspace {
                let pinned = workspace.state.keepsVerticalBrowserTabsExpanded
                let label = pinned ? "Collapse browser tab bar" : "Keep browser tab bar expanded"
                Button {
                    workspace.state.keepsVerticalBrowserTabsExpanded.toggle()
                    if !workspace.state.keepsVerticalBrowserTabsExpanded { railHovered = false }
                } label: {
                    Image(systemName: "sidebar.right")
                        .font(.system(size: 15.5, weight: .medium))
                        .foregroundStyle(pinned ? .primary : .secondary)
                        .frame(width: 26, height: 26)
                        .background(
                            BrowserChromeMetrics.tabFill(selected: pinned, hovered: expandButtonHovered, colorScheme: colorScheme),
                            in: RoundedRectangle(cornerRadius: 6.5)
                        )
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .onHover { expandButtonHovered = $0 }
                .onDisappear { expandButtonHovered = false }
                .help(label)
                .accessibilityLabel(label)
                .accessibilityValue(pinned ? "Expanded" : "Collapsed")
                .accessibilityIdentifier("browser-tab-rail-expand")
            }
        }
        .buttonStyle(.borderless)
    }

    private var addressSuggestionsDropdown: some View {
        let items = visibleAddressSuggestions
        return VStack(alignment: .leading, spacing: 2) {
            ForEach(Array(items.enumerated()), id: \.element.id) { index, suggestion in
                let selected = selectedSuggestionIndex == index
                let hovered = hoveredSuggestionURL == suggestion.url
                HStack(spacing: 8) {
                    Button { navigate(to: suggestion.url) } label: {
                        HStack(spacing: 8) {
                            cachedSiteIcon(for: suggestion, size: 15)
                            VStack(alignment: .leading, spacing: 1) {
                                Text(suggestion.title)
                                    .font(.system(size: 12.5, weight: selected ? .medium : .regular))
                                    .lineLimit(1)
                                if let host = suggestion.url.host, host != suggestion.title {
                                    Text(displaySubtitle(for: suggestion.url))
                                        .font(.system(size: 11))
                                        .foregroundStyle(.secondary)
                                        .lineLimit(1)
                                }
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(suggestion.label)
                    .accessibilityAddTraits(selected ? .isSelected : [])
                    if !suggestion.bookmark, hovered || selected {
                        Button { removeHistoryEntry(suggestion.url) } label: {
                            Image(systemName: "xmark")
                                .font(.system(size: 10, weight: .semibold))
                                .foregroundStyle(.secondary)
                                .frame(width: 20, height: 20)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .help("Remove from history")
                        .accessibilityLabel("Remove \(suggestion.title) from history")
                    }
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .background(
                    BrowserChromeMetrics.tabFill(selected: selected, hovered: hovered, colorScheme: colorScheme),
                    in: RoundedRectangle(cornerRadius: 7)
                )
                .onHover { inside in
                    if inside { hoveredSuggestionURL = suggestion.url }
                    else if hoveredSuggestionURL == suggestion.url { hoveredSuggestionURL = nil }
                }
            }
        }
        .padding(6)
        .frame(maxWidth: 520, alignment: .leading)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 10))
        .overlay {
            RoundedRectangle(cornerRadius: 10)
                .strokeBorder(Color(nsColor: .separatorColor).opacity(0.6), lineWidth: 1)
                .allowsHitTesting(false)
        }
        .shadow(color: .black.opacity(0.14), radius: 10, y: 4)
        .padding(.horizontal, 14)
        .padding(.top, 6)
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

    private func clearAddressSuggestions() {
        addressEdited = false
        addressTypedQuery = ""
        suppressInlineAutofill = false
        addressSuggestions = .init()
        selectedSuggestionIndex = nil
        hoveredSuggestionURL = nil
    }

    private func moveSuggestionSelection(_ delta: Int) -> Bool {
        let count = visibleAddressSuggestions.count
        guard count > 0 else { return false }
        if let current = selectedSuggestionIndex {
            let next = current + delta
            selectedSuggestionIndex = (0..<count).contains(next) ? next : nil
        } else {
            selectedSuggestionIndex = delta > 0 ? 0 : count - 1
        }
        return true
    }

    private func removeHistoryEntry(_ url: URL) {
        addressSuggestions.entries.removeAll { $0.url == url }
        topSites.removeAll { $0.url == url }
        if let selected = selectedSuggestionIndex, selected >= visibleAddressSuggestions.count {
            selectedSuggestionIndex = nil
        }
        guard let library = session.historyLibrary else { return }
        Task { @MainActor in
            await Task.detached(priority: .utility) {
                try? library.remove(url: url)
            }.value
            topSitesRevision &+= 1
        }
    }

    private func focusAddressAndSelectAll() {
        guard !isInteractionBlocked else { return }
        addressFocusRequest &+= 1
    }

    private func blurAddress() {
        addressBlurRequest &+= 1
        addressFocused = false
        clearAddressSuggestions()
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
            address = ""
            // Only an explicit human new-tab action changes editor focus.
            addressFocusRequest &+= 1
        } catch { addressError = error.localizedDescription }
    }

    private func submitAddress(_ rawInput: String) {
        guard !isInteractionBlocked else { return }
        if let index = selectedSuggestionIndex, visibleAddressSuggestions.indices.contains(index) {
            navigate(to: visibleAddressSuggestions[index].url)
            return
        }
        do {
            let url = try EmbeddedBrowserURLPolicy.normalize(rawInput)
            navigate(to: url)
        } catch { addressError = error.localizedDescription }
    }

    private func navigate(to url: URL) {
        guard !isInteractionBlocked else { return }
        do {
            if let id = selectedTab?.id {
                try session.navigate(tabID: id, to: url, fromAddressBar: true)
            } else {
                let id = try session.createTab(url: nil)
                try session.navigate(tabID: id, to: url, fromAddressBar: true)
            }
            addressError = nil
            address = url.absoluteString
            blurAddress()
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
                    favicon.frame(width: 14 * scale, height: 14 * scale)
                    if !compact {
                        if pinned { Image(systemName: "pin.fill").font(.system(size: 10 * scale)).accessibilityLabel("Pinned") }
                        Text(displayTitle)
                            .font(.system(size: BrowserChromeMetrics.textSize, weight: selected ? .medium : .regular))
                            .lineLimit(1)
                            .frame(maxWidth: .infinity, alignment: .leading)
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
            in: RoundedRectangle(cornerRadius: 7 * scale)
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

    func makeNSView(context: Context) -> EmbeddedBrowserPageContainer {
        let view = EmbeddedBrowserPageContainer()
        // AppKit can include the surrounding split pane in a child's visibleRect
        // unless the page host clips at its own bounds.
        view.clipsToBounds = true
        view.update(session: session, tabID: tabID, webView: webView, interactionBlocked: isInteractionBlocked)
        return view
    }

    func updateNSView(_ view: EmbeddedBrowserPageContainer, context: Context) {
        view.update(session: session, tabID: tabID, webView: webView, interactionBlocked: isInteractionBlocked)
    }

    static func dismantleNSView(_ view: EmbeddedBrowserPageContainer, coordinator: ()) {
        view.detach()
    }
}

@MainActor
private final class EmbeddedBrowserPageContainer: NSView {
    private weak var session: EmbeddedBrowserSession?
    private var mountedTabID: UUID?
    private weak var mountedWebView: WKWebView?
    private var interactionBlocked = false

    func update(session: EmbeddedBrowserSession, tabID: UUID, webView: WKWebView, interactionBlocked: Bool) {
        if mountedWebView !== webView {
            detach()
            self.session = session
            mountedTabID = tabID
            try? session.presentTab(tabID, in: self)
            mountedWebView = webView
        }
        self.interactionBlocked = interactionBlocked
        if interactionBlocked { relinquishPageFocus() }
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
private struct EmbeddedBrowserAddressField: NSViewRepresentable {
    @Binding var text: String
    @Binding var isFocused: Bool
    let focusRequest: Int
    let blurRequest: Int
    let placeholder: String
    let typedPrefix: String
    let inlineCompletion: String?
    let onUserEdit: (String, Bool) -> Void
    let onMoveSelection: (Int) -> Bool
    let onSubmit: (String) -> Void
    let onCancel: () -> Void

    final class Field: NSTextField {
        var lastFocusRequest = 0
        var lastBlurRequest = 0
        var onFocusChange: ((Bool) -> Void)?
        private var selectAllAfterFirstMouseDown = false

        override func becomeFirstResponder() -> Bool {
            let accepted = super.becomeFirstResponder()
            guard accepted else { return false }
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
            super.selectText(sender)
            selectAllAfterFirstMouseDown = false
            if let editor = currentEditor(), window?.firstResponder === editor {
                onFocusChange?(true)
            }
        }

        override func textDidEndEditing(_ notification: Notification) {
            selectAllAfterFirstMouseDown = false
            super.textDidEndEditing(notification)
            onFocusChange?(false)
        }

        func focusAndSelect() {
            guard let window else { return }
            if let editor = currentEditor() as? NSTextView, window.firstResponder === editor {
                if !editor.hasMarkedText() { editor.selectAll(nil) }
            } else {
                window.makeFirstResponder(self)
                selectText(nil)
            }
        }

        func blurIfFocused() {
            guard let window, let editor = currentEditor(), window.firstResponder === editor else { return }
            window.makeFirstResponder(nil)
        }
    }

    @MainActor
    final class Coordinator: NSObject, NSTextFieldDelegate {
        var parent: EmbeddedBrowserAddressField
        var lastPublishedText: String
        var pendingDeletion = false

        init(_ parent: EmbeddedBrowserAddressField) {
            self.parent = parent
            self.lastPublishedText = parent.text
        }

        func controlTextDidChange(_ notification: Notification) {
            guard let sender = notification.object as? NSTextField else { return }
            let editor = sender.currentEditor() as? NSTextView
            if editor?.hasMarkedText() == true { return }
            let value = sender.stringValue
            let isDeletion = pendingDeletion || value.count < lastPublishedText.count
            pendingDeletion = false
            lastPublishedText = value
            parent.text = value
            parent.onUserEdit(value, isDeletion)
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
            case #selector(NSResponder.moveDown(_:)):
                return parent.onMoveSelection(1)
            case #selector(NSResponder.moveUp(_:)):
                return parent.onMoveSelection(-1)
            case #selector(NSResponder.insertNewline(_:)):
                let submitted = textView.string
                lastPublishedText = submitted
                parent.text = submitted
                parent.onSubmit(submitted)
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
        field.font = .systemFont(ofSize: BrowserChromeMetrics.textSize)
        field.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        field.setContentHuggingPriority(.defaultLow, for: .horizontal)
        field.setContentHuggingPriority(.required, for: .vertical)
        field.placeholderString = placeholder
        field.setAccessibilityLabel("Website address")
        field.setAccessibilityIdentifier("browser-address")
        field.identifier = NSUserInterfaceItemIdentifier("browser-address")
        field.stringValue = text
        field.lastFocusRequest = focusRequest
        field.lastBlurRequest = blurRequest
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
        if text != context.coordinator.lastPublishedText {
            context.coordinator.lastPublishedText = text
            if field.stringValue != text {
                field.stringValue = text
                if let editor = field.currentEditor() as? NSTextView, editor.string != text {
                    editor.string = text
                }
            }
        }
        if let completion = inlineCompletion,
           !typedPrefix.isEmpty,
           completion.hasPrefix(typedPrefix),
           completion.count > typedPrefix.count,
           let editor = field.currentEditor() as? NSTextView,
           field.window?.firstResponder === editor,
           !editor.hasMarkedText(),
           editor.string == typedPrefix,
           editor.selectedRange() == NSRange(location: typedPrefix.utf16.count, length: 0) {
            editor.string = completion
            editor.selectedRange = NSRange(
                location: typedPrefix.utf16.count,
                length: completion.utf16.count - typedPrefix.utf16.count
            )
            context.coordinator.lastPublishedText = completion
        }
        if field.lastFocusRequest != focusRequest {
            field.lastFocusRequest = focusRequest
            field.focusAndSelect()
        }
        if field.lastBlurRequest != blurRequest {
            field.lastBlurRequest = blurRequest
            field.blurIfFocused()
        }
    }
}

@MainActor
private struct AddressFieldClickTarget: NSViewRepresentable {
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
        view.onPress = onPress
        return view
    }

    func updateNSView(_ view: ClickView, context: Context) {
        view.onPress = onPress
    }
}
