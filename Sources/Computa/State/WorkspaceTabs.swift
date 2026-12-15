import Foundation
import Observation

enum WorkspaceFeatures {
    // Release switch, not a user preference. Existing memberships stay on disk.
    static let spaces = false
}

enum BrowserAddressPlacement: String, Codable {
    case titleBar, sidebar
}

enum WorkspaceLayout {
    case chatListWithSidePane
    case mixedTabsWithSidePane
    case mixedTabs

    var mixesBrowserTabs: Bool { self != .chatListWithSidePane }
    var allowsBrowserSidePane: Bool { self != .mixedTabs }
}

/// A tab is a reference. Conversations and WebKit pages retain their own lifetimes.
struct WorkspaceTabID: Codable, Hashable, Sendable {
    enum Kind: String, Codable { case agent, browser }
    let kind: Kind
    let id: String

    static func agent(_ id: String) -> Self { Self(kind: .agent, id: id) }
    static func browser(_ id: UUID) -> Self { Self(kind: .browser, id: id.uuidString) }
}

/// Relaunch metadata only. WebKit leases, runtime handles and message contents never cross launches.
struct WorkspaceSpace: Identifiable, Codable, Equatable {
    var id = UUID()
    var name: String
    // The first space owns unassigned tabs, including every pre-Spaces installation.
    var members: Set<WorkspaceTabID> = []
    var agent: String?
    var page: UUID?
    var primary = false
    var sidePane = false
}

struct SavedWorkspace: Codable, Equatable {
    /// The flat tab list below remains the shared page/draft manifest for older builds.
    /// A window owns references into it, never another copy of a chat or a WebKit session.
    struct Window: Codable, Equatable {
        let id: UUID
        var order: [WorkspaceTabID]
        var selectedAgent: String?
        let selectedPage: UUID?
        let browserIsPrimary: Bool
        let frame: CGRect?
        var showsBrowserPane: Bool? = nil
        // Missing in older snapshots. nil = ordinary layout; false/true =
        // expanded browser with the agent rail expanded/collapsed.
        var expandedBrowserRailCollapsed: Bool? = nil
        var temporaryDraftIDs: Set<String>?
        var spaces: [WorkspaceSpace]? = nil
        var activeSpace: UUID? = nil
        // Includes historical rows without opening their tabs or loading their transcripts.
        var agentRailOrder: [String]? = nil
    }
    var windows: [Window]? = nil
    var focusedWindow: UUID? = nil

    struct ThinkingSelection: Codable, Equatable {
        let model: String
        let effort: String
    }
    var thinkingSelections: [String: ThinkingSelection]? = nil
    // Additive key: an older build can still decode the workspace and the
    // legacy (explicit effort only) selections, even after a downgrade.
    struct ModelSelection: Codable, Equatable {
        let model: String
        let threadModel: String
    }
    var modelSelections: [String: ModelSelection]? = nil

    struct ProviderSignIn: Codable, Equatable {
        let provider: String
        let kimiProfileID: UUID?
    }

    struct Page: Codable, Equatable {
        let id: UUID
        let url: URL?
        let mobile: Bool
        var title: String? = nil
        var signIn: ProviderSignIn? = nil
        // Only the tab kind is saved. The phone-passkey profile owns the website state.
        var chatGPTWorkspace: Bool? = nil
    }

    struct Draft: Codable, Equatable {
        let title: String
        let summary: String
        let workspace: String
        let model: String
        let thinkingEffort: String?

        init(_ task: AgentTask) {
            title = task.title
            summary = task.summary
            workspace = task.workspace
            model = task.model
            thinkingEffort = task.thinkingEffort
        }

        func task(id: String) -> AgentTask {
            AgentTask(id: id, title: title, summary: summary, status: .draft, workspace: workspace, model: model, thinkingEffort: thinkingEffort)
        }
    }

    struct Agent: Codable, Equatable {
        struct Conversation: Codable, Equatable {
            let id: String
            let title: String
        }
        var id = UUID()
        var name: String
        var instructions: String = ""
        var avatarFile: String? = nil
        var history: [Conversation] = []
    }

    // Keyed by the current conversation, initially the draft ID and then the bound thread ID.
    var agents: [String: Agent]? = nil
    // Open-tab labels only; conversations and runtime status are never cached here.
    var openAgentTitles: [String: String]? = nil
    var deletedRemoteAgentIDs: [String]? = nil
    var deletedAgentIDs: [String]? = nil
    var order: [WorkspaceTabID]
    var pinnedCount: Int? = nil
    var selectedAgent: String?
    var drafts: [String: Draft]
    var browserProfile: UUID?
    var pages: [Page]
    var selectedPage: UUID?
    var browserIsPrimary: Bool
    var showsBrowserPane: Bool

    /// Older snapshots can contain a deletion alongside the very tab it deleted.
    /// Filter the two sections separately so a deleted pin never promotes a regular tab.
    mutating func reconcileDeletedAgents(bindings: [FirstMessageStore.Record] = []) {
        guard let ids = deletedAgentIDs, !ids.isEmpty else { return }
        var deleted = Set(ids.map { $0.lowercased() })
        for record in bindings where deleted.contains(record.localID.uuidString.lowercased()) || deleted.contains(record.id.lowercased()) {
            deleted.insert(record.localID.uuidString.lowercased())
            deleted.insert(record.id.lowercased())
        }
        deletedAgentIDs = deleted.sorted()
        let boundary = min(max(0, pinnedCount ?? 0), order.count)
        func keep(_ tab: WorkspaceTabID) -> Bool { tab.kind != .agent || !deleted.contains(tab.id.lowercased()) }
        let pins = order.prefix(boundary).filter(keep)
        order = pins + order.dropFirst(boundary).filter(keep)
        pinnedCount = pins.isEmpty ? nil : pins.count
        if let selectedAgent, deleted.contains(selectedAgent.lowercased()) { self.selectedAgent = nil }
        windows = windows?.map { savedWindow in
            var window = savedWindow
            window.order = window.order.filter(keep)
            window.agentRailOrder?.removeAll { deleted.contains($0.lowercased()) }
            if let spaces = window.spaces {
                window.spaces = spaces.map { space in
                    var copy = space
                    copy.members = Set(copy.members.filter(keep))
                    if let id = copy.agent, deleted.contains(id.lowercased()) { copy.agent = nil }
                    return copy
                }
            }
            if let id = window.selectedAgent, deleted.contains(id.lowercased()) {
                let spaces = window.spaces ?? []
                let current = spaces.firstIndex { $0.id == window.activeSpace } ?? 0
                window.selectedAgent = window.order.first { tab in
                    tab.kind == .agent && (spaces.indices.dropFirst().first { spaces[$0].members.contains(tab) } ?? 0) == current
                }?.id
            }
            window.temporaryDraftIDs = window.temporaryDraftIDs?.filter { !deleted.contains($0.lowercased()) }
            return window
        }
        drafts = drafts.filter { !deleted.contains($0.key.lowercased()) }
        agents = agents?.filter { !deleted.contains($0.key.lowercased()) }
        thinkingSelections = thinkingSelections?.filter { !deleted.contains($0.key.lowercased()) }
        modelSelections = modelSelections?.filter { !deleted.contains($0.key.lowercased()) }
    }
}

@MainActor @Observable
final class WorkspaceTabs {
    private static let legacyKey = "Computa.Workspace.OpenAgents.v1"
    private static let snapshotKey = "Computa.Workspace.OpenTabs.v2"
    let id: UUID
    var frame: CGRect?
    let family: UUID
    var isClosed = false
    var selectedTaskID: String? {
        didSet { if selectedTaskID != oldValue { onChange?() } }
    }
    // A window can show a composer without changing its restorable tab selection.
    struct NewAgentDraft {
        var task: AgentTask
        var profile: SavedWorkspace.Agent?
    }
    var newAgentDraft: NewAgentDraft?
    var launcherChat: LauncherChat?
    // Transient intent travels with the window's revisioned snapshot. Never
    // send a one-shot DOM event to whichever conversation happens to be mounted.
    struct ConversationFind: Codable, Equatable, Sendable {
        var id = UUID()
        let taskID: String
    }
    var conversationFind: ConversationFind?
    var showsNewAgent = false
    var presentedTaskID: String? { showsNewAgent ? newAgentDraft?.task.id : selectedTaskID }
    var showsPrimaryBrowser: Bool { !showsNewAgent && browserIsPrimary }
    var selectedEntryID: String?
    var selectedPage: UUID?
    // Transient so a new tab can receive address focus after its window attaches.
    var requestedBrowserAddress: UUID?
    var requestedBalancedSplit: UUID?
    var savedChatSelection: AppState.SavedChatSelection?
    var isSidebarCollapsed = false
    // Per-window presentation, separate from the ordinary sidebar preference.
    var expandedBrowserRailCollapsed: Bool? {
        didSet { if oldValue != expandedBrowserRailCollapsed { onChange?() } }
    }
    // Window tiling affects presentation only. An explicit expansion still wins
    // when the window widens, and only that choice belongs in saved layouts.
    var usesCompactPanes = false
    var compactBrowserRailCollapsed = true
    var isBrowserExpanded: Bool {
        expandedBrowserRailCollapsed != nil || (usesCompactPanes && browserSidePaneOpen && !showsPrimaryBrowser)
    }
    var effectiveSidebarCollapsed: Bool {
        expandedBrowserRailCollapsed ?? (isBrowserExpanded ? compactBrowserRailCollapsed : isSidebarCollapsed)
    }
    var presentsBrowserSidePane: Bool { isBrowserExpanded || browserSidePaneOpen }
    var presentedSheet: SheetDestination?
    var isAPIProvidersPresented = false
    var browserTabOpenError: String?
    var isReviewPresented = false
    var review: AppReviewState?
    @ObservationIgnored var reviewGeneration: UInt64 = 0
    @ObservationIgnored var reviewRefresh: Task<Void, Never>?
    struct DraftHandoff: Codable, Equatable, Sendable {
        var id = UUID()
        let drafts: [String: String]
    }
    var draftHandoff: DraftHandoff?
    var temporaryDraftIDs: Set<String> = []

    func forgetDraftProfile(_ id: String) { agents.removeValue(forKey: id.lowercased()) }
    var isDropTarget = false
    var selectionRevision: UInt64 = 0
    private let defaults: UserDefaults?
    @ObservationIgnored private(set) var saved: SavedWorkspace?
    @ObservationIgnored var onChange: (() -> Void)?
    private(set) var order: [WorkspaceTabID]
    private(set) var agentRailOrder: [String] = []
    let spacesEnabled: Bool
    var spaces = [WorkspaceSpace(name: "Main")]
    var activeIndex = 0
    var activeSpace: WorkspaceSpace { spaces[activeIndex] }
    @TaskLocal static var toolSpaceID: UUID?
    var toolSpaceIndex: Int { Self.toolSpaceID.flatMap { id in spaces.firstIndex { $0.id == id } } ?? activeIndex }
    var draftsBySpace: [UUID: NewAgentDraft] = [:]
    var presentingDraftSpaces: Set<UUID> = []
    func spaceIndex(for tab: WorkspaceTabID) -> Int {
        spaces.indices.dropFirst().first { spaces[$0].members.contains(tab) } ?? 0
    }
    // Only flatten human-facing navigation. Membership still scopes background
    // browser tools and is retained if a later release turns Spaces back on.
    func isInVisibleSpace(_ tab: WorkspaceTabID) -> Bool {
        !spacesEnabled || spaceIndex(for: tab) == activeIndex
    }
    func register(_ tab: WorkspaceTabID, in index: Int) {
        for i in spaces.indices.dropFirst() where spaces[i].members.contains(tab) { spaces[i].members.remove(tab) }
        if index != 0 { spaces[index].members.insert(tab) }
    }
    var visibleOrder: [WorkspaceTabID] {
        !spacesEnabled || spaces.count == 1 ? order : order.filter { isInVisibleSpace($0) }
    }
    func rememberSpace() {
        spaces[activeIndex].agent = selectedTaskID
        spaces[activeIndex].page = selectedPage
        spaces[activeIndex].sidePane = browserSidePaneOpen
        spaces[activeIndex].primary = browserIsPrimary
        draftsBySpace[activeSpace.id] = newAgentDraft
        if showsNewAgent { presentingDraftSpaces.insert(activeSpace.id) }
        else { presentingDraftSpaces.remove(activeSpace.id) }
    }
    func savedSpaces(_ references: [WorkspaceTabID: WorkspaceTabID]) -> [WorkspaceSpace]? {
        if spaces.count == 1 && spaces[0].name == "Main" { return nil }
        return spaces.map { space in
            var copy = space
            copy.members = Set(space.members.compactMap { references[$0] })
            copy.agent = space.agent.flatMap { references[.agent($0)]?.id }
            return copy
        }
    }
    private func replaceSpaceReference(_ old: WorkspaceTabID, with new: WorkspaceTabID) {
        guard old != new else { return }
        for i in spaces.indices {
            if spaces[i].members.remove(old) != nil { spaces[i].members.insert(new) }
            if old.kind == .agent && spaces[i].agent == old.id { spaces[i].agent = new.id }
        }
    }
    // The prefix is the Pinned section. Shortcuts, selection and drag all use this same order.
    private(set) var pinnedCount = 0
    var pinnedTabs: ArraySlice<WorkspaceTabID> { order.prefix(pinnedCount) }
    @MainActor @Observable
    final class AgentProfiles {
        var entries: [String: SavedWorkspace.Agent]
        var deletedRemoteIDs: Set<String> = []
        var deletedIDs: Set<String>
        init(_ entries: [String: SavedWorkspace.Agent], deletedIDs: Set<String> = []) {
            self.entries = entries
            self.deletedIDs = deletedIDs
        }
    }
    private let profiles: AgentProfiles
    private(set) var agents: [String: SavedWorkspace.Agent] {
        get { profiles.entries }
        set { profiles.entries = newValue }
    }
    var deletedRemoteAgentIDs: Set<String> {
        get { profiles.deletedRemoteIDs }
        set { profiles.deletedRemoteIDs = newValue }
    }
    var deletedAgentIDs: Set<String> {
        get { profiles.deletedIDs }
        set { profiles.deletedIDs = newValue }
    }
    enum ClosedTab {
        case agent(String)
        case browser(SavedWorkspace.Page, paneIndex: Int)

        var tab: WorkspaceTabID {
            switch self {
            case .agent(let id): .agent(id)
            case .browser(let page, _): .browser(page.id)
            }
        }
    }

    // Session-only history of explicit user closes. Closed pages retain no WebKit or tool handles.
    private(set) var recentlyClosed: [(content: ClosedTab, sectionIndex: Int, pinned: Bool, spaceID: UUID)] = []
    private(set) var hasSavedAgents: Bool
    var browserSidePaneOpen = false
    var browserIsPrimary = false {
        didSet { if oldValue != browserIsPrimary { onChange?() } }
    }

    init(defaults: UserDefaults, firstMessages: [FirstMessageStore.Record] = [], spacesEnabled: Bool = WorkspaceFeatures.spaces) {
        self.spacesEnabled = spacesEnabled
        family = UUID()
        self.defaults = defaults
        let original = defaults.data(forKey: Self.snapshotKey).flatMap { try? JSONDecoder().decode(SavedWorkspace.self, from: $0) }
        var snapshot = original
        snapshot?.reconcileDeletedAgents(bindings: firstMessages)
        saved = original
        profiles = AgentProfiles(snapshot?.agents ?? [:], deletedIDs: Set((snapshot?.deletedAgentIDs ?? []).map { $0.lowercased() }))
        profiles.deletedRemoteIDs = Set((snapshot?.deletedRemoteAgentIDs ?? []).map { $0.lowercased() })
        let legacy = defaults.stringArray(forKey: Self.legacyKey)
        hasSavedAgents = snapshot != nil || legacy != nil
        var seen = Set<WorkspaceTabID>()
        id = snapshot?.windows?.first?.id ?? UUID()
        let tabs = snapshot?.order ?? (legacy ?? []).map(WorkspaceTabID.agent)
        let boundary = max(0, min(snapshot?.pinnedCount ?? 0, tabs.count))
        let pins = tabs.prefix(boundary).filter { seen.insert($0).inserted }
        pinnedCount = pins.count
        order = pins + tabs.dropFirst(boundary).filter { seen.insert($0).inserted }
        if let layout = snapshot?.windows?.first { restore(layout, pins: Set(pins)) }
        if let snapshot, snapshot != original { save(snapshot) }
    }

    init(temporaryFor primary: WorkspaceTabs, id: UUID = UUID()) {
        spacesEnabled = primary.spacesEnabled
        self.id = id
        family = primary.family
        defaults = nil
        profiles = primary.profiles
        agentRailOrder = primary.agentRailOrder
        onChange = primary.onChange
        order = []
        hasSavedAgents = true
    }

    func restore(_ layout: SavedWorkspace.Window, pins: Set<WorkspaceTabID>) {
        order = layout.order
        agentRailOrder = layout.agentRailOrder ?? []
        if let saved = layout.spaces, !saved.isEmpty, Set(saved.map(\.id)).count == saved.count {
            spaces = saved
            activeIndex = saved.firstIndex { $0.id == layout.activeSpace } ?? 0
        }
        pinnedCount = order.prefix(while: pins.contains).count
        frame = layout.frame
        temporaryDraftIDs = layout.temporaryDraftIDs ?? []
        selectedTaskID = layout.selectedAgent
        selectedPage = layout.selectedPage
        if layout.spaces != nil {
            // An empty former Space need not leave the unified window blank.
            // Conversely a unified selection may be outside the group on re-enable.
            if selectedTaskID.map({ !isInVisibleSpace(.agent($0)) }) ?? !spacesEnabled {
                selectedTaskID = visibleOrder.first { $0.kind == .agent }?.id
            }
            if selectedPage.map({ !isInVisibleSpace(.browser($0)) }) ?? !spacesEnabled {
                selectedPage = visibleOrder.first { $0.kind == .browser }.flatMap { UUID(uuidString: $0.id) }
            }
        }
        browserIsPrimary = layout.browserIsPrimary
        browserSidePaneOpen = layout.showsBrowserPane ?? false
        expandedBrowserRailCollapsed = layout.expandedBrowserRailCollapsed
    }

    var selection: WorkspaceTabID? {
        if browserIsPrimary, let selectedPage { return .browser(selectedPage) }
        return selectedTaskID.map(WorkspaceTabID.agent)
    }

    /// Seed from the pre-upgrade list once. Afterwards activity and open/closed
    /// state only affect row content, never the position of an existing ID.
    func rememberAgentRows(tasks: [AgentTask], savedChats: [SavedChatSummary]) {
        var known = Set(agentRailOrder)
        var fresh = order.compactMap { tab in
            tab.kind == .agent && known.insert(tab.id).inserted ? tab.id : nil
        }
        var history: [(String, TimeInterval)] = []
        for t in tasks where known.insert(t.id).inserted { history.append((t.id, t.updatedAt.timeIntervalSince1970)) }
        for t in savedChats where known.insert(t.id).inserted { history.append((t.id, t.updatedAt)) }
        fresh += history.sorted { $0.1 > $1.1 }.map(\.0)
        if !fresh.isEmpty { agentRailOrder.append(contentsOf: fresh) }
    }

    /// Only an intentional drop uses this path. A historical row can be moved
    /// without opening a runtime thread. Preserve browser and other-space slots.
    @discardableResult
    func moveAgentRow(_ id: String, relativeTo target: String?, after: Bool) -> Bool {
        guard let from = agentRailOrder.firstIndex(of: id), id != target,
              isInVisibleSpace(.agent(id)) else { return false }
        if let target {
            guard agentRailOrder.contains(target), isInVisibleSpace(.agent(target)),
                  pinnedTabs.contains(.agent(id)) == pinnedTabs.contains(.agent(target)) else { return false }
        }
        agentRailOrder.remove(at: from)
        let index = target.flatMap { agentRailOrder.firstIndex(of: $0) }.map { $0 + (after ? 1 : 0) } ?? agentRailOrder.count
        agentRailOrder.insert(id, at: index)
        let rank = Dictionary(agentRailOrder.enumerated().map { ($1, $0) }, uniquingKeysWith: min)
        let pinned = pinnedTabs.contains(.agent(id))
        let slots = order.indices.filter { i in
            let tab = order[i]
            return tab.kind == .agent && isInVisibleSpace(tab) && (i < pinnedCount) == pinned
        }
        let arranged = slots.map { order[$0] }.sorted { rank[$0.id, default: .max] < rank[$1.id, default: .max] }
        for (i, tab) in zip(slots, arranged) { order[i] = tab }
        onChange?()
        return true
    }

    /// Mutate both sides of a transfer before the primary snapshot is written.
    func removeTransferred(_ tabs: Set<WorkspaceTabID>) {
        guard !tabs.isEmpty else { return }
        pinnedCount -= pinnedTabs.filter(tabs.contains).count
        order.removeAll(where: tabs.contains)
        for i in spaces.indices { spaces[i].members.subtract(tabs) }
        recentlyClosed.removeAll { tabs.contains($0.content.tab) }
        selectionRevision &+= 1
    }

    func insertTransferred(_ tabs: [WorkspaceTabID], pinned: Set<WorkspaceTabID>, before target: WorkspaceTabID?) {
        let index = target.flatMap { order.firstIndex(of: $0) } ?? order.count
        let pins = tabs.filter(pinned.contains)
        order.insert(contentsOf: tabs.filter { !pinned.contains($0) }, at: max(index, pinnedCount))
        order.insert(contentsOf: pins, at: min(index, pinnedCount))
        pinnedCount += pins.count
        if !agentRailOrder.isEmpty {
            let ids = tabs.filter { $0.kind == .agent }.map(\.id)
            if !ids.isEmpty {
                let moving = Set(ids)
                agentRailOrder.removeAll(where: moving.contains)
                let anchor = target.flatMap { order.firstIndex(of: $0) }.flatMap {
                    order[$0...].first { $0.kind == .agent && !moving.contains($0.id) }
                }
                let slot = anchor.flatMap { agentRailOrder.firstIndex(of: $0.id) } ?? agentRailOrder.count
                agentRailOrder.insert(contentsOf: ids, at: slot)
            }
        }
        let moved = Set(tabs)
        if activeIndex != 0 { spaces[activeIndex].members.formUnion(moved) }
        recentlyClosed.removeAll { moved.contains($0.content.tab) }
    }

    func save(_ snapshot: SavedWorkspace) {
        guard let defaults else { return }
        var snapshot = snapshot
        snapshot.reconcileDeletedAgents()
        guard saved != snapshot, let data = try? JSONEncoder().encode(snapshot) else { return }
        defaults.set(data, forKey: Self.snapshotKey)
        saved = snapshot
        hasSavedAgents = true
    }

    func rememberClose(_ content: ClosedTab) {
        guard let index = order.firstIndex(of: content.tab) else { return }
        recentlyClosed.removeAll { $0.content.tab == content.tab }
        if recentlyClosed.count == 32 { recentlyClosed.removeFirst() }
        let pinned = index < pinnedCount
        recentlyClosed.append((content, pinned ? index : index - pinnedCount, pinned, spaces[spaceIndex(for: content.tab)].id))
    }

    var lastClosedBrowserTab: (page: SavedWorkspace.Page, paneIndex: Int)? {
        for record in recentlyClosed.reversed() where record.spaceID == spaces[toolSpaceIndex].id {
            if case .browser(let page, let paneIndex) = record.content, page.chatGPTWorkspace != true, page.signIn == nil {
                return (page, paneIndex)
            }
        }
        return nil
    }

    func open(_ tab: WorkspaceTabID, atEnd: Bool = false, in space: Int? = nil, keepAgentSlot: Bool = false) {
        guard !order.contains(tab), tab.kind != .agent || !deletedAgentIDs.contains(tab.id.lowercased()) else { return }
        register(tab, in: space ?? toolSpaceIndex)
        // Both the explicit reopen command and opening a closed chat from Search consume its entry.
        let record = recentlyClosed.last { $0.content.tab == tab }
        recentlyClosed.removeAll { $0.content.tab == tab }
        if let record, record.pinned {
            order.insert(tab, at: min(record.sectionIndex, pinnedCount))
            pinnedCount += 1
        } else if keepAgentSlot, tab.kind == .agent {
            // Match the already-visible rail instead of promoting a history row
            // to the front just because its transcript is now open.
            let later = agentRailOrder.firstIndex(of: tab.id).map { Set(agentRailOrder.suffix(from: $0 + 1)) } ?? []
            let slot = order.indices.dropFirst(pinnedCount).first { order[$0].kind == .agent && later.contains(order[$0].id) }
            order.insert(tab, at: slot ?? order.count)
        } else if let record {
            order.insert(tab, at: min(pinnedCount + record.sectionIndex, order.count))
        } else if atEnd {
            order.append(tab)
        } else {
            order.insert(tab, at: min(pinnedCount, order.count))
        }
        onChange?()
    }

    func setPinned(_ tab: WorkspaceTabID, pinned: Bool) {
        guard let index = order.firstIndex(of: tab), (index < pinnedCount) != pinned else { return }
        order.remove(at: index)
        if !pinned { pinnedCount -= 1 }
        order.insert(tab, at: pinnedCount)
        if pinned { pinnedCount += 1 }
        onChange?()
    }

    func agent(for task: AgentTask) -> SavedWorkspace.Agent? {
        if newAgentDraft?.task.id == task.id { return newAgentDraft?.profile }
        return agents[(task.runtimeThreadID ?? task.id).lowercased()] ?? agents[task.id.lowercased()]
    }

    func agent(forKey key: String) -> SavedWorkspace.Agent? {
        if newAgentDraft?.task.id.lowercased() == key.lowercased() { return newAgentDraft?.profile }
        return agents[key.lowercased()]
    }

    func setAgent(_ agent: SavedWorkspace.Agent, for task: AgentTask) {
        if newAgentDraft?.task.id == task.id {
            newAgentDraft?.profile = agent
            return
        }
        agents[(task.runtimeThreadID ?? task.id).lowercased()] = agent
        onChange?()
    }

    func setAgent(_ agent: SavedWorkspace.Agent, forKey key: String) {
        if newAgentDraft?.task.id.lowercased() == key.lowercased() {
            newAgentDraft?.profile = agent
            return
        }
        agents[key.lowercased()] = agent
        onChange?()
    }

    func removeAgentProfiles(forKeys keys: [String]) {
        var removed = false
        for key in keys {
            if agents.removeValue(forKey: key.lowercased()) != nil { removed = true }
        }
        if removed { onChange?() }
    }

    func markAgentsDeleted(_ ids: [String]) {
        let normalized = ids.map { $0.lowercased() }.filter { !$0.isEmpty }
        guard !normalized.isEmpty else { return }
        deletedAgentIDs.formUnion(normalized)
        agentRailOrder.removeAll { deletedAgentIDs.contains($0.lowercased()) }
        for id in normalized {
            recentlyClosed.removeAll { record in
                if case .agent(let closedID) = record.content { return closedID.lowercased() == id }
                return false
            }
        }
        onChange?()
    }

    /// Repair the tab reference if the process exited between saving a thread binding and saving preferences.
    func restoreBinding(draft: String, thread: String) {
        guard draft != thread else { return }
        if let i = agentRailOrder.firstIndex(of: draft) { agentRailOrder[i] = thread }
        if let index = order.firstIndex(of: .agent(draft)) { order[index] = .agent(thread) }
        replaceSpaceReference(.agent(draft), with: .agent(thread))
        if selectedTaskID == draft { selectedTaskID = thread }
        if saved?.selectedAgent == draft { saved?.selectedAgent = thread }
        saved?.drafts.removeValue(forKey: draft)
        bindAgent(draft: draft, thread: thread)
    }

    func bindAgent(draft: String, thread: String) {
        guard draft.lowercased() != thread.lowercased(), let agent = agents.removeValue(forKey: draft.lowercased()) else { return }
        agents[thread.lowercased()] = agent
    }

    func startConversation(after task: AgentTask, newID: String) {
        guard let index = order.firstIndex(of: .agent(task.id)) else { return }
        let previous = task.runtimeThreadID ?? task.id
        var agent = self.agent(for: task) ?? .init(name: task.title)
        agent.history.insert(.init(id: previous, title: task.title), at: 0)
        agents.removeValue(forKey: previous.lowercased())
        agents.removeValue(forKey: task.id.lowercased())
        agents[newID.lowercased()] = agent
        order[index] = .agent(newID)
        if let i = agentRailOrder.firstIndex(of: task.id) { agentRailOrder[i] = newID }
        replaceSpaceReference(.agent(task.id), with: .agent(newID))
        // AppState publishes selection and saves the complete replacement together.
    }

    func close(_ tab: WorkspaceTabID) {
        guard let index = order.firstIndex(of: tab) else { return }
        register(tab, in: 0)
        if index < pinnedCount { pinnedCount -= 1 }
        order.remove(at: index)
        onChange?()
    }

    func move(_ tab: WorkspaceTabID, to target: WorkspaceTabID) {
        guard tab != target, let from = order.firstIndex(of: tab), let to = order.firstIndex(of: target),
              (from < pinnedCount) == (to < pinnedCount) else { return }
        order.remove(at: from)
        order.insert(tab, at: to)
        if tab.kind == .agent, target.kind == .agent,
           let a = agentRailOrder.firstIndex(of: tab.id), let b = agentRailOrder.firstIndex(of: target.id) {
            agentRailOrder.remove(at: a)
            agentRailOrder.insert(tab.id, at: b)
        }
        onChange?()
    }

    /// Exchange only the two visible agent slots. Interleaved pages and tabs from
    /// other spaces retain their exact positions in the persisted window order.
    func exchangeAgentSlots(_ tab: WorkspaceTabID, _ neighbor: WorkspaceTabID) {
        guard tab.kind == .agent, neighbor.kind == .agent, tab != neighbor,
              let from = order.firstIndex(of: tab), let to = order.firstIndex(of: neighbor),
              (from < pinnedCount) == (to < pinnedCount) else { return }
        order.swapAt(from, to)
        if let a = agentRailOrder.firstIndex(of: tab.id), let b = agentRailOrder.firstIndex(of: neighbor.id) {
            agentRailOrder.swapAt(a, b)
        }
        onChange?()
    }

    /// On upgrade, open the current conversation and any still-running agents.
    /// An explicitly empty saved workspace stays empty on the next launch.
    func initialAgent(in tasks: [AgentTask]) -> String? {
        guard !tasks.isEmpty else { return nil }
        let ids = Set(tasks.map(\.id))
        var localForThread: [String: String] = [:]
        for task in tasks {
            localForThread[AgentTask.identityKey(task.id)] = task.id
            if let thread = task.runtimeThreadID { localForThread[AgentTask.identityKey(thread)] = task.id }
        }
        let hadOpenAgents = order.contains { $0.kind == .agent }
        if !agentRailOrder.isEmpty {
            var unique = Set<String>()
            let local = agentRailOrder.map { localForThread[AgentTask.identityKey($0)] ?? $0 }.filter { unique.insert($0).inserted }
            if local != agentRailOrder { agentRailOrder = local }
        }
        var seen = Set<WorkspaceTabID>()
        func restored(_ tab: WorkspaceTabID) -> WorkspaceTabID? {
            let local = tab.kind == .browser || ids.contains(tab.id)
                ? tab : localForThread[AgentTask.identityKey(tab.id)].map(WorkspaceTabID.agent)
            guard let local, seen.insert(local).inserted else { return nil }
            replaceSpaceReference(tab, with: local)
            return local
        }
        let pins = pinnedTabs.compactMap(restored)
        order = pins + order.dropFirst(pinnedCount).compactMap(restored)
        pinnedCount = pins.count
        if defaults != nil && (!spacesEnabled || spaces.count == 1) && (!hasSavedAgents || (hadOpenAgents && !order.contains { $0.kind == .agent })) {
            let seed = tasks.filter { $0.id == tasks.first?.id || $0.status == .running }
            order.insert(contentsOf: seed.map { .agent($0.id) }, at: pinnedCount)
        }
        if let selected = selectedTaskID ?? (saved?.windows == nil ? saved?.selectedAgent : nil) {
            let local = localForThread[AgentTask.identityKey(selected)] ?? selected
            if visibleOrder.contains(.agent(local)) { return local }
        }
        return visibleOrder.first { $0.kind == .agent }?.id
    }
}

extension AppState {
    var canChangeSpace: Bool {
        workspaceTabs.spacesEnabled && !isShuttingDown && !workspaceTabs.isClosed && !approvalGateBlocksInteraction &&
            presentedSheet == nil && !workspaceTabs.isAPIProvidersPresented && !transferringWorkspaceTabs
    }

    @discardableResult
    func createSpace(named raw: String) -> UUID? {
        guard canChangeSpace, let name = validSpaceName(raw, excluding: nil) else { return nil }
        let space = WorkspaceSpace(name: name)
        workspaceTabs.spaces.append(space)
        selectSpace(space.id)
        return space.id
    }

    func validSpaceName(_ raw: String, excluding: UUID?) -> String? {
        let name = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, name.count <= 48, !name.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains),
              !workspaceTabs.spaces.contains(where: { $0.id != excluding && $0.name.localizedCaseInsensitiveCompare(name) == .orderedSame })
        else { return nil }
        return name
    }

    func renameSpace(_ id: UUID, to raw: String) {
        guard canChangeSpace, let i = workspaceTabs.spaces.firstIndex(where: { $0.id == id }),
              let name = validSpaceName(raw, excluding: id) else { return }
        workspaceTabs.spaces[i].name = name
        saveWorkspace()
    }

    func selectAdjacentSpace(_ delta: Int) {
        let w = workspaceTabs
        guard delta == -1 || delta == 1, w.spaces.count > 1 else { return }
        let index = w.activeIndex + delta
        if w.spaces.indices.contains(index) { selectSpace(w.spaces[index].id) }
    }

    func selectSpace(_ id: UUID) {
        let w = workspaceTabs
        guard canChangeSpace, let index = w.spaces.firstIndex(where: { $0.id == id }), index != w.activeIndex else { return }
        transferringWorkspaceTabs = true
        defer { transferringWorkspaceTabs = false; saveWorkspace() }
        w.rememberSpace()
        w.activeIndex = index
        let space = w.activeSpace
        let visible = w.visibleOrder
        let agent = space.agent.flatMap { visible.contains(.agent($0)) ? $0 : nil } ?? visible.first { $0.kind == .agent }?.id
        let page = space.page.flatMap { visible.contains(.browser($0)) ? $0 : nil }
            ?? visible.first { $0.kind == .browser }.flatMap { UUID(uuidString: $0.id) }
        w.launcherChat = nil
        w.requestedBrowserAddress = nil
        w.isReviewPresented = false
        updateSelectedConversation(agent, acknowledging: false)
        w.selectedPage = page
        w.browserIsPrimary = mixesBrowserTabsInSidebar && page != nil && (space.primary || agent == nil)
        w.browserSidePaneOpen = workspaceLayout.allowsBrowserSidePane && space.sidePane
        w.newAgentDraft = w.draftsBySpace.removeValue(forKey: id)
        w.showsNewAgent = w.presentingDraftSpaces.remove(id) != nil && w.newAgentDraft != nil
        if let tab = displayedBrowserTab { browserSession.selectTab(tab.id, notifyWorkspace: false) }
    }

    func moveTab(_ tab: WorkspaceTabID, toSpace id: UUID) {
        let w = workspaceTabs
        guard canChangeSpace, let i = w.spaces.firstIndex(where: { $0.id == id }), i != w.activeIndex else { return }
        if !w.order.contains(tab), tab.kind == .agent, w.activeIndex == 0, workspaceWindows.owner(of: tab) == nil,
           tasks.contains(where: { $0.id == tab.id }) {
            w.open(tab)
        }
        guard w.visibleOrder.contains(tab) else { return }
        transferringWorkspaceTabs = true
        defer { transferringWorkspaceTabs = false; saveWorkspace() }
        if tab.kind == .browser && !w.order.contains(where: { w.spaceIndex(for: $0) == i }) {
            w.spaces[i].sidePane = workspaceLayout.allowsBrowserSidePane && !mixesBrowserTabsInSidebar
        }
        w.register(tab, in: i)
        if tab.kind == .agent, w.selectedTaskID == tab.id {
            updateSelectedConversation(w.visibleOrder.first { $0.kind == .agent }?.id, acknowledging: false)
        }
        if tab.kind == .browser, w.selectedPage?.uuidString == tab.id {
            w.selectedPage = w.visibleOrder.first { $0.kind == .browser }.flatMap { UUID(uuidString: $0.id) }
            if let next = displayedBrowserTab { browserSession.selectTab(next.id, notifyWorkspace: false) }
            else { w.browserIsPrimary = false; w.browserSidePaneOpen = false }
        }
    }

    func removeEmptySpace(_ id: UUID) {
        let w = workspaceTabs
        guard canChangeSpace, w.activeSpace.id == id, w.activeIndex > 0, w.visibleOrder.isEmpty,
              w.newAgentDraft == nil else { return }
        let i = w.activeIndex
        selectSpace(w.spaces[i-1].id)
        w.spaces.remove(at: i)
        w.draftsBySpace[id] = nil
        w.presentingDraftSpaces.remove(id)
        saveWorkspace()
    }

    var primaryBrowserID: UUID? {
        let browserOnly = !workspaceLayout.allowsBrowserSidePane && workspaceTabs.isBrowserExpanded
        return workspaceTabs.showsPrimaryBrowser || browserOnly ? displayedBrowserTab?.workspaceID : nil
    }

    var openWorkspaceTabs: [WorkspaceTabID] {
        let agents = Set(tasks.map(\.id))
        let restoring = waitingForWorkspaceHistory
        if !mixesBrowserTabsInSidebar {
            return workspaceTabs.visibleOrder.filter { $0.kind == .agent && (restoring || agents.contains($0.id)) }
        }
        let browsers = Set(browserSession.workspaceBrowserTabs.map { $0.workspaceID.uuidString })
        return workspaceTabs.visibleOrder.filter { $0.kind == .agent ? (restoring || agents.contains($0.id)) : browsers.contains($0.id) }
    }

    enum TabDirection: Int { case previous = -1, next = 1 }

    var selectedWorkspaceTab: WorkspaceTabID? {
        guard !workspaceTabs.showsNewAgent else { return nil }
        return primaryBrowserID.map(WorkspaceTabID.browser) ?? selectedTaskID.map(WorkspaceTabID.agent)
    }

    /// Both sidebar layouts and the browser tab strip project the same saved order and pin boundary.
    var windowBrowserTabs: [EmbeddedBrowserTab] {
        let byID = Dictionary(uniqueKeysWithValues: browserSession.workspaceBrowserTabs.map { ($0.workspaceID.uuidString, $0) })
        return workspaceTabs.visibleOrder.compactMap { $0.kind == .browser ? byID[$0.id] : nil }
    }

    func setWorkspaceTabPinned(_ tab: WorkspaceTabID, pinned: Bool) {
        guard !workspaceTabs.isClosed, !approvalGateBlocksInteraction, presentedSheet == nil,
              workspaceTabs.order.contains(tab), workspaceTabs.pinnedTabs.contains(tab) != pinned else { return }
        if tab.kind == .agent && !mixesBrowserTabsInSidebar { return }
        if tab.kind == .browser {
            guard let page = browserSession.workspaceBrowserTabs.first(where: { .browser($0.workspaceID) == tab }) else { return }
            browserSession.setPopupPinned(page, pinned: pinned)
        }
        workspaceTabs.setPinned(tab, pinned: pinned)
    }

    func commandTab(inBrowserPane: Bool) -> WorkspaceTabID? {
        guard inBrowserPane else { return selectedWorkspaceTab }
        return displayedBrowserTab.map { .browser($0.workspaceID) }
    }

    func reloadableBrowserTabID(inBrowserPane: Bool) -> UUID? {
        guard shouldPresentBrowserPane, !approvalGateBlocksInteraction, presentedSheet == nil,
              inBrowserPane || primaryBrowserID != nil,
              let tab = displayedBrowserTab,
              tab.url != nil || tab.isChatGPTWorkspace, !tab.isLoading else { return nil }
        return tab.id
    }

    /// In the default agent-sidebar + browser-pane layout, tab-switching and reordering
    /// shortcuts (`Cmd+Shift+[`/`]`, `Cmd+Ctrl+Shift+[`/`]`, and `Cmd+1..9`) always target browser tabs.
    var tabNavigationTargetsBrowserPane: Bool { !mixesBrowserTabsInSidebar || workspaceTabs.isBrowserExpanded }

    func commandTabs(inBrowserPane: Bool) -> [WorkspaceTabID] {
        inBrowserPane ? windowBrowserTabs.map { .browser($0.workspaceID) } : openWorkspaceTabs
    }

    var openAgentTabs: [WorkspaceTabID] {
        let tabs = openWorkspaceTabs.filter { $0.kind == .agent }
        guard !mixesBrowserTabsInSidebar else { return tabs }
        let open = Set(tabs)
        return workspaceTabs.agentRailOrder.map(WorkspaceTabID.agent).filter(open.contains)
    }

    func performAgentTabShortcut(_ direction: TabDirection, moving: Bool) {
        guard !isShuttingDown, !workspaceTabs.isClosed, !approvalGateBlocksInteraction,
              presentedSheet == nil, !workspaceTabs.isAPIProvidersPresented else { return }
        let tabs = openAgentTabs
        guard !tabs.isEmpty else { return }
        let index = workspaceTabs.presentedTaskID.flatMap { tabs.firstIndex(of: .agent($0)) }
        if moving {
            guard let index else { return }
            let next = index + direction.rawValue
            if tabs.indices.contains(next) { workspaceTabs.exchangeAgentSlots(tabs[index], tabs[next]) }
        } else {
            let next = index.map { ($0 + direction.rawValue + tabs.count) % tabs.count }
                ?? (direction == .next ? 0 : tabs.count - 1)
            if tabs[next] != selectedWorkspaceTab || workspaceTabs.isBrowserExpanded {
                selectWorkspaceTab(tabs[next])
            }
        }
    }

    /// Moves the currently selected tab one slot backward (up/left) or forward (down/right),
    /// clamping at the section ends and preserving the pinned/unpinned boundary.
    @discardableResult
    func moveSelectedWorkspaceTab(_ direction: TabDirection, inBrowserPane: Bool = false) -> Bool {
        guard !workspaceTabs.isClosed, !approvalGateBlocksInteraction, presentedSheet == nil else { return false }
        let tabs = commandTabs(inBrowserPane: inBrowserPane)
        guard let current = commandTab(inBrowserPane: inBrowserPane),
              let index = tabs.firstIndex(of: current) else { return false }
        if inBrowserPane && !isBrowserPresented { isBrowserPresented = true }
        let targetIndex = index + direction.rawValue
        guard tabs.indices.contains(targetIndex) else { return false }
        let target = tabs[targetIndex]
        guard let from = workspaceTabs.order.firstIndex(of: current),
              let to = workspaceTabs.order.firstIndex(of: target),
              (from < workspaceTabs.pinnedCount) == (to < workspaceTabs.pinnedCount) else { return false }
        workspaceTabs.move(current, to: target)
        return true
    }

    func selectNumberedWorkspaceTab(_ number: Int, inBrowserPane: Bool = false) {
        let tabs = commandTabs(inBrowserPane: inBrowserPane)
        let target: WorkspaceTabID
        switch number {
        case 1...8 where number <= tabs.count: target = tabs[number - 1]
        case 9:
            guard let last = tabs.last else { return }
            target = last
        default: return
        }
        if target != commandTab(inBrowserPane: inBrowserPane) || (inBrowserPane && !isBrowserPresented) || target.kind == .browser {
            selectWorkspaceTab(target)
        }
    }

    func selectAdjacentWorkspaceTab(_ direction: TabDirection, inBrowserPane: Bool = false) {
        let tabs = commandTabs(inBrowserPane: inBrowserPane)
        guard let first = tabs.first, let last = tabs.last else { return }
        let current = commandTab(inBrowserPane: inBrowserPane)
        let target: WorkspaceTabID
        if let current, let index = tabs.firstIndex(of: current) {
            target = tabs[(index + direction.rawValue + tabs.count) % tabs.count]
        } else {
            target = direction == .next ? first : last
        }
        if target != current || (inBrowserPane && !isBrowserPresented) || target.kind == .browser {
            selectWorkspaceTab(target)
        }
    }

    func selectWorkspaceTab(_ tab: WorkspaceTabID, focusPage: Bool = true) {
        guard !approvalGateBlocksInteraction, presentedSheet == nil else { return }
        switch tab.kind {
        case .agent:
            guard tasks.contains(where: { $0.id == tab.id }) || (waitingForWorkspaceHistory && workspaceTabs.order.contains(tab)) else { return }
            selectTask(tab.id)
        case .browser:
            guard workspaceTabs.visibleOrder.contains(tab), let id = UUID(uuidString: tab.id),
                  let page = browserSession.workspaceBrowserTabs.first(where: { $0.workspaceID == id }) else { return }
            browserSession.selectTab(page.id, focusPage: focusPage)
            if workspaceTabs.isBrowserExpanded { return } // Keep the chat selection to restore on exit.
            if mixesBrowserTabsInSidebar {
                workspaceTabs.showsNewAgent = false
                savedChatSelection = nil
                workspaceTabs.browserIsPrimary = true
            } else { isBrowserPresented = true }
        }
    }

    func addressableBrowserPage(in window: WorkspaceTabs) -> UUID? {
        window.showsPrimaryBrowser || window.isBrowserExpanded || (workspaceLayout.allowsBrowserSidePane && window.browserSidePaneOpen) ? window.selectedPage : nil
    }

    /// Use ChatGPT's own add-account operation. Never replace another tab or
    /// manufacture an account switch by editing site storage.
    func addChatGPTBrowserAccount() {
        guard !workspaceTabs.isAPIProvidersPresented, browserSession.workspaceProfileID != nil else { return }
        if let workspaceID = newWorkspaceBrowserTab(url: ChatGPTBrowserSignIn.addAccount) {
            browserSession.beginChatGPTAccountGuide(workspaceID: workspaceID)
            workspaceTabs.requestedBrowserAddress = nil
        }
    }

    /// A human command is the only way to create this tab. Keep the current
    /// WebKit page (including any other signed-in account) intact.
    func openChatGPTWorkspace() {
        guard !workspaceTabs.isClosed, !approvalGateBlocksInteraction, presentedSheet == nil,
              !workspaceTabs.isAPIProvidersPresented else { return }
        do {
            let page = try browserSession.chatGPTWorkspaceTab(in: windowBrowserTabs)
            workspaceTabs.requestedBrowserAddress = nil
            selectWorkspaceTab(.browser(page.workspaceID))
            saveWorkspace()
        } catch {
            presentBrowserTabOpenError(error)
        }
    }

    /// Launch Services delivers links to the scene that should own the new human tab.
    func openExternalWebsite(_ url: URL, in window: WorkspaceTabs) {
        guard EmbeddedBrowserURLPolicy.acceptsExternalWebURL(url) else { return }
        workspaceWindows.withWindow(window) { _ = newWorkspaceBrowserTab(url: url) }
    }

    @discardableResult
    func newWorkspaceBrowserTab(url: URL = EmbeddedBrowserURLPolicy.newTabURL, besideChat: Bool = false,
                                fromAddressBar: Bool = false, choice: ChromeProfileLibrary.AddressChoice? = nil) -> UUID? {
        guard !workspaceTabs.isClosed, !approvalGateBlocksInteraction, presentedSheet == nil else { return nil }
        let tabs = workspaceTabs
        let alreadySplit = tabs.browserSidePaneOpen && !tabs.isBrowserExpanded && !tabs.showsPrimaryBrowser
        do {
            let id = try browserSession.createTab(url: url, fromAddressBar: fromAddressBar, choice: choice)
            guard let page = browserSession.humanTab(id: id) else { return nil }
            if besideChat && workspaceLayout.allowsBrowserSidePane {
                browserSession.selectTab(page.id)
                tabs.expandedBrowserRailCollapsed = nil
                tabs.browserIsPrimary = false
                if tabs.presentedTaskID == nil && savedChatSelection == nil {
                    if let agent = openWorkspaceTabs.first(where: { $0.kind == .agent }) { selectTask(agent.id) }
                    else {
                        presentNewAgent()
                        tabs.launcherChat = nil // Focus the address, not the new composer.
                    }
                }
                isBrowserPresented = true
                if !alreadySplit && !tabs.usesCompactPanes { tabs.requestedBalancedSplit = page.workspaceID }
                saveWorkspace()
            } else { selectWorkspaceTab(.browser(page.workspaceID), focusPage: false) }
            return page.workspaceID
        } catch {
            presentBrowserTabOpenError(error)
            return nil
        }
    }

    func closeWorkspaceTab(_ tab: WorkspaceTabID) {
        guard !workspaceTabs.isClosed, workspaceTabs.order.contains(tab), !approvalGateBlocksInteraction, presentedSheet == nil else { return }
        switch tab.kind {
        case .agent:
            guard openWorkspaceTabs.contains(tab) else { return }
            workspaceTabs.rememberClose(.agent(tab.id))
            removeWorkspaceTab(tab, wasSelected: primaryBrowserID == nil && selectedTaskID == tab.id)
        case .browser:
            if let page = browserSession.workspaceBrowserTabs.first(where: { $0.workspaceID.uuidString == tab.id }) {
                if let saved = browserSession.restorablePage(for: page, pinned: workspaceTabs.pinnedTabs.contains(tab)),
                   let index = browserSession.workspaceBrowserTabs.firstIndex(where: { $0.id == page.id }) {
                    workspaceTabs.rememberClose(.browser(saved, paneIndex: index))
                }
                browserSession.closeTab(page.id)
            }
        }
    }

    private var lastClosedTab: WorkspaceTabs.ClosedTab? {
        workspaceTabs.recentlyClosed.last { record in
            guard !workspaceTabs.spacesEnabled || record.spaceID == workspaceTabs.activeSpace.id else { return false }
            switch record.content {
            case .agent(let id): return mixesBrowserTabsInSidebar && tasks.contains { $0.id == id }
            case .browser: return true
            }
        }?.content
    }

    var canReopenClosedTab: Bool {
        !approvalGateBlocksInteraction && presentedSheet == nil && lastClosedTab != nil
    }

    func reopenClosedTab() {
        guard canReopenClosedTab, let closed = lastClosedTab else { return }
        if case .browser(let page, let index) = closed {
            do {
                try browserSession.reopenWorkspacePage(page, at: index)
            } catch {
                // Creation failures leave the close record available for retry.
                presentBrowserTabOpenError(error)
                return
            }
        }
        selectWorkspaceTab(closed.tab)
    }

    func removeWorkspaceTab(_ tab: WorkspaceTabID, wasSelected: Bool) {
        let order = mixesBrowserTabsInSidebar ? workspaceTabs.visibleOrder : openWorkspaceTabs
        let index = order.firstIndex(of: tab) ?? 0
        workspaceTabs.close(tab)
        let remaining = openWorkspaceTabs
        let next = wasSelected && !remaining.isEmpty ? remaining[min(index, remaining.count - 1)] : nil
        if wasSelected { workspaceTabs.browserIsPrimary = false }
        if let next, next.kind == .agent {
            // A page can close itself. The visible, focused chat acknowledges its own completion.
            updateSelectedConversation(next.id, acknowledging: false)
            return
        }
        if tab.kind == .agent, selectedTaskID == tab.id {
            // Closing a tab preserves the transcript and any running turn.
            updateSelectedConversation(remaining.first { $0.kind == .agent }?.id, acknowledging: false)
        }
        if let next { selectWorkspaceTab(next, focusPage: false) }
    }

    func presentBrowserTabOpenError(_ error: Error) {
        if workspaceLayout.allowsBrowserSidePane {
            isBrowserPresented = true  // This layout displays session errors inside the browser pane.
        } else {
            browserTabOpenError = error.localizedDescription
        }
    }

    func toggleBrowserExpansion() {
        guard workspaceLayout.allowsBrowserSidePane, !workspaceTabs.isClosed, presentedSheet == nil,
              !workspaceTabs.isAPIProvidersPresented, !approvalGateBlocksInteraction else { return }
        if workspaceTabs.isBrowserExpanded {
            revealChatPane()
        } else {
            workspaceTabs.expandedBrowserRailCollapsed = true
        }
    }

    func revealChatPane() {
        if workspaceTabs.usesCompactPanes { isBrowserPresented = false }
        else { workspaceTabs.expandedBrowserRailCollapsed = nil }
    }

    /// Change the panes, not the selected chat or page. In particular, don't
    /// reselect an agent: that would dismiss an unsent new-agent draft.
    func toggleAgentPane() {
        let tabs = workspaceTabs
        guard !isShuttingDown, !tabs.isClosed, tabs.presentedSheet == nil,
              !tabs.isAPIProvidersPresented, !approvalGateBlocksInteraction else { return }
        if tabs.isBrowserExpanded || primaryBrowserID != nil {
            revealChatPane()
            tabs.browserIsPrimary = false
            if !tabs.usesCompactPanes && displayedBrowserTab != nil && workspaceLayout.allowsBrowserSidePane { isBrowserPresented = true }
            if tabs.presentedTaskID == nil && savedChatSelection == nil {
                if let agent = openWorkspaceTabs.first(where: { $0.kind == .agent }) {
                    selectTask(agent.id)
                } else {
                    presentNewAgent()
                }
            }
            isTaskSidebarCollapsed = false
        } else if tabs.usesCompactPanes {
            isBrowserPresented = true
        } else if workspaceLayout.allowsBrowserSidePane || displayedBrowserTab != nil {
            // Keep the chat mounted behind the icon rail, including its editor.
            tabs.expandedBrowserRailCollapsed = true
        } else {
            // A tab-only workspace with no browser tab has no page to expand.
            isTaskSidebarCollapsed.toggle()
        }
    }

    func toggleWorkspaceBrowser() {
        guard workspaceLayout.allowsBrowserSidePane else { return }
        if workspaceTabs.isBrowserExpanded {
            workspaceTabs.browserIsPrimary = false
            isBrowserPresented = false
        } else if primaryBrowserID != nil {
            workspaceTabs.browserIsPrimary = false
            isBrowserPresented = selectedTaskID != nil
        } else {
            isBrowserPresented.toggle()
        }
    }
}
