import AutomationCore
import Foundation

struct ModelProviderSetup: Codable, Equatable, Sendable {
    let route: String
    let name: String
    let connected: Bool
    enum CheckStatus: String, Codable, Sendable { case checking, installRequired, signInRequired, settingUp, unavailable }
    var checkStatus: CheckStatus? = nil
    var detail: String? = nil

    static func checkStatus(for status: WebsiteModelSetupStatus) -> CheckStatus? {
        switch status {
        case .checking: .checking
        case .signInRequired: .signInRequired
        case .failed: .unavailable
        case .unchecked, .loaded: nil
        }
    }
}

struct WorkspaceBrowserSnapshot: Codable, Equatable, Sendable {
    let id: String
    let title: String
    let host: String?
    let favicon: Data?
    let isFaviconLoading: Bool
    let pinIsTemporary: Bool
    let canGoBack: Bool
    let canGoForward: Bool
    let canReload: Bool
    let isLoading: Bool
}

struct LauncherChat: Codable, Equatable, Sendable {
    var id = UUID()
    let taskID: String
    let unsentDraft: String?
}

struct WebUISnapshot: Codable, Equatable, Sendable {
    var revision: UInt64 = 0
    var sidebarRail = SidebarRailGeometry.compact
    let sidebarRailPaint: SidebarRailPaint?
    var trafficLightClearance: CGFloat = 0
    var isTaskSidebarPeeked = false
    var nativeSidebarControls = false
    var canViewConversation: Bool?
    var launcherChat: LauncherChat?
    var conversationFind: WorkspaceTabs.ConversationFind?
    let titlebarHeight: CGFloat?
    let allowsBrowserSidePane: Bool
    let mixesBrowserTabsInSidebar: Bool
    var draftHandoff: WorkspaceTabs.DraftHandoff?
    var sidebarDropTarget: Bool?
    let workspaceOrder: [WorkspaceTabID]
    let agentRailOrder: [String]?
    struct SpaceLabel: Codable, Equatable, Sendable { let id: UUID; let name: String }
    let workspaceSpaces: [SpaceLabel]
    let currentSpaceID: UUID?
    let workspacePinnedCount: Int
    let workspaceBrowsers: [WorkspaceBrowserSnapshot]
    let primaryBrowserID: String?
    let isBrowserExpanded: Bool
    let selectedTaskID: String?
    var selectedEntryID: String?
    let selectedAgentProfile: SavedWorkspace.Agent?
    let selectedMemory: AgentMemorySnapshot?
    let memoryNotice: String?
    let priorAgentConversationIDs: [String]
    let agentNames: [String: String]
    let canonicalAgentChatIDs: [String: String]
    let agentAvatars: [String: String]
    let canStartFresh: Bool
    let savedChats: [SavedChatSummary]
    let restoringAgents: [String: String]?
    let savedChatSelection: AppState.SavedChatSelection?
    let newAgentDraft: WebTaskSnapshot?
    var tasks: [WebTaskSnapshot]
    let pendingApprovalCount: Int
    let connection: WebConnectionSnapshot
    let permissions: WebPermissionSnapshot
    let appearance: String
    let browserAddressPlacement: BrowserAddressPlacement
    let browserTabLayout: String
    let browserRailBehavior: String
    let accessMode: String
    let defaultThinkingEffort: String?
    let defaultModel: String
    let modelOptions: [LocalModelOption]
    let selectedModelAvailableForNewPrompt: Bool
    let providerSetups: [ModelProviderSetup]
    let configuredAPIProviderNames: [String]?
    let websiteModelsRefreshing: Bool
    let canRefreshWebsiteModels: Bool
    let canDiscoverCLIModels: Bool
    let websiteModelsError: String?
    let codexCLIUsage: [CodexCLIUsage.Bucket]?
    let codexCLIUsageRefreshing: Bool?
    let showToolPayloads: Bool
    let isInspectorPresented: Bool
    let isTaskSidebarCollapsed: Bool
    let isBrowserPresented: Bool
    let isReviewPresented: Bool
    let review: AppReviewState?
    let chromeProfileImportStatus: String?
    let importingChromeProfile: Bool
    let isSettingsPresented: Bool
    let promptReceipts: [PromptReceipt]
    let dictation: VoiceDictationSnapshot
    let workspaceAccount: WorkspaceAccountSnapshot

    @MainActor
    init(state: AppState, titlebarHeight: CGFloat? = nil) {
        self.titlebarHeight = titlebarHeight
        allowsBrowserSidePane = state.workspaceLayout.allowsBrowserSidePane
        mixesBrowserTabsInSidebar = state.mixesBrowserTabsInSidebar
        sidebarRail = mixesBrowserTabsInSidebar ? .compact : .agents
        sidebarRailPaint = mixesBrowserTabsInSidebar ? nil : .system
        launcherChat = state.workspaceTabs.launcherChat
        conversationFind = state.workspaceTabs.conversationFind
        draftHandoff = state.workspaceTabs.draftHandoff
        sidebarDropTarget = state.workspaceTabs.isDropTarget ? true : nil
        workspaceOrder = state.openWorkspaceTabs
        let window = state.workspaceTabs
        workspaceSpaces = window.spacesEnabled ? window.spaces.map { SpaceLabel(id: $0.id, name: $0.name) } : []
        currentSpaceID = window.spacesEnabled ? window.activeSpace.id : nil
        // Filter presentation, never the canonical task list or its queues. Legacy saved chats
        // stay discoverable in Main; secondary spaces show only their own conversations.
        let includesLibrary = !window.spacesEnabled || window.activeIndex == 0
        let spaceAgents: Set<String> = window.spacesEnabled ? Set((includesLibrary ? window.spaces.dropFirst().flatMap(\.members) : Array(window.activeSpace.members))
            .filter { $0.kind == .agent }.map { $0.id.lowercased() }) : []
        func visibleAgent(_ id: String) -> Bool { !window.deletedAgentIDs.contains(id.lowercased()) && includesLibrary != spaceAgents.contains(id.lowercased()) }
        agentRailOrder = mixesBrowserTabsInSidebar ? nil : window.agentRailOrder.filter(visibleAgent)
        let open = Set(workspaceOrder)
        workspacePinnedCount = mixesBrowserTabsInSidebar ? state.workspaceTabs.pinnedTabs.filter(open.contains).count : 0
        workspaceBrowsers = mixesBrowserTabsInSidebar ? state.browserSession.workspaceBrowserTabs.filter { open.contains(.browser($0.workspaceID)) }.map {
            WorkspaceBrowserSnapshot(id: $0.workspaceID.uuidString, title: $0.title, host: $0.url?.host,
                                     favicon: $0.favicon, isFaviconLoading: $0.isFaviconLoading, pinIsTemporary: $0.pinIsTemporary,
                                     canGoBack: $0.canGoBack, canGoForward: $0.canGoForward,
                                     canReload: $0.url != nil || $0.isChatGPTWorkspace, isLoading: $0.isLoading)
        } : []
        primaryBrowserID = state.primaryBrowserID?.uuidString
        isBrowserExpanded = state.workspaceTabs.isBrowserExpanded
        selectedTaskID = state.selectedTaskID
        newAgentDraft = state.workspaceTabs.showsNewAgent ? state.workspaceTabs.newAgentDraft.map { WebTaskSnapshot($0.task, modelSelectable: state.canChangeModel(for: $0.task.id)) } : nil
        selectedEntryID = newAgentDraft == nil ? state.selectedEntryID : nil
        selectedAgentProfile = state.selectedTask.flatMap { state.workspaceTabs.agent(for: $0) }
        selectedMemory = state.selectedTask.map { state.memories(for: $0) }
        memoryNotice = state.memoryNotice.flatMap { $0.taskID == state.selectedTask?.id ? $0.text : nil }
        canStartFresh = state.selectedTask.map(state.canStartFresh) ?? false
        var names = state.workspaceTabs.agents.mapValues(\.name)
        var avatars: [String: String] = [:]
        for (key, profile) in state.workspaceTabs.agents {
            if let file = profile.avatarFile, let url = AgentAvatarStore.webURL(forFilename: file) {
                avatars[key] = url
            }
        }
        for task in state.tasks {
            if let agent = state.workspaceTabs.agent(for: task) {
                names[task.id] = agent.name
                if let file = agent.avatarFile, let url = AgentAvatarStore.webURL(forFilename: file) {
                    avatars[task.id] = url
                }
            }
        }
        if let draft = state.workspaceTabs.newAgentDraft, let profile = draft.profile {
            names[draft.task.id] = profile.name
            if let file = profile.avatarFile, let url = AgentAvatarStore.webURL(forFilename: file) {
                avatars[draft.task.id] = url
            }
        }
        let prior = Set(state.workspaceTabs.agents.values.flatMap { $0.history.map { $0.id.lowercased() } })
        let priorLocalIDs = state.tasks.compactMap { task in
            prior.contains((task.runtimeThreadID ?? task.id).lowercased()) ? task.id.lowercased() : nil
        }
        priorAgentConversationIDs = prior.union(priorLocalIDs).sorted()
        agentNames = names
        canonicalAgentChatIDs = state.remoteSyncCache.serverChatIDByLocalKey
        agentAvatars = avatars
        savedChats = state.savedChats.filter { visibleAgent($0.id) }
        // A window can paint its saved tabs before any backend has returned tasks.
        // Keep these references presentation-only: no fake tasks, prompts or read receipts.
        var pending: [String: String] = [:]
        if state.waitingForWorkspaceHistory {
            let loaded = Set(state.tasks.map(\.id))
            let cached = state.workspaceWindows.primary.saved?.openAgentTitles
            for tab in workspaceOrder where tab.kind == .agent && !loaded.contains(tab.id) {
                pending[tab.id] = names[tab.id.lowercased()] ?? cached?[tab.id] ?? "Saved agent"
            }
        }
        restoringAgents = pending.isEmpty ? nil : pending
        if state.savedChatSelection == nil, newAgentDraft == nil, let id = selectedTaskID, let title = pending[id] {
            var selection = AppState.SavedChatSelection(id: id, restoringTitle: title)
            if case .failed(let message) = state.connectionState { selection.error = message }
            savedChatSelection = selection
        } else {
            savedChatSelection = state.savedChatSelection
        }
        tasks = state.tasks.filter { visibleAgent($0.id) }.map { task in
            WebTaskSnapshot(
                task,
                includeEntries: task.id == state.selectedTaskID,
                includeToolPayloads: state.showToolPayloads,
                modelSelectable: state.canChangeModel(for: task.id),
                queuedPrompts: task.id == state.selectedTaskID ? state.queuedPromptsForDisplay(taskID: task.id) : [],
                queuePaused: state.pausedQueueTaskIDs.contains(task.id),
                queueRecovery: state.queueRecoveryPhase(for: task.id),
                queueReviewToken: state.queueReviewTokens[task.id],
                manualRestartTurnID: state.manualRestartTurnID(for: task.id),
                canStartQueuedTurn: state.canStartQueuedTurn(taskID: task.id),
                canSteer: state.canSteer(taskID: task.id),
                supportsImageSteering: state.supportsImageSteering(modelID: task.model),
                isBusy: state.isBusy(taskID: task.id),
                websiteSessionCleanupAvailable: state.canRetryWebsiteSessionCleanup(taskID: task.id),
                websiteSessionCleanupInProgress: state.websiteSessionCleanupTaskIDs.contains(task.id),
                websiteSessionCleanupOutcome: state.currentWebsiteSessionCleanupReceipt(taskID: task.id)?.outcome.rawValue,
                websiteSessionCleanupReceiptSaved: state.currentWebsiteSessionCleanupReceipt(taskID: task.id)?.receiptSaved,
                activeTurnStartedAt: state.activeTurnStartedAt(for: task.id),
                activeActivityGroupID: state.activeActivityGroupID(for: task.id),
                hasUnreadCompletion: state.hasUnreadCompletion(for: task.id),
                unreadCompletionID: state.unreadCompletionID(for: task.id)
            )
        }
        pendingApprovalCount = state.approvalGateBlocksInteraction
            ? Set(state.pendingApprovals.map(\.id)).union(state.resolvingApprovalIDs).count
            : 0
        connection = WebConnectionSnapshot(state.connectionState)
        permissions = WebPermissionSnapshot(state.automationPermissions)
        appearance = state.appearance.rawValue
        browserAddressPlacement = state.browserAddressPlacement
        browserTabLayout = state.usesVerticalBrowserTabs ? "vertical" : "horizontal"
        browserRailBehavior = state.keepsVerticalBrowserTabsExpanded ? "pinned" : "hover"
        accessMode = state.accessMode.rawValue
        defaultThinkingEffort = state.defaultThinkingEffort
        defaultModel = state.defaultModel
        modelOptions = state.modelOptions
        selectedModelAvailableForNewPrompt = LocalModelOption.availableForNewPrompt(
            state.selectedTask?.model ?? state.defaultModel,
            thinkingEffort: state.selectedTask.map(\.thinkingEffort) ?? state.defaultThinkingEffort, in: modelOptions)
        var setups = WebsiteModelCatalog.discoveryProviders.map { provider in
            ModelProviderSetup(route: "browser/" + provider, name: WebsiteModelCatalog.providerLabel(provider),
                connected: state.websiteModelChoices.contains { choice in choice.provider == provider }
                    || state.websiteModeChoices.contains { choice in choice.provider == provider },
                checkStatus: ModelProviderSetup.checkStatus(for: state.websiteModelSetupStatus(for: provider)))
        }
        if let id = state.alibabaPickerID {
            setups.append(ModelProviderSetup(route: "api/" + id, name: "Alibaba",
                connected: state.apiProviders.contains(where: \.isAlibabaModelStudioInference)))
        }
        setups.append(ModelProviderSetup(route: InstalledCodexCLI.route, name: "Codex CLI",
            connected: !state.installedCLIOptions.isEmpty, checkStatus: state.cliSetupCheckStatus(InstalledCodexCLI.route) ?? state.installedCLICheckStatus,
            detail: state.installedCLIError))
        setups += state.providerCLISetups
        providerSetups = setups
        configuredAPIProviderNames = state.apiProviders.map(\.name)
        websiteModelsRefreshing = state.websiteModelsRefreshing
        canRefreshWebsiteModels = state.canRefreshWebsiteModels
        canDiscoverCLIModels = state.canDiscoverCLIModels
        websiteModelsError = state.websiteModelsError
        let showsCodexCLIUsage = state.selectedTask.flatMap { InstalledCodexCLI.slug($0.model) } != nil
        codexCLIUsage = showsCodexCLIUsage ? state.codexCLIUsage : nil
        codexCLIUsageRefreshing = showsCodexCLIUsage ? state.codexCLIUsageRefreshing : nil
        showToolPayloads = state.showToolPayloads
        isInspectorPresented = state.isInspectorPresented
        isTaskSidebarCollapsed = state.isTaskSidebarCollapsed
        isBrowserPresented = state.isBrowserPresented
        isReviewPresented = state.isReviewPresented
        review = state.review
        chromeProfileImportStatus = state.chromeProfileImportStatus
        importingChromeProfile = state.importingChromeProfile
        isSettingsPresented = state.presentedSheet == .settings
        promptReceipts = state.promptReceipts
        dictation = state.voiceDictation.snapshot
        workspaceAccount = state.workspaceAccount.snapshot
    }
}

struct WebTaskSnapshot: Codable, Equatable, Sendable {
    let id: String
    let title: String
    let summary: String
    let status: String
    let statusTone: String
    let updatedAt: TimeInterval
    let workspace: String
    let artifactDirectory: String?
    let model: String
    let thinkingEffort: String?
    let hasBoundThread: Bool
    let modelSelectable: Bool
    let queuedPrompts: [QueuedPrompt]
    let queuePaused: Bool
    let queueRecovery: String?
    let queueReviewToken: String?
    let interruptedTurnID: String?
    let manualRestartTurnID: String?
    let canStartQueuedTurn: Bool
    let canSteer: Bool
    let supportsImageSteering: Bool
    let isBusy: Bool
    let websiteSessionCleanupAvailable: Bool
    let websiteSessionCleanupInProgress: Bool
    let websiteSessionCleanupOutcome: String?
    let websiteSessionCleanupReceiptSaved: Bool?
    let activeTurnStartedAt: TimeInterval?
    let activeActivityGroupID: String?
    let hasUnreadCompletion: Bool
    let unreadCompletionID: String?
    let branch: String?
    var entries: [WebEntrySnapshot]

    init(
        _ task: AgentTask,
        includeEntries: Bool = true,
        includeToolPayloads: Bool = true,
        modelSelectable: Bool = true,
        queuedPrompts: [QueuedPrompt] = [],
        queuePaused: Bool = false,
        queueRecovery: String? = nil,
        queueReviewToken: String? = nil,
        manualRestartTurnID: String? = nil,
        canStartQueuedTurn: Bool = false,
        canSteer: Bool = false,
        supportsImageSteering: Bool = false,
        isBusy: Bool = false,
        websiteSessionCleanupAvailable: Bool = false,
        websiteSessionCleanupInProgress: Bool = false,
        websiteSessionCleanupOutcome: String? = nil,
        websiteSessionCleanupReceiptSaved: Bool? = nil,
        activeTurnStartedAt: TimeInterval? = nil,
        activeActivityGroupID: String? = nil,
        hasUnreadCompletion: Bool = false,
        unreadCompletionID: String? = nil
    ) {
        id = task.id
        title = task.title
        summary = task.summary
        status = task.status.label
        statusTone = task.status.webTone
        updatedAt = task.updatedAt.timeIntervalSince1970
        workspace = task.workspace
        artifactDirectory = task.artifactDirectory
        model = task.model
        thinkingEffort = task.thinkingEffort
        hasBoundThread = task.runtimeThreadID != nil
        self.modelSelectable = modelSelectable
        self.queuedPrompts = queuedPrompts
        self.queuePaused = queuePaused
        self.queueRecovery = queueRecovery
        self.queueReviewToken = queueReviewToken
        self.interruptedTurnID = task.restartInterruptedTurnID
        self.manualRestartTurnID = manualRestartTurnID
        self.canStartQueuedTurn = canStartQueuedTurn
        self.canSteer = canSteer
        self.supportsImageSteering = supportsImageSteering
        self.isBusy = isBusy
        self.websiteSessionCleanupAvailable = websiteSessionCleanupAvailable
        self.websiteSessionCleanupInProgress = websiteSessionCleanupInProgress
        self.websiteSessionCleanupOutcome = websiteSessionCleanupOutcome
        self.websiteSessionCleanupReceiptSaved = websiteSessionCleanupReceiptSaved
        self.activeTurnStartedAt = activeTurnStartedAt
        self.activeActivityGroupID = activeActivityGroupID
        self.hasUnreadCompletion = hasUnreadCompletion
        self.unreadCompletionID = hasUnreadCompletion ? unreadCompletionID : nil
        branch = task.branch
        entries = includeEntries
            ? task.entries.map { WebEntrySnapshot($0, includeToolPayload: includeToolPayloads) }
            : []
    }

    private enum CodingKeys: String, CodingKey {
        case id, title, summary, status, statusTone, updatedAt, workspace, artifactDirectory, model, thinkingEffort, modelSelectable, hasBoundThread
        case queuedPrompts, queuePaused, canStartQueuedTurn, canSteer, isBusy, websiteSessionCleanupAvailable
        case supportsImageSteering
        case interruptedTurnID, manualRestartTurnID
        case queueRecovery, queueReviewToken
        case websiteSessionCleanupInProgress, websiteSessionCleanupOutcome, websiteSessionCleanupReceiptSaved
        case activeTurnStartedAt, activeActivityGroupID, hasUnreadCompletion, unreadCompletionID, branch, entries
    }

    init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        id = try values.decode(String.self, forKey: .id)
        title = try values.decode(String.self, forKey: .title)
        summary = try values.decode(String.self, forKey: .summary)
        status = try values.decode(String.self, forKey: .status)
        statusTone = try values.decode(String.self, forKey: .statusTone)
        updatedAt = try values.decode(TimeInterval.self, forKey: .updatedAt)
        workspace = try values.decode(String.self, forKey: .workspace)
        artifactDirectory = try values.decodeIfPresent(String.self, forKey: .artifactDirectory)
        model = try values.decode(String.self, forKey: .model)
        thinkingEffort = try values.decodeIfPresent(String.self, forKey: .thinkingEffort)
        hasBoundThread = try values.decodeIfPresent(Bool.self, forKey: .hasBoundThread) ?? false
        modelSelectable = try values.decode(Bool.self, forKey: .modelSelectable)
        queuedPrompts = try values.decode([QueuedPrompt].self, forKey: .queuedPrompts)
        queuePaused = try values.decode(Bool.self, forKey: .queuePaused)
        queueRecovery = try values.decodeIfPresent(String.self, forKey: .queueRecovery)
        queueReviewToken = try values.decodeIfPresent(String.self, forKey: .queueReviewToken)
        interruptedTurnID = try values.decodeIfPresent(String.self, forKey: .interruptedTurnID)
        manualRestartTurnID = try values.decodeIfPresent(String.self, forKey: .manualRestartTurnID)
        canStartQueuedTurn = try values.decodeIfPresent(Bool.self, forKey: .canStartQueuedTurn) ?? false
        canSteer = try values.decode(Bool.self, forKey: .canSteer)
        supportsImageSteering = try values.decodeIfPresent(Bool.self, forKey: .supportsImageSteering) ?? false
        isBusy = try values.decode(Bool.self, forKey: .isBusy)
        websiteSessionCleanupAvailable = try values.decode(Bool.self, forKey: .websiteSessionCleanupAvailable)
        websiteSessionCleanupInProgress = try values.decode(Bool.self, forKey: .websiteSessionCleanupInProgress)
        websiteSessionCleanupOutcome = try values.decodeIfPresent(String.self, forKey: .websiteSessionCleanupOutcome)
        websiteSessionCleanupReceiptSaved = try values.decodeIfPresent(Bool.self, forKey: .websiteSessionCleanupReceiptSaved)
        activeTurnStartedAt = try values.decodeIfPresent(TimeInterval.self, forKey: .activeTurnStartedAt)
        activeActivityGroupID = try values.decodeIfPresent(String.self, forKey: .activeActivityGroupID)
        hasUnreadCompletion = try values.decodeIfPresent(Bool.self, forKey: .hasUnreadCompletion) ?? false
        let completionID = try values.decodeIfPresent(String.self, forKey: .unreadCompletionID)
        unreadCompletionID = hasUnreadCompletion ? completionID : nil
        branch = try values.decodeIfPresent(String.self, forKey: .branch)
        entries = try values.decode([WebEntrySnapshot].self, forKey: .entries)
    }
}

struct WebEntryImageSnapshot: Codable, Equatable, Sendable {
    let id: String
    let url: String
    let mimeType: String
    let filename: String?
}

struct WebEntrySnapshot: Codable, Equatable, Sendable {
    let id: String
    let kind: String
    let title: String
    var body: String
    let timestamp: TimeInterval
    let workedForSeconds: TimeInterval?
    let isStreaming: Bool
    let activityGroupID: String?
    let assistantPhase: String?
    let tool: WebToolSnapshot?
    let fileChanges: [AgentFileChange]?
    let turnID: String?
    let images: [WebEntryImageSnapshot]?

    init(_ entry: TimelineEntry, includeToolPayload: Bool = true) {
        id = entry.id
        kind = entry.kind.rawValue
        title = entry.title
        body = entry.body
        timestamp = entry.timestamp.timeIntervalSince1970
        workedForSeconds = entry.workedForSeconds
        isStreaming = entry.isStreaming
        activityGroupID = entry.activityGroupID
        assistantPhase = entry.kind == .assistant ? TimelineEntry.validAssistantPhase(entry.assistantPhase) : nil
        tool = entry.toolEvent.map { WebToolSnapshot($0, includePayload: includeToolPayload) }
        fileChanges = entry.fileChanges
        turnID = entry.turnID
        let mappedImages: [WebEntryImageSnapshot] = (entry.images ?? []).compactMap { img in
            guard let url = ChatImageStore.webURL(forFilename: img.filename) else { return nil }
            return WebEntryImageSnapshot(id: img.id, url: url, mimeType: img.mimeType, filename: img.originalName)
        }
        images = mappedImages.isEmpty ? nil : mappedImages
    }
}

struct WebToolSnapshot: Codable, Equatable, Sendable {
    let name: String
    let summary: String
    let status: String
    let tone: String
    let input: String
    let output: String?
    let duration: TimeInterval?

    init(_ tool: ToolEvent, includePayload: Bool = true) {
        name = tool.name
        summary = tool.summary
        status = tool.status.label
        tone = tool.status.webTone
        input = includePayload ? tool.input : ""
        output = includePayload ? tool.output : nil
        duration = tool.duration
    }
}

struct WebConnectionSnapshot: Codable, Equatable, Sendable {
    let state: String
    let label: String
    let tone: String

    init(_ connection: RuntimeConnectionState) {
        label = connection.label
        switch connection {
        case .disconnected:
            state = "disconnected"
            tone = "orange"
        case .connecting:
            state = "connecting"
            tone = "blue"
        case .connected:
            state = "connected"
            tone = "green"
        case .failed:
            state = "failed"
            tone = "red"
        }
    }
}

struct WebPermissionSnapshot: Codable, Equatable, Sendable {
    let accessibility: String
    let screenRecording: String

    init(_ permissions: AutomationPermissionSnapshot) {
        accessibility = permissions.accessibility.webLabel
        screenRecording = permissions.screenRecording.webLabel
    }
}

private extension TaskStatus {
    var webTone: String {
        switch self {
        case .running: "blue"
        case .waiting: "orange"
        case .failed: "red"
        case .completed: "green"
        case .draft: "neutral"
        }
    }
}

private extension ToolRunStatus {
    var webTone: String {
        switch self {
        case .running: "blue"
        case .succeeded: "green"
        case .needsApproval: "orange"
        case .failed: "red"
        }
    }
}

private extension PermissionGrant {
    var webLabel: String {
        switch self {
        case .granted: "Granted"
        case .notGranted: "Not granted"
        }
    }
}

/// Incremental diff between two consecutive `WebUISnapshot`s when only the selected task's
/// metadata or trailing entries changed (tool calls, reasoning steps, turn status changes).
/// Avoids re-encoding and XPC-bridging hundreds of unchanged historical entries on every event.
struct WebSnapshotPatch: Codable, Equatable, Sendable {
    let baseRevision: UInt64
    let revision: UInt64
    let selectedEntryID: String?
    let nativeSidebarControls: Bool
    let taskIndex: Int
    let taskID: String
    let taskWithoutEntries: WebTaskSnapshot
    let prefixCount: Int
    let tailEntries: [WebEntrySnapshot]

    static func make(from previous: WebUISnapshot, to current: WebUISnapshot) -> WebSnapshotPatch? {
        guard previous.revision > 0, current.revision > previous.revision,
              previous.selectedTaskID == current.selectedTaskID,
              let selectedID = current.selectedTaskID,
              previous.tasks.count == current.tasks.count,
              let idx = current.tasks.firstIndex(where: { $0.id == selectedID }),
              previous.tasks[idx].id == selectedID else { return nil }

        let prevEntries = previous.tasks[idx].entries
        let nextEntries = current.tasks[idx].entries
        let limit = min(prevEntries.count, nextEntries.count)
        var prefixCount = 0
        while prefixCount < limit && prevEntries[prefixCount] == nextEntries[prefixCount] {
            prefixCount &+= 1
        }
        guard prefixCount >= 4 else { return nil }

        // Mathematically verify no other top-level field or non-selected task changed.
        var prevNormalized = previous
        var nextNormalized = current
        prevNormalized.revision = 0
        nextNormalized.revision = 0
        prevNormalized.selectedEntryID = nil
        nextNormalized.selectedEntryID = nil
        prevNormalized.nativeSidebarControls = false
        nextNormalized.nativeSidebarControls = false
        prevNormalized.tasks[idx].entries = []
        nextNormalized.tasks[idx] = prevNormalized.tasks[idx]
        guard prevNormalized == nextNormalized else { return nil }

        var taskMeta = current.tasks[idx]
        taskMeta.entries = []
        let tail = prefixCount < nextEntries.count ? Array(nextEntries[prefixCount...]) : []
        return WebSnapshotPatch(
            baseRevision: previous.revision,
            revision: current.revision,
            selectedEntryID: current.selectedEntryID,
            nativeSidebarControls: current.nativeSidebarControls,
            taskIndex: idx,
            taskID: selectedID,
            taskWithoutEntries: taskMeta,
            prefixCount: prefixCount,
            tailEntries: tail
        )
    }
}
