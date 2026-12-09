import AppKit
import WebKit
import XCTest
@testable import Computa

@MainActor
final class WorkspaceWindowTests: XCTestCase {
    func testShippingFlagUnifiesExistingSpacesWithoutLosingMembershipOrWideningAgentTools() async throws {
        let prefs = isolatedTestPreferences(), profile = UUID()
        let oldSession = EmbeddedBrowserSession(profileID: profile, defaults: prefs)
        let old = AppState(tasks: [], preferences: prefs, browserSession: oldSession, spacesEnabled: true)
        let a = try old.createAgent(name: "Writer", select: true)
        let p = try XCTUnwrap(old.newWorkspaceBrowserTab())
        let research = try XCTUnwrap(old.createSpace(named: "Research"))
        let b = try old.createAgent(name: "Reader", select: true)
        let q = try XCTUnwrap(old.newWorkspaceBrowserTab())
        let empty = try XCTUnwrap(old.createSpace(named: "Empty"))
        old.saveWorkspace()
        oldSession.shutdown()

        let session = EmbeddedBrowserSession(profileID: profile, defaults: prefs)
        defer { session.shutdown() }
        let state = AppState(tasks: [], preferences: prefs, browserSession: session)
        let snapshot = WebUISnapshot(state: state)
        XCTAssertTrue(snapshot.workspaceSpaces.isEmpty)
        XCTAssertNil(snapshot.currentSpaceID)
        XCTAssertEqual(Set(snapshot.tasks.map(\.id)), [a.id, b.id])
        XCTAssertEqual(Set(state.openAgentTabs), [.agent(a.id), .agent(b.id)])
        XCTAssertEqual(Set(state.windowBrowserTabs.map(\.workspaceID)), [p, q])
        XCTAssertNotNil(state.selectedTaskID)
        XCTAssertNotNil(state.displayedBrowserTab)
        state.selectTask(a.id)
        state.selectWorkspaceTab(.browser(q))
        XCTAssertEqual(state.selectedTaskID, a.id)
        XCTAssertEqual(state.displayedBrowserTab?.workspaceID, q)
        XCTAssertTrue(state.workspaceTabs.moveAgentRow(a.id, relativeTo: b.id, after: true))
        XCTAssertFalse(state.canChangeSpace)
        XCTAssertNil(state.createSpace(named: "Blocked"))
        state.renameSpace(research, to: "Blocked")
        state.selectAdjacentSpace(-1)
        state.moveTab(.agent(a.id), toSpace: research)
        state.removeEmptySpace(empty)
        XCTAssertEqual(state.workspaceTabs.activeSpace.id, empty)
        let list = try await state.executeWorkspaceBrowserTool("browser_tab_list", argumentsData: Data("{}".utf8), callingTaskID: a.id)
        let body = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(list.utf8)) as? [String: Any])
        XCTAssertEqual(body["count"] as? Int, 1, "A unified human view must not expand a background agent's browser scope")
        state.saveWorkspace()

        let laterSession = EmbeddedBrowserSession(profileID: profile, defaults: prefs)
        defer { laterSession.shutdown() }
        let later = AppState(tasks: [], preferences: prefs, browserSession: laterSession, spacesEnabled: true)
        XCTAssertEqual(later.workspaceTabs.spaces.map(\.name), ["Main", "Research", "Empty"])
        XCTAssertTrue(later.openAgentTabs.isEmpty)
        XCTAssertNil(later.displayedBrowserTab)
        later.selectSpace(research)
        XCTAssertEqual(later.openAgentTabs, [.agent(b.id)])
        XCTAssertEqual(later.windowBrowserTabs.map(\.workspaceID), [q])
        later.selectAdjacentSpace(-1)
        XCTAssertEqual(later.openAgentTabs, [.agent(a.id)])
        XCTAssertEqual(later.windowBrowserTabs.map(\.workspaceID), [p])
    }

    func testBrowserTabBodyDropMovesOnlyThatPageIntoDestinationSpace() throws {
        let prefs = isolatedTestPreferences()
        let session = EmbeddedBrowserSession(persistent: false, defaults: prefs)
        defer { session.shutdown() }
        let state = AppState(tasks: [], preferences: prefs, browserSession: session, spacesEnabled: true)
        let source = state.workspaceWindows.primary, destination = state.workspaceWindows.createTemporary()
        let page = try XCTUnwrap(state.newWorkspaceBrowserTab())
        let peer = try XCTUnwrap(state.newWorkspaceBrowserTab())
        let id = try XCTUnwrap(session.workspaceBrowserTabs.first { $0.workspaceID == page }?.id)
        let original = try XCTUnwrap(session.webView(for: id))
        let space = try XCTUnwrap(state.workspaceWindows.withWindow(destination) { state.createSpace(named: "Research") })
        let window = NSWindow(contentRect: .init(x: 0, y: 0, width: 900, height: 600), styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let sidebar = WKWebView()
        window.contentView = sidebar
        state.windowHosting.attach(window, tabs: destination, sidebar: sidebar, width: { 42 })
        let point = CGPoint(x: window.frame.midX, y: window.frame.midY)
        func hit(_ item: WorkspaceTabID?, from tabs: WorkspaceTabs) -> WorkspaceTabs? {
            state.windowHosting.dropDestination(at: point, from: tabs, tab: item, orderedWindows: [window])
        }
        XCTAssertTrue(hit(.browser(page), from: source) === destination)
        XCTAssertNil(hit(nil, from: source), "A normal titlebar drag must not merge entire windows over content")
        XCTAssertNil(hit(.browser(page), from: destination))
        XCTAssertNil(hit(.agent("agent"), from: source))
        destination.presentedSheet = .settings
        XCTAssertNil(hit(.browser(page), from: source))
        destination.presentedSheet = nil
        XCTAssertTrue(state.transferTabs([.browser(page)], from: source, to: try XCTUnwrap(hit(.browser(page), from: source))))
        XCTAssertEqual(destination.activeSpace.id, space)
        XCTAssertEqual(destination.visibleOrder, [.browser(page)])
        XCTAssertEqual(source.visibleOrder, [.browser(peer)])
        XCTAssertTrue(session.webView(for: id) === original)
    }

    func testCommandTWithNoWindowPreparesOneChatAndBrowserInPrimaryScene() throws {
        let prefs = isolatedTestPreferences()
        let session = EmbeddedBrowserSession(persistent: false, defaults: prefs)
        defer { session.shutdown() }
        let state = AppState(tasks: [], preferences: prefs, browserSession: session)
        let primary = state.workspaceWindows.primary
        var opened: [UUID] = []
        state.windowHosting.open(.browser, from: nil) { opened.append($0.id) }
        XCTAssertEqual(opened, [primary.id])
        XCTAssertTrue(state.workspaceWindows.temporary.isEmpty)
        XCTAssertEqual(primary.visibleOrder.count, 1)
        XCTAssertNotNil(primary.newAgentDraft)
        XCTAssertEqual(primary.presentedTaskID, primary.newAgentDraft?.task.id)
        XCTAssertNil(primary.launcherChat)
        XCTAssertTrue(primary.browserSidePaneOpen)
        XCTAssertFalse(primary.isBrowserExpanded)
        XCTAssertFalse(primary.showsPrimaryBrowser)
        XCTAssertNotNil(primary.selectedPage)
        XCTAssertEqual(primary.requestedBrowserAddress, primary.selectedPage)
        XCTAssertTrue(state.tasks.isEmpty)
    }

    func testCommandTFromChatOnlyKeepsTheSelectedAgent() throws {
        let prefs = isolatedTestPreferences()
        let session = EmbeddedBrowserSession(persistent: false, defaults: prefs)
        defer { session.shutdown() }
        let agents = ["First", "Second"].map { AgentTask(title: $0, summary: "", status: .draft, workspace: "", model: "local") }
        let state = AppState(tasks: agents, preferences: prefs, browserSession: session)
        for agent in agents { state.workspaceTabs.open(.agent(agent.id)) }
        state.selectTask(agents[1].id)
        state.isBrowserPresented = false
        let page = try XCTUnwrap(state.newWorkspaceBrowserTab(besideChat: true))
        XCTAssertEqual(state.workspaceTabs.presentedTaskID, agents[1].id)
        XCTAssertEqual(state.workspaceTabs.selectedPage, page)
        XCTAssertEqual(state.workspaceTabs.requestedBalancedSplit, page)
        XCTAssertTrue(state.shouldPresentBrowserPane)
        XCTAssertFalse(state.workspaceTabs.showsPrimaryBrowser)
        XCTAssertFalse(state.workspaceTabs.showsNewAgent)
    }

    func testWholeSpacesRestoreSelectionsPagesMovesAndAnEmptySpaceAcrossLaunch() throws {
        let prefs = isolatedTestPreferences()
        let profile = UUID() // Only identifier-backed stores opt in to page restoration.
        let session = EmbeddedBrowserSession(profileID: profile, defaults: prefs)
        let state = AppState(tasks: [], preferences: prefs, browserSession: session, spacesEnabled: true)
        defer { session.shutdown() }
        let home = state.workspaceTabs.activeSpace.id
        let a = try state.createAgent(name: "Writer", select: true)
        let p = try session.createTab()
        let page = try XCTUnwrap(session.humanTab(id: p))
        let live = try XCTUnwrap(session.webView(for: p))
        state.isBrowserPresented = true
        let research = try XCTUnwrap(state.createSpace(named: "Research"))
        XCTAssertTrue(state.openWorkspaceTabs.isEmpty)
        XCTAssertTrue(state.windowBrowserTabs.isEmpty)
        XCTAssertNil(state.selectedTaskID)
        XCTAssertNil(state.displayedBrowserTab)
        XCTAssertFalse(state.isBrowserPresented)
        XCTAssertNil(state.createSpace(named: " research "))
        let b = try state.createAgent(name: "Reader", select: true)
        let q = try session.createTab()
        let other = try XCTUnwrap(session.humanTab(id: q))
        state.isBrowserPresented = true
        state.renameSpace(research, to: "Reading")
        state.selectAdjacentSpace(-1)
        XCTAssertEqual(state.selectedTaskID, a.id)
        XCTAssertEqual(state.displayedBrowserTab?.id, p)
        XCTAssertTrue(session.webView(for: p) === live)
        XCTAssertTrue(state.isBrowserPresented)
        XCTAssertEqual(WebUISnapshot(state: state).tasks.map(\.id), [a.id])
        state.moveTab(.browser(page.workspaceID), toSpace: research)
        XCTAssertTrue(state.windowBrowserTabs.isEmpty)
        state.selectSpace(research)
        XCTAssertEqual(Set(state.windowBrowserTabs.map(\.workspaceID)), [other.workspaceID, page.workspaceID])
        XCTAssertEqual(state.displayedBrowserTab?.workspaceID, other.workspaceID)
        XCTAssertTrue(session.webView(for: p) === live)
        state.selectSpace(home)
        state.moveTab(.agent(a.id), toSpace: research)
        XCTAssertNil(state.selectedTaskID)
        XCTAssertTrue(WebUISnapshot(state: state).tasks.isEmpty)
        state.selectSpace(research)
        let empty = try XCTUnwrap(state.createSpace(named: "Later"))
        state.saveWorkspace()
        let fresh = EmbeddedBrowserSession(profileID: profile, defaults: prefs)
        let restored = AppState(tasks: [], preferences: prefs, browserSession: fresh, spacesEnabled: true)
        defer { fresh.shutdown() }
        XCTAssertEqual(restored.workspaceTabs.activeSpace.id, empty)
        XCTAssertNil(restored.selectedTaskID)
        XCTAssertNil(restored.displayedBrowserTab)
        XCTAssertTrue(restored.openWorkspaceTabs.isEmpty)
        restored.removeEmptySpace(empty)
        XCTAssertEqual(restored.workspaceTabs.activeSpace.id, research)
        XCTAssertEqual(restored.workspaceTabs.activeSpace.name, "Reading")
        XCTAssertEqual(restored.selectedTaskID, b.id)
        XCTAssertEqual(restored.displayedBrowserTab?.workspaceID, other.workspaceID)
        XCTAssertEqual(Set(restored.windowBrowserTabs.map(\.workspaceID)), [page.workspaceID, other.workspaceID])
        restored.removeEmptySpace(research)
        XCTAssertEqual(restored.workspaceTabs.spaces.count, 2)
        restored.presentSettings()
        restored.selectSpace(home)
        XCTAssertEqual(restored.workspaceTabs.activeSpace.id, research)
        XCTAssertNil(restored.createSpace(named: "Blocked"))
    }

    func testSpaceMembershipMigratesThroughThreadBindingsAndWindowTransfers() throws {
        let prefs = isolatedTestPreferences()
        let tabs = WorkspaceTabs(defaults: prefs, spacesEnabled: true)
        tabs.open(.agent("existing"))
        tabs.spaces.append(.init(name: "Other"))
        tabs.activeIndex = 1
        tabs.open(.agent("draft"))
        tabs.restoreBinding(draft: "draft", thread: "thread")
        XCTAssertEqual(tabs.visibleOrder, [.agent("thread")])
        let task = AgentTask(id: "thread", title: "Thread", summary: "", status: .completed, workspace: "", model: "local")
        tabs.startConversation(after: task, newID: "fresh")
        XCTAssertEqual(tabs.visibleOrder, [.agent("fresh")])
        tabs.removeTransferred([.agent("fresh")])
        let detached = WorkspaceTabs(temporaryFor: tabs)
        detached.insertTransferred([.agent("fresh")], pinned: [], before: nil)
        XCTAssertTrue(tabs.visibleOrder.isEmpty)
        XCTAssertEqual(detached.visibleOrder, [.agent("fresh")])
        XCTAssertEqual(tabs.order, [.agent("existing")])
    }

    func testSpaceBackgroundBrowserToolsCreateInOriginWithoutRevealingOrRetargeting() async throws {
        let prefs = isolatedTestPreferences()
        let session = EmbeddedBrowserSession(persistent: false, defaults: prefs)
        defer { session.shutdown() }
        let state = AppState(tasks: [], preferences: prefs, browserSession: session, spacesEnabled: true)
        let first = try state.createAgent(name: "Writer", select: true)
        let home = state.workspaceTabs.activeSpace.id
        let research = try XCTUnwrap(state.createSpace(named: "Reading"))
        _ = try state.createAgent(name: "Reader", select: true)
        let owned = try XCTUnwrap(session.humanTab(id: try session.createTab()))
        let fixture = try InitialRequestHTTPFixture(finalStatus: 200, finalHTML: "<title>Background reference</title>")
        let url = try await fixture.start().appendingPathComponent("human/final")
        defer { fixture.stop() }
        let args = try JSONSerialization.data(withJSONObject: ["url": url.absoluteString, "select": true, "show_browser": true])
        _ = try await state.executeWorkspaceBrowserTool("browser_tab_create", argumentsData: args, callingTaskID: first.id)
        let listed = try await state.executeWorkspaceBrowserTool("browser_tab_list", argumentsData: Data("{}".utf8), callingTaskID: first.id)
        let data = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(listed.utf8)) as? [String: Any])
        XCTAssertEqual(data["count"] as? Int, 1)
        XCTAssertNotEqual(data["active_tab_id"] as? String, owned.id.uuidString)
        XCTAssertEqual(state.workspaceTabs.activeSpace.id, research)
        XCTAssertEqual(state.displayedBrowserTab?.id, owned.id)
        XCTAssertEqual(state.windowBrowserTabs.map(\.id), [owned.id])
        state.selectSpace(home)
        XCTAssertEqual(state.selectedTaskID, first.id)
        XCTAssertEqual(state.displayedBrowserTab?.url, url)
        XCTAssertTrue(state.isBrowserPresented)
    }

    func testSpaceMixedLayoutRestoresPrimaryPageAndUnsentNewAgent() throws {
        let prefs = isolatedTestPreferences()
        let session = EmbeddedBrowserSession(persistent: false, defaults: prefs)
        defer { session.shutdown() }
        let state = AppState(tasks: [], preferences: prefs, browserSession: session, workspaceLayout: .mixedTabs, spacesEnabled: true)
        let home = state.workspaceTabs.activeSpace.id
        _ = try state.createAgent(name: "Main agent", select: true)
        let page = try XCTUnwrap(session.humanTab(id: try session.createTab()))
        state.selectWorkspaceTab(.browser(page.workspaceID))
        let other = try XCTUnwrap(state.createSpace(named: "Writing"))
        let draft = state.presentNewAgent()
        state.selectSpace(home)
        XCTAssertEqual(state.primaryBrowserID, page.workspaceID)
        XCTAssertNil(state.workspaceTabs.newAgentDraft)
        state.selectSpace(other)
        XCTAssertTrue(state.workspaceTabs.showsNewAgent)
        XCTAssertEqual(state.selectedTask?.id, draft.id)
        XCTAssertTrue(state.windowBrowserTabs.isEmpty)
    }


    func testColdStartShowsSavedRowsAndLastAgentBeforeHistoryArrives() throws {
        let prefs = isolatedTestPreferences()
        let tabs: [WorkspaceTabID] = [.agent("first"), .agent("last")]
        let layout = SavedWorkspace.Window(id: UUID(), order: tabs, selectedAgent: "last",
                                           selectedPage: nil, browserIsPrimary: false, frame: nil)
        let saved = SavedWorkspace(windows: [layout], order: tabs, selectedAgent: "last",
                                   drafts: [:], pages: [], browserIsPrimary: false, showsBrowserPane: false)
        prefs.set(try JSONEncoder().encode(saved), forKey: "Computa.Workspace.OpenTabs.v2")
        let state = AppState(tasks: [], preferences: prefs,
                             browserSession: EmbeddedBrowserSession(persistent: false, defaults: prefs))
        defer { state.browserSession.shutdown() }
        let first = WebUISnapshot(state: state)
        XCTAssertEqual(first.workspaceOrder, tabs)
        XCTAssertEqual(first.selectedTaskID, "last")
        XCTAssertEqual(first.savedChatSelection?.id, "last", "The selected pane must not show the new-task chooser")
        XCTAssertTrue(state.tasks.isEmpty, "Display metadata must not become runnable tasks")
        state.replaceTasks(with: [AgentTask(id: "last", title: "Actual chat", summary: "", status: .completed, workspace: "", model: "local")])
        let ready = WebUISnapshot(state: state)
        XCTAssertNil(ready.savedChatSelection)
        XCTAssertEqual(ready.selectedTaskID, "last")
        XCTAssertEqual(ready.tasks.first?.title, "Actual chat")
        XCTAssertEqual(ready.workspaceOrder, [.agent("last")])
    }

    func testColdStartRetainsCachedLabelsAndHonorsSelectionMadeDuringRestore() throws {
        let prefs = isolatedTestPreferences()
        let rows = ["first", "last"].map { id in AgentTask(id: id, runtimeThreadID: id, title: "Title for " + id,
            summary: "", status: .completed, workspace: "", model: "local") }
        let initial = AppState(tasks: rows, preferences: prefs, browserSession: EmbeddedBrowserSession(persistent: false, defaults: prefs))
        defer { initial.browserSession.shutdown() }
        initial.selectTask("first")
        initial.selectTask("last")
        initial.prepareWorkspaceForQuit()
        let next = AppState(tasks: [], preferences: prefs, browserSession: EmbeddedBrowserSession(persistent: false, defaults: prefs))
        defer { next.browserSession.shutdown() }
        XCTAssertEqual(WebUISnapshot(state: next).savedChatSelection?.restoringTitle, "Title for last")
        next.saveWorkspace() // A frame change during startup must not erase cached titles.
        next.selectSidebarChat("first")
        XCTAssertEqual(WebUISnapshot(state: next).savedChatSelection?.restoringTitle, "Title for first")
        next.connectionState = .failed(message: "Fixture offline")
        XCTAssertEqual(WebUISnapshot(state: next).savedChatSelection?.error, "Fixture offline")
        next.replaceTasks(with: rows)
        XCTAssertEqual(next.selectedTaskID, "first")
        XCTAssertNil(WebUISnapshot(state: next).restoringAgents)
    }

    func testNumberedShortcutsCountPinsAndUseTheLastTabOfTheActiveWindow() throws {
        let prefs = isolatedTestPreferences()
        let session = EmbeddedBrowserSession(persistent: false, defaults: prefs)
        defer { session.shutdown() }
        let tasks = (1...10).map { AgentTask(title: "Agent \($0)", summary: "", status: .draft, workspace: "", model: "local") }
        let state = AppState(tasks: tasks, preferences: prefs, browserSession: session, workspaceLayout: .mixedTabs)
        let agents = tasks.map { WorkspaceTabID.agent($0.id) }
        for agent in agents { state.workspaceTabs.open(agent) }
        let pageID = try session.createTab()
        let page = WorkspaceTabID.browser(try XCTUnwrap(session.humanTab(id: pageID)).workspaceID)
        state.workspaceTabs.setPinned(page, pinned: true)
        state.workspaceTabs.setPinned(agents[3], pinned: true)

        var expected = [page, agents[3]] + agents.reversed().filter { $0 != agents[3] }
        XCTAssertEqual(state.openWorkspaceTabs, expected)
        for number in 1...8 {
            state.selectNumberedWorkspaceTab(number)
            XCTAssertEqual(state.selectedWorkspaceTab, expected[number - 1])
        }
        state.selectNumberedWorkspaceTab(9)
        XCTAssertEqual(state.selectedWorkspaceTab, agents[0])
        state.workspaceTabs.setPinned(page, pinned: false)
        expected.swapAt(0, 1)
        XCTAssertEqual(state.openWorkspaceTabs, expected)
        state.selectNumberedWorkspaceTab(1)
        XCTAssertEqual(state.selectedWorkspaceTab, agents[3])

        let detached = state.workspaceWindows.createTemporary()
        state.focusWorkspace(detached)
        state.selectNumberedWorkspaceTab(9)
        XCTAssertNil(state.selectedWorkspaceTab)
        state.createTask()
        let first = try XCTUnwrap(state.selectedWorkspaceTab)
        state.createTask()
        let second = try XCTUnwrap(state.selectedWorkspaceTab)
        XCTAssertEqual(state.openWorkspaceTabs, [second, first])
        state.selectNumberedWorkspaceTab(8)
        XCTAssertEqual(state.selectedWorkspaceTab, second)
        state.selectNumberedWorkspaceTab(9)
        XCTAssertEqual(state.selectedWorkspaceTab, first)
        state.presentedSheet = .settings
        state.selectNumberedWorkspaceTab(1)
        XCTAssertEqual(state.selectedWorkspaceTab, first)
        state.presentedSheet = nil

        state.focusWorkspace(state.workspaceWindows.primary)
        XCTAssertEqual(state.selectedWorkspaceTab, agents[3])
    }

    func testSidebarKeyboardCommandKeepsItsWindowAndOnlyPersistsThePrimaryRail() {
        let prefs = isolatedTestPreferences()
        let state = AppState(tasks: [], preferences: prefs)
        defer { state.browserSession.shutdown() }
        let primary = state.workspaceWindows.primary
        let secondary = state.workspaceWindows.createTemporary()
        let primaryCommand = WebWorkspaceView(state: state, window: primary).sidebarCollapseBinding
        let secondaryCommand = WebWorkspaceView(state: state, window: secondary).sidebarCollapseBinding

        state.focusWorkspace(secondary)
        primaryCommand.wrappedValue.toggle()
        XCTAssertTrue(primary.isSidebarCollapsed)
        XCTAssertFalse(secondary.isSidebarCollapsed)
        XCTAssertTrue(prefs.bool(forKey: "taskSidebarCollapsed"))

        state.focusWorkspace(primary)
        secondaryCommand.wrappedValue.toggle()
        secondaryCommand.wrappedValue.toggle()
        XCTAssertFalse(secondary.isSidebarCollapsed)
        XCTAssertTrue(primaryCommand.wrappedValue)
        XCTAssertTrue(prefs.bool(forKey: "taskSidebarCollapsed"))
        primaryCommand.wrappedValue.toggle()
        XCTAssertFalse(prefs.bool(forKey: "taskSidebarCollapsed"))
    }

    func testNewAgentDoesNotChangeSidebarSearchOrRestoredSelectionUntilFirstSend() throws {
        let prefs = isolatedTestPreferences()
        let browser = EmbeddedBrowserSession(profileID: UUID(), defaults: prefs)
        defer { browser.shutdown() }
        let state = AppState(tasks: [], preferences: prefs, browserSession: browser, workspaceLayout: .mixedTabs)
        state.createTask()
        let previous = try XCTUnwrap(state.selectedWorkspaceTab)
        let pageID = try browser.createTab()
        let page = WorkspaceTabID.browser(try XCTUnwrap(browser.humanTab(id: pageID)?.workspaceID))
        state.selectWorkspaceTab(page)
        let order = state.openWorkspaceTabs
        let saved = try XCTUnwrap(state.workspaceTabs.saved)
        let draft = state.presentNewAgent()
        for _ in 0..<5 {
            XCTAssertEqual(state.presentNewAgent().id, draft.id)
            let snapshot = WebUISnapshot(state: state)
            XCTAssertEqual(snapshot.newAgentDraft?.id, draft.id)
            XCTAssertEqual(snapshot.selectedTaskID, draft.id)
            XCTAssertFalse(snapshot.tasks.contains { $0.id == draft.id })
            XCTAssertFalse(snapshot.savedChats.contains { $0.id == draft.id })
            XCTAssertEqual(snapshot.workspaceOrder, order)
            XCTAssertNil(snapshot.primaryBrowserID)
            state.selectWorkspaceTab(page)
            XCTAssertNil(WebUISnapshot(state: state).newAgentDraft)
        }
        state.presentNewAgent()
        state.composerDrafts[draft.id] = "typed but unsent"
        state.saveAgentSettings(taskID: draft.id, name: "Review", instructions: "Use the fixture.")
        state.saveWorkspace()
        XCTAssertEqual(WorkspaceTabs(defaults: prefs).saved, saved)
        let afterRestart = WorkspaceTabs(defaults: prefs)
        XCTAssertEqual(afterRestart.saved?.selectedPage?.uuidString, page.id)
        XCTAssertNil(afterRestart.newAgentDraft)
        XCTAssertFalse(state.acceptPrompt(prompt: "   ", taskID: draft.id, requestID: "blank"))
        XCTAssertFalse(state.acceptPrompt(prompt: String(repeating: "x", count: 200_001), taskID: draft.id, requestID: "too-long"))
        XCTAssertEqual(state.openWorkspaceTabs, order)
        state.selectWorkspaceTab(previous)
        XCTAssertNil(WebUISnapshot(state: state).newAgentDraft)
        XCTAssertEqual(state.presentNewAgent().id, draft.id)
        XCTAssertEqual(state.composerText, "typed but unsent")
        XCTAssertTrue(state.acceptPrompt(prompt: "typed but unsent", taskID: draft.id, requestID: "first"))
        XCTAssertTrue(state.acceptPrompt(prompt: "typed but unsent", taskID: draft.id, requestID: "first"))
        XCTAssertFalse(state.acceptPrompt(prompt: "a different message", taskID: draft.id, requestID: "first"))
        XCTAssertEqual(state.workspaceTabs.agent(for: draft)?.name, "Review")
        XCTAssertEqual(state.openWorkspaceTabs, [.agent(draft.id)] + order)
        XCTAssertEqual(state.selectedWorkspaceTab, .agent(draft.id))
        XCTAssertNil(WebUISnapshot(state: state).newAgentDraft)
        XCTAssertEqual(state.queuedPromptsForDisplay(taskID: draft.id).count, 1)
        XCTAssertNil(state.composerDrafts[draft.id])
        XCTAssertNotEqual(state.presentNewAgent().id, draft.id)
    }

    func testUnsentComposerBelongsToItsWindowAndCloseLeavesActualTabsAlone() throws {
        let prefs = isolatedTestPreferences()
        let browser = EmbeddedBrowserSession(persistent: false, defaults: prefs)
        defer { browser.shutdown() }
        let state = AppState(tasks: [], preferences: prefs, browserSession: browser, workspaceLayout: .mixedTabs)
        let primary = state.workspaceWindows.primary
        let detached = state.workspaceWindows.createTemporary()
        let draft = state.presentNewAgent()
        state.workspaceWindows.withWindow(detached) {
            state.createTask()
            let previous = state.selectedWorkspaceTab
            let otherDraft = state.presentNewAgent()
            XCTAssertNotEqual(draft.id, otherDraft.id)
            XCTAssertFalse(state.acceptPrompt(prompt: "wrong window", taskID: draft.id, requestID: "foreign"))
            let window = showWindow(detached, state: state)
            defer { window.close() }
            state.windowHosting.closeTabOrWindow(window, inBrowserPane: false)
            XCTAssertTrue(window.isVisible)
            XCTAssertEqual(state.selectedWorkspaceTab, previous)
            XCTAssertEqual(detached.recentlyClosed.count, 0)
            XCTAssertEqual(state.presentNewAgent().id, otherDraft.id)
        }
        state.workspaceWindows.withWindow(primary) {
            XCTAssertEqual(state.presentNewAgent().id, draft.id)
            XCTAssertTrue(primary.order.isEmpty)
        }
    }

    func testPinsFollowTabsThroughUndoBindingFreshContextAndWindowTransfers() throws {
        let prefs = isolatedTestPreferences()
        let session = EmbeddedBrowserSession(profileID: UUID(), defaults: prefs)
        defer { session.shutdown() }
        let state = AppState(tasks: [], preferences: prefs, browserSession: session, workspaceLayout: .mixedTabs)
        let primary = state.workspaceWindows.primary, detached = state.workspaceWindows.createTemporary()
        state.createTask()
        let agent = try XCTUnwrap(state.selectedWorkspaceTab)
        let pageID = try session.createTab()
        let page = WorkspaceTabID.browser(try XCTUnwrap(session.humanTab(id: pageID)?.workspaceID))
        primary.setPinned(page, pinned: true)
        primary.setPinned(agent, pinned: true)
        state.createTask()
        let regular = try XCTUnwrap(state.selectedWorkspaceTab)
        XCTAssertEqual(primary.order, [page, agent, regular])
        primary.setPinned(page, pinned: true)
        primary.move(regular, to: page)
        XCTAssertEqual(primary.order, [page, agent, regular])
        XCTAssertEqual(primary.pinnedCount, 2)

        state.closeWorkspaceTab(page)
        XCTAssertEqual(Array(primary.pinnedTabs), [agent])
        state.reopenClosedTab()
        XCTAssertEqual(Array(primary.pinnedTabs), [page, agent])
        let reopened = try XCTUnwrap(session.workspaceBrowserTabs.first { .browser($0.workspaceID) == page })
        let view = try XCTUnwrap(session.webView(for: reopened.id))
        XCTAssertTrue(state.transferTabs([page, regular], from: primary, to: detached))
        XCTAssertEqual(Array(primary.pinnedTabs), [agent])
        XCTAssertEqual(Array(detached.pinnedTabs), [page])
        XCTAssertTrue(state.transferTabs(detached.order, from: detached, to: primary, before: agent))
        XCTAssertEqual(primary.order, [page, agent, regular])
        XCTAssertEqual(primary.pinnedCount, 2)
        XCTAssertTrue(view === session.webView(for: reopened.id))
        XCTAssertEqual(WorkspaceTabs(defaults: prefs).pinnedCount, 2)

        let task = try XCTUnwrap(state.tasks.first { $0.id == agent.id })
        primary.startConversation(after: task, newID: "fresh")
        XCTAssertEqual(Array(primary.pinnedTabs), [page, .agent("fresh")])
        primary.restoreBinding(draft: "fresh", thread: "bound")
        XCTAssertEqual(Array(primary.pinnedTabs), [page, .agent("bound")])
        primary.setPinned(page, pinned: false)
        XCTAssertEqual(Array(primary.pinnedTabs), [.agent("bound")])
        XCTAssertEqual(primary.order, [.agent("bound"), page, regular])
    }

    func testDetachedPinsRestoreInOrderAndReturnToPrimaryOnWindowClose() throws {
        let prefs = isolatedTestPreferences(), profile = UUID()
        let session = try makePersistentBrowserTestSession(profileID: profile, defaults: prefs)
        defer { session.shutdown() }
        let state = AppState(tasks: [], preferences: prefs, browserSession: session, workspaceLayout: .mixedTabs)
        let main = state.workspaceWindows.primary, detached = state.workspaceWindows.createTemporary()
        state.createTask()
        let original = try XCTUnwrap(main.selection)
        let selectedID = try session.createTab()
        let selected = try XCTUnwrap(session.humanTab(id: selectedID)?.workspaceID)
        state.selectWorkspaceTab(.browser(selected))
        main.setPinned(original, pinned: true)
        let (agent, page, regular) = try state.workspaceWindows.withWindow(detached) {
            state.createTask()
            let agent = try XCTUnwrap(detached.selection)
            state.saveAgentSettings(taskID: agent.id, name: "Pinned agent", instructions: "Remember the fixture.")
            state.createTask()
            let regular = try XCTUnwrap(detached.selection)
            let tabID = try session.createTab()
            let page = try XCTUnwrap(session.humanTab(id: tabID))
            _ = try session.createTab()
            detached.setPinned(.browser(page.workspaceID), pinned: true)
            detached.setPinned(agent, pinned: true)
            return (agent, page, regular)
        }
        let browser = WorkspaceTabID.browser(page.workspaceID)
        let expected = [original, browser, agent, .browser(selected)]
        XCTAssertEqual(main.order, [original, .browser(selected)])
        XCTAssertEqual(WorkspaceTabs(defaults: prefs).order, main.order)
        detached.setPinned(agent, pinned: false)
        XCTAssertFalse(WorkspaceWindows(defaults: prefs).temporary.first?.pinnedTabs.contains(agent) == true)
        detached.setPinned(agent, pinned: true)

        let next = try makePersistentBrowserTestSession(profileID: profile, defaults: prefs)
        defer { next.shutdown() }
        let restored = AppState(tasks: [], preferences: prefs, browserSession: next, workspaceLayout: .mixedTabs)
        XCTAssertEqual(restored.workspaceTabs.order, main.order)
        XCTAssertEqual(Array(restored.workspaceTabs.pinnedTabs), [original])
        let restoredDetached = try XCTUnwrap(restored.workspaceWindows.temporary.first)
        XCTAssertEqual(restoredDetached.id, detached.id)
        XCTAssertEqual(restoredDetached.order, detached.order)
        XCTAssertEqual(Array(restoredDetached.pinnedTabs), [browser, agent])
        XCTAssertEqual(restored.selectedWorkspaceTab, .browser(selected))
        XCTAssertTrue(restored.tasks.contains { $0.id == regular.id })
        let restoredAgent = try XCTUnwrap(restored.tasks.first { $0.id == agent.id })
        XCTAssertEqual(restored.workspaceTabs.agent(for: restoredAgent)?.name, "Pinned agent")

        let view = try XCTUnwrap(session.webView(for: page.id))
        state.composerDrafts[agent.id] = "Unsent text"
        state.discardTemporaryWindow(detached)
        XCTAssertEqual(main.order, expected)
        XCTAssertEqual(main.selection, .browser(selected))
        XCTAssertEqual(main.draftHandoff?.drafts[agent.id], "Unsent text")
        XCTAssertTrue(view === session.webView(for: page.id))
        XCTAssertEqual(Set(session.workspaceBrowserTabs.map(\.workspaceID)), [page.workspaceID, selected])
        XCTAssertFalse(state.tasks.contains { $0.id == regular.id })
        XCTAssertEqual(WorkspaceTabs(defaults: prefs).order, expected)
    }

    func testQuitRestoresSeparateWindowsAndPreservesFocusedTab() async throws {
        let prefs = isolatedTestPreferences(), profile = UUID()
        let session = try makePersistentBrowserTestSession(profileID: profile, defaults: prefs)
        let state = AppState(tasks: [], preferences: prefs, browserSession: session, workspaceLayout: .mixedTabs)
        let primary = state.workspaceWindows.primary
        let mainID = try session.createTab()
        let mainTab = WorkspaceTabID.browser(try XCTUnwrap(session.humanTab(id: mainID)).workspaceID)
        primary.setPinned(mainTab, pinned: true)
        let closed = state.workspaceWindows.createTemporary()
        let removed = try state.workspaceWindows.withWindow(closed) {
            state.createTask()
            return try XCTUnwrap(closed.selectedTaskID)
        }
        let closedHost = showWindow(closed, state: state)
        closedHost.close()
        XCTAssertTrue(closed.isClosed)
        let open = state.workspaceWindows.createTemporary()
        let (agent, page) = try state.workspaceWindows.withWindow(open) {
            state.createTask()
            let agent = try XCTUnwrap(open.selectedTaskID)
            let browserID = try session.createTab()
            let page = WorkspaceTabID.browser(try XCTUnwrap(session.humanTab(id: browserID)).workspaceID)
            state.selectWorkspaceTab(page)
            return (agent, page)
        }
        let openHost = showWindow(open, state: state)
        state.focusWorkspace(open)
        let expected = open.order
        XCTAssertEqual(Set(open.order), [.agent(agent), page])
        state.prepareWorkspaceForQuit()
        // Cocoa can close a window while the application's runtime is shutting down.
        openHost.close()
        _ = await state.shutdownRuntime()
        let nextBrowser = try makePersistentBrowserTestSession(profileID: profile, defaults: prefs)
        defer { nextBrowser.shutdown() }
        let next = AppState(tasks: [], preferences: prefs, browserSession: nextBrowser, workspaceLayout: .mixedTabs)
        XCTAssertEqual(next.workspaceWindows.all.map(\.id), [primary.id, open.id])
        XCTAssertEqual(next.workspaceWindows.focused.id, open.id)
        XCTAssertEqual(next.workspaceWindows.primary.order, [mainTab])
        XCTAssertEqual(Array(next.workspaceWindows.primary.pinnedTabs), [mainTab])
        XCTAssertEqual(next.workspaceTabs.order, expected)
        XCTAssertEqual(next.workspaceTabs.frame, open.frame)
        XCTAssertEqual(next.selectedWorkspaceTab, page)
        XCTAssertTrue(next.tasks.contains { $0.id == agent })
        XCTAssertFalse(next.tasks.contains { $0.id == removed })
    }

    func testBrowserExpansionSurvivesRelaunchPerWindowAndCanBeCleared() throws {
        let prefs = isolatedTestPreferences(), profile = UUID()
        let session = try makePersistentBrowserTestSession(profileID: profile, defaults: prefs)
        defer { session.shutdown() }
        let state = AppState(tasks: [], preferences: prefs, browserSession: session)
        let main = state.workspaceWindows.primary, other = state.workspaceWindows.createTemporary()
        for window in [main, other] {
            try state.workspaceWindows.withWindow(window) {
                _ = try session.createTab()
                state.isBrowserPresented = true
            }
        }
        state.workspaceWindows.withWindow(other) {
            state.toggleBrowserExpansion()
            state.isTaskSidebarCollapsed = false // expanded browser, visible agent rail
        }
        let next = try makePersistentBrowserTestSession(profileID: profile, defaults: prefs)
        defer { next.shutdown() }
        let restored = AppState(tasks: [], preferences: prefs, browserSession: next)
        let a = restored.workspaceWindows.primary, b = try XCTUnwrap(restored.workspaceWindows.temporary.first)
        XCTAssertEqual([a.id, b.id], [main.id, other.id])
        XCTAssertEqual(a.selectedPage, main.selectedPage)
        XCTAssertEqual(b.selectedPage, other.selectedPage)
        XCTAssertNil(a.expandedBrowserRailCollapsed)
        XCTAssertTrue(a.browserSidePaneOpen)
        XCTAssertEqual(b.expandedBrowserRailCollapsed, false)
        guard b.isBrowserExpanded else { return }
        restored.workspaceWindows.withWindow(a) {
            restored.isBrowserPresented = false
            restored.toggleBrowserExpansion()
        }
        restored.workspaceWindows.withWindow(b) { restored.toggleBrowserExpansion() }
        // No quit or extra tab change is needed to commit the choice.
        let again = WorkspaceWindows(defaults: prefs)
        XCTAssertEqual(again.primary.expandedBrowserRailCollapsed, true)
        XCTAssertFalse(again.primary.browserSidePaneOpen, "Remember the layout underneath expansion")
        XCTAssertFalse(again.primary.browserIsPrimary)
        let split = try XCTUnwrap(again.temporary.first)
        XCTAssertNil(split.expandedBrowserRailCollapsed)
        XCTAssertTrue(split.browserSidePaneOpen)
    }

    func testRestoredWindowsPreservePaneChoiceWithoutRevivingDeletedAgents() throws {
        let prefs = isolatedTestPreferences(), primary = UUID(), second = UUID()
        let snapshot = SavedWorkspace(windows: [
            .init(id: primary, order: [.agent("keep")], selectedAgent: "keep", selectedPage: nil,
                  browserIsPrimary: false, frame: nil, showsBrowserPane: false),
            .init(id: second, order: [.agent("gone")], selectedAgent: "gone", selectedPage: nil,
                  browserIsPrimary: false, frame: nil, showsBrowserPane: true, temporaryDraftIDs: ["gone"])
        ], focusedWindow: second, deletedAgentIDs: ["gone"], order: [.agent("keep"), .agent("gone")],
           selectedAgent: "keep", drafts: [:], pages: [], browserIsPrimary: false, showsBrowserPane: true)
        prefs.set(try JSONEncoder().encode(snapshot), forKey: "Computa.Workspace.OpenTabs.v2")
        let windows = WorkspaceWindows(defaults: prefs)
        XCTAssertFalse(windows.primary.browserSidePaneOpen)
        XCTAssertFalse(windows.primary.isBrowserExpanded, "Snapshots without an expansion field retain their ordinary layout")
        let restored = try XCTUnwrap(windows.temporary.first)
        XCTAssertTrue(restored.browserSidePaneOpen)
        XCTAssertFalse(restored.isBrowserExpanded)
        XCTAssertTrue(restored.order.isEmpty)
        XCTAssertNil(restored.selectedTaskID)
        XCTAssertTrue(restored.temporaryDraftIDs.isEmpty)
    }

    func testDetachedBrowserPinRestoresIntoItsOwnWindowWithAnEmptyPrimary() throws {
        let prefs = isolatedTestPreferences(), profile = UUID()
        let session = try makePersistentBrowserTestSession(profileID: profile, defaults: prefs)
        defer { session.shutdown() }
        let state = AppState(tasks: [], preferences: prefs, browserSession: session, workspaceLayout: .mixedTabs)
        let main = state.workspaceWindows.primary, detached = state.workspaceWindows.createTemporary()
        let id = try session.createTab()
        let page = WorkspaceTabID.browser(try XCTUnwrap(session.humanTab(id: id)?.workspaceID))
        main.setPinned(page, pinned: true)
        XCTAssertTrue(state.transferTabs([page], from: main, to: detached))
        XCTAssertTrue(main.order.isEmpty)
        let next = try makePersistentBrowserTestSession(profileID: profile, defaults: prefs)
        defer { next.shutdown() }
        let restored = AppState(tasks: [], preferences: prefs, browserSession: next, workspaceLayout: .mixedTabs)
        XCTAssertTrue(restored.workspaceWindows.primary.order.isEmpty)
        let other = try XCTUnwrap(restored.workspaceWindows.temporary.first)
        XCTAssertEqual(Array(other.pinnedTabs), [page])
        XCTAssertEqual(other.selection, page)
    }

    func testClosingOrMergingPrimaryPromotesOnlyTheSurvivingWindowOnRestart() throws {
        for merge in [false, true] {
            let prefs = isolatedTestPreferences()
            let state = AppState(tasks: [], preferences: prefs, workspaceLayout: .mixedTabs)
            defer { state.browserSession.shutdown() }
            let main = state.workspaceWindows.primary
            state.createTask()
            let original = try XCTUnwrap(main.selection)
            let secondary = state.workspaceWindows.createTemporary()
            state.workspaceWindows.withWindow(secondary) { state.createTask() }
            let other = try XCTUnwrap(secondary.selection)
            let host = showWindow(main, state: state)
            if merge { XCTAssertTrue(state.transferTabs(main.order, from: main, to: secondary)) }
            host.close()
            let next = WorkspaceWindows(defaults: prefs)
            XCTAssertEqual(next.all.map(\.id), [secondary.id])
            XCTAssertEqual(next.primary.order, merge ? [other, original] : [other])
            XCTAssertEqual(next.primary.selection, merge ? original : other)
        }
    }

    func testClosingTheBackgroundPrimaryKeepsTheFrontWindowFocused() throws {
        let prefs = isolatedTestPreferences()
        let state = AppState(tasks: [], preferences: prefs, workspaceLayout: .mixedTabs)
        defer { state.browserSession.shutdown() }
        let windows = state.workspaceWindows, primary = windows.primary
        state.createTask()
        let pin = try XCTUnwrap(primary.selection)
        primary.setPinned(pin, pinned: true)
        let second = windows.createTemporary(), front = windows.createTemporary()
        state.focusWorkspace(front)
        showWindow(primary, state: state).close()
        let restored = WorkspaceWindows(defaults: prefs)
        XCTAssertEqual(restored.all.map(\.id), [second.id, front.id])
        XCTAssertEqual(restored.restoredFocusID, front.id)
        XCTAssertEqual(restored.temporary.first?.pinnedTabs.first, pin)
    }

    func testRestoredFramesRemainOnAvailableDisplays() {
        let main = CGRect(x: 0, y: 20, width: 1440, height: 880)
        let left = CGRect(x: -1440, y: 0, width: 1440, height: 900)
        let frame = CGRect(x: -1200, y: 100, width: 1000, height: 700)
        XCTAssertEqual(WorkspaceWindowHosting.visibleFrame(for: frame, screens: [main, left]), frame)
        XCTAssertEqual(WorkspaceWindowHosting.visibleFrame(for: frame, screens: [main]),
                       CGRect(x: 0, y: 100, width: 1000, height: 700))
        let partlyOffscreen = CGRect(x: 480, y: 60, width: 1100, height: 640)
        XCTAssertEqual(WorkspaceWindowHosting.visibleFrame(for: partlyOffscreen, screens: [main]),
                       CGRect(x: 340, y: 60, width: 1100, height: 640))
        XCTAssertEqual(WorkspaceWindowHosting.visibleFrame(for: main.insetBy(dx: -500, dy: -500), screens: [main]), main)
    }

    func testCloseShortcutClosesOnlyItsLastTabAndWindow() throws {
        let prefs = isolatedTestPreferences()
        let session = EmbeddedBrowserSession(persistent: false, defaults: prefs)
        defer { session.shutdown() }
        let state = AppState(tasks: [], preferences: prefs, browserSession: session, workspaceLayout: .mixedTabs)
        let main = state.workspaceWindows.primary
        let other = state.workspaceWindows.createTemporary()
        state.createTask()
        let agent = try XCTUnwrap(state.selectedTaskID)
        state.apply(.taskStatusChanged(taskID: agent, status: .running))
        state.activeTurnTaskIDs.insert(agent)
        let first = try session.createTab()
        let firstPage = try XCTUnwrap(session.humanTab(id: first))
        state.selectWorkspaceTab(.browser(firstPage.workspaceID))
        let second = try state.workspaceWindows.withWindow(other) {
            let id = try session.createTab()
            let page = try XCTUnwrap(session.humanTab(id: id))
            state.selectWorkspaceTab(.browser(page.workspaceID))
            return page
        }
        let mainWindow = showWindow(main, state: state)
        let otherWindow = showWindow(other, state: state)
        defer { mainWindow.close(); otherWindow.close() }

        state.focusWorkspace(other)
        state.windowHosting.closeTabOrWindow(mainWindow, inBrowserPane: false)
        XCTAssertTrue(mainWindow.isVisible)
        XCTAssertEqual(main.order, [.agent(agent)])
        XCTAssertNil(session.humanTab(id: first))
        XCTAssertEqual(other.selection, .browser(second.workspaceID))

        state.windowHosting.closeTabOrWindow(mainWindow, inBrowserPane: false)
        XCTAssertFalse(mainWindow.isVisible)
        XCTAssertTrue(main.order.isEmpty)
        XCTAssertEqual(main.recentlyClosed.last?.content.tab, .agent(agent))
        XCTAssertTrue(otherWindow.isVisible)
        XCTAssertNotNil(session.humanTab(id: second.id))
        XCTAssertTrue(state.isBusy(taskID: agent))

        state.windowHosting.closeTabOrWindow(otherWindow, inBrowserPane: false)
        XCTAssertFalse(otherWindow.isVisible)
        XCTAssertTrue(other.isClosed)
        XCTAssertNil(session.humanTab(id: second.id))
    }

    func testCloseShortcutClosesAnEmptyWindowAndHonorsSettings() {
        let prefs = isolatedTestPreferences()
        let session = EmbeddedBrowserSession(persistent: false, defaults: prefs)
        defer { session.shutdown() }
        let state = AppState(tasks: [], preferences: prefs, browserSession: session, workspaceLayout: .mixedTabs)
        let tabs = state.workspaceWindows.primary
        let window = showWindow(tabs, state: state)
        defer { window.close() }
        XCTAssertTrue(tabs.order.isEmpty)
        tabs.presentedSheet = .settings
        state.windowHosting.closeTabOrWindow(window, inBrowserPane: false)
        XCTAssertTrue(window.isVisible)
        tabs.presentedSheet = nil
        state.windowHosting.closeTabOrWindow(window, inBrowserPane: false)
        XCTAssertFalse(window.isVisible)
    }

    private func showWindow(_ tabs: WorkspaceTabs, state: AppState) -> NSWindow {
        let window = NSWindow(contentRect: .init(x: 0, y: 0, width: 240, height: 180),
                              styleMask: [.titled, .closable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.animationBehavior = .none
        let sidebar = WKWebView()
        window.contentView = sidebar
        state.windowHosting.attach(window, tabs: tabs, sidebar: sidebar, width: { 200 })
        window.orderBack(nil)
        return window
    }

    func testMoveLiveTabsAndMergePreservesPageStateAgentQueueAndPrimaryRestore() async throws {
        let defaults = isolatedTestPreferences()
        let session = EmbeddedBrowserSession(defaults: defaults)
        defer { session.shutdown() }
        let runtime = QueueControlledRuntime()
        let state = AppState(tasks: [], runtime: runtime, preferences: defaults, browserSession: session, workspaceLayout: .mixedTabs)
        state.createTask()
        let original = try XCTUnwrap(state.selectedTaskID)
        let pageID = try session.createTab()
        let page = try XCTUnwrap(session.humanTab(id: pageID))
        let ref = WorkspaceTabID.browser(page.workspaceID)
        let view = try XCTUnwrap(session.webView(for: pageID))
        _ = try await view.evaluateJavaScript("window.unsaved = 'before move'")
        state.selectWorkspaceTab(ref)
        state.createTask()
        let active = try XCTUnwrap(state.selectedTaskID)
        state.apply(.taskStatusChanged(taskID: active, status: .running))
        state.activeTurnTaskIDs.insert(active)
        _ = await state.submitOrQueue(prompt: "Still queued", toTaskID: active)
        let queued = try XCTUnwrap(state.queuedPrompts[active]?.first)
        XCTAssertTrue(state.beginQueueEdit(taskID: active, id: queued.id))
        state.updateQueueEditDraft(taskID: active, id: queued.id, text: "Uncommitted queue edit")
        state.composerDrafts[active] = "Unsent editor text"

        let windows = state.workspaceWindows
        let main = windows.primary, other = windows.createTemporary()
        XCTAssertTrue(state.transferTabs([ref], from: main, to: other))
        XCTAssertEqual(main.selection, .agent(active))
        XCTAssertEqual(other.selection, ref)
        XCTAssertEqual(main.saved?.pages.map(\.id), [page.workspaceID])
        XCTAssertTrue(state.transferTabs([.agent(active)], from: main, to: other, before: ref))
        XCTAssertEqual(main.order, [.agent(original)])
        XCTAssertEqual(main.saved?.selectedAgent, original)
        XCTAssertEqual(other.order, [.agent(active), ref])
        XCTAssertEqual(other.draftHandoff?.drafts[active], "Unsent editor text")
        XCTAssertEqual(main.draftHandoff?.drafts[active], "")
        windows.withWindow(main) { state.closeWorkspaceTab(ref) }
        XCTAssertNotNil(session.webView(for: pageID), "A stale close from the previous window must not close the moved browser.")
        XCTAssertTrue(windows.focused === main)
        state.apply(.assistantMessageDelta(taskID: active, itemID: "live-reply", delta: "Still working"))
        XCTAssertEqual(other.selectedEntryID, "live-reply")
        XCTAssertNotEqual(main.selectedEntryID, "live-reply")
        windows.withWindow(other) {
            XCTAssertEqual(state.queuedPromptsForDisplay(taskID: active).map(\.text), ["Uncommitted queue edit"])
            XCTAssertEqual(state.queuedPrompts[active]?.map(\.text), ["Still queued"])
            XCTAssertTrue(state.cancelQueueEdit(taskID: active, id: queued.id))
            XCTAssertEqual(state.queuedPromptsForDisplay(taskID: active).map(\.text), ["Still queued"])
            state.selectWorkspaceTab(ref)
            state.createTask()
        }
        let newAgent = try XCTUnwrap(other.selectedTaskID)
        XCTAssertTrue(main.saved?.drafts.keys.contains(newAgent) == true)
        XCTAssertTrue(view === session.webView(for: pageID))
        let liveValue = try await view.evaluateJavaScript("window.unsaved") as? String
        XCTAssertEqual(liveValue, "before move")
        let sourceOrder = other.order
        XCTAssertTrue(state.transferTabs(sourceOrder, from: other, to: main, before: .agent(original)))
        state.discardTemporaryWindow(other)
        XCTAssertEqual(main.order, sourceOrder + [.agent(original)])
        XCTAssertEqual(main.selection, .agent(newAgent))
        XCTAssertEqual(state.queuedPrompts[active]?.map(\.text), ["Still queued"])
        XCTAssertTrue(view === session.webView(for: pageID))
        let restored = WorkspaceTabs(defaults: defaults)
        XCTAssertEqual(restored.order, main.order)
        XCTAssertEqual(restored.saved?.selectedAgent, newAgent)
        XCTAssertEqual(restored.saved?.pages.map(\.id), [page.workspaceID])
        XCTAssertTrue(WorkspaceWindows(defaults: defaults).temporary.isEmpty)
    }

    func testCloseTemporaryWindowDiscardsOnlyItsTabsAndCannotReplayStaleDrop() throws {
        let prefs = isolatedTestPreferences()
        let session = EmbeddedBrowserSession(defaults: prefs)
        defer { session.shutdown() }
        let state = AppState(tasks: [], preferences: prefs, browserSession: session, workspaceLayout: .mixedTabs)
        state.createTask()
        let main = state.workspaceTabs, agent = try XCTUnwrap(main.selection)
        let a = state.workspaceWindows.createTemporary(), b = state.workspaceWindows.createTemporary()
        XCTAssertTrue(state.transferTabs([agent], from: main, to: a))
        let moving = try state.workspaceWindows.withWindow(a) {
            let id = try session.createTab()
            let tab = try XCTUnwrap(session.humanTab(id: id))
            state.selectWorkspaceTab(.browser(tab.workspaceID))
            return tab
        }
        let ref = WorkspaceTabID.browser(moving.workspaceID)
        XCTAssertTrue(state.transferTabs([ref], from: a, to: b))
        XCTAssertFalse(state.transferTabs([ref], from: a, to: main))
        XCTAssertEqual(a.selection, agent)
        state.workspaceWindows.withWindow(b) { state.createTask() }
        state.discardTemporaryWindow(a)
        XCTAssertNotNil(session.webView(for: moving.id))
        state.discardTemporaryWindow(b)
        XCTAssertNil(session.webView(for: moving.id))
        XCTAssertTrue(main.order.isEmpty)
        XCTAssertFalse(state.transferTabs([agent], from: a, to: main))
        XCTAssertTrue(WorkspaceTabs(defaults: prefs).order.isEmpty)
        XCTAssertTrue(main.saved?.pages.isEmpty == true)
        XCTAssertTrue(main.saved?.drafts.isEmpty == true)
        XCTAssertTrue(main.recentlyClosed.isEmpty)
    }

    func testTransferCancelsAtomicallyWhenDestinationBlockedOrTargetStale() throws {
        let session = EmbeddedBrowserSession(persistent: false)
        defer { session.shutdown() }
        let state = AppState(tasks: [], preferences: isolatedTestPreferences(), browserSession: session, workspaceLayout: .mixedTabs)
        state.createTask()
        let main = state.workspaceTabs, tab = try XCTUnwrap(main.selection)
        let other = state.workspaceWindows.createTemporary()
        other.presentedSheet = .settings
        XCTAssertFalse(state.transferTabs([tab], from: main, to: other))
        other.presentedSheet = nil
        XCTAssertFalse(state.transferTabs([tab], from: main, to: other, before: .agent("stale")))
        XCTAssertFalse(state.transferTabs([tab, .agent("missing")], from: main, to: other))
        XCTAssertEqual(main.order, [tab])
        XCTAssertTrue(other.order.isEmpty)
    }

    func testAgentSidebarClickUsesOriginatingWindowWhenAnotherWindowOwnsTab() throws {
        let prefs = isolatedTestPreferences()
        let session = EmbeddedBrowserSession(persistent: false, defaults: prefs)
        defer { session.shutdown() }
        let agent = AgentTask(id: "agent", title: "Agent", summary: "", status: .completed, workspace: "", model: "local")
        let state = AppState(tasks: [agent], preferences: prefs, browserSession: session)
        let owner = state.workspaceWindows.primary
        state.selectTask(agent.id)
        let clicked = state.workspaceWindows.createTemporary()
        // The bridge scopes the click even if the global focused window is stale.
        state.workspaceWindows.withWindow(clicked) { state.selectSidebarChat(agent.id) }
        XCTAssertEqual(clicked.selectedTaskID, agent.id)
        XCTAssertTrue(state.workspaceWindows.owner(of: .agent(agent.id)) === clicked)
        XCTAssertFalse(owner.order.contains(.agent(agent.id)))
    }

    func testAgentSelectionAndActivityPreserveManualRailOrderAcrossRelaunch() throws {
        let prefs = isolatedTestPreferences()
        let session = EmbeddedBrowserSession(persistent: false, defaults: prefs)
        defer { session.shutdown() }
        let tasks = ["A", "B", "C", "D"].enumerated().map { i, id in
            AgentTask(id: id, runtimeThreadID: id, title: id, summary: "", status: .completed,
                      updatedAt: Date(timeIntervalSince1970: Double(50 - i)), workspace: "", model: "local")
        }
        let state = AppState(tasks: tasks, preferences: prefs, browserSession: session)
        let rail = state.workspaceTabs
        let original = tasks.map(\.id)
        XCTAssertEqual(rail.agentRailOrder, original)
        state.selectSidebarChat("D")
        var updated = tasks[2]
        updated.updatedAt = .now
        state.apply(.taskUpserted(updated))
        XCTAssertEqual(rail.agentRailOrder, original)
        XCTAssertTrue(rail.moveAgentRow("C", relativeTo: "A", after: false))
        XCTAssertFalse(rail.order.contains(.agent("C")), "Moving a history row must not open it")
        for id in ["C", "A", "D", "B"] { state.selectSidebarChat(id) }
        let expected = ["C", "A", "B", "D"]
        XCTAssertEqual(WebUISnapshot(state: state).agentRailOrder, expected)
        XCTAssertEqual(state.openAgentTabs.map(\.id), expected)
        let other = EmbeddedBrowserSession(persistent: false, defaults: prefs)
        defer { other.shutdown() }
        let restored = AppState(tasks: Array(tasks.reversed()), preferences: prefs, browserSession: other)
        XCTAssertEqual(WebUISnapshot(state: restored).agentRailOrder, expected)
    }

    func testControlBracketShortcutsTargetOnlyAgentsInTheirSpaceAndWindow() throws {
        for layout in [WorkspaceLayout.chatListWithSidePane, .mixedTabsWithSidePane, .mixedTabs] {
            let prefs = isolatedTestPreferences()
            let session = EmbeddedBrowserSession(persistent: false, defaults: prefs)
            defer { session.shutdown() }
            let agents = (0..<3).map { AgentTask(title: "Fixture \($0)", summary: "", status: .completed,
                updatedAt: Date(timeIntervalSince1970: Double(100 - $0)), workspace: "", model: "local") }
            let state = AppState(tasks: agents, preferences: prefs, browserSession: session, workspaceLayout: layout, spacesEnabled: true)
            let tabs = state.workspaceTabs
            let keys = agents.map { WorkspaceTabID.agent($0.id) }
            let window = NSWindow(contentRect: .init(x: 0, y: 0, width: 320, height: 220),
                                  styleMask: [.titled], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            let view = WKWebView()
            window.contentView = view
            state.windowHosting.attach(window, tabs: tabs, sidebar: view, width: { 200 })
            defer { window.close() }
            func route(_ chars: String, _ mods: NSEvent.ModifierFlags) throws -> Bool {
                let event = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: mods,
                    timestamp: 0, windowNumber: window.windowNumber, context: nil, characters: chars,
                    charactersIgnoringModifiers: chars, isARepeat: false, keyCode: ["[", "{"].contains(chars) ? 33 : 30))
                return state.windowHosting.handleReservedBrowserShortcut(event)
            }
            let select: NSEvent.ModifierFlags = [.control, .shift]
            let move: NSEvent.ModifierFlags = [.control, .option, .shift]
            for key in keys { tabs.close(key) }
            tabs.open(keys[0], atEnd: true)
            let p = try XCTUnwrap(state.newWorkspaceBrowserTab())
            tabs.open(keys[1], atEnd: true)
            let q = try XCTUnwrap(state.newWorkspaceBrowserTab())
            tabs.open(keys[2], atEnd: true)
            state.selectTask(agents[0].id)
            let before = tabs.order
            let pages = state.windowBrowserTabs.map(\.workspaceID)
            XCTAssertEqual(Set(pages), Set([p, q]))
            let page = state.displayedBrowserTab?.id

            XCTAssertTrue(try route("{", select))
            XCTAssertEqual(state.selectedTaskID, agents[2].id, "Selection wraps to the last agent")
            XCTAssertTrue(try route("]", select))
            XCTAssertEqual(state.selectedTaskID, agents[0].id)
            XCTAssertTrue(try route("[", move))
            XCTAssertEqual(tabs.order, before, "Moving at the upper edge must not wrap")
            XCTAssertTrue(try route("}", move))
            XCTAssertEqual(state.openAgentTabs, [keys[1], keys[0], keys[2]])
            XCTAssertEqual(state.selectedTaskID, agents[0].id)
            for index in before.indices where before[index].kind == .browser {
                XCTAssertEqual(tabs.order[index], before[index])
            }
            XCTAssertTrue(try route("{", move))
            XCTAssertEqual(tabs.order, before)
            XCTAssertEqual(state.windowBrowserTabs.map(\.workspaceID), pages)
            XCTAssertEqual(state.displayedBrowserTab?.id, page)
            XCTAssertFalse(try route("[", [.control, .option]))
            XCTAssertFalse(try route("]", [.command, .control, .shift, .option]))
            if layout == .chatListWithSidePane {
                XCTAssertTrue(try route("{", [.command, .shift]))
                XCTAssertTrue(try route("}", [.command, .control, .shift]))
                XCTAssertEqual(state.openAgentTabs, keys, "Command chords still act on browser tabs")
                XCTAssertEqual(state.selectedTaskID, agents[0].id)
            } else {
                state.setWorkspaceTabPinned(keys[0], pinned: true)
                let pinned = tabs.order
                XCTAssertTrue(try route("]", move))
                XCTAssertEqual(tabs.order, pinned)
                state.setWorkspaceTabPinned(keys[0], pinned: false)
            }
            let mainSpace = tabs.activeSpace.id
            let second = try XCTUnwrap(state.createSpace(named: "Other"))
            XCTAssertTrue(try route("]", select))
            XCTAssertNil(state.selectedTaskID, "An empty space cannot select across spaces")
            state.selectSpace(mainSpace)
            state.moveTab(keys[1], toSpace: second)
            state.selectTask(agents[0].id)
            XCTAssertTrue(try route("]", select))
            XCTAssertEqual(state.selectedTaskID, agents[2].id)
            let hiddenSlot = tabs.order.firstIndex(of: keys[1])
            XCTAssertTrue(try route("[", move))
            XCTAssertEqual(tabs.order.firstIndex(of: keys[1]), hiddenSlot)
            tabs.presentedSheet = .settings
            XCTAssertFalse(try route("]", select))
            XCTAssertEqual(state.selectedTaskID, agents[2].id)
            tabs.presentedSheet = nil
            let other = state.workspaceWindows.createTemporary()
            state.focusWorkspace(other)
            XCTAssertTrue(try route("]", select))
            XCTAssertEqual(tabs.presentedTaskID, agents[0].id)
            XCTAssertNil(other.presentedTaskID, "Route by event window, not the last focused workspace")
        }
    }

    func testBrowserTabShortcutsTraverseAndJumpAcrossTwentyTabs() throws {
        let prefs = isolatedTestPreferences()
        let session = EmbeddedBrowserSession(persistent: false, defaults: prefs)
        defer { session.shutdown() }
        let agents = (1...3).map { AgentTask(title: "Agent \($0)", summary: "", status: .draft, workspace: "", model: "local") }
        let state = AppState(tasks: agents, preferences: prefs, browserSession: session)
        for agent in agents { state.workspaceTabs.open(.agent(agent.id)) }
        state.selectTask(agents[1].id)
        XCTAssertTrue(state.tabNavigationTargetsBrowserPane)

        var browserTabs: [WorkspaceTabID] = []
        for _ in 1...20 {
            let id = try session.createTab()
            let page = try XCTUnwrap(session.humanTab(id: id))
            browserTabs.append(.browser(page.workspaceID))
        }
        let inBrowser = state.tabNavigationTargetsBrowserPane
        XCTAssertEqual(state.commandTabs(inBrowserPane: inBrowser), browserTabs)

        // Cmd+1..8 jump directly to browser tabs 1..8 without switching the selected agent.
        for number in 1...8 {
            state.selectNumberedWorkspaceTab(number, inBrowserPane: inBrowser)
            XCTAssertEqual(state.commandTab(inBrowserPane: inBrowser), browserTabs[number - 1])
            XCTAssertEqual(state.selectedTaskID, agents[1].id)
        }
        // Cmd+9 always jumps to the last browser tab (tab 20 of 20).
        state.selectNumberedWorkspaceTab(9, inBrowserPane: inBrowser)
        XCTAssertEqual(state.commandTab(inBrowserPane: inBrowser), browserTabs[19])
        XCTAssertEqual(state.selectedTaskID, agents[1].id)

        // Cmd+Shift+] wraps from last (20) to first (1); Cmd+Shift+[ wraps from first (1) to last (20).
        state.selectAdjacentWorkspaceTab(.next, inBrowserPane: inBrowser)
        XCTAssertEqual(state.commandTab(inBrowserPane: inBrowser), browserTabs[0])
        state.selectAdjacentWorkspaceTab(.next, inBrowserPane: inBrowser)
        XCTAssertEqual(state.commandTab(inBrowserPane: inBrowser), browserTabs[1])
        state.selectAdjacentWorkspaceTab(.previous, inBrowserPane: inBrowser)
        XCTAssertEqual(state.commandTab(inBrowserPane: inBrowser), browserTabs[0])
        state.selectAdjacentWorkspaceTab(.previous, inBrowserPane: inBrowser)
        XCTAssertEqual(state.commandTab(inBrowserPane: inBrowser), browserTabs[19])

        // Re-selecting the current browser tab while the browser pane is collapsed reveals the pane.
        state.isBrowserPresented = false
        XCTAssertFalse(state.isBrowserPresented)
        state.selectNumberedWorkspaceTab(9, inBrowserPane: inBrowser)
        XCTAssertTrue(state.isBrowserPresented)
        XCTAssertEqual(state.commandTab(inBrowserPane: inBrowser), browserTabs[19])

        // With fewer than 9 tabs, Cmd+4..8 are no-ops and Cmd+9 selects the last tab.
        let detached = state.workspaceWindows.createTemporary()
        state.focusWorkspace(detached)
        var fewTabs: [WorkspaceTabID] = []
        for _ in 1...3 {
            let id = try session.createTab()
            let page = try XCTUnwrap(session.humanTab(id: id))
            fewTabs.append(.browser(page.workspaceID))
        }
        state.selectNumberedWorkspaceTab(1, inBrowserPane: inBrowser)
        XCTAssertEqual(state.commandTab(inBrowserPane: inBrowser), fewTabs[0])
        state.selectNumberedWorkspaceTab(5, inBrowserPane: inBrowser)
        XCTAssertEqual(state.commandTab(inBrowserPane: inBrowser), fewTabs[0])
        state.selectNumberedWorkspaceTab(9, inBrowserPane: inBrowser)
        XCTAssertEqual(state.commandTab(inBrowserPane: inBrowser), fewTabs[2])

        // Mixed-tabs layout keeps legacy mixed-sidebar targeting.
        let mixed = AppState(tasks: [], preferences: isolatedTestPreferences(), browserSession: session, workspaceLayout: .mixedTabs)
        XCTAssertFalse(mixed.tabNavigationTargetsBrowserPane)
    }

    func testReservedBrowserShortcutsAreNeverStolenByChatAndWorkForDynamicTabs() throws {
        let prefs = isolatedTestPreferences()
        let session = EmbeddedBrowserSession(persistent: false, defaults: prefs)
        defer { session.shutdown() }
        let agents = (1...3).map { AgentTask(title: "Agent \($0)", summary: "", status: .draft, workspace: "", model: "local") }
        let state = AppState(tasks: agents, preferences: prefs, browserSession: session)
        for agent in agents { state.workspaceTabs.open(.agent(agent.id)) }
        state.selectTask(agents[1].id)

        // Attach the workspace window BEFORE any browser tabs exist (covers dynamic tab creation).
        let window = showWindow(state.workspaceWindows.primary, state: state)
        defer { window.close() }

        func keyEvent(_ chars: String, mods: NSEvent.ModifierFlags, keyCode: UInt16 = 0, in target: NSWindow? = nil) throws -> NSEvent {
            try XCTUnwrap(NSEvent.keyEvent(
                with: .keyDown,
                location: .zero,
                modifierFlags: mods,
                timestamp: ProcessInfo.processInfo.systemUptime,
                windowNumber: (target ?? window).windowNumber,
                context: nil,
                characters: chars,
                charactersIgnoringModifiers: chars,
                isARepeat: false,
                keyCode: keyCode
            ))
        }

        // With zero browser tabs, browser tab shortcuts are still reserved (consumed as no-ops) and never switch or close chats.
        XCTAssertTrue(state.windowHosting.handleReservedBrowserShortcut(try keyEvent("{", mods: [.command, .shift], keyCode: 33)))
        XCTAssertTrue(state.windowHosting.handleReservedBrowserShortcut(try keyEvent("}", mods: [.command, .shift], keyCode: 30)))
        XCTAssertTrue(state.windowHosting.handleReservedBrowserShortcut(try keyEvent("1", mods: .command, keyCode: 18)))
        XCTAssertTrue(state.windowHosting.handleReservedBrowserShortcut(try keyEvent("w", mods: .command, keyCode: 13)))
        XCTAssertEqual(state.selectedTaskID, agents[1].id)
        XCTAssertEqual(state.openWorkspaceTabs.count, 3)
        XCTAssertTrue(window.isVisible)

        // Open 12 browser tabs dynamically after launch.
        var browserTabs: [WorkspaceTabID] = []
        for _ in 1...12 {
            let id = try XCTUnwrap(state.newWorkspaceBrowserTab(url: URL(string: "https://example.test/\(browserTabs.count + 1)")!))
            browserTabs.append(.browser(id))
        }
        XCTAssertEqual(state.commandTabs(inBrowserPane: true), browserTabs)
        XCTAssertEqual(state.selectedTaskID, agents[1].id)

        // Cmd+1..8 jump directly to browser tabs 1..8; Cmd+9 jumps to tab 12 (last).
        for number in 1...8 {
            XCTAssertTrue(state.windowHosting.handleReservedBrowserShortcut(try keyEvent("\(number)", mods: .command)))
            XCTAssertEqual(state.commandTab(inBrowserPane: true), browserTabs[number - 1])
            XCTAssertEqual(state.selectedTaskID, agents[1].id)
        }
        XCTAssertTrue(state.windowHosting.handleReservedBrowserShortcut(try keyEvent("9", mods: .command)))
        XCTAssertEqual(state.commandTab(inBrowserPane: true), browserTabs[11])
        XCTAssertEqual(state.selectedTaskID, agents[1].id)

        // Cmd+Shift+] wraps from last (12) to first (1); Cmd+Shift+[ wraps back to 12.
        XCTAssertTrue(state.windowHosting.handleReservedBrowserShortcut(try keyEvent("}", mods: [.command, .shift], keyCode: 30)))
        XCTAssertEqual(state.commandTab(inBrowserPane: true), browserTabs[0])
        XCTAssertTrue(state.windowHosting.handleReservedBrowserShortcut(try keyEvent("[", mods: [.command, .shift], keyCode: 33)))
        XCTAssertEqual(state.commandTab(inBrowserPane: true), browserTabs[11])
        XCTAssertEqual(state.selectedTaskID, agents[1].id)

        // Cmd+W closes ONLY the active browser tab (never an agent), and Cmd+Shift+T reopens ONLY that browser tab.
        let closedTab = browserTabs[11]
        XCTAssertTrue(state.windowHosting.handleReservedBrowserShortcut(try keyEvent("w", mods: .command, keyCode: 13)))
        XCTAssertEqual(state.windowBrowserTabs.count, 11)
        XCTAssertEqual(state.openWorkspaceTabs.count, 3)
        XCTAssertEqual(state.selectedTaskID, agents[1].id)
        XCTAssertTrue(state.windowHosting.handleReservedBrowserShortcut(try keyEvent("t", mods: [.command, .shift], keyCode: 17)))
        XCTAssertEqual(state.windowBrowserTabs.count, 12)
        XCTAssertEqual(state.commandTab(inBrowserPane: true), closedTab)

        // When browser pane is collapsed, Cmd+W does NOT close hidden browser tabs or agents;
        // Cmd+2 / Cmd+Shift+[ / Cmd+L reveal the browser pane cleanly.
        state.isBrowserPresented = false
        XCTAssertTrue(state.windowHosting.handleReservedBrowserShortcut(try keyEvent("w", mods: .command, keyCode: 13)))
        XCTAssertEqual(state.windowBrowserTabs.count, 12)
        XCTAssertEqual(state.openWorkspaceTabs.count, 3)
        XCTAssertTrue(state.windowHosting.handleReservedBrowserShortcut(try keyEvent("2", mods: .command, keyCode: 19)))
        XCTAssertTrue(state.isBrowserPresented)
        XCTAssertEqual(state.commandTab(inBrowserPane: true), browserTabs[1])
        state.isBrowserPresented = false
        XCTAssertTrue(state.windowHosting.handleReservedBrowserShortcut(try keyEvent("l", mods: .command, keyCode: 37)))
        XCTAssertTrue(state.isBrowserPresented)

        // Closing the final browser tab when no agents exist must not close the workspace window itself.
        let freshWindowTabs = state.workspaceWindows.createTemporary()
        let freshWindow = showWindow(freshWindowTabs, state: state)
        defer { freshWindow.close() }
        state.workspaceWindows.withWindow(freshWindowTabs) {
            _ = state.newWorkspaceBrowserTab()
        }
        XCTAssertTrue(state.windowHosting.handleReservedBrowserShortcut(try keyEvent("w", mods: .command, keyCode: 13, in: freshWindow)))
        XCTAssertTrue(freshWindowTabs.order.isEmpty)
        XCTAssertTrue(freshWindow.isVisible)

        // Blocking states and foreign windows never intercept.
        state.presentedSheet = .settings
        XCTAssertFalse(state.windowHosting.handleReservedBrowserShortcut(try keyEvent("1", mods: .command, keyCode: 18)))
        state.presentedSheet = nil
        let foreign = NSWindow(contentRect: .init(x: 0, y: 0, width: 200, height: 120),
                               styleMask: [.titled, .closable], backing: .buffered, defer: false)
        foreign.isReleasedWhenClosed = false
        defer { foreign.close() }
        XCTAssertFalse(state.windowHosting.handleReservedBrowserShortcut(try keyEvent("w", mods: .command, keyCode: 13, in: foreign)))

        // Non-browser shortcuts (Close Window, Chat Search, Sidebar Toggle, Screenshot, Editing, Option chords) never match.
        XCTAssertNil(WorkspaceWindowHosting.ReservedBrowserShortcut.match(try keyEvent("w", mods: [.command, .shift])))
        XCTAssertNil(WorkspaceWindowHosting.ReservedBrowserShortcut.match(try keyEvent("k", mods: .command)))
        XCTAssertNil(WorkspaceWindowHosting.ReservedBrowserShortcut.match(try keyEvent("b", mods: .command)))
        XCTAssertNil(WorkspaceWindowHosting.ReservedBrowserShortcut.match(try keyEvent("4", mods: [.command, .shift])))
        XCTAssertNil(WorkspaceWindowHosting.ReservedBrowserShortcut.match(try keyEvent("1", mods: [.command, .option])))
        XCTAssertNil(WorkspaceWindowHosting.ReservedBrowserShortcut.match(try keyEvent("c", mods: .command)))
        XCTAssertEqual(WorkspaceWindowHosting.ReservedBrowserShortcut.match(try keyEvent("l", mods: [.command, .shift])), .searchTabs)
        XCTAssertEqual(WorkspaceWindowHosting.ReservedBrowserShortcut.match(try keyEvent("L", mods: [.command, .shift])), .searchTabs)
        XCTAssertNil(WorkspaceWindowHosting.ReservedBrowserShortcut.match(try keyEvent("l", mods: [.command, .option])))
    }

    func testLocalEventMonitorRoutesBrowserShortcutsEvenWhenChatWebViewIsFirstResponder() throws {
        let prefs = isolatedTestPreferences()
        let session = EmbeddedBrowserSession(persistent: false, defaults: prefs)
        defer { session.shutdown() }
        let agents = (1...3).map { AgentTask(title: "Agent \($0)", summary: "", status: .draft, workspace: "", model: "local") }
        let state = AppState(tasks: agents, preferences: prefs, browserSession: session)
        for agent in agents { state.workspaceTabs.open(.agent(agent.id)) }
        state.selectTask(agents[0].id)

        // Attach a live workspace window with a focused chat WKWebView before opening any browser tabs.
        let window = showWindow(state.workspaceWindows.primary, state: state)
        defer { window.close() }
        let chatWebView = try XCTUnwrap(window.contentView as? WKWebView)
        window.makeFirstResponder(chatWebView)

        var browserTabs: [WorkspaceTabID] = []
        for idx in 1...4 {
            let id = try XCTUnwrap(state.newWorkspaceBrowserTab(url: URL(string: "https://example.test/live-\(idx)")!))
            browserTabs.append(.browser(id))
        }
        XCTAssertEqual(state.commandTab(inBrowserPane: true), browserTabs[3])

        func send(_ chars: String, mods: NSEvent.ModifierFlags, keyCode: UInt16) throws {
            let event = try XCTUnwrap(NSEvent.keyEvent(
                with: .keyDown,
                location: .zero,
                modifierFlags: mods,
                timestamp: ProcessInfo.processInfo.systemUptime,
                windowNumber: window.windowNumber,
                context: nil,
                characters: chars,
                charactersIgnoringModifiers: chars,
                isARepeat: false,
                keyCode: keyCode
            ))
            NSApp.sendEvent(event)
        }

        // Real AppKit event dispatch hits the local event monitor before chat WKWebView or SwiftUI menus.
        try send("1", mods: .command, keyCode: 18)
        XCTAssertEqual(state.commandTab(inBrowserPane: true), browserTabs[0])
        XCTAssertEqual(state.selectedTaskID, agents[0].id)

        try send("}", mods: [.command, .shift], keyCode: 30)
        XCTAssertEqual(state.commandTab(inBrowserPane: true), browserTabs[1])
        XCTAssertEqual(state.selectedTaskID, agents[0].id)

        try send("9", mods: .command, keyCode: 25)
        XCTAssertEqual(state.commandTab(inBrowserPane: true), browserTabs[3])
        XCTAssertEqual(state.selectedTaskID, agents[0].id)

        try send("{", mods: [.command, .shift], keyCode: 33)
        XCTAssertEqual(state.commandTab(inBrowserPane: true), browserTabs[2])
        XCTAssertEqual(state.selectedTaskID, agents[0].id)

        try send("w", mods: .command, keyCode: 13)
        XCTAssertEqual(state.windowBrowserTabs.count, 3)
        XCTAssertEqual(state.openWorkspaceTabs.count, 3)
        XCTAssertEqual(state.selectedTaskID, agents[0].id)
    }

    func testCmdCtrlShiftBracketsMoveActiveBrowserTabAndRespectBoundaries() throws {
        let prefs = isolatedTestPreferences()
        let session = EmbeddedBrowserSession(persistent: false, defaults: prefs)
        defer { session.shutdown() }
        let agents = (1...2).map { AgentTask(title: "Agent \($0)", summary: "", status: .draft, workspace: "", model: "local") }
        let state = AppState(tasks: agents, preferences: prefs, browserSession: session)
        for agent in agents { state.workspaceTabs.open(.agent(agent.id)) }
        state.selectTask(agents[0].id)

        let window = showWindow(state.workspaceWindows.primary, state: state)
        defer { window.close() }
        let chatWebView = try XCTUnwrap(window.contentView as? WKWebView)
        window.makeFirstResponder(chatWebView)

        func keyEvent(_ chars: String, mods: NSEvent.ModifierFlags, keyCode: UInt16 = 0) throws -> NSEvent {
            try XCTUnwrap(NSEvent.keyEvent(
                with: .keyDown,
                location: .zero,
                modifierFlags: mods,
                timestamp: ProcessInfo.processInfo.systemUptime,
                windowNumber: window.windowNumber,
                context: nil,
                characters: chars,
                charactersIgnoringModifiers: chars,
                isARepeat: false,
                keyCode: keyCode
            ))
        }

        // Shortcut matching: Cmd+Ctrl+Shift+[/] moves tabs; Cmd+[/] is history Back/Forward; Ctrl-only or Option chords do not match.
        XCTAssertEqual(WorkspaceWindowHosting.ReservedBrowserShortcut.match(try keyEvent("{", mods: [.command, .control, .shift], keyCode: 33)), .moveTabPrevious)
        XCTAssertEqual(WorkspaceWindowHosting.ReservedBrowserShortcut.match(try keyEvent("[", mods: [.command, .control, .shift], keyCode: 33)), .moveTabPrevious)
        XCTAssertEqual(WorkspaceWindowHosting.ReservedBrowserShortcut.match(try keyEvent("}", mods: [.command, .control, .shift], keyCode: 30)), .moveTabNext)
        XCTAssertEqual(WorkspaceWindowHosting.ReservedBrowserShortcut.match(try keyEvent("]", mods: [.command, .control, .shift], keyCode: 30)), .moveTabNext)
        XCTAssertEqual(WorkspaceWindowHosting.ReservedBrowserShortcut.match(try keyEvent("[", mods: .command, keyCode: 33)), .navigateBack)
        XCTAssertEqual(WorkspaceWindowHosting.ReservedBrowserShortcut.match(try keyEvent("]", mods: .command, keyCode: 30)), .navigateForward)
        XCTAssertNil(WorkspaceWindowHosting.ReservedBrowserShortcut.match(try keyEvent("[", mods: [.command, .control], keyCode: 33)))
        XCTAssertNil(WorkspaceWindowHosting.ReservedBrowserShortcut.match(try keyEvent("{", mods: [.command, .option, .shift], keyCode: 33)))

        // With zero browser tabs, Cmd+Ctrl+Shift+[/] is reserved (no-op) and never disturbs chats; Back/Forward passes through when hidden.
        XCTAssertTrue(state.windowHosting.handleReservedBrowserShortcut(try keyEvent("{", mods: [.command, .control, .shift], keyCode: 33)))
        XCTAssertTrue(state.windowHosting.handleReservedBrowserShortcut(try keyEvent("}", mods: [.command, .control, .shift], keyCode: 30)))
        XCTAssertFalse(state.windowHosting.handleReservedBrowserShortcut(try keyEvent("[", mods: .command, keyCode: 33)))
        XCTAssertEqual(state.selectedTaskID, agents[0].id)

        // Open 4 browser tabs: [T1, T2, T3, T4], with T4 selected.
        var tabs: [WorkspaceTabID] = []
        for idx in 1...4 {
            let id = try XCTUnwrap(state.newWorkspaceBrowserTab(url: URL(string: "https://example.test/move-\(idx)")!))
            tabs.append(.browser(id))
        }
        XCTAssertEqual(state.commandTabs(inBrowserPane: true), tabs)
        XCTAssertEqual(state.commandTab(inBrowserPane: true), tabs[3])

        // Back/Forward is reserved while browser pane is visible.
        XCTAssertTrue(state.windowHosting.handleReservedBrowserShortcut(try keyEvent("[", mods: .command, keyCode: 33)))
        XCTAssertTrue(state.windowHosting.handleReservedBrowserShortcut(try keyEvent("]", mods: .command, keyCode: 30)))

        // Real AppKit dispatch: move T4 up/left step-by-step to the top, clamping at index 0.
        NSApp.sendEvent(try keyEvent("{", mods: [.command, .control, .shift], keyCode: 33))
        XCTAssertEqual(state.commandTabs(inBrowserPane: true), [tabs[0], tabs[1], tabs[3], tabs[2]])
        XCTAssertEqual(state.commandTab(inBrowserPane: true), tabs[3])

        NSApp.sendEvent(try keyEvent("{", mods: [.command, .control, .shift], keyCode: 33))
        NSApp.sendEvent(try keyEvent("{", mods: [.command, .control, .shift], keyCode: 33))
        XCTAssertEqual(state.commandTabs(inBrowserPane: true), [tabs[3], tabs[0], tabs[1], tabs[2]])
        XCTAssertEqual(state.commandTab(inBrowserPane: true), tabs[3])

        // Clamps at top (does not wrap to bottom).
        NSApp.sendEvent(try keyEvent("{", mods: [.command, .control, .shift], keyCode: 33))
        XCTAssertEqual(state.commandTabs(inBrowserPane: true), [tabs[3], tabs[0], tabs[1], tabs[2]])
        XCTAssertEqual(state.selectedTaskID, agents[0].id)

        // Move T4 down/right twice, then clamp at bottom.
        NSApp.sendEvent(try keyEvent("}", mods: [.command, .control, .shift], keyCode: 30))
        XCTAssertEqual(state.commandTabs(inBrowserPane: true), [tabs[0], tabs[3], tabs[1], tabs[2]])
        NSApp.sendEvent(try keyEvent("}", mods: [.command, .control, .shift], keyCode: 30))
        NSApp.sendEvent(try keyEvent("}", mods: [.command, .control, .shift], keyCode: 30))
        NSApp.sendEvent(try keyEvent("}", mods: [.command, .control, .shift], keyCode: 30))
        XCTAssertEqual(state.commandTabs(inBrowserPane: true), [tabs[0], tabs[1], tabs[2], tabs[3]])
        XCTAssertEqual(state.commandTab(inBrowserPane: true), tabs[3])

        // Pinned boundary: pin T1 and T2; pinned tabs stay within pinned section, unpinned stay within unpinned section.
        state.setWorkspaceTabPinned(tabs[0], pinned: true)
        state.setWorkspaceTabPinned(tabs[1], pinned: true)
        XCTAssertEqual(state.commandTabs(inBrowserPane: true), [tabs[0], tabs[1], tabs[2], tabs[3]])

        // Select T3 (first unpinned) and try moving up into pinned section -> clamped!
        state.selectWorkspaceTab(tabs[2])
        XCTAssertFalse(state.moveSelectedWorkspaceTab(.previous, inBrowserPane: true))
        XCTAssertEqual(state.commandTabs(inBrowserPane: true), [tabs[0], tabs[1], tabs[2], tabs[3]])

        // Select T2 (last pinned) -> cannot cross down into unpinned, CAN move up past T1.
        state.selectWorkspaceTab(tabs[1])
        XCTAssertFalse(state.moveSelectedWorkspaceTab(.next, inBrowserPane: true))
        XCTAssertTrue(state.moveSelectedWorkspaceTab(.previous, inBrowserPane: true))
        XCTAssertEqual(state.commandTabs(inBrowserPane: true), [tabs[1], tabs[0], tabs[2], tabs[3]])
        XCTAssertEqual(state.commandTab(inBrowserPane: true), tabs[1])

        // Moving a tab while the browser pane is collapsed reveals the pane.
        state.isBrowserPresented = false
        XCTAssertTrue(state.moveSelectedWorkspaceTab(.next, inBrowserPane: true))
        XCTAssertTrue(state.isBrowserPresented)
        XCTAssertEqual(state.commandTabs(inBrowserPane: true), [tabs[0], tabs[1], tabs[2], tabs[3]])
    }
}
