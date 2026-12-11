import AppKit
import WebKit
import SwiftUI

/// The app owns this drag. Browser documents and the system pasteboard never receive
/// a tab handle. Coordinates are converted in each window's own point space.
@MainActor
final class WorkspaceWindowHosting: NSObject {
    @MainActor private final class Host {
        weak var window: NSWindow?
        weak var sidebar: WKWebView?
        let tabs: WorkspaceTabs
        let width: () -> CGFloat
        let browserCommandsAllowed: () -> Bool
        var lastClickInBrowser = false
        // A click on noneditable content need not change first responder.
        // Compare the editing control, not AppKit's shared field-editor object.
        weak var focusAtClick: NSView?
        init(_ window: NSWindow, _ sidebar: WKWebView, _ tabs: WorkspaceTabs,
             width: @escaping () -> CGFloat, browserCommandsAllowed: @escaping () -> Bool) {
            self.window = window
            self.sidebar = sidebar
            self.tabs = tabs
            self.width = width
            self.browserCommandsAllowed = browserCommandsAllowed
        }

        var sidebarFrame: CGRect? {
            guard let window, let sidebar, sidebar.window === window, !sidebar.isHiddenOrHasHiddenAncestor else { return nil }
            var rect = sidebar.visibleRect
            rect.size.width = min(rect.width, width())
            return window.convertToScreen(sidebar.convert(rect, to: nil))
        }

        func row(at point: CGPoint) async -> (tab: WorkspaceTabID, after: Bool)? {
            guard let window, let sidebar else { return nil }
            let local = sidebar.convert(window.convertPoint(fromScreen: point), from: nil)
            let y = sidebar.isFlipped ? local.y : sidebar.bounds.height - local.y
            let result = try? await sidebar.callAsyncJavaScript("""
                const row = document.elementFromPoint(x, y)?.closest('.workspace-tab-row[draggable="true"]');
                if (!row) return null;
                const bounds = row.getBoundingClientRect();
                return [row.dataset.dragKind, row.dataset.dragId, y < bounds.top + bounds.height / 2 ? 'before' : 'after'];
                """, arguments: ["x": local.x, "y": y], in: nil, contentWorld: .page)
            guard let fields = result as? [String], fields.count == 3, let kind = WorkspaceTabID.Kind(rawValue: fields[0]) else { return nil }
            let row = WorkspaceTabID(kind: kind, id: fields[1])
            return (row, fields[2] == "after")
        }
    }

    fileprivate let browserAnchors = NSHashTable<BrowserTabAnchorView>.weakObjects()

    private func browserAnchor(in host: Host, at point: CGPoint) -> BrowserTabAnchorView? {
        browserAnchors.allObjects.first { view in
            guard view.tabs === host.tabs, let window = view.window, window === host.window,
                  !view.isHiddenOrHasHiddenAncestor else { return false }
            return view.bounds.intersection(view.visibleRect).contains(view.convert(window.convertPoint(fromScreen: point), from: nil))
        }
    }

    func beginBrowserTabDrag(_ tab: WorkspaceTabID, from tabs: WorkspaceTabs) {
        guard drag == nil, tab.kind == .browser, let sidebar = hosts[tabs.id]?.sidebar else { return }
        beginTabDrag(tab, from: tabs, sidebar: sidebar)
    }

    private enum Drag {
        case tab(WorkspaceTabID)
        case window(origin: CGPoint)
    }
    private struct PendingDetach {
        let tab: WorkspaceTabID
        let source: WorkspaceTabs
        let point: CGPoint
    }

    private weak var state: AppState?
    private var hosts: [UUID: Host] = [:]
    private var pending: [UUID: PendingDetach] = [:]
    var openScene: ((UUID) -> Void)? { didSet { openRestoredScenesIfReady() } }
    private var awaitingSceneRequest: [UUID]
    private var restoringFocus: UUID?
    private var source: Host?
    private var drag: Drag?
    private var highlighted: Host?
    private var monitor: Any?
    private var shortcutMonitor: Any?
    private var releaseTimer: Timer?
    private var badge: NSPanel?

    init(state: AppState) {
        self.state = state
        awaitingSceneRequest = Array(state.workspaceWindows.restoredWindowIDs.dropFirst())
        restoringFocus = state.workspaceWindows.restoredFocusID
        super.init()
        NotificationCenter.default.addObserver(self, selector: #selector(resignedActive(_:)), name: NSApplication.didResignActiveNotification, object: nil)
    }

    func attach(_ window: NSWindow, tabs: WorkspaceTabs, sidebar: WKWebView,
                width: @escaping () -> CGFloat,
                browserCommandsAllowed: @escaping () -> Bool = { true }) {
        guard let state, !tabs.isClosed else { return }
        if hosts[tabs.id]?.sidebar === sidebar && hosts[tabs.id]?.window === window { return }
        let host = Host(window, sidebar, tabs, width: width, browserCommandsAllowed: browserCommandsAllowed)
        hosts[tabs.id] = host
        installShortcutMonitorIfNeeded()
        let center = NotificationCenter.default
        for (selector, name) in [(#selector(focused(_:)), NSWindow.didBecomeKeyNotification),
                                 (#selector(closed(_:)), NSWindow.willCloseNotification),
                                 (#selector(visibilityChanged(_:)), NSWindow.didChangeOcclusionStateNotification),
                                 (#selector(frameChanged(_:)), NSWindow.didMoveNotification),
                                 (#selector(frameChanged(_:)), NSWindow.didResizeNotification),
                                 (#selector(frameChanged(_:)), NSWindow.didEndLiveResizeNotification),
                                 (#selector(willMove(_:)), NSWindow.willMoveNotification)] {
            center.removeObserver(self, name: name, object: window)
            center.addObserver(self, selector: selector, name: name, object: window)
        }
        window.tabbingMode = .disallowed
        // The workspace store opens each scene once, even if macOS Resume is disabled.
        window.isRestorable = false
        if tabs === state.workspaceWindows.primary { state.workspaceWindows.primaryIsClosed = false }
        if restoringFocus == nil { recordFrame(host) }
        if window.isKeyWindow && restoringFocus == nil { state.focusWorkspace(tabs) }
        openRestoredScenesIfReady()
        Task { @MainActor [weak self] in self?.finishRestoringFocus() }
        if let move = pending.removeValue(forKey: tabs.id) {
            // The drop point is an initial placement hint, not a frame to
            // restore after the scene is presented. A tiler (or the user)
            // may move the window before the deferred tab handoff runs.
            if !window.isVisible && !window.isMiniaturized && !window.styleMask.contains(.fullScreen) {
                place(window, at: move.point)
            }
            // Scene creation is asynchronous. Keep the original tab until there
            // is a real destination window, then recheck its ownership.
            Task { @MainActor [weak self, weak window] in
                guard let self, let window, !tabs.isClosed else { return }
                if self.hosts[move.source.id]?.window?.isVisible == true,
                   state.transferTabs([move.tab], from: move.source, to: tabs) {
                    self.closeIfEmpty(move.source)
                } else { window.close() }
            }
        }
    }

    private func openRestoredScenesIfReady() {
        guard let state, let openScene, hosts[state.workspaceWindows.primary.id] != nil else { return }
        let ids = awaitingSceneRequest
        awaitingSceneRequest.removeAll()
        for id in ids where hosts[id] == nil { openScene(id) }
    }

    private func finishRestoringFocus() {
        guard let state, let id = restoringFocus, let host = hosts[id], let window = host.window,
              state.workspaceWindows.restoredWindowIDs.allSatisfy({ hosts[$0]?.window?.isVisible == true }) else { return }
        // WindowGroup cascades a newly ordered scene after attach. Apply the saved
        // frames only once the real windows are on screen, before committing geometry.
        for id in state.workspaceWindows.restoredWindowIDs {
            guard let host = hosts[id], let saved = host.tabs.frame,
                  let frame = Self.visibleFrame(for: saved) else { continue }
            host.window?.setFrame(frame, display: false)
        }
        window.makeKeyAndOrderFront(nil)
        restoringFocus = nil
        for host in hosts.values { recordFrame(host) }
        state.focusWorkspace(host.tabs)
    }

    static func visibleFrame(for saved: CGRect, screens: [CGRect] = NSScreen.screens.map(\.visibleFrame)) -> CGRect? {
        guard !saved.isEmpty, !saved.isInfinite, !saved.isNull, let first = screens.first else { return nil }
        // Retain the display with the largest overlap; recover onto the main display if it was unplugged.
        let area = screens.reduce(first) { best, next in
            let a = saved.intersection(best), b = saved.intersection(next)
            return b.width * b.height > a.width * a.height ? next : best
        }
        let width = min(saved.width, area.width), height = min(saved.height, area.height)
        return CGRect(x: min(max(saved.minX, area.minX), area.maxX - width),
                      y: min(max(saved.minY, area.minY), area.maxY - height), width: width, height: height)
    }

    private func recordFrame(_ host: Host) {
        guard restoringFocus == nil, let window = host.window, !window.inLiveResize, !window.isMiniaturized, !window.styleMask.contains(.fullScreen),
              !window.frame.isEmpty, host.tabs.frame != window.frame else { return }
        host.tabs.frame = window.frame
        state?.saveWorkspace()
    }

    @objc private func visibilityChanged(_ note: Notification) {
        guard restoringFocus != nil else { return }
        Task { @MainActor [weak self] in self?.finishRestoringFocus() }
    }

    @objc private func frameChanged(_ note: Notification) {
        if let host = host(note) { recordFrame(host) }
    }

    enum NewItem { case browser, chatGPT, addChatGPTAccount, agent, window }

    /// Route the File menu to the originating window even when a page owns the keyboard.
    func open(_ item: NewItem, from origin: NSWindow?, showWindow: (WorkspaceTabs) -> Void) {
        guard let state, !state.isShuttingDown, !state.approvalGateBlocksInteraction,
              origin?.attachedSheet == nil, origin?.sheetParent == nil else { return }
        // A transient panel or a responder handoff may leave no registered key
        // window. Reuse the last attached workspace, not a new WindowGroup scene.
        let focused = state.workspaceWindows.focused
        let current = origin.flatMap(host(for:))?.tabs ?? (item == .browser || item == .chatGPT || item == .addChatGPTAccount
            ? ([focused] + state.workspaceWindows.all).first { !$0.isClosed && hosts[$0.id]?.window != nil }
            : nil)
        if let current, hosts[current.id]?.window?.attachedSheet != nil { return }
        let source = current ?? state.workspaceWindows.focused
        guard source.presentedSheet == nil, !source.isAPIProvidersPresented else { return }

        let primary = state.workspaceWindows.primary
        let target: WorkspaceTabs
        if item == .window && (!hosts.isEmpty || primary.newAgentDraft != nil) {
            target = state.workspaceWindows.createTemporary()
        } else {
            target = current ?? primary
        }
        state.workspaceWindows.withWindow(target) {
            switch item {
            case .browser: openNewBrowserTab(in: state)
            case .chatGPT: state.openChatGPTWorkspace()
            case .addChatGPTAccount: state.addChatGPTBrowserAccount()
            case .agent, .window: state.presentNewAgent()
            }
        }
        if target !== current { showWindow(target) }
    }

    func bringForward(_ tabs: WorkspaceTabs) { hosts[tabs.id]?.window?.makeKeyAndOrderFront(nil) }

    private func openNewBrowserTab(in state: AppState) {
        let tabs = state.workspaceTabs
        tabs.requestedBrowserAddress = state.newWorkspaceBrowserTab(besideChat: !tabs.isBrowserExpanded)
    }

    static let browserTabSearchRequestNotification = Notification.Name("Computa.BrowserTabSearch.Request")

    enum ReservedBrowserShortcut: Equatable {
        case previousTab
        case nextTab
        case moveTabPrevious
        case moveTabNext
        case navigateBack
        case navigateForward
        case selectTab(Int)
        case closeTab
        case newBrowserTab
        case reopenClosedTab
        case reloadPage
        case zoom(BrowserPageZoomCommand)
        case focusAddress
        case searchTabs
        case toggleAgentPane
        case agentTab(AppState.TabDirection, moving: Bool)
        case find

        static func match(_ event: NSEvent) -> Self? {
            guard event.type == .keyDown else { return nil }
            let mods = event.modifierFlags
                .intersection(.deviceIndependentFlagsMask)
                .subtracting([.capsLock, .numericPad, .function])
            let chars = event.charactersIgnoringModifiers ?? ""
            if mods == [.control, .shift] || mods == [.control, .option, .shift] {
                switch chars {
                case "[", "{": return .agentTab(.previous, moving: mods.contains(.option))
                case "]", "}": return .agentTab(.next, moving: mods.contains(.option))
                default: return nil
                }
            }
            guard mods.contains(.command), !mods.contains(.option) else { return nil }
            if mods == [.command, .control, .shift] {
                switch chars {
                case "[", "{": return .moveTabPrevious
                case "]", "}": return .moveTabNext
                default: return nil
                }
            }
            guard !mods.contains(.control) else { return nil }
            if mods == [.command, .shift] {
                switch chars.lowercased() {
                case "[", "{": return .previousTab
                case "]", "}": return .nextTab
                case "t": return .reopenClosedTab
                case "l": return .searchTabs
                case "b": return .toggleAgentPane
                case "+", "=": return .zoom(.zoomIn)
                default: return nil
                }
            }
            guard mods == .command else { return nil }
            if chars.count == 1, let scalar = chars.unicodeScalars.first,
               scalar.value >= UnicodeScalar("1").value, scalar.value <= UnicodeScalar("9").value {
                return .selectTab(Int(scalar.value - UnicodeScalar("0").value))
            }
            switch chars.lowercased() {
            case "[": return .navigateBack
            case "]": return .navigateForward
            case "w": return .closeTab
            case "t": return .newBrowserTab
            case "f": return .find
            case "r": return .reloadPage
            case "+", "=": return .zoom(.zoomIn)
            case "-": return .zoom(.zoomOut)
            case "0": return .zoom(.actualSize)
            case "l": return .focusAddress
            default: return nil
            }
        }
    }

    private func installShortcutMonitorIfNeeded() {
        guard shortcutMonitor == nil else { return }
        shortcutMonitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .leftMouseDown]) { [weak self] event in
            guard let self else { return event }
            if event.type == .leftMouseDown {
                // Toolbar buttons and noneditable page text don't always become first responder.
                if let window = event.window { self.recordPaneClick(in: window, at: event.locationInWindow) }
                return event
            }
            return self.handleReservedBrowserShortcut(event) ? nil : event
        }
    }

    func recordPaneClick(in window: NSWindow, at location: NSPoint) {
        guard window.contentLayoutRect.contains(location), let host = host(for: window), let chat = host.sidebar else { return }
        host.lastClickInBrowser = !chat.visibleRect.contains(chat.convert(location, from: nil))
        host.focusAtClick = findFocusOwner(in: window)
    }

    private func findFocusOwner(in window: NSWindow) -> NSView? {
        let responder = window.firstResponder as? NSView
        return (responder as? NSTextView).flatMap { $0.isFieldEditor ? $0.delegate as? NSView : nil } ?? responder
    }

    private func removeShortcutMonitorIfUnused() {
        guard hosts.isEmpty, let shortcutMonitor else { return }
        NSEvent.removeMonitor(shortcutMonitor)
        self.shortcutMonitor = nil
    }

    private func shortcutHost(in window: NSWindow?) -> Host? {
        guard let state, !state.isShuttingDown, NSApp.modalWindow == nil,
              let window, let host = host(for: window), !host.tabs.isClosed,
              window.attachedSheet == nil, window.sheetParent == nil,
              !state.approvalGateBlocksInteraction, host.tabs.presentedSheet == nil,
              !host.tabs.isAPIProvidersPresented, host.browserCommandsAllowed() else { return nil }
        return host
    }

    func toggleAgentPane(in window: NSWindow?) {
        guard let state, let host = shortcutHost(in: window) else { return }
        state.workspaceWindows.withWindow(host.tabs) { state.toggleAgentPane() }
    }

    private enum FindTarget {
        case browserPage(container: EmbeddedBrowserPageContainer, page: WKWebView)
        case browserChrome(container: EmbeddedBrowserPageContainer)
        case chat(chat: WKWebView, taskID: String, container: EmbeddedBrowserPageContainer?)
    }

    private func resolveFindTarget(in window: NSWindow, host: Host, state: AppState) -> FindTarget? {
        guard let chat = host.sidebar else { return nil }
        let displayedTab = state.shouldPresentBrowserPane ? state.displayedBrowserTab : nil
        let page = displayedTab.flatMap { state.browserSession.webView(for: $0.id) }
        // A leased or hidden page is not a user-visible browser target.
        let container = (page?.superview as? EmbeddedBrowserPageContainer).flatMap {
            $0.window === window && !$0.isHiddenOrHasHiddenAncestor ? $0 : nil
        }
        let owner = findFocusOwner(in: window)
        let browserOnly = host.tabs.isBrowserExpanded || host.tabs.showsPrimaryBrowser
        let wantsPage: Bool
        if browserOnly { wantsPage = true }
        else if let owner, owner === host.focusAtClick { wantsPage = host.lastClickInBrowser && state.shouldPresentBrowserPane }
        else if let owner, let container, owner === container || owner.isDescendant(of: container) { wantsPage = true }
        else if let owner, ["browser-address", "browser-tab-search"].contains(owner.identifier?.rawValue ?? "") { wantsPage = true }
        else if let owner, owner === chat || owner.isDescendant(of: chat) { wantsPage = false }
        else { wantsPage = host.lastClickInBrowser && state.shouldPresentBrowserPane }
        host.focusAtClick = nil
        if wantsPage {
            guard let container, let page else { return nil }
            let inNativeBrowserChrome = owner.map {
                ["browser-page-find", "browser-address", "browser-tab-search"].contains($0.identifier?.rawValue ?? "")
                    || container.ownsFindChrome($0)
            } ?? false
            let hasLiveWebpage = page.url != nil || displayedTab?.isLoading == true
            if inNativeBrowserChrome || !hasLiveWebpage {
                return .browserChrome(container: container)
            }
            return .browserPage(container: container, page: page)
        }
        guard let id = host.tabs.presentedTaskID, !host.tabs.isReviewPresented, chat.window === window,
              WebUIResourceLocator.contains(chat.url) else { return nil }
        return .chat(chat: chat, taskID: id, container: container)
    }

    private func presentNativeFind(for target: FindTarget, in window: NSWindow, host: Host) -> Bool {
        switch target {
        case .browserPage(let container, _), .browserChrome(let container):
            guard container.showPageFind() else { return false }
            host.tabs.conversationFind = nil
            return true
        case .chat(let chat, let id, let container):
            guard window.makeFirstResponder(chat) else { return false }
            container?.closePageFind()
            host.tabs.conversationFind = .init(taskID: id)
            return true
        }
    }

    @discardableResult
    func findInFocusedPane(in window: NSWindow?) -> Bool {
        guard let window, let state, let host = shortcutHost(in: window) else { return false }
        return state.workspaceWindows.withWindow(host.tabs) {
            guard let target = resolveFindTarget(in: window, host: host, state: state) else { return false }
            return presentNativeFind(for: target, in: window, host: host)
        }
    }

    /// Give the active webpage first refusal on Cmd+F via standard WebKit key
    /// dispatch (keydown + event.preventDefault(), as used by Google Docs,
    /// Sheets, Notion, and web editors). If the page leaves Cmd+F unhandled,
    /// WebKit falls back to Edit -> Find in Focused Pane… in the main menu.
    private func handleFindShortcut(in window: NSWindow, host: Host, state: AppState) -> Bool {
        guard let target = resolveFindTarget(in: window, host: host, state: state) else { return false }
        switch target {
        case .browserPage(let container, let page):
            host.tabs.conversationFind = nil
            let pageOwnsFocus = (window.firstResponder as? NSView).map { $0 === page || $0.isDescendant(of: page) } ?? false
            if !pageOwnsFocus, !window.makeFirstResponder(page) {
                return container.showPageFind()
            }
            return false
        case .browserChrome, .chat:
            return presentNativeFind(for: target, in: window, host: host)
        }
    }

    /// Intercept reserved shortcuts before chat/webpage WebViews. Only the
    /// agent commands are layout-independent.
    @discardableResult
    func handleReservedBrowserShortcut(_ event: NSEvent) -> Bool {
        // A new keyboard interaction supersedes a click that didn't transfer
        // focus (including a Tab traversal through the shared field editor).
        let matched = ReservedBrowserShortcut.match(event)
        if event.type == .keyDown, matched != .find, let window = event.window { host(for: window)?.focusAtClick = nil }
        guard let state, let shortcut = matched,
              let window = event.window ?? NSApp.keyWindow,
              let host = shortcutHost(in: window)
        else { return false }

        return state.workspaceWindows.withWindow(host.tabs) {
            switch shortcut {
            case .newBrowserTab:
                if !event.isARepeat { openNewBrowserTab(in: state) }
                return true
            case .agentTab(let direction, let moving):
                state.performAgentTabShortcut(direction, moving: moving)
                if !moving, let chat = host.sidebar, chat.window === window,
                   !host.tabs.isBrowserExpanded, !host.tabs.showsPrimaryBrowser {
                    _ = window.makeFirstResponder(chat)
                }
                return true
            case .find:
                return handleFindShortcut(in: window, host: host, state: state)
            case .toggleAgentPane:
                if !event.isARepeat { state.toggleAgentPane() }
                return true
            case _ where !state.tabNavigationTargetsBrowserPane:
                return false
            case .previousTab:
                state.selectAdjacentWorkspaceTab(.previous, inBrowserPane: true)
                return true
            case .nextTab:
                state.selectAdjacentWorkspaceTab(.next, inBrowserPane: true)
                return true
            case .moveTabPrevious:
                state.moveSelectedWorkspaceTab(.previous, inBrowserPane: true)
                return true
            case .moveTabNext:
                state.moveSelectedWorkspaceTab(.next, inBrowserPane: true)
                return true
            case .navigateBack:
                guard state.shouldPresentBrowserPane, let tab = state.displayedBrowserTab else { return false }
                if tab.canGoBack { state.browserSession.goBack(tabID: tab.id) }
                return true
            case .navigateForward:
                guard state.shouldPresentBrowserPane, let tab = state.displayedBrowserTab else { return false }
                if tab.canGoForward { state.browserSession.goForward(tabID: tab.id) }
                return true
            case .selectTab(let number):
                state.selectNumberedWorkspaceTab(number, inBrowserPane: true)
                return true
            case .closeTab:
                closeTabOrWindow(window, inBrowserPane: true)
                return true
            case .reopenClosedTab:
                if state.canReopenClosedTab { state.reopenClosedTab() }
                return true
            case .reloadPage:
                if state.shouldPresentBrowserPane,
                   let id = state.reloadableBrowserTabID(inBrowserPane: true) {
                    state.browserSession.reload(tabID: id)
                }
                return true
            case .zoom(let command):
                guard state.shouldPresentBrowserPane, let tab = state.displayedBrowserTab else { return false }
                state.browserSession.changePageZoom(command, tabID: tab.id)
                return true
            case .focusAddress:
                _ = focusBrowserAddress(in: window)
                return true
            case .searchTabs:
                _ = openBrowserTabSearch(in: window)
                return true
            }
        }
    }

    @discardableResult
    func openBrowserTabSearch(in window: NSWindow?) -> Bool {
        guard let state, let window, let host = host(for: window),
              window.attachedSheet == nil, window.sheetParent == nil,
              !state.approvalGateBlocksInteraction,
              host.tabs.presentedSheet == nil, !host.tabs.isAPIProvidersPresented,
              host.browserCommandsAllowed()
        else { return false }
        let hasTabs = state.workspaceWindows.withWindow(host.tabs) { () -> Bool in
            guard !state.windowBrowserTabs.isEmpty else { return false }
            if !state.isBrowserPresented { state.isBrowserPresented = true }
            return true
        }
        guard hasTabs else { return false }
        NotificationCenter.default.post(name: Self.browserTabSearchRequestNotification, object: window)
        return true
    }

    @discardableResult
    func focusBrowserAddress(in window: NSWindow?) -> Bool {
        guard let state, let window, let host = host(for: window),
              window.attachedSheet == nil, window.sheetParent == nil,
              !state.approvalGateBlocksInteraction,
              host.tabs.presentedSheet == nil, !host.tabs.isAPIProvidersPresented,
              host.browserCommandsAllowed()
        else { return false }
        let hasTab = state.workspaceWindows.withWindow(host.tabs) { () -> Bool in
            guard state.displayedBrowserTab != nil else { return false }
            if !state.isBrowserPresented { state.isBrowserPresented = true }
            return true
        }
        guard hasTab else { return false }
        BrowserAddressPalette.request(in: window)
        return true
    }

    func closeTabOrWindow(_ window: NSWindow?, inBrowserPane: Bool) {
        guard let state, let window, let host = host(for: window), window.attachedSheet == nil,
              !state.approvalGateBlocksInteraction, host.tabs.presentedSheet == nil, !host.tabs.isAPIProvidersPresented else { return }
        var closedBrowserTab = false
        state.workspaceWindows.withWindow(host.tabs) {
            if host.tabs.showsNewAgent && !inBrowserPane { host.tabs.showsNewAgent = false }
            else if inBrowserPane {
                if state.shouldPresentBrowserPane, let tab = state.commandTab(inBrowserPane: true) {
                    state.closeWorkspaceTab(tab)
                    closedBrowserTab = true
                }
            } else if let tab = state.commandTab(inBrowserPane: false) {
                state.closeWorkspaceTab(tab)
            }
        }
        if host.tabs.order.isEmpty && (!inBrowserPane || !closedBrowserTab) {
            window.performClose(nil)
        }
    }

    private func host(for window: NSWindow) -> Host? {
        hosts.values.first { $0.window === window }
    }

    private func host(_ notification: Notification) -> Host? {
        guard let window = notification.object as? NSWindow else { return nil }
        return host(for: window)
    }

    @objc private func focused(_ note: Notification) {
        if restoringFocus != nil {
            Task { @MainActor [weak self] in self?.finishRestoringFocus() }
        } else if let host = host(note) { state?.focusWorkspace(host.tabs) }
    }

    @objc private func closed(_ note: Notification) {
        guard let host = host(note), let window = host.window else { return }
        if source === host || highlighted === host { cancelDrag() }
        hosts.removeValue(forKey: host.tabs.id)
        removeShortcutMonitorIfUnused()
        NotificationCenter.default.removeObserver(self, name: nil, object: window)
        guard let state, !state.isShuttingDown else { return }
        if restoringFocus != nil { restoringFocus = nil }
        if host.tabs === state.workspaceWindows.primary {
            state.workspaceWindows.primaryIsClosed = true
            let windows = state.workspaceWindows
            let survivor = windows.temporary.first { $0 === windows.focused } ?? windows.temporary.first
            if let survivor {
                state.returnWindowPins(from: host.tabs, to: survivor)
                state.focusWorkspace(survivor)
            }
            state.saveWorkspace()
        } else { state.discardTemporaryWindow(host.tabs) }
    }

    func beginTabDrag(_ tab: WorkspaceTabID, from tabs: WorkspaceTabs, sidebar: WKWebView) {
        guard let state, let host = hosts[tabs.id], host.sidebar === sidebar,
              state.canTransferTabs(from: tabs, to: tabs),
              tabs.order.contains(tab) || (!state.mixesBrowserTabsInSidebar && tab.kind == .agent
                && tabs.agentRailOrder.contains(tab.id) && tabs.isInVisibleSpace(tab)),
              NSEvent.pressedMouseButtons & 1 != 0 else { return }
        track(.tab(tab), from: host)
        let title: String
        if tab.kind == .agent {
            title = state.tasks.first { $0.id == tab.id }.map { tabs.agent(for: $0)?.name ?? $0.title }
                ?? tabs.agent(forKey: tab.id)?.name ?? state.savedChats.first { $0.id == tab.id }?.title ?? "Agent"
        } else {
            title = state.browserSession.workspaceBrowserTabs.first { $0.workspaceID.uuidString == tab.id }?.title ?? "Browser tab"
        }
        let label = NSTextField(labelWithString: title.isEmpty ? "Browser tab" : title)
        label.lineBreakMode = .byTruncatingTail
        let panel = NSPanel(contentRect: .init(x: 0, y: 0, width: min(220, max(72, label.intrinsicContentSize.width + 24)), height: 28),
                            styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: true)
        panel.ignoresMouseEvents = true
        panel.level = .floating
        panel.hasShadow = true
        panel.isOpaque = false
        panel.backgroundColor = .clear
        let bubble = NSVisualEffectView(frame: NSRect(origin: .zero, size: panel.frame.size))
        bubble.material = .popover
        bubble.state = .active
        bubble.wantsLayer = true
        bubble.layer?.cornerRadius = 7
        label.frame = bubble.bounds.insetBy(dx: 10, dy: 5)
        bubble.addSubview(label)
        panel.contentView = bubble
        badge = panel
        updateDrag(at: NSEvent.mouseLocation)
        panel.orderFront(nil)
    }

    @objc private func willMove(_ note: Notification) {
        guard drag == nil, NSEvent.pressedMouseButtons & 1 != 0, let host = host(note), let window = host.window,
              let state, !host.tabs.order.isEmpty, state.canTransferTabs(from: host.tabs, to: host.tabs) else { return }
        track(.window(origin: window.frame.origin), from: host)
    }

    private func track(_ type: Drag, from host: Host) {
        cancelDrag()
        source = host
        drag = type
        monitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseUp, .leftMouseDragged, .keyDown]) { [weak self] event in
            guard let self else { return event }
            if event.type == .keyDown && event.keyCode == 53 {
                self.cancelDrag()
                return nil
            }
            if event.type == .leftMouseUp { self.finishDrag(at: NSEvent.mouseLocation) }
            else if event.type == .leftMouseDragged { self.updateDrag(at: NSEvent.mouseLocation) }
            return event
        }
        // AppKit's titlebar move loop may consume mouseUp itself. Observe the
        // button only during this physical drag, including event-tracking mode.
        let timer = Timer(timeInterval: 1.0 / 30, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                if NSEvent.pressedMouseButtons & 1 == 0 { self.finishDrag(at: NSEvent.mouseLocation) }
                else { self.updateDrag(at: NSEvent.mouseLocation) }
            }
        }
        releaseTimer = timer
        RunLoop.main.add(timer, forMode: .common)
    }

    private func destination(at point: CGPoint) -> Host? {
        guard let source, let drag else { return nil }
        let tab: WorkspaceTabID? = if case .tab(let item) = drag { item } else { nil }
        let windows = NSApp.orderedWindows.filter { $0.isVisible && !$0.isMiniaturized && !$0.ignoresMouseEvents }
        return dropDestination(at: point, from: source.tabs, tab: tab, orderedWindows: windows).flatMap { hosts[$0.id] }
    }

    /// Hit-test app-owned window geometry, never the external webpage DOM. Only an
    /// individual browser tab gets the enlarged cross-window drop area.
    func dropDestination(at point: CGPoint, from source: WorkspaceTabs, tab: WorkspaceTabID?,
                         orderedWindows: [NSWindow]) -> WorkspaceTabs? {
        for window in orderedWindows where window.frame.contains(point) {
            if tab == nil, window === hosts[source.id]?.window { continue }
            guard window.attachedSheet == nil, let host = host(for: window), let state,
                  state.canTransferTabs(from: source, to: host.tabs) else { return nil }
            if tab?.kind == .browser && source !== host.tabs { return host.tabs }
            return host.sidebarFrame?.contains(point) == true || browserAnchor(in: host, at: point) != nil ? host.tabs : nil
        }
        return nil
    }

    private func updateDrag(at point: CGPoint) {
        badge?.setFrameTopLeftPoint(.init(x: point.x + 14, y: point.y - 8))
        let target = destination(at: point)
        if highlighted !== target {
            highlighted?.tabs.isDropTarget = false
            highlighted = target
            target?.tabs.isDropTarget = true
        }
    }

    private func finishDrag(at point: CGPoint) {
        guard let drag, let source, let state else { return }
        let target = destination(at: point)
        cancelDrag()
        if case .window(let origin) = drag {
            guard let target, target !== source, let window = source.window, window.frame.origin != origin else { return }
        }
        if let target {
            let sourceSpace = source.tabs.activeSpace.id, targetSpace = target.tabs.activeSpace.id
            Task { @MainActor in
                let before: WorkspaceTabID?
                var sidebarHit: (tab: WorkspaceTabID, after: Bool)?
                let inSidebar = target.sidebarFrame?.contains(point) == true
                if let anchor = browserAnchor(in: target, at: point), let tab = anchor.tab, let window = anchor.window {
                    let local = anchor.convert(window.convertPoint(fromScreen: point), from: nil)
                    if anchor.isAfterMidpoint(local), let index = target.tabs.order.firstIndex(of: tab) {
                        before = target.tabs.order.dropFirst(index + 1).first
                    } else { before = tab }
                } else if inSidebar {
                    sidebarHit = await target.row(at: point)
                    if let hit = sidebarHit, let index = target.tabs.order.firstIndex(of: hit.tab) {
                        before = hit.after ? target.tabs.order.dropFirst(index + 1).first : hit.tab
                    } else { before = nil }
                } else { before = nil }
                guard self.hosts[source.tabs.id] === source, self.hosts[target.tabs.id] === target,
                      source.tabs.activeSpace.id == sourceSpace, target.tabs.activeSpace.id == targetSpace else { return }
                if case .tab(let tab) = drag, tab.kind == .agent, !state.mixesBrowserTabsInSidebar,
                   target === source, inSidebar, state.canTransferTabs(from: source.tabs, to: target.tabs) {
                    _ = source.tabs.moveAgentRow(tab.id, relativeTo: sidebarHit?.tab.id, after: sidebarHit?.after ?? false)
                    return
                }
                let tabs: [WorkspaceTabID]
                switch drag {
                case .tab(let tab): tabs = [tab]
                case .window: tabs = source.tabs.order
                }
                guard state.transferTabs(tabs, from: source.tabs, to: target.tabs, before: before) else { return }
                if target !== source { self.bringForward(target.tabs) }
                if case .window = drag { source.window?.close() }
                else { self.closeIfEmpty(source.tabs) }
            }
            return
        }
        guard case .tab(let tab) = drag else { return }
        detach(tab, from: source.tabs, at: point)
    }

    func detach(_ tab: WorkspaceTabID, from source: WorkspaceTabs, at point: CGPoint) {
        guard let state, let openScene, hosts[source.id] != nil,
              state.canTransferTabs(from: source, to: source), source.order.contains(tab) else { return }
        let window = state.workspaceWindows.createTemporary()
        pending[window.id] = PendingDetach(tab: tab, source: source, point: point)
        openScene(window.id)
    }

    @objc private func resignedActive(_ note: Notification) { cancelDrag() }

    private func cancelDrag() {
        if let monitor {
            NSEvent.removeMonitor(monitor)
            self.monitor = nil
        }
        releaseTimer?.invalidate()
        releaseTimer = nil
        badge?.orderOut(nil)
        badge = nil
        highlighted?.tabs.isDropTarget = false
        highlighted = nil
        drag = nil
        source = nil
    }

    private func closeIfEmpty(_ window: WorkspaceTabs) {
        if window !== state?.workspaceWindows.primary && window.order.isEmpty { hosts[window.id]?.window?.close() }
    }

    private func place(_ window: NSWindow, at point: CGPoint) {
        guard let screen = NSScreen.screens.first(where: { $0.frame.contains(point) }) else { return }
        let area = screen.visibleFrame
        window.setFrameTopLeftPoint(.init(x: max(area.minX, min(point.x - 64, area.maxX - window.frame.width)),
                                          y: min(area.maxY, max(point.y + 12, area.minY + window.frame.height))))
    }
}

/// App-owned geometry for dropping onto native browser tabs. No drag payload is exposed to webpages.
final class BrowserTabAnchorView: NSView {
    weak var tabs: WorkspaceTabs?
    var tab: WorkspaceTabID?
    var vertical = false
    override var isFlipped: Bool { true }
    func isAfterMidpoint(_ point: CGPoint) -> Bool {
        vertical ? point.y >= bounds.midY : point.x >= bounds.midX
    }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}

struct BrowserTabDropAnchor: NSViewRepresentable {
    let hosting: WorkspaceWindowHosting
    let tabs: WorkspaceTabs
    let tab: WorkspaceTabID
    let vertical: Bool
    func makeNSView(context: Context) -> BrowserTabAnchorView { BrowserTabAnchorView() }
    func updateNSView(_ view: BrowserTabAnchorView, context: Context) {
        view.tabs = tabs
        view.tab = tab
        view.vertical = vertical
        hosting.browserAnchors.add(view)
    }
}
