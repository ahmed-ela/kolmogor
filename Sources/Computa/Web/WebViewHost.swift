import SwiftUI
import WebKit
import ImageIO

@MainActor
struct WebWorkspaceView: View {
    // Shared by the scene and AppKit so a window manager sees the same floor.
    static let minimumSize = CGSize(width: 480, height: 480)
    private static let wideChatWidth: CGFloat = 600
    private static let wideBrowserWidth: CGFloat = 360
    @Bindable var state: AppState
    let windowTabs: WorkspaceTabs

    init(state: AppState, window: WorkspaceTabs? = nil) {
        self.state = state
        self.windowTabs = window ?? state.workspaceTabs
    }

    @State private var showsAccessModeSettings = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.controlActiveState) private var controlActiveState

    @State private var trafficLightClearance: CGFloat = 0
    @State private var sidebarPeeked = false
    @State private var launcherError: String?
    @State private var launcherPresented = false
    @State private var editingBrowserID: UUID?
    @State private var addressFocusRequest = 0
    @State private var inlineAddressFocusRequest = 0
    @State private var tabSearchRequest = 0

    private var commandPanelPresented: Bool { launcherPresented || editingBrowserID != nil }

    var sidebarCollapseBinding: Binding<Bool> {
        Binding(get: { windowTabs.effectiveSidebarCollapsed }, set: { collapsed in
            state.workspaceWindows.withWindow(windowTabs) { state.isTaskSidebarCollapsed = collapsed }
        })
    }

    private func openBrowserAddress() {
        guard launcherAllowed, let id = state.addressableBrowserPage(in: windowTabs) else { return }
        if state.browserSession.workspaceBrowserTabs.contains(where: { $0.workspaceID == id && $0.isChatGPTWorkspace }) {
            // A general address always opens in WebKit, never in the signed-in profile.
            state.workspaceWindows.withWindow(windowTabs) {
                windowTabs.requestedBrowserAddress = state.newWorkspaceBrowserTab(besideChat: !windowTabs.isBrowserExpanded)
            }
            return
        }
        launcherPresented = false
        if (!state.mixesBrowserTabsInSidebar || windowTabs.isBrowserExpanded) && !windowTabs.showsPrimaryBrowser {
            editingBrowserID = nil
            inlineAddressFocusRequest &+= 1
        } else {
            editingBrowserID = id
            addressFocusRequest &+= 1
        }
    }

    private func openBrowserTabSearch() {
        guard launcherAllowed, !state.mixesBrowserTabsInSidebar || windowTabs.isBrowserExpanded, !windowTabs.showsPrimaryBrowser else { return }
        launcherPresented = false
        editingBrowserID = nil
        tabSearchRequest &+= 1
    }

    private func closeBrowserAddress() {
        let editedID = editingBrowserID
        editingBrowserID = nil
        guard launcherAllowed, let editedID, state.addressableBrowserPage(in: windowTabs) == editedID,
              let tab = state.browserSession.workspaceBrowserTabs.first(where: { $0.workspaceID == editedID }) else { return }
        state.browserSession.focusPageAfterEditing(tab.id)
    }

    private var launcherAllowed: Bool {
        windowTabs.presentedSheet == nil && !showsAccessModeSettings && !windowTabs.isAPIProvidersPresented
            && !state.approvalGateBlocksInteraction
    }

    private var findableTaskID: String? {
        guard launcherAllowed, !commandPanelPresented, !windowTabs.isBrowserExpanded, !windowTabs.showsPrimaryBrowser,
              !windowTabs.isReviewPresented else { return nil }
        return windowTabs.presentedTaskID
    }

    private func openLauncher() {
        guard launcherAllowed else { return }
        editingBrowserID = nil
        launcherError = nil
        launcherPresented = true
    }

    private func launch(_ destination: NewTabDestination, text: String) {
        guard launcherPresented, launcherAllowed, !windowTabs.isClosed else { return }
        state.workspaceWindows.withWindow(windowTabs) { openTab(destination, text: text) }
    }

    private func openTab(_ destination: NewTabDestination, text: String) {
        let query = text.trimmingCharacters(in: .whitespacesAndNewlines)
        switch destination {
        case .browser:
            let url: URL
            do { url = query.isEmpty ? EmbeddedBrowserURLPolicy.newTabURL : try EmbeddedBrowserURLPolicy.normalize(query) }
            catch { launcherError = error.localizedDescription; return }
            launcherPresented = false
            state.newWorkspaceBrowserTab(url: url, fromAddressBar: !query.isEmpty)
        case .agent:
            if state.isReviewPresented { state.toggleReview() }
            do {
                windowTabs.launcherChat = try state.launchNewAgent(prompt: query)
                launcherPresented = false
            } catch { launcherError = error.localizedDescription }
        }
    }

    var body: some View {
        GeometryReader { geometry in
            state.workspaceWindows.withWindow(windowTabs) { workspace(size: geometry.size, topInset: geometry.safeAreaInsets.top) }
        }
        .frame(minWidth: Self.minimumSize.width, minHeight: Self.minimumSize.height)
        .focusedSceneValue(\.tabWorkspace, state)
        .focusedSceneValue(\.workspaceSidebarCollapsed, launcherAllowed && !commandPanelPresented ? sidebarCollapseBinding : nil)
        .focusedSceneValue(\.browserPageCommandsAllowed, launcherAllowed && !commandPanelPresented)
        .onChange(of: windowTabs.effectiveSidebarCollapsed) { _, _ in sidebarPeeked = false }
        .onChange(of: windowTabs.isBrowserExpanded) { _, _ in sidebarPeeked = false }
        .onChange(of: findableTaskID) { _, id in
            if let request = windowTabs.conversationFind, request.taskID != id { windowTabs.conversationFind = nil }
        }
        .onChange(of: windowTabs.requestedBrowserAddress, initial: true) { _, requested in
            guard let requested else { return }
            windowTabs.requestedBrowserAddress = nil
            if requested == state.addressableBrowserPage(in: windowTabs) { openBrowserAddress() }
        }
        .onChange(of: windowTabs.launcherChat?.id) { _, request in
            if request != nil && windowTabs.showsNewAgent {
                launcherPresented = false
                editingBrowserID = nil
            }
        }
        .onChange(of: state.addressableBrowserPage(in: windowTabs)) { _, current in
            if current != editingBrowserID { editingBrowserID = nil }
        }
        .onChange(of: windowTabs.activeSpace.id) { _, _ in
            launcherPresented = false
            launcherError = nil
            editingBrowserID = nil
        }
        .onChange(of: commandPanelPresented) { _, presented in if presented { sidebarPeeked = false } }
        .onChange(of: launcherAllowed) { _, allowed in
            if !allowed {
                launcherPresented = false
                editingBrowserID = nil
                sidebarPeeked = false
            }
        }
    }

    @ViewBuilder private func titlebarAddressEditor(at anchor: Anchor<CGRect>?) -> some View {
        if let anchor, launcherAllowed, let editingBrowserID,
           let tab = state.browserSession.workspaceBrowserTabs.first(where: { $0.workspaceID == editingBrowserID }) {
            GeometryReader { geometry in
                let rect = geometry[anchor]
                Color.clear.contentShape(Rectangle()).onTapGesture(perform: closeBrowserAddress)
                BrowserAddressPalette(state: state, window: windowTabs, tab: tab, focusRequest: addressFocusRequest,
                                      titlebarHeight: rect.height, close: closeBrowserAddress)
                    .id(tab.id)
                    .frame(width: rect.width)
                    .offset(x: rect.minX, y: rect.minY)
            }
        }
    }

    private func browserPane(rowHeight: CGFloat, topInset: CGFloat, browserPrimary: Bool, titlebarAddress: Bool, windowAddress: Bool, sidebarWidth: CGFloat, leadingPeekOverflow: CGFloat = 0, pinnedLeadingRailWidth: CGFloat? = nil) -> some View {
        let selectedPageID = state.displayedBrowserTab?.id
        let edit: (() -> Void)? = titlebarAddress && !windowAddress ? { self.openBrowserAddress() } : nil
        return EmbeddedBrowserPane(
            session: state.browserSession,
            tabRowHeight: rowHeight,
            usesSidebarTabs: browserPrimary,
            workspacePageID: browserPrimary ? selectedPageID : nil,
            workspace: (state, windowTabs),
            openTitlebarAddress: edit,
            externalAddressFocusRequest: inlineAddressFocusRequest,
            externalTabSearchRequest: tabSearchRequest,
            reservesWindowTitlebar: windowAddress,
            showsNewTabButton: state.workspaceLayout.allowsBrowserSidePane,
            titlebarLeadingInset: titlebarAddress || windowTabs.isBrowserExpanded ? max(0, trafficLightClearance - sidebarWidth) : 0,
            titlebarTrailingInset: topInset > 0 && state.workspaceLayout.allowsBrowserSidePane
                ? BrowserTitlebarToggle(state: state, tabs: windowTabs).width : 0,
            leadingPeekOverflow: leadingPeekOverflow,
            pinnedLeadingRailWidth: pinnedLeadingRailWidth,
            isInteractionBlocked: state.approvalGateBlocksInteraction || commandPanelPresented,
            canLoadModels: state.canRefreshWebsiteModels,
            modelSetupStatus: state.websiteModelSetupStatus(for:),
            onLoadModels: { id in Task { await state.loadSignedInModels(tabID: id) } },
            canConfigureKimiProfile: state.canConfigureKimiProfile,
            onSwitchKimiProfile: state.switchKimiSignInProfile(from:),
            onCloseTab: { tab in state.workspaceWindows.withWindow(windowTabs) { state.closeWorkspaceTab(tab) } },
            onClose: {
                guard state.workspaceLayout.allowsBrowserSidePane else { return }
                windowTabs.browserIsPrimary = false
                state.workspaceWindows.withWindow(windowTabs) { state.isBrowserPresented = false }
            }
        )
    }

    @ViewBuilder
    private func workspacePanes(@ViewBuilder content: () -> some View) -> some View {
        if state.workspaceLayout.allowsBrowserSidePane {
            HSplitView(content: content)
        } else {
            // The mixed sidebar has a fixed width and draws its own edge below the title bar.
            HStack(spacing: 0, content: content)
        }
    }

    private func workspace(size: CGSize, topInset: CGFloat) -> some View {
        // Align the sidebar and any visible pane controls with the native title bar.
        let rowHeight = BrowserChromeMetrics.headerHeight(nativeInset: topInset, scaled: state.workspaceLayout.allowsBrowserSidePane)
        let browserPrimary = state.primaryBrowserID != nil && state.shouldPresentBrowserPane
        let sidebarOnly = browserPrimary || (windowTabs.isBrowserExpanded && state.shouldPresentBrowserPane)
        let titlebarAddress = browserPrimary && state.browserAddressPlacement == .titleBar
        let windowAddress = titlebarAddress && !state.workspaceLayout.allowsBrowserSidePane
        let compact = state.isTaskSidebarCollapsed && !sidebarPeeked
        let selectedPageID = state.displayedBrowserTab?.id
        var snapshot = WebUISnapshot(state: state, titlebarHeight: rowHeight)
        let sidebarWidth = compact ? snapshot.sidebarRail.width : snapshot.sidebarRail.expandedWidth
        let pinnedSidebarWidth = state.isTaskSidebarCollapsed ? snapshot.sidebarRail.width : snapshot.sidebarRail.expandedWidth
        let pinnedLeadingRailWidth: CGFloat? = sidebarOnly && state.isTaskSidebarCollapsed ? snapshot.sidebarRail.width : nil
        let peekOverflow = sidebarOnly && state.isTaskSidebarCollapsed && sidebarPeeked
            ? snapshot.sidebarRail.expandedWidth - snapshot.sidebarRail.width
            : 0
        // Keep both panes usable in a narrow tile. The chat always stays in
        // the same split item, so crossing the breakpoint cannot lose a draft.
        let narrow = size.width < Self.wideChatWidth + Self.wideBrowserWidth + 1
        let stacked = narrow && !sidebarOnly && state.shouldPresentBrowserPane && state.workspaceLayout.allowsBrowserSidePane
        let lowerHeight = stacked ? floor(size.height / 2) : 0
        snapshot.trafficLightClearance = trafficLightClearance
        snapshot.isTaskSidebarPeeked = sidebarPeeked
        snapshot.canViewConversation = !sidebarOnly && controlActiveState == .key && launcherAllowed && !commandPanelPresented
        return ZStack(alignment: .center) {
            VStack(spacing: 0) {
                workspacePanes {
                    CodexWebView(
                        state: state, windowTabs: windowTabs,
                        snapshot: snapshot,
                        sidebarControlsEnabled: launcherAllowed && !commandPanelPresented,
                        setTrafficLightClearance: { trafficLightClearance = $0 },
                        setSidebarPeeked: { sidebarPeeked = $0 },
                        openTabLauncher: openLauncher,
                        openBrowserAddress: openBrowserAddress,
                        openBrowserTabSearch: openBrowserTabSearch,
                        consumeLauncherChat: { id, request in
                            guard windowTabs.launcherChat?.taskID == id, windowTabs.launcherChat?.id == request else { return false }
                            windowTabs.launcherChat = nil
                            return windowTabs.presentedTaskID == id && !windowTabs.showsPrimaryBrowser && !windowTabs.isBrowserExpanded && launcherAllowed && !commandPanelPresented
                        },
                        showAccessModeSettings: { showsAccessModeSettings = true }
                    )
                    .modifier(WorkspaceShellWidth(browserPrimary: sidebarOnly, sidebarWidth: sidebarWidth,
                                                  chatMinimum: narrow ? 0 : min(Self.wideChatWidth, floor((size.width - 1) / 2))))
                    .animation(
                        sidebarOnly && !reduceMotion ? .timingCurve(SidebarRail.transitionCurve, duration: SidebarRail.transitionDuration) : nil,
                        value: compact
                    )
                    // Each split item has its own safe area. Let the web sidebar
                    // paint behind the traffic lights using its actual width and theme.
                    .ignoresSafeArea(.container, edges: .top)

                    // External pages are sibling views, never children of the
                    // privileged Octane document or its script-message bridge.
                    // Hiding the pane preserves the session and every tab.
                    if state.shouldPresentBrowserPane && !stacked {
                        AnimatedPeekOverflow(overflow: peekOverflow) { animatedOverflow in
                            browserPane(rowHeight: rowHeight, topInset: topInset, browserPrimary: browserPrimary, titlebarAddress: titlebarAddress, windowAddress: windowAddress, sidebarWidth: pinnedSidebarWidth, leadingPeekOverflow: animatedOverflow, pinnedLeadingRailWidth: pinnedLeadingRailWidth)
                        }
                        .animation(
                            sidebarOnly && !reduceMotion ? .timingCurve(SidebarRail.transitionCurve, duration: SidebarRail.transitionDuration) : nil,
                            value: peekOverflow
                        )
                        .frame(minWidth: narrow ? 0 : Self.wideBrowserWidth, idealWidth: 640, maxWidth: .infinity, maxHeight: .infinity)
                        .background {
                            if !sidebarOnly, let request = windowTabs.requestedBalancedSplit {
                                InitialBrowserSplit {
                                    guard windowTabs.requestedBalancedSplit == request else { return false }
                                    windowTabs.requestedBalancedSplit = nil
                                    return true
                                }
                            }
                        }
                        .ignoresSafeArea(.container, edges: .top)
                        // When this pane opens, the chat already occupies the whole split.
                        // Give the new pane room above its minimum before growing the chat.
                        .layoutPriority(1)
                    }
                }
                if stacked {
                    Divider()
                    browserPane(rowHeight: rowHeight, topInset: 0, browserPrimary: false, titlebarAddress: false, windowAddress: false, sidebarWidth: sidebarWidth)
                        .frame(height: lowerHeight)
                        .task(id: windowTabs.requestedBalancedSplit) { windowTabs.requestedBalancedSplit = nil }
                }
            }
            .overlay(alignment: .top) {
                if windowAddress, let tab = state.displayedBrowserTab {
                    VStack(spacing: 0) {
                        BrowserTitlebarAddressControls(session: state.browserSession, tab: tab, rowHeight: rowHeight,
                                                       edit: openBrowserAddress, allowSiteInfo: {
                                !state.approvalGateBlocksInteraction && windowTabs.presentedSheet == nil && !windowTabs.isClosed
                                    && windowTabs.selectedPage == tab.workspaceID && !commandPanelPresented
                            })
                            .buttonStyle(.plain)
                            .padding(.horizontal, 8)
                            .padding(.leading, trafficLightClearance)
                            .frame(height: rowHeight)
                        Divider()
                    }
                    .background(Color(nsColor: .windowBackgroundColor))
                }
            }
            .allowsHitTesting(!state.approvalGateBlocksInteraction && !commandPanelPresented)
            .accessibilityHidden(state.approvalGateBlocksInteraction || commandPanelPresented)
            .disabled(state.approvalGateBlocksInteraction)
            .overlayPreferenceValue(BrowserAddressBounds.self) { anchor in
                if titlebarAddress { titlebarAddressEditor(at: anchor) }
            }

            if !titlebarAddress, let editingBrowserID, launcherAllowed,
               let tab = state.browserSession.workspaceBrowserTabs.first(where: { $0.workspaceID == editingBrowserID }) {
                ZStack(alignment: Alignment(horizontal: .center, vertical: .commandFieldCenter)) {
                    Color.black.opacity(0.10)
                        .onTapGesture(perform: closeBrowserAddress)
                        .alignmentGuide(.commandFieldCenter) { $0.height / 3 }
                    BrowserAddressPalette(state: state, window: windowTabs, tab: tab, focusRequest: addressFocusRequest, close: closeBrowserAddress)
                        .id(tab.id)
                }
            } else if launcherPresented && launcherAllowed {
                Color.black.opacity(0.10).onTapGesture { launcherPresented = false }
                WorkspaceTabLauncher(library: state.browserSession.historyLibrary,
                                     error: launcherError, protectFocus: { field, active in
                    if let selectedPageID { state.browserSession.protectCommandField(field, on: selectedPageID, active: active) }
                }, launch: launch, openPage: { url, choice in
                    guard launcherPresented, launcherAllowed else { return }
                    launcherPresented = false
                    state.workspaceWindows.withWindow(windowTabs) {
                        _ = state.newWorkspaceBrowserTab(url: url, fromAddressBar: true, choice: choice)
                    }
                }, cancel: { launcherPresented = false })
            }

            // The web surface stays inert through approval settlement.
            if state.resolvingApprovalIDs.isEmpty,
               let request = state.presentedApproval {
                Color.black.opacity(0.16)
                    .onTapGesture { } // Outside clicks never resolve an approval.
                    .accessibilityHidden(true)

                NativeApprovalGate(
                    request: request,
                    remainingCount: max(0, state.pendingApprovals.count - 1),
                    isResolving: state.resolvingApprovalIDs.contains(request.id)
                ) { approved in
                    Task { @MainActor in
                        await state.resolveApproval(request, approved: approved)
                    }
                }
                .padding(24)
            }
        }
        .overlay(alignment: .bottomLeading) {
            // WebKit reserves this part of the task sidebar. Keep its native
            // controls above the approval shield and outside the web bridge.
            if state.presentedSheet == nil {
                NativeRuntimeStatusBar(state: state, compact: compact, iconCenter: snapshot.sidebarRail.iconCenter)
                    .frame(maxWidth: compact ? snapshot.sidebarRail.width : 190, alignment: .leading)
                    .frame(height: 34)
                    .padding(.bottom, lowerHeight)
            }
        }
        .ignoresSafeArea()
        // A detached WKWebView is not a visible WebKit page. Keep owned model
        // views attached and renderable without showing or focusing them.
        .background(Color(nsColor: .windowBackgroundColor))
        .background {
            EmbeddedModelRenderHost(session: state.browserSession)
                .allowsHitTesting(false)
                .accessibilityHidden(true)
        }
        .onAppear { state.browserSession.enableWorkspaceFavicons() }
        .onChange(of: windowTabs.presentedSheet) { _, sheet in
            if sheet != .settings { showsAccessModeSettings = false }
        }
        .alert("Couldn’t open a browser tab", isPresented: Binding(
            get: { windowTabs.browserTabOpenError != nil }, set: { if !$0 { windowTabs.browserTabOpenError = nil } }
        )) { Button("OK") { windowTabs.browserTabOpenError = nil } } message: {
            Text(windowTabs.browserTabOpenError ?? "")
        }
        .sheet(isPresented: $showsAccessModeSettings) {
            NativeAccessModeSettings(state: state)
        }
        .sheet(isPresented: Binding(get: { windowTabs.isAPIProvidersPresented && !state.approvalGateBlocksInteraction },
            set: { windowTabs.isAPIProvidersPresented = $0 })) {
            APIProviderSettingsView(settings: state.apiProviderSettings, alibabaSetupID: state.alibabaSetupID)
        }
    }
}

/// Apply the initial divider once, after the new pane has joined its real
/// split view. Afterwards AppKit owns the divider, including user drags.
private struct InitialBrowserSplit: NSViewRepresentable {
    let consume: @MainActor () -> Bool
    final class Probe: NSView {
        var consume: (@MainActor () -> Bool)?
        private var scheduled = false
        override func viewDidMoveToWindow() { super.viewDidMoveToWindow(); schedule() }
        override func layout() { super.layout(); schedule() }
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
        func schedule() {
            guard !scheduled, window != nil, consume != nil else { return }
            scheduled = true
            Task { @MainActor [weak self] in
                guard let self else { return }
                defer { scheduled = false }
                var ancestor = superview
                while let v = ancestor {
                    if let split = v as? NSSplitView, split.isVertical, split.arrangedSubviews.count == 2,
                       split.bounds.width > 1, consume?() == true {
                        split.setPosition(floor((split.bounds.width - split.dividerThickness) / 2), ofDividerAt: 0)
                        return
                    }
                    ancestor = v.superview
                }
            }
        }
    }
    func makeNSView(context: Context) -> Probe { Probe() }
    func updateNSView(_ view: Probe, context: Context) { view.consume = consume; view.schedule() }
}

// Lay out each intermediate split width. An implicit animation on the WebKit
// surface itself shifts its contents around the center as it resizes.
private nonisolated struct WorkspaceShellWidth: AnimatableModifier {
    let browserPrimary: Bool
    var sidebarWidth: CGFloat
    let chatMinimum: CGFloat

    var animatableData: CGFloat {
        get { sidebarWidth }
        set { sidebarWidth = newValue }
    }

    func body(content: Content) -> some View {
        content
            .frame(minWidth: browserPrimary ? sidebarWidth : chatMinimum,
                   idealWidth: browserPrimary ? sidebarWidth : 640,
                   maxWidth: browserPrimary ? sidebarWidth : .infinity,
                   maxHeight: .infinity, alignment: .leading)
            .transaction { if browserPrimary { $0.animation = nil } }
    }
}

private struct AnimatedPeekOverflow<Content: View>: View, Animatable {
    var overflow: CGFloat
    let content: (CGFloat) -> Content

    nonisolated var animatableData: CGFloat {
        get { overflow }
        set { overflow = newValue }
    }

    var body: some View {
        content(overflow)
    }
}

@MainActor
private struct CodexWebView: NSViewRepresentable {
    let state: AppState
    let windowTabs: WorkspaceTabs
    let snapshot: WebUISnapshot
    let sidebarControlsEnabled: Bool
    let setTrafficLightClearance: (CGFloat) -> Void
    let setSidebarPeeked: (Bool) -> Void
    let openTabLauncher: () -> Void
    let openBrowserAddress: () -> Void
    let openBrowserTabSearch: () -> Void
    let consumeLauncherChat: (String, UUID) -> Bool
    let showAccessModeSettings: () -> Void

    func makeCoordinator() -> WebBridge {
        WebBridge(state: state, window: windowTabs, consumeLauncherChat: consumeLauncherChat, showAccessModeSettings: showAccessModeSettings)
    }

    func makeNSView(context: Context) -> WKWebView {
        let controller = WKUserContentController()
        controller.add(context.coordinator, name: WebBridge.handlerName)
        controller.addScriptMessageHandler(context.coordinator, contentWorld: .page, name: WebBridge.quotaHandler)
        if WebBridge.diagnosticsEnabled {
            controller.addUserScript(WKUserScript(
                source: WebBridge.diagnosticBootstrapScript,
                injectionTime: .atDocumentStart,
                forMainFrameOnly: true
            ))
        }

        let configuration = WKWebViewConfiguration()
        configuration.userContentController = controller
        configuration.websiteDataStore = .nonPersistent()
        configuration.preferences.isElementFullscreenEnabled = false
        configuration.defaultWebpagePreferences.allowsContentJavaScript = true
        configuration.setURLSchemeHandler(
            WebUIResourceSchemeHandler(avatarStore: state.agentAvatarStore, chatImageStore: state.chatImageStore) { [weak state, weak windowTabs] taskID, entryID, path in
                guard let state, let windowTabs, !windowTabs.isClosed else { return nil }
                return state.workspaceWindows.withWindow(windowTabs) {
                    guard let task = state.selectedTask, task.id == taskID,
                          let reply = task.entries.first(where: { $0.id == entryID && $0.kind == .assistant }),
                          reply.body.contains("](\(path))")
                              || reply.body.contains("](<\(path)>)")
                              || reply.body.contains("](\(path) ") else { return nil }
                    var roots: [String] = []
                    if task.workspace.hasPrefix("/"), task.workspace != "/" {
                        roots.append(task.workspace)
                    }
                    if let artifact = task.artifactDirectory,
                       WorkspacePNGReader.isTrustedArtifactDirectory(artifact) {
                        roots.append(artifact)
                    }
                    return roots.isEmpty ? nil : roots
                }
            },
            forURLScheme: WebUIResourceLocator.scheme
        )

        let webView = WindowConfiguredWebView(frame: .zero, configuration: configuration)
        webView.openTabLauncher = openTabLauncher
        webView.openBrowserAddress = openBrowserAddress
        webView.openBrowserTabSearch = openBrowserTabSearch
        webView.windowTabs = windowTabs
        webView.browserCommandsAllowed = sidebarControlsEnabled
        context.coordinator.onThreadTitleBounds = { [weak webView] id, rect in
            if let rect { webView?.threadTitle = (id, rect) }
            else if webView?.threadTitle?.id == id { webView?.threadTitle = nil }
        }
        context.coordinator.onComposerReady = { [weak webView] request in
            webView?.deliverComposerInput(for: request)
        }
        webView.configureTitlebarControls(state: state, tabs: windowTabs)
        webView.navigationDelegate = context.coordinator
        webView.setValue(false, forKey: "drawsBackground")
        webView.allowsMagnification = false
        webView.allowsBackForwardNavigationGestures = false
#if DEBUG
        webView.isInspectable = true
#endif
        webView.onTrafficLightClearance = setTrafficLightClearance
        webView.rail.onHover = setSidebarPeeked
        context.coordinator.attach(webView: webView)
        context.coordinator.update(snapshot: snapshot)

        if WebUIResourceLocator.indexURL != nil {
            webView.load(URLRequest(url: WebUIResourceLocator.appURL))
        } else {
            webView.loadHTMLString(Self.missingResourceHTML, baseURL: nil)
        }

        return webView
    }

    func updateNSView(_ webView: WKWebView, context: Context) {
        let shell = webView as? WindowConfiguredWebView
        let compact = snapshot.isTaskSidebarCollapsed && !snapshot.isTaskSidebarPeeked
        let railWidth = compact ? snapshot.sidebarRail.width : snapshot.sidebarRail.expandedWidth
        shell?.discardStaleComposerInput()
        shell?.sidebarWidth = railWidth
        shell?.browserCommandsAllowed = sidebarControlsEnabled
        shell?.resizeBrowserTitlebarControls()
        shell?.trackSidebar(width: snapshot.isTaskSidebarCollapsed && sidebarControlsEnabled ? railWidth : 0)
        webView.needsLayout = true
        context.coordinator.update(snapshot: snapshot)
    }

    static func dismantleNSView(_ webView: WKWebView, coordinator: WebBridge) {
        webView.configuration.userContentController.removeScriptMessageHandler(
            forName: WebBridge.handlerName
        )
        webView.configuration.userContentController.removeScriptMessageHandler(forName: WebBridge.quotaHandler, contentWorld: .page)
        webView.navigationDelegate = nil
    }

    private static let missingResourceHTML = """
    <!doctype html>
    <meta charset="utf-8">
    <style>
      body { font: 14px -apple-system; margin: 0; min-height: 100vh; display: grid;
             place-items: center; color: #555; background: #f8f8f7; }
      main { text-align: center; max-width: 420px; }
    </style>
    <main><h2>Kolmogor UI is unavailable</h2>
    <p>The bundled Octane assets could not be found. Rebuild WebUI before packaging the app.</p></main>
    """
}

@MainActor
protocol ChatPasteboardSource: AnyObject {
    var pasteboardForImagePaste: () -> NSPasteboard { get set }
}

@MainActor
private final class WindowConfiguredWebView: WKWebView, ChatPasteboardSource {
    // Only read on the user's paste gesture. Tests supply a private pasteboard.
    var pasteboardForImagePaste: () -> NSPasteboard = { .general }
    weak var windowTabs: WorkspaceTabs?
    var threadTitle: (id: String, rect: CGRect)?
    var sidebarWidth = SidebarRail.expandedWidth
    var browserCommandsAllowed = true
    var openTabLauncher: (() -> Void)?
    var openBrowserAddress: (() -> Void)?
    var openBrowserTabSearch: (() -> Void)?
    let rail = SidebarRail()
    var onTrafficLightClearance: ((CGFloat) -> Void)?
    private var lastTrafficLightClearance: CGFloat?

    // The native view can receive typing before the local document has painted its composer.
    // Keep those events in this window and deliver them once to the acknowledged focus request.
    private var pendingComposerRequest: UUID?
    private var pendingComposerInput: [NSEvent] = []

    private var composerFocusRequest: UUID? {
        guard let tabs = windowTabs, !tabs.isClosed, !tabs.isBrowserExpanded, tabs.showsNewAgent,
              let request = tabs.launcherChat, request.taskID == tabs.presentedTaskID,
              tabs.presentedSheet == nil, !tabs.isAPIProvidersPresented, state?.approvalGateBlocksInteraction == false
        else { return nil }
        return request.id
    }

    func discardStaleComposerInput() {
        if pendingComposerRequest != composerFocusRequest {
            pendingComposerInput.removeAll()
            pendingComposerRequest = nil
        }
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        guard event.type == .keyDown, event.charactersIgnoringModifiers?.lowercased() == "v",
              event.modifierFlags.intersection([.command, .control, .option, .shift]) == .command,
              let responder = window?.firstResponder as? NSView,
              responder === self || responder.isDescendant(of: self),
              let tabs = windowTabs, !tabs.isClosed, !tabs.isBrowserExpanded, !tabs.showsPrimaryBrowser,
              !tabs.isReviewPresented, tabs.presentedSheet == nil, !tabs.isAPIProvidersPresented,
              state?.approvalGateBlocksInteraction == false, let taskID = tabs.presentedTaskID,
              WebUIResourceLocator.contains(url) else { return super.performKeyEquivalent(with: event) }
        let board = pasteboardForImagePaste()
        let jpeg = NSPasteboard.PasteboardType("public.jpeg")
        // Finder copies file URLs, not pixels. Read only a single, explicitly
        // pasted image file; never treat clipboard prose or a web URL as a path.
        if board.availableType(from: [.png, jpeg, .tiff]) == nil,
           board.types?.contains(.fileURL) == true,
           let urls = board.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL],
           urls.count == 1, let file = urls.first, file.isFileURL,
           ["png", "jpeg", "jpg"].contains(file.pathExtension.lowercased()) {
            let pasteID = UUID().uuidString
            notifyImagePaste(taskID: taskID, url: nil, pasteID: pasteID, reading: true)
            Task { [weak self] in
                let image = await Task.detached(priority: .userInitiated) { Self.readCopiedImage(file) }.value
                guard let self, WebUIResourceLocator.contains(self.url) else { return }
                self.notifyImagePaste(taskID: taskID, url: image?.dataURL, pasteID: pasteID)
            }
            return true
        }
        guard let type = board.availableType(from: [.png, jpeg, .tiff]), let raw = board.data(forType: type),
              let bytes = type == .tiff ? Self.clipboardPNG(fromTIFF: raw) : raw,
              !bytes.isEmpty, bytes.count <= ChatInputImage.maximumBytes else {
            // Let WebKit handle text, file URLs and formats it can normalize.
            return super.performKeyEquivalent(with: event)
        }
        let url = "data:" + (type == jpeg ? "image/jpeg" : "image/png") + ";base64," + bytes.base64EncodedString()
        notifyImagePaste(taskID: taskID, url: url)
        return true
    }

    private func notifyImagePaste(taskID: String, url: String?, pasteID: String = "", reading: Bool = false) {
        callAsyncJavaScript("window.dispatchEvent(new CustomEvent('chat-image-paste', {detail}));",
                            arguments: ["detail": ["taskID": taskID, "url": url ?? "", "id": pasteID, "reading": reading] as [String: Any]],
                            in: nil, in: .page) { _ in }
    }

    private nonisolated static func readCopiedImage(_ file: URL) -> ChatInputImage? {
        let fd = open(file.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { return nil }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
              (1...Int64(ChatInputImage.maximumBytes)).contains(info.st_size),
              let bytes = try? handle.read(upToCount: ChatInputImage.maximumBytes + 1) else { return nil }
        return ChatInputImage(mime: file.pathExtension.lowercased() == "png" ? "image/png" : "image/jpeg", bytes: bytes)
    }

    // Some AppKit applications put only TIFF on the clipboard. Bound both the
    // source and decoded bitmap, then give the model a broadly supported PNG.
    private static func clipboardPNG(fromTIFF bytes: Data) -> Data? {
        guard bytes.count <= 32 * 1024 * 1024,
              let source = CGImageSourceCreateWithData(bytes as CFData, nil),
              CGImageSourceGetType(source) as String? == "public.tiff",
              let image = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceThumbnailMaxPixelSize: 2048,
                kCGImageSourceCreateThumbnailWithTransform: true
              ] as CFDictionary) else { return nil }
        let data = NSMutableData()
        guard let output = CGImageDestinationCreateWithData(data, "public.png" as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(output, image, nil)
        guard CGImageDestinationFinalize(output) else { return nil }
        return data as Data
    }

    override func keyDown(with event: NSEvent) {
        guard event.modifierFlags.intersection([.command, .control]).isEmpty,
              let request = composerFocusRequest
        else { super.keyDown(with: event); return }
        discardStaleComposerInput()
        pendingComposerRequest = request
        pendingComposerInput.append(event)
    }

    override func keyUp(with event: NSEvent) {
        guard let request = pendingComposerRequest, composerFocusRequest == request,
              pendingComposerInput.contains(where: { $0.type == .keyDown && $0.keyCode == event.keyCode })
        else { super.keyUp(with: event); return }
        pendingComposerInput.append(event)
    }

    func deliverComposerInput(for request: UUID) {
        guard pendingComposerRequest == request else { return }
        let input = pendingComposerInput
        pendingComposerInput.removeAll()
        pendingComposerRequest = nil
        for event in input {
            if event.type == .keyDown { super.keyDown(with: event) }
            else { super.keyUp(with: event) }
        }
    }

    @objc private func titlebarDidChange(_ notification: Notification) { updateTrafficLightClearance() }

    private func updateTrafficLightClearance() {
        guard let window else { return }
        let frames = [NSWindow.ButtonType.closeButton, .miniaturizeButton, .zoomButton].compactMap { kind -> CGRect? in
            guard let button = window.standardWindowButton(kind), button.window === window,
                  !button.isHiddenOrHasHiddenAncestor, !button.bounds.isEmpty else { return nil }
            return button.convert(button.bounds, to: nil)
        }
        // Reserve the window controls and their outer margin only in the browser toolbar.
        let lights = (frames.map(\.maxX).max() ?? 0) + (frames.map(\.minX).min() ?? 0)
        let leadingEdge = titlebarControls.filter { $0.layoutAttribute == .left && $0.view.window === window }
            .map { $0.view.convert($0.view.bounds, to: nil).maxX }.max() ?? 0
        let clearance = max(lights, leadingEdge)
        guard clearance != lastTrafficLightClearance else { return }
        lastTrafficLightClearance = clearance
        // AppKit can lay out the title bar during a SwiftUI update.
        DispatchQueue.main.async { [weak self, weak window] in
            guard let self, let window, self.window === window, self.lastTrafficLightClearance == clearance else { return }
            self.onTrafficLightClearance?(clearance)
        }
    }

    private var trackedWidth: CGFloat = 0
    private var railArea: NSTrackingArea?
    private var titlebarControls: [NSTitlebarAccessoryViewController] = []

    private weak var state: AppState?
    private let compose = NSButton()

    func configureTitlebarControls(state: AppState, tabs: WorkspaceTabs) {
        self.state = state
        if !state.mixesBrowserTabsInSidebar {
            titlebarControls = [accessory(.left, SidebarTitlebarToggle(state: state, tabs: tabs))]
        }
        guard state.workspaceLayout.allowsBrowserSidePane else { return }
        titlebarControls.append(accessory(.right, BrowserTitlebarToggle(state: state, tabs: tabs)))
        guard state.mixesBrowserTabsInSidebar else { return }
        compose.image = NSImage(systemSymbolName: "square.and.pencil", accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: NSFont.systemFontSize * BrowserChromeMetrics.topBarScale, weight: .regular))
        compose.imagePosition = .imageOnly
        compose.bezelStyle = .accessoryBarAction
        compose.showsBorderOnlyWhileMouseInside = true
        compose.setAccessibilityLabel("New agent")
        compose.identifier = .init("chat-new")
        compose.toolTip = "New agent (⇧⌘N)"
        compose.target = self
        compose.action = #selector(createChat)
        compose.isHidden = true
        addSubview(compose)
    }

    func resizeBrowserTitlebarControls() {
        guard let state, let windowTabs,
              let view = titlebarControls.first(where: { $0.layoutAttribute == .right })?.view else { return }
        // AppKit sizes an accessory from its initial frame. Keep that frame and
        // the address bar's reserved inset in sync when a window gains/loses a rail.
        let width = BrowserTitlebarToggle(state: state, tabs: windowTabs).width
        if view.frame.width != width { view.setFrameSize(NSSize(width: width, height: view.frame.height)) }
    }

    func trackSidebar(width: CGFloat) {
        guard width != trackedWidth else { return }
        trackedWidth = width
        updateTrackingAreas()
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        // One tracking rectangle spans the list, title bar and Settings footer,
        // including the handoff from the trusted web view to a native browser tab.
        let rect = NSRect(x: bounds.minX, y: bounds.minY, width: min(trackedWidth, bounds.width), height: bounds.height)
        if railArea?.rect == rect { return }
        if let railArea { removeTrackingArea(railArea); self.railArea = nil }
        guard !rect.isEmpty else { return }
        var options: NSTrackingArea.Options = [.mouseEnteredAndExited, .activeInKeyWindow]
        if trackedWidth == (state?.mixesBrowserTabsInSidebar == false ? SidebarRailGeometry.agents.expandedWidth : SidebarRail.expandedWidth) { options.insert(.assumeInside) }
        let area = NSTrackingArea(rect: rect, options: options, owner: rail, userInfo: nil)
        addTrackingArea(area)
        railArea = area
    }

    override func layout() {
        super.layout()
        updateTrafficLightClearance()
        guard let window, let state, let windowTabs, compose.superview != nil else { return }
        compose.isHidden = !window.styleMask.contains(.titled) || windowTabs.presentedSheet != nil || windowTabs.showsPrimaryBrowser || windowTabs.isBrowserExpanded
        compose.isEnabled = !state.approvalGateBlocksInteraction
        guard !compose.isHidden else { return }
        let height = window.frame.height - window.contentLayoutRect.maxY
        let buttonWidth: CGFloat = 31
        let buttonHeight: CGFloat = 24
        let top = BrowserChromeMetrics.headerHeight(nativeInset: height, scaled: state.workspaceLayout.allowsBrowserSidePane) / 2 - buttonHeight / 2
        let trailing = windowTabs.browserSidePaneOpen ? 6 : BrowserTitlebarToggle(state: state, tabs: windowTabs).width + 4
        compose.frame = NSRect(x: bounds.maxX - trailing - buttonWidth,
                               y: isFlipped ? bounds.minY + top : bounds.maxY - top - buttonHeight,
                               width: buttonWidth, height: buttonHeight)
    }

    @objc private func createChat() {
        guard let state, let windowTabs, !state.approvalGateBlocksInteraction, windowTabs.presentedSheet == nil else { return }
        _ = state.workspaceWindows.withWindow(windowTabs) { state.presentNewAgent() }
        guard WebUIResourceLocator.contains(url) else { return }
        evaluateJavaScript("document.dispatchEvent(new Event('kolmogor-clear-chat-search'))")
    }

    private func accessory(_ edge: NSLayoutConstraint.Attribute, _ content: some View) -> NSTitlebarAccessoryViewController {
        let controller = NSTitlebarAccessoryViewController()
        let control = NSHostingView(rootView: content)
        control.setFrameSize(control.fittingSize)
        controller.view = control
        controller.layoutAttribute = edge
        return controller
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        // Keep the blank title bar draggable; only real controls participate in hit testing.
        if compose.superview != nil, !compose.isHidden, let superview, compose.frame.contains(convert(point, from: superview)) { return compose }
        if let window, let superview, superview.convert(point, to: nil).y >= window.contentLayoutRect.maxY {
            if let title = threadTitle, let tabs = windowTabs, title.id == tabs.presentedTaskID,
               !tabs.showsPrimaryBrowser, !tabs.isBrowserExpanded {
                let local = convert(point, from: superview)
                let css = CGPoint(x: local.x - bounds.minX, y: isFlipped ? local.y - bounds.minY : bounds.maxY - local.y)
                if title.rect.contains(css) { return super.hitTest(point) }
            }
            return nil
        }
        return super.hitTest(point)
    }

    @objc private func handleBrowserAddressRequest(_ notification: Notification) { openBrowserAddress?() }

    @objc private func handleBrowserTabSearchRequest(_ notification: Notification) { openBrowserTabSearch?() }

    @objc private func handleTabLauncherRequest(_ notification: Notification) {
        openTabLauncher?()
    }

    @objc private func windowResignedKey(_ notification: Notification) { rail.onHover(false) }

    override func viewWillMove(toWindow newWindow: NSWindow?) {
        if let window {
            lastTrafficLightClearance = nil
            NotificationCenter.default.removeObserver(self, name: NSWindow.didUpdateNotification, object: window)
            NotificationCenter.default.removeObserver(self, name: NSView.frameDidChangeNotification, object: nil)
            NotificationCenter.default.removeObserver(self, name: NSWindow.didResignKeyNotification, object: window)
            NotificationCenter.default.removeObserver(self, name: WorkspaceTabLauncher.requestNotification, object: window)
            NotificationCenter.default.removeObserver(self, name: BrowserAddressPalette.requestNotification, object: window)
            NotificationCenter.default.removeObserver(self, name: WorkspaceWindowHosting.browserTabSearchRequestNotification, object: window)
        }
        if let window, window !== newWindow, window.styleMask.contains(.titled) {
            for control in titlebarControls {
                if let index = window.titlebarAccessoryViewControllers.firstIndex(of: control) {
                    window.removeTitlebarAccessoryViewController(at: index)
                }
            }
        }
        super.viewWillMove(toWindow: newWindow)
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        guard let window else { return }
        NotificationCenter.default.addObserver(self, selector: #selector(windowResignedKey(_:)), name: NSWindow.didResignKeyNotification, object: window)
        NotificationCenter.default.addObserver(self, selector: #selector(handleBrowserAddressRequest(_:)),
                                               name: BrowserAddressPalette.requestNotification, object: window)
        NotificationCenter.default.addObserver(self, selector: #selector(handleBrowserTabSearchRequest(_:)),
                                               name: WorkspaceWindowHosting.browserTabSearchRequestNotification, object: window)
        NotificationCenter.default.addObserver(self, selector: #selector(handleTabLauncherRequest(_:)),
                                               name: WorkspaceTabLauncher.requestNotification, object: window)
        NotificationCenter.default.addObserver(self, selector: #selector(titlebarDidChange(_:)),
                                               name: NSWindow.didUpdateNotification, object: window)
        if let state, let windowTabs {
            state.windowHosting.attach(
                window,
                tabs: windowTabs,
                sidebar: self,
                width: { [weak self] in self?.sidebarWidth ?? 0 },
                browserCommandsAllowed: { [weak self] in self?.browserCommandsAllowed ?? false }
            )
        }
        window.title = "Kolmogor"
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
        window.styleMask.insert(.fullSizeContentView)
        window.minSize = WebWorkspaceView.minimumSize
        guard window.styleMask.contains(.titled) else { return }
        if state?.workspaceLayout.allowsBrowserSidePane == true {
            if window.toolbar == nil {
                let toolbar = NSToolbar(identifier: "KolmogorWindowTitlebar")
                toolbar.displayMode = .iconOnly
                window.toolbar = toolbar
            }
            window.toolbarStyle = .unifiedCompact
        }
        for kind in [NSWindow.ButtonType.closeButton, .miniaturizeButton, .zoomButton] {
            guard let button = window.standardWindowButton(kind) else { continue }
            button.postsFrameChangedNotifications = true
            NotificationCenter.default.addObserver(self, selector: #selector(titlebarDidChange(_:)),
                name: NSView.frameDidChangeNotification, object: button)
        }
        for control in titlebarControls where !window.titlebarAccessoryViewControllers.contains(control) {
            window.addTitlebarAccessoryViewController(control)
        }
    }
}

private struct BrowserTitlebarToggle: View {
    #if SWIFT_PACKAGE
    // Command-line SwiftPM copies the SVG without compiling the asset catalog.
    private static let globe: Image = {
        guard let url = Bundle.module.url(forResource: "BrowserGlobe", withExtension: "svg"),
              let image = NSImage(contentsOf: url) else { return Image(systemName: "globe") }
        return Image(nsImage: image)
    }()
    #else
    private static let globe = Image(decorative: "BrowserGlobe")
    #endif
    let state: AppState
    let tabs: WorkspaceTabs

    private var showsRailToggle: Bool {
        state.usesVerticalBrowserTabs && tabs.presentsBrowserSidePane && !tabs.showsPrimaryBrowser
    }
    var width: CGFloat { showsRailToggle ? 104 : 71 } // extra 31pt target + 2pt spacing

    var body: some View {
        HStack(spacing: 2) {
            Button {
                state.workspaceWindows.withWindow(tabs) { state.toggleBrowserExpansion() }
            } label: {
                Image(systemName: tabs.isBrowserExpanded ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right")
                    .font(.system(size: 15, weight: .medium))
                    .foregroundStyle(tabs.isBrowserExpanded ? Color.accentColor : .secondary)
                    .frame(width: 31, height: 24)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.borderless)
            .accessibilityIdentifier("browser-expand-toggle")
            .accessibilityLabel(tabs.isBrowserExpanded ? "Restore previous layout" : "Expand browser")
            .help(tabs.isBrowserExpanded ? "Restore previous layout" : "Expand browser to fill the window")
            if showsRailToggle { railToggle }
            browserToggle
        }
        .disabled(tabs.presentedSheet != nil || tabs.isAPIProvidersPresented || state.approvalGateBlocksInteraction)
        .frame(width: width, alignment: .leading)
    }

    private var railToggle: some View {
        let pinned = state.keepsVerticalBrowserTabsExpanded
        return Button {
            state.keepsVerticalBrowserTabsExpanded.toggle()
        } label: {
            Image(systemName: "sidebar.right")
                .font(.system(size: 15, weight: .medium))
                .foregroundStyle(pinned ? Color.accentColor : .secondary)
                .frame(width: 31, height: 24)
                .contentShape(Rectangle())
        }
        .buttonStyle(.borderless)
        .accessibilityIdentifier("browser-tab-rail-expand")
        .accessibilityLabel(pinned ? "Collapse browser tab bar" : "Keep browser tab bar expanded")
        .accessibilityValue(pinned ? "Kept expanded" : "Expands on hover")
        .help(pinned ? "Collapse browser tab bar; expand on hover" : "Keep browser tab bar expanded")
    }

    private var browserToggle: some View {
        let showing = tabs.isBrowserExpanded || (tabs.browserSidePaneOpen && !tabs.showsPrimaryBrowser)
        return Toggle(isOn: Binding(get: { showing }, set: { _ in
            state.workspaceWindows.withWindow(tabs) { state.toggleWorkspaceBrowser() }
        })) {
            Self.globe
                .renderingMode(.template)
                .resizable()
                .frame(width: 18, height: 18)
                .foregroundStyle(showing ? Color.accentColor : .secondary)
                .frame(width: 31, height: 24)
                .contentShape(Rectangle())
        }
        .toggleStyle(.button)
        .buttonStyle(.borderless)
        .accessibilityLabel("Browser")
        .accessibilityIdentifier("browser-toggle")
        .help(showing ? "Hide browser" : "Show browser")
    }
}

enum WebUIResourceLocator {
    static let scheme = "localcodex-app"
    static let host = "ui"
    static let appURL = URL(string: "\(scheme)://\(host)/index.html")!

    static var indexURL: URL? {
        candidateBundles.lazy.compactMap { bundle in
            bundle.url(
                forResource: "index",
                withExtension: "html",
                subdirectory: "WebUI"
            )
        }.first
    }

    static func contains(_ url: URL?) -> Bool {
        guard let url else { return false }
        return url.scheme == scheme && url.host == host && safeRelativePath(for: url) != nil
    }

    static func fileURL(for url: URL) -> URL? {
        guard contains(url),
              let root = indexURL?.deletingLastPathComponent().standardizedFileURL,
              let relativePath = safeRelativePath(for: url)
        else {
            return nil
        }

        let candidate = root.appendingPathComponent(relativePath).standardizedFileURL
        guard candidate.path.hasPrefix(root.path + "/") else { return nil }
        return candidate
    }

    private static func safeRelativePath(for url: URL) -> String? {
        let relativePath = String(url.path.drop(while: { $0 == "/" }))
        guard !relativePath.isEmpty,
              !relativePath.split(separator: "/", omittingEmptySubsequences: false).contains(".."),
              !relativePath.contains("\\")
        else {
            return nil
        }
        return relativePath
    }

    private static var candidateBundles: [Bundle] {
#if SWIFT_PACKAGE
        [Bundle.module, Bundle.main]
#else
        [Bundle.main]
#endif
    }
}

// Walk from host-selected roots with directory descriptors: an untrusted reply
// cannot choose an arbitrary root, follow a symlink, or load non-still images.
actor WorkspacePNGReader {
    struct Preview: Sendable {
        let data: Data
        let mimeType: String
    }

    private enum Format {
        case png, jpeg, webp
    }

    static let shared = WorkspacePNGReader()

    nonisolated static func isTrustedArtifactDirectory(_ path: String) -> Bool {
        let brainRoot = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".gemini/antigravity-cli/brain", isDirectory: true).path
        let prefix = brainRoot + "/"
        guard path.hasPrefix(prefix) else { return false }
        let tail = String(path.dropFirst(prefix.count)).trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        return !tail.isEmpty && !tail.contains("/") && !tail.contains("\\") && UUID(uuidString: tail) != nil
    }

    /// Strictly relative PNG files inside `directory`.
    func read(directory: String, path: String) -> Data? {
        guard !path.hasPrefix("/"), !path.lowercased().hasPrefix("file://") else { return nil }
        return readPreview(roots: [directory], path: path, allowJPEGAndWebP: false)?.data
    }

    /// Still PNG, JPEG, or WebP files referenced either relatively inside the
    /// workspace (`roots.first`) or by absolute / `file://` path strictly inside
    /// one of the host-authorized `roots`.
    func readPreview(roots: [String], path: String, allowJPEGAndWebP: Bool = true) -> Preview? {
        guard !roots.isEmpty, !path.isEmpty, path.utf8.count <= 2048, !Task.isCancelled else { return nil }
        let lowerPath = path.lowercased()
        guard !path.contains("\\"), !path.contains("?"), !path.contains("#"),
              !lowerPath.contains("%2e"), !lowerPath.contains("%2f"),
              !lowerPath.contains("%5c"), !lowerPath.contains("%00"),
              !path.utf8.contains(where: { $0 < 0x20 || $0 == 0x7F }) else { return nil }

        let candidate: String
        if lowerPath.hasPrefix("file://") {
            guard lowerPath.hasPrefix("file:///") else { return nil }
            guard let decoded = String(path.dropFirst("file://".count)).removingPercentEncoding,
                  decoded.hasPrefix("/"), !decoded.contains("\\"),
                  !decoded.utf8.contains(where: { $0 < 0x20 || $0 == 0x7F }) else { return nil }
            candidate = decoded
        } else if path.contains("://") || path.hasPrefix("//") {
            return nil
        } else if path.hasPrefix("/") {
            if path.contains("%") {
                guard let decoded = path.removingPercentEncoding,
                      decoded.hasPrefix("/"), !decoded.contains("\\"),
                      !decoded.utf8.contains(where: { $0 < 0x20 || $0 == 0x7F }) else { return nil }
                candidate = decoded
            } else {
                candidate = path
            }
        } else {
            guard !path.contains("%") else { return nil }
            candidate = path
        }

        let baseRoot: String
        let relative: String
        if candidate.hasPrefix("/") {
            var matched: (String, String)?
            for rawRoot in roots where rawRoot.hasPrefix("/") && rawRoot != "/" {
                let trimmed = rawRoot.hasSuffix("/") ? String(rawRoot.dropLast()) : rawRoot
                if candidate.hasPrefix(trimmed + "/") {
                    matched = (trimmed, String(candidate.dropFirst(trimmed.count + 1)))
                    break
                }
                let resolved = URL(fileURLWithPath: trimmed).resolvingSymlinksInPath().path
                if resolved != "/", candidate.hasPrefix(resolved + "/") {
                    matched = (resolved, String(candidate.dropFirst(resolved.count + 1)))
                    break
                }
            }
            guard let matched else { return nil }
            baseRoot = matched.0
            relative = matched.1
        } else {
            guard let first = roots.first, first.hasPrefix("/"), first != "/" else { return nil }
            baseRoot = first.hasSuffix("/") ? String(first.dropLast()) : first
            relative = candidate.hasPrefix("./") ? String(candidate.dropFirst(2)) : candidate
        }

        let parts = relative.split(separator: "/", omittingEmptySubsequences: false)
        guard (1...8).contains(parts.count),
              parts.allSatisfy({ part in
                  !part.isEmpty && part.utf8.count <= 128 && part.first != "."
                      && !part.utf8.contains(where: { $0 < 0x20 || $0 == 0x7F || $0 == 0x25 || $0 == 0x5C })
              }),
              let name = parts.last else { return nil }

        let lowerName = name.lowercased()
        let format: Format
        if lowerName.hasSuffix(".png") {
            format = .png
        } else if allowJPEGAndWebP && (lowerName.hasSuffix(".jpg") || lowerName.hasSuffix(".jpeg")) {
            format = .jpeg
        } else if allowJPEGAndWebP && lowerName.hasSuffix(".webp") {
            format = .webp
        } else {
            return nil
        }

        let flags = O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC
        var parent = open(baseRoot, flags | O_DIRECTORY)
        guard parent >= 0 else { return nil }
        defer { close(parent) }
        for part in parts.dropLast() {
            let next = openat(parent, String(part), flags | O_DIRECTORY)
            guard next >= 0 else { return nil }
            close(parent)
            parent = next
        }
        let fd = openat(parent, String(name), flags)
        guard fd >= 0 else { return nil }
        let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        let limit = 16 * 1024 * 1024
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_nlink == 1,
              info.st_size > 0, info.st_size <= limit,
              let data = try? file.read(upToCount: limit + 1), data.count <= limit else { return nil }

        switch format {
        case .png:
            guard let clean = Self.stillPixels(data) else { return nil }
            return Preview(data: clean, mimeType: "image/png")
        case .jpeg:
            guard data.count >= 3, data[0] == 0xFF, data[1] == 0xD8, data[2] == 0xFF else { return nil }
            return Self.sanitizedStillImage(data, expectedUTI: "public.jpeg", outputUTI: "public.jpeg", mimeType: "image/jpeg")
        case .webp:
            guard data.count >= 12,
                  data[0] == 0x52, data[1] == 0x49, data[2] == 0x46, data[3] == 0x46,
                  data[8] == 0x57, data[9] == 0x45, data[10] == 0x42, data[11] == 0x50 else { return nil }
            return Self.sanitizedStillImage(data, expectedUTI: "org.webmproject.webp", outputUTI: "public.png", mimeType: "image/png")
        }
    }

    // Re-encode bounded single-frame JPEG/WebP pixels through ImageIO so EXIF,
    // XMP, polyglot trailing payloads, and animated frames never reach WebKit.
    private static func sanitizedStillImage(
        _ data: Data,
        expectedUTI: String,
        outputUTI: String,
        mimeType: String
    ) -> Preview? {
        guard let source = CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary),
              CGImageSourceGetType(source) as String? == expectedUTI,
              CGImageSourceGetCount(source) == 1,
              let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = props[kCGImagePropertyPixelWidth] as? Int,
              let height = props[kCGImagePropertyPixelHeight] as? Int,
              (1...8192).contains(width), (1...8192).contains(height),
              width * height <= 16 * 1024 * 1024,
              let image = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                  kCGImageSourceCreateThumbnailFromImageAlways: true,
                  kCGImageSourceThumbnailMaxPixelSize: 4096,
                  kCGImageSourceCreateThumbnailWithTransform: true,
                  kCGImageSourceShouldCacheImmediately: true,
              ] as CFDictionary) else { return nil }
        let out = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(out, outputUTI as CFString, 1, nil) else { return nil }
        let options: CFDictionary? = outputUTI == "public.jpeg"
            ? [kCGImageDestinationLossyCompressionQuality: 0.9] as CFDictionary
            : nil
        CGImageDestinationAddImage(destination, image, options)
        guard CGImageDestinationFinalize(destination), out.length > 0 else { return nil }
        return Preview(data: out as Data, mimeType: mimeType)
    }

    // Pass only the chunks necessary to decode bounded still pixels. In particular
    // JPEG/HTML disguised as PNG, animations, EXIF, and compressed metadata do
    // not reach the WebView. WebKit's PNG decoder validates the retained chunks.
    private static func stillPixels(_ data: Data) -> Data? {
        let signature = Data([137,80,78,71,13,10,26,10])
        guard data.starts(with: signature) else { return nil }
        func uint(_ i: Int) -> Int {
            Int(data[i]) << 24 | Int(data[i+1]) << 16 | Int(data[i+2]) << 8 | Int(data[i+3])
        }
        var out = signature, i = 8, count = 0, pixels = false
        while i + 12 <= data.count, count < 8192 {
            let length = uint(i), end = i + 12 + length
            guard end <= data.count else { return nil }
            let kind = uint(i + 4)
            if i == 8 {
                guard kind == 0x49484452, length == 13 else { return nil } // IHDR
                let w = uint(i + 8), h = uint(i + 12)
                guard (1...8192).contains(w), (1...8192).contains(h), w * h <= 16 * 1024 * 1024 else { return nil }
            } else {
                switch kind {
                case 0x49444154: pixels = pixels || length > 0 // IDAT
                case 0x504c5445, 0x74524e53, 0x73524742: break // PLTE, tRNS, sRGB
                case 0x49454e44: // IEND
                    guard pixels, length == 0, end == data.count else { return nil }
                    out.append(data[i..<end])
                    return out
                case 0x6163544c, 0x6663544c, 0x66644154: return nil // APNG
                default:
                    guard data[i+4] & 0x20 != 0 else { return nil }
                    i = end; count += 1; continue
                }
            }
            out.append(data[i..<end])
            i = end; count += 1
        }
        return nil
    }
}

@MainActor
private final class WebUIResourceSchemeHandler: NSObject, WKURLSchemeHandler {
    private let avatarStore: AgentAvatarStore
    private let chatImageStore: ChatImageStore

    private let previewRoots: (String, String, String) -> [String]?
    private var pending: [ObjectIdentifier: Task<Void, Never>] = [:]

    init(
        avatarStore: AgentAvatarStore,
        chatImageStore: ChatImageStore = .shared,
        previewRoots: @escaping (String, String, String) -> [String]?
    ) {
        self.avatarStore = avatarStore
        self.chatImageStore = chatImageStore
        self.previewRoots = previewRoots
    }

    func webView(_ webView: WKWebView, start urlSchemeTask: WKURLSchemeTask) {
        if let url = urlSchemeTask.request.url,
           url.scheme == WebUIResourceLocator.scheme,
           url.host == WebUIResourceLocator.host {
            if url.path == "/chat-preview" {
                let args = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
                func param(_ name: String) -> String? { args.first { $0.name == name }?.value }
                guard urlSchemeTask.request.httpMethod == "GET", args.count == 3,
                      let task = param("task"), let entry = param("entry"), let path = param("path"),
                      let roots = previewRoots(task, entry, path) else {
                    urlSchemeTask.didFailWithError(CocoaError(.fileReadNoPermission)); return
                }
                let id = ObjectIdentifier(urlSchemeTask)
                pending[id] = Task {
                    let preview = await WorkspacePNGReader.shared.readPreview(roots: roots, path: path)
                    guard !Task.isCancelled else { return }
                    pending[id] = nil
                    guard let preview, previewRoots(task, entry, path) == roots else {
                        urlSchemeTask.didFailWithError(CocoaError(.fileReadUnknown)); return
                    }
                    urlSchemeTask.didReceive(URLResponse(url: url, mimeType: preview.mimeType, expectedContentLength: preview.data.count, textEncodingName: nil))
                    urlSchemeTask.didReceive(preview.data)
                    urlSchemeTask.didFinish()
                }
                return
            }
            let relativePath = String(url.path.drop(while: { $0 == "/" }))
            if relativePath.hasPrefix(ChatImageStore.webPathPrefix) {
                let filename = String(relativePath.dropFirst(ChatImageStore.webPathPrefix.count))
                if let loaded = chatImageStore.data(forFilename: filename) {
                    let response = URLResponse(
                        url: url,
                        mimeType: loaded.mimeType,
                        expectedContentLength: loaded.data.count,
                        textEncodingName: nil
                    )
                    urlSchemeTask.didReceive(response)
                    urlSchemeTask.didReceive(loaded.data)
                    urlSchemeTask.didFinish()
                    return
                }
                urlSchemeTask.didFailWithError(
                    CocoaError(.fileNoSuchFile, userInfo: [NSURLErrorKey: url])
                )
                return
            }
            if relativePath.hasPrefix(AgentAvatarStore.webPathPrefix) {
                let filename = String(relativePath.dropFirst(AgentAvatarStore.webPathPrefix.count))
                if let data = avatarStore.data(forFilename: filename) {
                    let response = URLResponse(
                        url: url,
                        mimeType: "image/png",
                        expectedContentLength: data.count,
                        textEncodingName: nil
                    )
                    urlSchemeTask.didReceive(response)
                    urlSchemeTask.didReceive(data)
                    urlSchemeTask.didFinish()
                    return
                }
                urlSchemeTask.didFailWithError(
                    CocoaError(.fileNoSuchFile, userInfo: [NSURLErrorKey: url])
                )
                return
            }
        }
        guard let url = urlSchemeTask.request.url,
              let fileURL = WebUIResourceLocator.fileURL(for: url),
              let data = try? Data(contentsOf: fileURL)
        else {
            urlSchemeTask.didFailWithError(
                CocoaError(.fileNoSuchFile, userInfo: [NSURLErrorKey: urlSchemeTask.request.url as Any])
            )
            return
        }

        let response = URLResponse(
            url: url,
            mimeType: Self.mimeType(for: fileURL.pathExtension),
            expectedContentLength: data.count,
            textEncodingName: Self.isText(fileURL.pathExtension) ? "utf-8" : nil
        )
        urlSchemeTask.didReceive(response)
        urlSchemeTask.didReceive(data)
        urlSchemeTask.didFinish()
    }

    func webView(_ webView: WKWebView, stop urlSchemeTask: WKURLSchemeTask) {
        pending.removeValue(forKey: ObjectIdentifier(urlSchemeTask))?.cancel()
    }

    private static func mimeType(for pathExtension: String) -> String {
        switch pathExtension.lowercased() {
        case "html": "text/html"
        case "js": "text/javascript"
        case "css": "text/css"
        case "json", "map": "application/json"
        case "svg": "image/svg+xml"
        case "png": "image/png"
        case "jpg", "jpeg": "image/jpeg"
        case "webp": "image/webp"
        case "woff": "font/woff"
        case "woff2": "font/woff2"
        default: "application/octet-stream"
        }
    }

    private static func isText(_ pathExtension: String) -> Bool {
        ["html", "js", "css", "json", "map", "svg"].contains(pathExtension.lowercased())
    }
}
