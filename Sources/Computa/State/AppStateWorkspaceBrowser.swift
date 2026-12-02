import Foundation

@MainActor
extension AppState {
    enum WorkspaceBrowserError: LocalizedError, Equatable {
        case unavailable
        case tabNotFound(String)
        case noActiveTab
        case privateTabProtected
        case tabBusy(String)
        case cannotNavigate(String)
        case noClosedBrowserTab
        case cannotReorder(String)

        var errorDescription: String? {
            switch self {
            case .unavailable: "Kolmogor's built-in browser workspace is unavailable."
            case .tabNotFound(let id): "No visible built-in browser tab matched id '\(id)'."
            case .noActiveTab: "There is no open built-in browser tab to target."
            case .privateTabProtected: "Dedicated sign-in or private tabs cannot be modified or closed by agents."
            case .tabBusy(let id): "Browser tab '\(id)' is currently in use by another active agent task."
            case .cannotNavigate(let message): message
            case .noClosedBrowserTab: "There is no recently closed browser tab to reopen."
            case .cannotReorder(let message): message
            }
        }
    }

    struct WorkspaceBrowserTabSummary: Encodable, Equatable {
        let tabID: String
        let workspaceID: String
        let title: String
        let url: String
        let selected: Bool
        let pinned: Bool
        let busy: Bool
        let isLoading: Bool
        let canGoBack: Bool
        let canGoForward: Bool
        let index: Int

        enum CodingKeys: String, CodingKey {
            case tabID = "tab_id"
            case workspaceID = "workspace_id"
            case title, url, selected, pinned, busy
            case isLoading = "is_loading"
            case canGoBack = "can_go_back"
            case canGoForward = "can_go_forward"
            case index
        }
    }

    func toolTargetWindow(for callingTaskID: AgentTask.ID?) -> WorkspaceTabs {
        if let callingTaskID,
           let owner = workspaceWindows.owner(of: .agent(callingTaskID)),
           !owner.isClosed {
            return owner
        }
        return workspaceWindows.focused
    }

    func withToolWorkspace<T>(callingTaskID: String?, _ body: @MainActor () async throws -> T) async rethrows -> T {
        let w = toolTargetWindow(for: callingTaskID)
        let space = callingTaskID.flatMap { id in w.order.contains(.agent(id)) ? w.spaces[w.spaceIndex(for: .agent(id))].id : nil } ?? w.activeSpace.id
        return try await workspaceWindows.withWindow(w) { try await WorkspaceTabs.$toolSpaceID.withValue(space, operation: body) }
    }
    private var spacePaneOpen: Bool {
        let w = workspaceTabs
        if w.toolSpaceIndex == w.activeIndex { return workspaceLayout.allowsBrowserSidePane ? isBrowserPresented : w.browserIsPrimary }
        let space = w.spaces[w.toolSpaceIndex]
        return workspaceLayout.allowsBrowserSidePane ? space.sidePane : space.primary
    }

    private func selectToolPage(_ page: EmbeddedBrowserTab, owner: WorkspaceTabs) {
        let i = owner.spaceIndex(for: .browser(page.workspaceID))
        if i == owner.activeIndex { browserSession.selectTab(page.id) }
        else { owner.spaces[i].page = page.workspaceID }
    }

    private func isTabLeasedByAnotherTask(
        _ tabID: UUID,
        callingTaskID: AgentTask.ID?,
        leaseOwners: [String: String]
    ) -> Bool {
        guard let owner = leaseOwners[tabID.uuidString] else { return false }
        guard let callingTaskID else { return true }
        let ownerKey = owner.lowercased()
        if ownerKey == callingTaskID.lowercased() { return false }
        if ownerKey == backendTaskID(for: callingTaskID).lowercased() { return false }
        return true
    }

    /// Visible workspace browser tabs eligible for agent control (excludes model
    /// inference pages, hidden background tool tabs, and dedicated sign-in tabs).
    private func accessibleWorkspaceBrowserTabs() -> [EmbeddedBrowserTab] {
        let eligible = browserSession.workspaceBrowserTabs.filter { tab in
            browserSession.browserToolTab(id: tab.id) != nil
        }
        let byWorkspaceID = Dictionary(uniqueKeysWithValues: eligible.map { ($0.workspaceID, $0) })
        if workspaceWindows.all.contains(where: { $0.spaces.count > 1 }) {
            return accessibleBrowserTabs(in: workspaceTabs)
        }
        var ordered: [EmbeddedBrowserTab] = []
        var seen = Set<UUID>()
        for window in workspaceWindows.all {
            for item in window.order where item.kind == .browser {
                if let workspaceID = UUID(uuidString: item.id),
                   let tab = byWorkspaceID[workspaceID],
                   seen.insert(tab.id).inserted {
                    ordered.append(tab)
                }
            }
        }
        for tab in eligible where seen.insert(tab.id).inserted {
            ordered.append(tab)
        }
        return ordered
    }

    private func accessibleBrowserTabs(in owner: WorkspaceTabs) -> [EmbeddedBrowserTab] {
        let eligible = browserSession.workspaceBrowserTabs.filter { tab in
            browserSession.browserToolTab(id: tab.id) != nil
        }
        let byWorkspaceID = Dictionary(uniqueKeysWithValues: eligible.map { ($0.workspaceID, $0) })
        return owner.order.compactMap { item in
            guard item.kind == .browser, owner.spaceIndex(for: item) == owner.toolSpaceIndex,
                  let workspaceID = UUID(uuidString: item.id) else { return nil }
            return byWorkspaceID[workspaceID]
        }
    }

    private func summary(
        for tab: EmbeddedBrowserTab,
        index: Int,
        busy: Bool = false
    ) -> WorkspaceBrowserTabSummary {
        let owner = workspaceWindows.owner(of: .browser(tab.workspaceID)) ?? workspaceTabs
        let isSelected = owner.spaces.count == 1 ? browserSession.selectedTabID == tab.id || owner.selectedPage == tab.workspaceID :
            (owner.toolSpaceIndex == owner.activeIndex ? owner.selectedPage : owner.spaces[owner.toolSpaceIndex].page) == tab.workspaceID
        let isPinned = owner.pinnedTabs.contains(.browser(tab.workspaceID))
        return WorkspaceBrowserTabSummary(
            tabID: tab.id.uuidString,
            workspaceID: tab.workspaceID.uuidString,
            title: tab.title,
            url: tab.url?.absoluteString ?? EmbeddedBrowserURLPolicy.newTabURL.absoluteString,
            selected: isSelected,
            pinned: isPinned,
            busy: busy,
            isLoading: tab.isLoading,
            canGoBack: tab.canGoBack,
            canGoForward: tab.canGoForward,
            index: index
        )
    }

    private func resolveWorkspaceBrowserTab(id rawID: String?) throws -> EmbeddedBrowserTab {
        if let rawID, !rawID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            let trimmed = rawID.trimmingCharacters(in: .whitespacesAndNewlines)
            guard let uuid = UUID(uuidString: trimmed) else {
                throw WorkspaceBrowserError.tabNotFound(trimmed)
            }
            guard let page = browserSession.workspaceBrowserTabs.first(where: { $0.id == uuid || $0.workspaceID == uuid }) else {
                throw WorkspaceBrowserError.tabNotFound(trimmed)
            }
            guard browserSession.browserToolTab(id: page.id) != nil else {
                throw WorkspaceBrowserError.privateTabProtected
            }
            if workspaceWindows.all.contains(where: { $0.spaces.count > 1 }), !accessibleBrowserTabs(in: workspaceTabs).contains(where: { $0.id == page.id }) {
                throw WorkspaceBrowserError.tabNotFound(trimmed)
            }
            return page
        }
        let accessible = accessibleWorkspaceBrowserTabs()
        if let selectedPage = workspaceTabs.toolSpaceIndex == workspaceTabs.activeIndex ? workspaceTabs.selectedPage : workspaceTabs.spaces[workspaceTabs.toolSpaceIndex].page,
           let selected = accessible.first(where: { $0.workspaceID == selectedPage }) {
            return selected
        }
        if let activeID = browserSession.selectedTabID,
           let selected = accessible.first(where: { $0.id == activeID }) {
            return selected
        }
        guard let fallback = accessible.first else {
            throw WorkspaceBrowserError.noActiveTab
        }
        return fallback
    }

    private func revealWorkspaceBrowser(in owner: WorkspaceTabs, selecting page: EmbeddedBrowserTab?) {
        let i = page.map { owner.spaceIndex(for: .browser($0.workspaceID)) } ?? owner.toolSpaceIndex
        if i != owner.activeIndex {
            if let page { owner.spaces[i].page = page.workspaceID }
            if mixesBrowserTabsInSidebar { owner.spaces[i].primary = true }
            else { owner.spaces[i].sidePane = true }
            saveWorkspace()
            return
        }
        if mixesBrowserTabsInSidebar {
            owner.showsNewAgent = false
            if owner === workspaceTabs { savedChatSelection = nil }
            owner.browserIsPrimary = true
        } else if workspaceLayout.allowsBrowserSidePane {
            owner.browserSidePaneOpen = true
        }
        if let page {
            owner.selectedPage = page.workspaceID
        }
        saveWorkspace()
    }

    /// Returns true if waiting for the human tab to finish loading hit the bounded deadline.
    private func waitForHumanTabLoad(id: UUID, timeout: Duration = .seconds(4)) async -> Bool {
        do {
            try await browserSession.waitForHumanTabReady(id: id, until: .now + timeout)
            return false
        } catch let error as BrowserTabBrokerError {
            if case .browserUnavailable(let detail) = error, detail.contains("before its deadline") {
                return true
            }
            return false
        } catch {
            return false
        }
    }

    func listWorkspaceBrowserTabs(
        callingTaskID: AgentTask.ID? = nil,
        leaseOwners: [String: String] = [:]
    ) -> [WorkspaceBrowserTabSummary] {
        accessibleWorkspaceBrowserTabs().enumerated().map { index, tab in
            summary(
                for: tab,
                index: index,
                busy: isTabLeasedByAnotherTask(tab.id, callingTaskID: callingTaskID, leaseOwners: leaseOwners)
            )
        }
    }

    func createWorkspaceBrowserTabForAgent(
        url: URL? = nil,
        select: Bool = true,
        showBrowser: Bool = true,
        pinned: Bool = false
    ) async throws -> (tab: WorkspaceBrowserTabSummary, readyTimedOut: Bool) {
        guard !isShuttingDown, !workspaceTabs.isClosed else { throw WorkspaceBrowserError.unavailable }
        let targetURL = url ?? EmbeddedBrowserURLPolicy.newTabURL
        let background = workspaceTabs.toolSpaceIndex != workspaceTabs.activeIndex
        let id = try browserSession.createTab(url: targetURL, select: select && !background)
        guard let page = browserSession.humanTab(id: id) else {
            throw WorkspaceBrowserError.unavailable
        }
        let owner = workspaceWindows.owner(of: .browser(page.workspaceID)) ?? workspaceTabs
        if background && select { selectToolPage(page, owner: owner) }
        if pinned {
            browserSession.setPopupPinned(page, pinned: true)
            owner.setPinned(.browser(page.workspaceID), pinned: true)
        }
        if showBrowser {
            revealWorkspaceBrowser(in: owner, selecting: select ? page : nil)
        } else {
            saveWorkspace()
        }
        var readyTimedOut = false
        if url != nil, ["http", "https"].contains(targetURL.scheme?.lowercased() ?? "") {
            readyTimedOut = await waitForHumanTabLoad(id: id)
        }
        let ordered = accessibleWorkspaceBrowserTabs()
        let index = ordered.firstIndex(where: { $0.id == page.id }) ?? max(0, ordered.count - 1)
        return (summary(for: page, index: index), readyTimedOut)
    }

    func selectWorkspaceBrowserTabForAgent(
        id rawID: String,
        showBrowser: Bool = true,
        callingTaskID: AgentTask.ID? = nil,
        leaseOwners: [String: String] = [:]
    ) throws -> WorkspaceBrowserTabSummary {
        guard !isShuttingDown, !workspaceTabs.isClosed else { throw WorkspaceBrowserError.unavailable }
        let page = try resolveWorkspaceBrowserTab(id: rawID)
        let owner = workspaceWindows.owner(of: .browser(page.workspaceID)) ?? workspaceTabs
        selectToolPage(page, owner: owner)
        if showBrowser {
            revealWorkspaceBrowser(in: owner, selecting: page)
        } else {
            saveWorkspace()
        }
        let ordered = accessibleWorkspaceBrowserTabs()
        let index = ordered.firstIndex(where: { $0.id == page.id }) ?? 0
        return summary(
            for: page,
            index: index,
            busy: isTabLeasedByAnotherTask(page.id, callingTaskID: callingTaskID, leaseOwners: leaseOwners)
        )
    }

    func closeWorkspaceBrowserTabForAgent(
        id rawID: String?,
        callingTaskID: AgentTask.ID? = nil,
        leaseOwners: [String: String] = [:]
    ) throws -> (closedID: String, remainingCount: Int, activeTabID: String?) {
        guard !isShuttingDown, !workspaceTabs.isClosed else { throw WorkspaceBrowserError.unavailable }
        let page = try resolveWorkspaceBrowserTab(id: rawID)
        if isTabLeasedByAnotherTask(page.id, callingTaskID: callingTaskID, leaseOwners: leaseOwners) {
            throw WorkspaceBrowserError.tabBusy(page.id.uuidString)
        }
        let owner = workspaceWindows.owner(of: .browser(page.workspaceID)) ?? workspaceTabs
        let workspaceTab = WorkspaceTabID.browser(page.workspaceID)
        if let saved = browserSession.restorablePage(for: page, pinned: owner.pinnedTabs.contains(workspaceTab)),
           let index = browserSession.workspaceBrowserTabs.firstIndex(where: { $0.id == page.id }) {
            owner.rememberClose(.browser(saved, paneIndex: index))
        }
        let closedID = page.id.uuidString
        browserSession.closeTab(page.id)
        let remaining = accessibleWorkspaceBrowserTabs()
        let activeID = browserSession.selectedTabID.flatMap { id in
            remaining.first(where: { $0.id == id })?.id.uuidString
        }
        saveWorkspace()
        return (closedID, remaining.count, activeID)
    }

    func navigateWorkspaceBrowserTabForAgent(
        id rawID: String?,
        action: String,
        url: URL? = nil,
        select: Bool = false,
        showBrowser: Bool = false,
        callingTaskID: AgentTask.ID? = nil,
        leaseOwners: [String: String] = [:]
    ) async throws -> (tab: WorkspaceBrowserTabSummary, readyTimedOut: Bool) {
        guard !isShuttingDown, !workspaceTabs.isClosed else { throw WorkspaceBrowserError.unavailable }
        let page = try resolveWorkspaceBrowserTab(id: rawID)
        if isTabLeasedByAnotherTask(page.id, callingTaskID: callingTaskID, leaseOwners: leaseOwners) {
            throw WorkspaceBrowserError.tabBusy(page.id.uuidString)
        }
        let owner = workspaceWindows.owner(of: .browser(page.workspaceID)) ?? workspaceTabs
        try browserSession.wakeTabIfNeeded(page.id)
        var readyTimedOut = false
        switch action {
        case "url":
            guard let url else {
                throw WorkspaceBrowserTools.ValidationError.invalidArguments("'url' is required when action is 'url'.")
            }
            try browserSession.navigate(tabID: page.id, to: url, fromAddressBar: true)
            readyTimedOut = await waitForHumanTabLoad(id: page.id)
        case "back":
            guard page.canGoBack else {
                throw WorkspaceBrowserError.cannotNavigate("This browser tab has no previous page in its back history.")
            }
            browserSession.goBack(tabID: page.id)
            readyTimedOut = await waitForHumanTabLoad(id: page.id)
        case "forward":
            guard page.canGoForward else {
                throw WorkspaceBrowserError.cannotNavigate("This browser tab has no next page in its forward history.")
            }
            browserSession.goForward(tabID: page.id)
            readyTimedOut = await waitForHumanTabLoad(id: page.id)
        case "reload":
            browserSession.reload(tabID: page.id)
            readyTimedOut = await waitForHumanTabLoad(id: page.id)
        default:
            throw WorkspaceBrowserTools.ValidationError.invalidArguments("Unsupported navigation action '\(action)'.")
        }
        if select {
            selectToolPage(page, owner: owner)
        }
        if showBrowser {
            revealWorkspaceBrowser(in: owner, selecting: select ? page : nil)
        } else {
            saveWorkspace()
        }
        let ordered = accessibleWorkspaceBrowserTabs()
        let index = ordered.firstIndex(where: { $0.id == page.id }) ?? 0
        return (summary(for: page, index: index), readyTimedOut)
    }

    func setWorkspaceBrowserTabPinnedForAgent(
        id rawID: String,
        pinned: Bool,
        callingTaskID: AgentTask.ID? = nil,
        leaseOwners: [String: String] = [:]
    ) throws -> WorkspaceBrowserTabSummary {
        guard !isShuttingDown, !workspaceTabs.isClosed else { throw WorkspaceBrowserError.unavailable }
        let page = try resolveWorkspaceBrowserTab(id: rawID)
        let owner = workspaceWindows.owner(of: .browser(page.workspaceID)) ?? workspaceTabs
        browserSession.setPopupPinned(page, pinned: pinned)
        owner.setPinned(.browser(page.workspaceID), pinned: pinned)
        saveWorkspace()
        let ordered = accessibleWorkspaceBrowserTabs()
        let index = ordered.firstIndex(where: { $0.id == page.id }) ?? 0
        return summary(
            for: page,
            index: index,
            busy: isTabLeasedByAnotherTask(page.id, callingTaskID: callingTaskID, leaseOwners: leaseOwners)
        )
    }

    func reopenWorkspaceBrowserTabForAgent(
        showBrowser: Bool = true,
        callingTaskID: AgentTask.ID? = nil,
        leaseOwners: [String: String] = [:]
    ) async throws -> (tab: WorkspaceBrowserTabSummary, readyTimedOut: Bool) {
        guard !isShuttingDown, !workspaceTabs.isClosed else { throw WorkspaceBrowserError.unavailable }
        guard let closed = workspaceTabs.lastClosedBrowserTab else {
            throw WorkspaceBrowserError.noClosedBrowserTab
        }
        try browserSession.reopenWorkspacePage(closed.page, at: closed.paneIndex)
        guard let page = browserSession.workspaceBrowserTabs.first(where: { $0.workspaceID == closed.page.id }) else {
            throw WorkspaceBrowserError.unavailable
        }
        let owner = workspaceWindows.owner(of: .browser(page.workspaceID)) ?? workspaceTabs
        selectToolPage(page, owner: owner)
        if showBrowser {
            revealWorkspaceBrowser(in: owner, selecting: page)
        } else {
            saveWorkspace()
        }
        var readyTimedOut = false
        if let url = closed.page.url, ["http", "https"].contains(url.scheme?.lowercased() ?? "") {
            readyTimedOut = await waitForHumanTabLoad(id: page.id)
        }
        let ordered = accessibleWorkspaceBrowserTabs()
        let index = ordered.firstIndex(where: { $0.id == page.id }) ?? 0
        return (
            summary(
                for: page,
                index: index,
                busy: isTabLeasedByAnotherTask(page.id, callingTaskID: callingTaskID, leaseOwners: leaseOwners)
            ),
            readyTimedOut
        )
    }

    func reorderWorkspaceBrowserTabForAgent(
        id rawID: String,
        toIndex requestedIndex: Int,
        callingTaskID: AgentTask.ID? = nil,
        leaseOwners: [String: String] = [:]
    ) throws -> (tab: WorkspaceBrowserTabSummary, tabs: [WorkspaceBrowserTabSummary]) {
        guard !isShuttingDown, !workspaceTabs.isClosed else { throw WorkspaceBrowserError.unavailable }
        let page = try resolveWorkspaceBrowserTab(id: rawID)
        let owner = workspaceWindows.owner(of: .browser(page.workspaceID)) ?? workspaceTabs
        let windowTabs = accessibleBrowserTabs(in: owner)
        guard !windowTabs.isEmpty,
              let currentIndex = windowTabs.firstIndex(where: { $0.id == page.id }) else {
            throw WorkspaceBrowserError.tabNotFound(rawID)
        }
        let clampedIndex = max(0, min(requestedIndex, windowTabs.count - 1))
        if clampedIndex != currentIndex {
            let sourceTab = WorkspaceTabID.browser(page.workspaceID)
            let targetPage = windowTabs[clampedIndex]
            let targetTab = WorkspaceTabID.browser(targetPage.workspaceID)
            let sourcePinned = owner.pinnedTabs.contains(sourceTab)
            let targetPinned = owner.pinnedTabs.contains(targetTab)
            guard sourcePinned == targetPinned else {
                throw WorkspaceBrowserError.cannotReorder(
                    sourcePinned
                        ? "Cannot move a pinned browser tab into the unpinned section; unpin it first with browser_tab_pin."
                        : "Cannot move an unpinned browser tab into the pinned section; pin it first with browser_tab_pin."
                )
            }
            owner.move(sourceTab, to: targetTab)
            saveWorkspace()
        }
        let ordered = accessibleWorkspaceBrowserTabs()
        let summaries = ordered.enumerated().map { idx, tab in
            summary(
                for: tab,
                index: idx,
                busy: isTabLeasedByAnotherTask(tab.id, callingTaskID: callingTaskID, leaseOwners: leaseOwners)
            )
        }
        guard let moved = summaries.first(where: { $0.tabID == page.id.uuidString }) else {
            throw WorkspaceBrowserError.unavailable
        }
        return (moved, summaries)
    }

    func setWorkspaceBrowserPaneVisibleForAgent(_ visible: Bool) throws -> (open: Bool, count: Int, activeTabID: String?) {
        guard !isShuttingDown, !workspaceTabs.isClosed else { throw WorkspaceBrowserError.unavailable }
        if workspaceTabs.toolSpaceIndex != workspaceTabs.activeIndex {
            let i = workspaceTabs.toolSpaceIndex
            if workspaceLayout.allowsBrowserSidePane { workspaceTabs.spaces[i].sidePane = visible }
            else { workspaceTabs.spaces[i].primary = visible && workspaceTabs.spaces[i].page != nil }
            saveWorkspace()
            let tabs = accessibleWorkspaceBrowserTabs()
            let active = tabs.first { $0.workspaceID == workspaceTabs.spaces[i].page }
            return (spacePaneOpen, tabs.count, active?.id.uuidString)
        }
        if workspaceLayout.allowsBrowserSidePane {
            isBrowserPresented = visible
            if !visible && workspaceTabs.browserIsPrimary {
                workspaceTabs.browserIsPrimary = false
            }
        } else if mixesBrowserTabsInSidebar {
            workspaceTabs.browserIsPrimary = visible && workspaceTabs.selectedPage != nil
        }
        saveWorkspace()
        let tabs = accessibleWorkspaceBrowserTabs()
        let activeID = browserSession.selectedTabID.flatMap { id in
            tabs.first(where: { $0.id == id })?.id.uuidString
        }
        let isOpen = workspaceLayout.allowsBrowserSidePane ? isBrowserPresented : workspaceTabs.browserIsPrimary
        return (isOpen, tabs.count, activeID)
    }

    func executeWorkspaceBrowserTool(
        _ tool: String,
        argumentsData: Data,
        callingTaskID: AgentTask.ID?
    ) async throws -> String {
        let leaseOwners = await embeddedBrowserTools.activeLeaseOwners()
        return try await withToolWorkspace(callingTaskID: callingTaskID) {
            guard let object = try JSONSerialization.jsonObject(with: argumentsData) as? [String: Any] else {
                throw WorkspaceBrowserTools.ValidationError.invalidArguments("Arguments must be a JSON object.")
            }
            try WorkspaceBrowserTools.validate(tool: tool, arguments: object)
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys]
            func encodeJSON<T: Encodable>(_ payload: T) throws -> String {
                String(decoding: try encoder.encode(payload), as: UTF8.self)
            }
            let paneOpen = spacePaneOpen

            switch tool {
            case "browser_tab_list":
                struct Response: Encodable {
                    let browserPaneOpen: Bool
                    let activeTabID: String?
                    let count: Int
                    let tabs: [WorkspaceBrowserTabSummary]
                    let next: String
                    enum CodingKeys: String, CodingKey {
                        case browserPaneOpen = "browser_pane_open"
                        case activeTabID = "active_tab_id"
                        case count, tabs, next
                    }
                }
                let tabs = listWorkspaceBrowserTabs(callingTaskID: callingTaskID, leaseOwners: leaseOwners)
                let activeID = tabs.first(where: \.selected)?.tabID
                return try encodeJSON(Response(
                    browserPaneOpen: paneOpen,
                    activeTabID: activeID,
                    count: tabs.count,
                    tabs: tabs,
                    next: "Use browser_tab_create/select/close/navigate/pin/reopen/reorder or browser_pane to control visible browser tabs. To inspect or interact with page DOM content, call browser_tabs then browser_bind(tab_id), browser_read, browser_click, or browser_fill."
                ))

            case "browser_tab_create":
                struct Response: Encodable {
                    let success: Bool
                    let browserPaneOpen: Bool
                    let readyTimedOut: Bool
                    let tab: WorkspaceBrowserTabSummary
                    let next: String
                    enum CodingKeys: String, CodingKey {
                        case success
                        case browserPaneOpen = "browser_pane_open"
                        case readyTimedOut = "ready_timed_out"
                        case tab, next
                    }
                }
                let url = (object["url"] as? String).flatMap { URL(string: $0.trimmingCharacters(in: .whitespacesAndNewlines)) }
                let select = (object["select"] as? Bool) ?? true
                let showBrowser = (object["show_browser"] as? Bool) ?? true
                let pinned = (object["pinned"] as? Bool) ?? false
                let created = try await createWorkspaceBrowserTabForAgent(
                    url: url,
                    select: select,
                    showBrowser: showBrowser,
                    pinned: pinned
                )
                let updatedPaneOpen = spacePaneOpen
                return try encodeJSON(Response(
                    success: true,
                    browserPaneOpen: updatedPaneOpen,
                    readyTimedOut: created.readyTimedOut,
                    tab: created.tab,
                    next: "Tab created in Kolmogor's built-in browser. To read or interact with its page DOM, call browser_tabs then browser_bind(tab_id), browser_read, browser_click, or browser_fill."
                ))

            case "browser_tab_select":
                struct Response: Encodable {
                    let success: Bool
                    let browserPaneOpen: Bool
                    let tab: WorkspaceBrowserTabSummary
                    enum CodingKeys: String, CodingKey {
                        case success
                        case browserPaneOpen = "browser_pane_open"
                        case tab
                    }
                }
                guard let tabID = object["tab_id"] as? String else {
                    throw WorkspaceBrowserTools.ValidationError.invalidArguments("'tab_id' is required.")
                }
                let showBrowser = (object["show_browser"] as? Bool) ?? true
                let selected = try selectWorkspaceBrowserTabForAgent(
                    id: tabID,
                    showBrowser: showBrowser,
                    callingTaskID: callingTaskID,
                    leaseOwners: leaseOwners
                )
                let updatedPaneOpen = spacePaneOpen
                return try encodeJSON(Response(success: true, browserPaneOpen: updatedPaneOpen, tab: selected))

            case "browser_tab_close":
                struct Response: Encodable {
                    let success: Bool
                    let closedTabID: String
                    let remainingCount: Int
                    let activeTabID: String?
                    enum CodingKeys: String, CodingKey {
                        case success
                        case closedTabID = "closed_tab_id"
                        case remainingCount = "remaining_count"
                        case activeTabID = "active_tab_id"
                    }
                }
                let tabID = object["tab_id"] as? String
                let closed = try closeWorkspaceBrowserTabForAgent(
                    id: tabID,
                    callingTaskID: callingTaskID,
                    leaseOwners: leaseOwners
                )
                return try encodeJSON(Response(
                    success: true,
                    closedTabID: closed.closedID,
                    remainingCount: closed.remainingCount,
                    activeTabID: closed.activeTabID
                ))

            case "browser_tab_navigate":
                struct Response: Encodable {
                    let success: Bool
                    let action: String
                    let browserPaneOpen: Bool
                    let readyTimedOut: Bool
                    let tab: WorkspaceBrowserTabSummary
                    enum CodingKeys: String, CodingKey {
                        case success, action
                        case browserPaneOpen = "browser_pane_open"
                        case readyTimedOut = "ready_timed_out"
                        case tab
                    }
                }
                guard let action = object["action"] as? String else {
                    throw WorkspaceBrowserTools.ValidationError.invalidArguments("'action' is required.")
                }
                let tabID = object["tab_id"] as? String
                let url = (object["url"] as? String).flatMap { URL(string: $0.trimmingCharacters(in: .whitespacesAndNewlines)) }
                let select = (object["select"] as? Bool) ?? false
                let showBrowser = (object["show_browser"] as? Bool) ?? false
                let updated = try await navigateWorkspaceBrowserTabForAgent(
                    id: tabID,
                    action: action,
                    url: url,
                    select: select,
                    showBrowser: showBrowser,
                    callingTaskID: callingTaskID,
                    leaseOwners: leaseOwners
                )
                let updatedPaneOpen = spacePaneOpen
                return try encodeJSON(Response(
                    success: true,
                    action: action,
                    browserPaneOpen: updatedPaneOpen,
                    readyTimedOut: updated.readyTimedOut,
                    tab: updated.tab
                ))

            case "browser_tab_pin":
                struct Response: Encodable {
                    let success: Bool
                    let tab: WorkspaceBrowserTabSummary
                }
                guard let tabID = object["tab_id"] as? String,
                      let pinned = object["pinned"] as? Bool else {
                    throw WorkspaceBrowserTools.ValidationError.invalidArguments("'tab_id' and 'pinned' are required.")
                }
                let updated = try setWorkspaceBrowserTabPinnedForAgent(
                    id: tabID,
                    pinned: pinned,
                    callingTaskID: callingTaskID,
                    leaseOwners: leaseOwners
                )
                return try encodeJSON(Response(success: true, tab: updated))

            case "browser_tab_reopen":
                struct Response: Encodable {
                    let success: Bool
                    let browserPaneOpen: Bool
                    let readyTimedOut: Bool
                    let tab: WorkspaceBrowserTabSummary
                    enum CodingKeys: String, CodingKey {
                        case success
                        case browserPaneOpen = "browser_pane_open"
                        case readyTimedOut = "ready_timed_out"
                        case tab
                    }
                }
                let showBrowser = (object["show_browser"] as? Bool) ?? true
                let reopened = try await reopenWorkspaceBrowserTabForAgent(
                    showBrowser: showBrowser,
                    callingTaskID: callingTaskID,
                    leaseOwners: leaseOwners
                )
                let updatedPaneOpen = spacePaneOpen
                return try encodeJSON(Response(
                    success: true,
                    browserPaneOpen: updatedPaneOpen,
                    readyTimedOut: reopened.readyTimedOut,
                    tab: reopened.tab
                ))

            case "browser_tab_reorder":
                struct Response: Encodable {
                    let success: Bool
                    let tab: WorkspaceBrowserTabSummary
                    let tabs: [WorkspaceBrowserTabSummary]
                }
                guard let tabID = object["tab_id"] as? String,
                      let indexNumber = object["index"] as? NSNumber else {
                    throw WorkspaceBrowserTools.ValidationError.invalidArguments("'tab_id' and 'index' are required.")
                }
                let reordered = try reorderWorkspaceBrowserTabForAgent(
                    id: tabID,
                    toIndex: indexNumber.intValue,
                    callingTaskID: callingTaskID,
                    leaseOwners: leaseOwners
                )
                return try encodeJSON(Response(success: true, tab: reordered.tab, tabs: reordered.tabs))

            case "browser_pane":
                struct Response: Encodable {
                    let success: Bool
                    let browserPaneOpen: Bool
                    let tabCount: Int
                    let activeTabID: String?
                    enum CodingKeys: String, CodingKey {
                        case success
                        case browserPaneOpen = "browser_pane_open"
                        case tabCount = "tab_count"
                        case activeTabID = "active_tab_id"
                    }
                }
                guard let visible = object["visible"] as? Bool else {
                    throw WorkspaceBrowserTools.ValidationError.invalidArguments("'visible' is required.")
                }
                let result = try setWorkspaceBrowserPaneVisibleForAgent(visible)
                return try encodeJSON(Response(
                    success: true,
                    browserPaneOpen: result.open,
                    tabCount: result.count,
                    activeTabID: result.activeTabID
                ))

            default:
                throw WorkspaceBrowserTools.ValidationError.unknownTool(tool)
            }
        }
    }
}
