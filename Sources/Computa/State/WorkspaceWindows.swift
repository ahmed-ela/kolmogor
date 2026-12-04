import Foundation
import Observation

/// Window-local presentation over a single collection of live agents and WebKit pages.
/// Closing a detached window returns only its pins. Open windows retain their own layouts across launches.
@MainActor @Observable
final class WorkspaceWindows {
    let primary: WorkspaceTabs
    private(set) var temporary: [WorkspaceTabs] = []
    let restoredWindowIDs: [UUID]
    let restoredFocusID: UUID?
    var primaryIsClosed = false
    private(set) var focused: WorkspaceTabs
    @TaskLocal private static var scope: WorkspaceTabs?

    init(defaults: UserDefaults, firstMessages: [FirstMessageStore.Record] = [], spacesEnabled: Bool = WorkspaceFeatures.spaces) {
        let primary = WorkspaceTabs(defaults: defaults, firstMessages: firstMessages, spacesEnabled: spacesEnabled)
        self.primary = primary
        focused = primary
        restoredWindowIDs = primary.saved?.windows?.map(\.id) ?? []
        restoredFocusID = primary.saved?.focusedWindow
        if let saved = primary.saved, let layouts = saved.windows {
            let pins = Set(saved.order.prefix(max(0, saved.pinnedCount ?? 0)))
            for layout in layouts.dropFirst() {
                let window = WorkspaceTabs(temporaryFor: primary, id: layout.id)
                window.restore(layout, pins: pins)
                temporary.append(window)
            }
        }
    }

    var all: [WorkspaceTabs] { [primary] + temporary }

    var current: WorkspaceTabs {
        if let scope = Self.scope, scope.family == primary.family { return scope }
        return focused
    }

    /// Bind snapshots, actions and their async continuations to the originating
    /// window. A key-window change must never retarget a pending UI operation.
    @discardableResult
    func withWindow<T>(_ window: WorkspaceTabs, _ body: () throws -> T) rethrows -> T {
        try Self.$scope.withValue(window, operation: body)
    }

    @discardableResult
    func withWindow<T>(_ window: WorkspaceTabs, _ body: @MainActor () async throws -> T) async rethrows -> T {
        try await Self.$scope.withValue(window, operation: body)
    }

    func focus(_ window: WorkspaceTabs) {
        guard window !== focused, all.contains(where: { $0 === window }) else { return }
        focused = window
        primary.onChange?()
    }

    var openWindows: [WorkspaceTabs] { primaryIsClosed ? temporary : all }

    func createTemporary() -> WorkspaceTabs {
        let window = WorkspaceTabs(temporaryFor: primary)
        window.isSidebarCollapsed = current.isSidebarCollapsed
        temporary.append(window)
        primary.onChange?()
        return window
    }

    func owner(of tab: WorkspaceTabID) -> WorkspaceTabs? {
        all.first { $0.order.contains(tab) }
    }

    func remove(_ window: WorkspaceTabs) {
        guard window !== primary else { return }
        temporary.removeAll { $0 === window }
        if focused === window { focused = openWindows.first ?? primary }
        window.isClosed = true
    }
}

extension AppState {
    func focusWorkspace(_ window: WorkspaceTabs) {
        guard !window.isClosed else { return }
        workspaceWindows.focus(window)
        if let page = window.selectedPage, let tab = browserSession.workspaceBrowserTabs.first(where: { $0.workspaceID == page }),
           browserSession.selectedTabID != tab.id, window.showsPrimaryBrowser || window.presentsBrowserSidePane {
            browserSession.selectTab(tab.id)
        }
    }

    var displayedBrowserTab: EmbeddedBrowserTab? {
        guard let id = workspaceTabs.selectedPage else { return nil }
        return browserSession.workspaceBrowserTabs.first { $0.workspaceID == id }
    }

    func canTransferTabs(from source: WorkspaceTabs, to destination: WorkspaceTabs) -> Bool {
        !isShuttingDown && !approvalGateBlocksInteraction
            && !source.isClosed && !destination.isClosed && source.family == workspaceWindows.primary.family
            && destination.family == source.family && source.presentedSheet == nil && destination.presentedSheet == nil
            && !source.isAPIProvidersPresented && !destination.isAPIProvidersPresented
    }

    /// Move references in one MainActor transaction. Runtime turns, queue
    /// acknowledgments and live WebKit objects continue under their original IDs.
    @discardableResult
    func transferTabs(_ tabs: [WorkspaceTabID], from source: WorkspaceTabs, to destination: WorkspaceTabs,
                      before target: WorkspaceTabID? = nil) -> Bool {
        let moved = Set(tabs)
        guard canTransferTabs(from: source, to: destination), !tabs.isEmpty, moved.count == tabs.count,
              moved.isSubset(of: Set(source.order)), target.map(destination.order.contains) != false else { return false }
        let pins = moved.intersection(source.pinnedTabs)
        if source === destination {
            guard target.map(moved.contains) != true else { return false }
            source.removeTransferred(moved)
            source.insertTransferred(tabs, pinned: pins, before: target)
            saveWorkspace()
            return true
        }
        guard moved.isDisjoint(with: destination.order) else { return false }
        let sourceSelection = source.selection
        let browserOnlyDestination = destination.order.isEmpty && destination.newAgentDraft == nil
            && tabs.allSatisfy { $0.kind == .browser }
        let nextIndex = sourceSelection.flatMap(source.order.firstIndex(of:)) ?? 0
        transferringWorkspaceTabs = true
        let movedDrafts = source.temporaryDraftIDs.filter { moved.contains(.agent($0)) }
        source.temporaryDraftIDs.subtract(movedDrafts)
        if destination !== workspaceWindows.primary { destination.temporaryDraftIDs.formUnion(movedDrafts) }
        source.removeTransferred(moved)
        destination.insertTransferred(tabs, pinned: pins, before: target)
        if let agent = source.selectedTaskID, moved.contains(.agent(agent)) {
            source.selectedTaskID = source.visibleOrder.first { $0.kind == .agent }?.id
            source.selectedEntryID = nil
        }
        if let page = source.selectedPage, moved.contains(.browser(page)) {
            source.selectedPage = source.visibleOrder.first { $0.kind == .browser }.flatMap { UUID(uuidString: $0.id) }
            if source.selectedPage == nil {
                source.expandedBrowserRailCollapsed = nil
                source.browserSidePaneOpen = false
                source.browserIsPrimary = false
            }
        }
        if let sourceSelection, moved.contains(sourceSelection) {
            if source.visibleOrder.isEmpty { source.browserIsPrimary = false }
            else { selectTransferred(source.visibleOrder[min(nextIndex, source.visibleOrder.count - 1)], in: source) }
        }
        handOffComposerDrafts(for: tabs, from: source, to: destination)
        selectTransferred(sourceSelection.flatMap { moved.contains($0) ? $0 : nil } ?? tabs[0], in: destination)
        if browserOnlyDestination && !mixesBrowserTabsInSidebar {
            // A torn-out page gets its window, not half a window beside an empty chat.
            destination.expandedBrowserRailCollapsed = true
        }
        transferringWorkspaceTabs = false
        saveWorkspace()
        return true
    }

    private func handOffComposerDrafts(for tabs: [WorkspaceTabID], from source: WorkspaceTabs, to destination: WorkspaceTabs) {
        let incomingAgents = tabs.filter { $0.kind == .agent }
        if !incomingAgents.isEmpty {
            // A second transfer can arrive before WebKit acknowledges the first.
            var incoming = destination.draftHandoff?.drafts ?? [:]
            var outgoing = source.draftHandoff?.drafts ?? [:]
            for tab in incomingAgents {
                incoming[tab.id] = composerDrafts[tab.id] ?? ""
                outgoing[tab.id] = ""
            }
            destination.draftHandoff = .init(drafts: incoming)
            source.draftHandoff = .init(drafts: outgoing)
        }
    }

    private func selectTransferred(_ tab: WorkspaceTabID, in window: WorkspaceTabs) {
        workspaceWindows.withWindow(window) {
            switch tab.kind {
            case .agent:
                window.browserIsPrimary = false
                updateSelectedConversation(tab.id, acknowledging: false)
            case .browser:
                selectWorkspaceTab(tab, focusPage: false)
            }
        }
    }

    func returnWindowPins(from window: WorkspaceTabs, to target: WorkspaceTabs) {
        let pins = Array(window.pinnedTabs)
        guard window !== target, let first = pins.first else { return }
        let moving = Set(pins)
        window.removeTransferred(moving)
        target.insertTransferred(pins, pinned: moving, before: nil)
        window.temporaryDraftIDs.subtract(pins.filter { $0.kind == .agent }.map(\.id))
        handOffComposerDrafts(for: pins, from: window, to: target)
        if target.selection == nil && target.newAgentDraft == nil { selectTransferred(first, in: target) }
    }

    func discardTemporaryWindow(_ window: WorkspaceTabs) {
        guard window !== workspaceWindows.primary, !window.isClosed else { return }
        let recipient = workspaceWindows.openWindows.first { $0 !== window } ?? workspaceWindows.primary
        returnWindowPins(from: window, to: recipient)
        let tabs = window.order
        if let draft = window.newAgentDraft { composerDrafts.removeValue(forKey: draft.task.id) }
        let discardable = Set(tasks.filter {
            window.temporaryDraftIDs.contains($0.id) && $0.runtimeThreadID == nil && $0.entries.isEmpty
                && !isBusy(taskID: $0.id) && queuedPrompts[$0.id, default: []].isEmpty
        }.map(\.id))
        tasks.removeAll { discardable.contains($0.id) }
        for id in discardable { window.forgetDraftProfile(id); composerDrafts.removeValue(forKey: id) }
        window.reviewRefresh?.cancel()
        workspaceWindows.remove(window)
        window.removeTransferred(Set(tabs))
        for tab in tabs where tab.kind == .agent { composerDrafts.removeValue(forKey: tab.id) }
        for tab in tabs where tab.kind == .browser {
            if let page = browserSession.workspaceBrowserTabs.first(where: { $0.workspaceID.uuidString == tab.id }) {
                browserSession.closeTab(page.id)
            }
        }
        saveWorkspace()
    }
}
