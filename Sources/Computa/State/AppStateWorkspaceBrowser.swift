import Foundation

@MainActor
extension AppState {
    enum WorkspaceBrowserError: LocalizedError, Equatable {
        case unavailable
        case tabNotFound(String)
        case noActiveTab
        case privateTabProtected
        case cannotNavigate(String)

        var errorDescription: String? {
            switch self {
            case .unavailable: "Kolmogor's built-in browser workspace is unavailable."
            case .tabNotFound(let id): "No visible built-in browser tab matched id '\(id)'."
            case .noActiveTab: "There is no open built-in browser tab to target."
            case .privateTabProtected: "Dedicated sign-in or private tabs cannot be modified or closed by agents."
            case .cannotNavigate(let message): message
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
        let isLoading: Bool
        let canGoBack: Bool
        let canGoForward: Bool
        let index: Int

        enum CodingKeys: String, CodingKey {
            case tabID = "tab_id"
            case workspaceID = "workspace_id"
            case title, url, selected, pinned
            case isLoading = "is_loading"
            case canGoBack = "can_go_back"
            case canGoForward = "can_go_forward"
            case index
        }
    }

    /// Visible workspace browser tabs eligible for agent control (excludes model
    /// inference pages, hidden background tool tabs, and dedicated sign-in tabs).
    private func accessibleWorkspaceBrowserTabs() -> [EmbeddedBrowserTab] {
        let eligible = browserSession.workspaceBrowserTabs.filter { tab in
            browserSession.browserToolTab(id: tab.id) != nil
        }
        let byWorkspaceID = Dictionary(uniqueKeysWithValues: eligible.map { ($0.workspaceID, $0) })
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

    private func summary(for tab: EmbeddedBrowserTab, index: Int) -> WorkspaceBrowserTabSummary {
        let owner = workspaceWindows.owner(of: .browser(tab.workspaceID)) ?? workspaceTabs
        let isSelected = browserSession.selectedTabID == tab.id || owner.selectedPage == tab.workspaceID
        let isPinned = owner.pinnedTabs.contains(.browser(tab.workspaceID))
        return WorkspaceBrowserTabSummary(
            tabID: tab.id.uuidString,
            workspaceID: tab.workspaceID.uuidString,
            title: tab.title,
            url: tab.url?.absoluteString ?? EmbeddedBrowserURLPolicy.newTabURL.absoluteString,
            selected: isSelected,
            pinned: isPinned,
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
            return page
        }
        let accessible = accessibleWorkspaceBrowserTabs()
        if let activeID = browserSession.selectedTabID,
           let selected = accessible.first(where: { $0.id == activeID }) {
            return selected
        }
        if let selectedPage = workspaceTabs.selectedPage,
           let selected = accessible.first(where: { $0.workspaceID == selectedPage }) {
            return selected
        }
        guard let fallback = accessible.first else {
            throw WorkspaceBrowserError.noActiveTab
        }
        return fallback
    }

    private func revealWorkspaceBrowser(in owner: WorkspaceTabs, selecting page: EmbeddedBrowserTab?) {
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

    func listWorkspaceBrowserTabs() -> [WorkspaceBrowserTabSummary] {
        accessibleWorkspaceBrowserTabs().enumerated().map { index, tab in
            summary(for: tab, index: index)
        }
    }

    func createWorkspaceBrowserTabForAgent(
        url: URL? = nil,
        select: Bool = true,
        showBrowser: Bool = true,
        pinned: Bool = false
    ) async throws -> WorkspaceBrowserTabSummary {
        guard !isShuttingDown, !workspaceTabs.isClosed else { throw WorkspaceBrowserError.unavailable }
        let targetURL = url ?? EmbeddedBrowserURLPolicy.newTabURL
        let id = try browserSession.createTab(url: targetURL, select: select)
        guard let page = browserSession.humanTab(id: id) else {
            throw WorkspaceBrowserError.unavailable
        }
        let owner = workspaceWindows.owner(of: .browser(page.workspaceID)) ?? workspaceTabs
        if pinned {
            owner.setPinned(.browser(page.workspaceID), pinned: true)
        }
        if showBrowser {
            revealWorkspaceBrowser(in: owner, selecting: select ? page : nil)
        } else {
            saveWorkspace()
        }
        if url != nil, ["http", "https"].contains(targetURL.scheme?.lowercased() ?? "") {
            try? await browserSession.waitForHumanTabReady(id: id, until: .now + .seconds(4))
        }
        let ordered = accessibleWorkspaceBrowserTabs()
        let index = ordered.firstIndex(where: { $0.id == page.id }) ?? max(0, ordered.count - 1)
        return summary(for: page, index: index)
    }

    func selectWorkspaceBrowserTabForAgent(id rawID: String, showBrowser: Bool = true) throws -> WorkspaceBrowserTabSummary {
        guard !isShuttingDown, !workspaceTabs.isClosed else { throw WorkspaceBrowserError.unavailable }
        let page = try resolveWorkspaceBrowserTab(id: rawID)
        let owner = workspaceWindows.owner(of: .browser(page.workspaceID)) ?? workspaceTabs
        browserSession.selectTab(page.id)
        if showBrowser {
            revealWorkspaceBrowser(in: owner, selecting: page)
        } else {
            saveWorkspace()
        }
        let ordered = accessibleWorkspaceBrowserTabs()
        let index = ordered.firstIndex(where: { $0.id == page.id }) ?? 0
        return summary(for: page, index: index)
    }

    func closeWorkspaceBrowserTabForAgent(id rawID: String?) throws -> (closedID: String, remainingCount: Int, activeTabID: String?) {
        guard !isShuttingDown, !workspaceTabs.isClosed else { throw WorkspaceBrowserError.unavailable }
        let page = try resolveWorkspaceBrowserTab(id: rawID)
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
        showBrowser: Bool = false
    ) async throws -> WorkspaceBrowserTabSummary {
        guard !isShuttingDown, !workspaceTabs.isClosed else { throw WorkspaceBrowserError.unavailable }
        let page = try resolveWorkspaceBrowserTab(id: rawID)
        let owner = workspaceWindows.owner(of: .browser(page.workspaceID)) ?? workspaceTabs
        try browserSession.wakeTabIfNeeded(page.id)
        switch action {
        case "url":
            guard let url else {
                throw WorkspaceBrowserTools.ValidationError.invalidArguments("'url' is required when action is 'url'.")
            }
            try browserSession.navigate(tabID: page.id, to: url, fromAddressBar: true)
            try? await browserSession.waitForHumanTabReady(id: page.id, until: .now + .seconds(4))
        case "back":
            guard page.canGoBack else {
                throw WorkspaceBrowserError.cannotNavigate("This browser tab has no previous page in its back history.")
            }
            browserSession.goBack(tabID: page.id)
            try? await browserSession.waitForHumanTabReady(id: page.id, until: .now + .seconds(4))
        case "forward":
            guard page.canGoForward else {
                throw WorkspaceBrowserError.cannotNavigate("This browser tab has no next page in its forward history.")
            }
            browserSession.goForward(tabID: page.id)
            try? await browserSession.waitForHumanTabReady(id: page.id, until: .now + .seconds(4))
        case "reload":
            browserSession.reload(tabID: page.id)
            try? await browserSession.waitForHumanTabReady(id: page.id, until: .now + .seconds(4))
        default:
            throw WorkspaceBrowserTools.ValidationError.invalidArguments("Unsupported navigation action '\(action)'.")
        }
        if select {
            browserSession.selectTab(page.id)
        }
        if showBrowser {
            revealWorkspaceBrowser(in: owner, selecting: select ? page : nil)
        } else {
            saveWorkspace()
        }
        let ordered = accessibleWorkspaceBrowserTabs()
        let index = ordered.firstIndex(where: { $0.id == page.id }) ?? 0
        return summary(for: page, index: index)
    }

    func setWorkspaceBrowserTabPinnedForAgent(id rawID: String, pinned: Bool) throws -> WorkspaceBrowserTabSummary {
        guard !isShuttingDown, !workspaceTabs.isClosed else { throw WorkspaceBrowserError.unavailable }
        let page = try resolveWorkspaceBrowserTab(id: rawID)
        let owner = workspaceWindows.owner(of: .browser(page.workspaceID)) ?? workspaceTabs
        owner.setPinned(.browser(page.workspaceID), pinned: pinned)
        saveWorkspace()
        let ordered = accessibleWorkspaceBrowserTabs()
        let index = ordered.firstIndex(where: { $0.id == page.id }) ?? 0
        return summary(for: page, index: index)
    }

    func setWorkspaceBrowserPaneVisibleForAgent(_ visible: Bool) throws -> (open: Bool, count: Int, activeTabID: String?) {
        guard !isShuttingDown, !workspaceTabs.isClosed else { throw WorkspaceBrowserError.unavailable }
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
        callingTaskID _: AgentTask.ID?
    ) async throws -> String {
        guard let object = try JSONSerialization.jsonObject(with: argumentsData) as? [String: Any] else {
            throw WorkspaceBrowserTools.ValidationError.invalidArguments("Arguments must be a JSON object.")
        }
        try WorkspaceBrowserTools.validate(tool: tool, arguments: object)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        func encodeJSON<T: Encodable>(_ payload: T) throws -> String {
            String(decoding: try encoder.encode(payload), as: UTF8.self)
        }
        let paneOpen = workspaceLayout.allowsBrowserSidePane ? isBrowserPresented : workspaceTabs.browserIsPrimary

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
            let tabs = listWorkspaceBrowserTabs()
            let activeID = tabs.first(where: \.selected)?.tabID
            return try encodeJSON(Response(
                browserPaneOpen: paneOpen,
                activeTabID: activeID,
                count: tabs.count,
                tabs: tabs,
                next: "Use browser_tab_create/select/close/navigate/pin or browser_pane to control visible browser tabs. To inspect or interact with page DOM content, call browser_tabs then browser_bind(tab_id), browser_read, browser_click, or browser_fill."
            ))

        case "browser_tab_create":
            struct Response: Encodable {
                let success: Bool
                let browserPaneOpen: Bool
                let tab: WorkspaceBrowserTabSummary
                let next: String
                enum CodingKeys: String, CodingKey {
                    case success
                    case browserPaneOpen = "browser_pane_open"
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
            let updatedPaneOpen = workspaceLayout.allowsBrowserSidePane ? isBrowserPresented : workspaceTabs.browserIsPrimary
            return try encodeJSON(Response(
                success: true,
                browserPaneOpen: updatedPaneOpen,
                tab: created,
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
            let tabID = object["tab_id"] as! String
            let showBrowser = (object["show_browser"] as? Bool) ?? true
            let selected = try selectWorkspaceBrowserTabForAgent(id: tabID, showBrowser: showBrowser)
            let updatedPaneOpen = workspaceLayout.allowsBrowserSidePane ? isBrowserPresented : workspaceTabs.browserIsPrimary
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
            let closed = try closeWorkspaceBrowserTabForAgent(id: tabID)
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
                let tab: WorkspaceBrowserTabSummary
                enum CodingKeys: String, CodingKey {
                    case success, action
                    case browserPaneOpen = "browser_pane_open"
                    case tab
                }
            }
            let tabID = object["tab_id"] as? String
            let action = object["action"] as! String
            let url = (object["url"] as? String).flatMap { URL(string: $0.trimmingCharacters(in: .whitespacesAndNewlines)) }
            let select = (object["select"] as? Bool) ?? false
            let showBrowser = (object["show_browser"] as? Bool) ?? false
            let updated = try await navigateWorkspaceBrowserTabForAgent(
                id: tabID,
                action: action,
                url: url,
                select: select,
                showBrowser: showBrowser
            )
            let updatedPaneOpen = workspaceLayout.allowsBrowserSidePane ? isBrowserPresented : workspaceTabs.browserIsPrimary
            return try encodeJSON(Response(success: true, action: action, browserPaneOpen: updatedPaneOpen, tab: updated))

        case "browser_tab_pin":
            struct Response: Encodable {
                let success: Bool
                let tab: WorkspaceBrowserTabSummary
            }
            let tabID = object["tab_id"] as! String
            let pinned = object["pinned"] as! Bool
            let updated = try setWorkspaceBrowserTabPinnedForAgent(id: tabID, pinned: pinned)
            return try encodeJSON(Response(success: true, tab: updated))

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
            let visible = object["visible"] as! Bool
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
