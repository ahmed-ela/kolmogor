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

        func row(at point: CGPoint) async -> WorkspaceTabID? {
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
            guard fields[2] == "after", let index = tabs.order.firstIndex(of: row) else { return row }
            return tabs.order.dropFirst(index + 1).first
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
    var openScene: ((UUID) -> Void)?
    private var source: Host?
    private var drag: Drag?
    private var highlighted: Host?
    private var monitor: Any?
    private var shortcutMonitor: Any?
    private var releaseTimer: Timer?
    private var badge: NSPanel?

    init(state: AppState) {
        self.state = state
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
                                 (#selector(willMove(_:)), NSWindow.willMoveNotification)] {
            center.removeObserver(self, name: name, object: window)
            center.addObserver(self, selector: selector, name: name, object: window)
        }
        window.tabbingMode = .disallowed
        if tabs !== state.workspaceWindows.primary { window.isRestorable = false }
        if window.isKeyWindow { state.focusWorkspace(tabs) }
        if let move = pending.removeValue(forKey: tabs.id) {
            // Scene creation is asynchronous. Keep the original tab until there
            // is a real destination window, then recheck its ownership.
            Task { @MainActor [weak self, weak window] in
                guard let self, let window, !tabs.isClosed else { return }
                if self.hosts[move.source.id]?.window?.isVisible == true,
                   state.transferTabs([move.tab], from: move.source, to: tabs) {
                    self.place(window, at: move.point)
                    self.closeIfEmpty(move.source)
                } else { window.close() }
            }
        }
    }

    enum NewItem { case browser, agent, window }

    /// Route the File menu to the originating window even when a page owns the keyboard.
    func open(_ item: NewItem, from origin: NSWindow?, showWindow: (WorkspaceTabs) -> Void) {
        guard let state, !state.isShuttingDown, !state.approvalGateBlocksInteraction,
              origin?.attachedSheet == nil, origin?.sheetParent == nil else { return }
        let current = origin.flatMap(host(for:))?.tabs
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
            case .browser: target.requestedBrowserAddress = state.newWorkspaceBrowserTab()
            case .agent, .window: state.presentNewAgent()
            }
        }
        if target !== current { showWindow(target) }
    }

    func bringForward(_ tabs: WorkspaceTabs) { hosts[tabs.id]?.window?.makeKeyAndOrderFront(nil) }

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
        case reopenClosedTab
        case reloadPage
        case zoom(BrowserPageZoomCommand)
        case focusAddress
        case searchTabs

        static func match(_ event: NSEvent) -> Self? {
            guard event.type == .keyDown else { return nil }
            let mods = event.modifierFlags
                .intersection(.deviceIndependentFlagsMask)
                .subtracting([.capsLock, .numericPad, .function])
            guard mods.contains(.command), !mods.contains(.option) else { return nil }

            let chars = event.charactersIgnoringModifiers ?? ""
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
        guard shortcutMonitor == nil, state?.tabNavigationTargetsBrowserPane == true else { return }
        shortcutMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self else { return event }
            return self.handleReservedBrowserShortcut(event) ? nil : event
        }
    }

    private func removeShortcutMonitorIfUnused() {
        guard hosts.isEmpty, let shortcutMonitor else { return }
        NSEvent.removeMonitor(shortcutMonitor)
        self.shortcutMonitor = nil
    }

    /// Reserve browser tab/page shortcuts exclusively for the built-in browser in
    /// the agent-sidebar + browser-pane layout, intercepting before chat/webpage
    /// WebViews and bypassing SwiftUI's stale dynamic menu-item enabling.
    @discardableResult
    func handleReservedBrowserShortcut(_ event: NSEvent) -> Bool {
        guard let state, !state.isShuttingDown, state.tabNavigationTargetsBrowserPane,
              NSApp.modalWindow == nil,
              let shortcut = ReservedBrowserShortcut.match(event),
              let window = event.window ?? NSApp.keyWindow,
              let host = host(for: window),
              window.attachedSheet == nil, window.sheetParent == nil,
              !state.approvalGateBlocksInteraction,
              host.tabs.presentedSheet == nil, !host.tabs.isAPIProvidersPresented,
              host.browserCommandsAllowed()
        else { return false }

        return state.workspaceWindows.withWindow(host.tabs) {
            switch shortcut {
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
        if host.tabs.showsDesktopChats && !inBrowserPane {
            host.tabs.desktopReader = nil
            host.tabs.showsDesktopChats = false
            return
        }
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
        if let host = host(note) { state?.focusWorkspace(host.tabs) }
    }

    @objc private func closed(_ note: Notification) {
        guard let host = host(note), let window = host.window else { return }
        if source === host || highlighted === host { cancelDrag() }
        hosts.removeValue(forKey: host.tabs.id)
        removeShortcutMonitorIfUnused()
        NotificationCenter.default.removeObserver(self, name: nil, object: window)
        state?.discardTemporaryWindow(host.tabs)
    }

    func beginTabDrag(_ tab: WorkspaceTabID, from tabs: WorkspaceTabs, sidebar: WKWebView) {
        guard let state, let host = hosts[tabs.id], host.sidebar === sidebar,
              state.canTransferTabs(from: tabs, to: tabs), tabs.order.contains(tab),
              NSEvent.pressedMouseButtons & 1 != 0 else { return }
        track(.tab(tab), from: host)
        let title: String
        if tab.kind == .agent {
            title = state.tasks.first { $0.id == tab.id }.map { tabs.agent(for: $0)?.name ?? $0.title } ?? "Agent"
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
        for window in NSApp.orderedWindows where window.isVisible && !window.isMiniaturized && !window.ignoresMouseEvents && window.frame.contains(point) {
            if case .window = drag, window === source?.window { continue }
            guard window.attachedSheet == nil, let host = host(for: window),
                  (host.sidebarFrame?.contains(point) == true || browserAnchor(in: host, at: point) != nil), let source, let state,
                  state.canTransferTabs(from: source.tabs, to: host.tabs) else { return nil }
            return host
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
            Task { @MainActor in
                let before: WorkspaceTabID?
                if let anchor = browserAnchor(in: target, at: point), let tab = anchor.tab, let window = anchor.window {
                    let local = anchor.convert(window.convertPoint(fromScreen: point), from: nil)
                    if anchor.isAfterMidpoint(local), let index = target.tabs.order.firstIndex(of: tab) {
                        before = target.tabs.order.dropFirst(index + 1).first
                    } else { before = tab }
                } else { before = await target.row(at: point) }
                guard self.hosts[source.tabs.id] === source, self.hosts[target.tabs.id] === target else { return }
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
        guard case .tab(let tab) = drag, let openScene,
              state.canTransferTabs(from: source.tabs, to: source.tabs), source.tabs.order.contains(tab) else { return }
        let window = state.workspaceWindows.createTemporary()
        pending[window.id] = PendingDetach(tab: tab, source: source.tabs, point: point)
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
