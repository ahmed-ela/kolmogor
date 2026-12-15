import AutomationCore
import Combine
import CryptoKit
import Foundation
import Observation
import OSLog

enum WebsiteModelSetupStatus: Equatable {
    case unchecked, checking
    case loaded(Int)
    case signInRequired(String)
    case failed(String)

    var isLoaded: Bool {
        if case .loaded = self { return true }
        return false
    }
}

private struct ActiveTurnTiming {
    let userEntryID: TimelineEntry.ID
    let accessMode: AccessMode
    let requestDigest: String
    let startedAt: Date
}

struct RemoteActiveTurnTiming: Equatable, Sendable {
    let userEntryID: TimelineEntry.ID
    let startedAt: Date
    var agentID: String? = nil
    var chatID: String? = nil
    var requestID: String? = nil
    var source: String? = nil
}

@MainActor
@Observable
final class AppState {
    var conversationRuntime: (any AgentRuntimeClient)? { runtime }
    @ObservationIgnored private let runtime: (any AgentRuntimeClient)?
    @ObservationIgnored private var runtimeShutdown: Task<RuntimeShutdownReport, Never>?
    @ObservationIgnored private var runtimeEventConsumer: Task<Void, Never>?
    @ObservationIgnored private(set) var isShuttingDown = false
    @ObservationIgnored private var taskSnapshotRevision: UInt64 = 0
    private var taskSelectionRevision: UInt64 {
        get { workspaceTabs.selectionRevision }
        set { workspaceTabs.selectionRevision = newValue }
    }
    @ObservationIgnored private let permissionClient: any AutomationPermissionClient
    @ObservationIgnored private let preferences: UserDefaults
    private static let runtimeOriginsKey = "Computa.RuntimeHandoffOrigins.v1"
    @ObservationIgnored private(set) var runtimeHandoffOrigins: [String: RuntimeHandoffOrigin]

    func rememberRuntimeHandoff(_ origin: RuntimeHandoffOrigin, threadID: String) {
        let key = threadID.lowercased()
        guard runtimeHandoffOrigins[key] != origin else { return }
        runtimeHandoffOrigins[key] = origin
        if let data = try? JSONEncoder().encode(runtimeHandoffOrigins) {
            preferences.set(data, forKey: Self.runtimeOriginsKey)
        }
    }

    @ObservationIgnored private let unreadCompletionStore: ChatUnreadCompletionStore?
    @ObservationIgnored private var unreadCompletionStoreLoaded = true
    private var unreadCompletions: [String: ChatUnreadCompletionStore.Record] = [:]
    private(set) var unreadCompletionPersistenceFailed = false
    private static let unreadLog = Logger(subsystem: "com.ahmedelamin.LocalCodex", category: "ChatReadState")
    private static let restartLog = Logger(subsystem: "com.ahmedelamin.LocalCodex", category: "AgentRestart")
    @ObservationIgnored private let queuedPromptStore: QueuedPromptStore?
    @ObservationIgnored private let queueSyncTransport: (any WorkspaceQueueSyncTransport)?
    @ObservationIgnored let agentSyncTransport: (any RemoteAgentSyncTransport)?
    @ObservationIgnored let syncedAgentLocalStore: SyncedAgentLocalStore?
    @ObservationIgnored var remoteSyncCache = SyncedAgentLocalStore.Snapshot()
    @ObservationIgnored var isApplyingRemoteSync = false
    @ObservationIgnored var remoteSyncStream: (any RemoteAgentEventConnection)?
    @ObservationIgnored var remoteSyncLifecycleTask: Task<Void, Never>?
    @ObservationIgnored var remoteReconcileTask: Task<Void, Never>?
    @ObservationIgnored var remoteSyncReconnectTask: Task<Void, Never>?
    @ObservationIgnored var remoteSyncReconnectAttempt = 0
    @ObservationIgnored var remoteSyncOutboundTasks: [String: Task<Void, Never>] = [:]
    @ObservationIgnored var syncedRemoteProfileAgentIDs: Set<String> = []
    @ObservationIgnored var activeMirroredTurns: [AgentTask.ID: ActiveMirroredTurn] = [:]
    @ObservationIgnored var pendingRemoteModelByTask: [AgentTask.ID: String] = [:]
    @ObservationIgnored var remoteMirrorHeartbeatInterval: Duration = .seconds(45)
    @ObservationIgnored var remoteSyncNeedsContextHandoff: Set<AgentTask.ID> = []
    @ObservationIgnored var remoteSyncedTaskIDs: Set<AgentTask.ID> = []
    @ObservationIgnored private var queuedPromptStoreLoaded = true
    @ObservationIgnored private var persistedQueueRecords: [String: QueuedPromptStore.TaskQueue] = [:]
    @ObservationIgnored private var restoredUnpausedQueueKeys: Set<String> = []
    // Independent of the paused preference: a recovered turn owns execution
    // until its terminal event. Neither a stale bridge action nor Send Now may
    // dispatch (or steer) a follow-up while this fence is held.
    private(set) var continuingTaskIDs: Set<String> = []
    private(set) var checkingRestartQueues = false
    // The launch snapshot is independent of edits while history loads. An edit
    // may revoke automatic queue rearming, but cannot release the review fence.
    @ObservationIgnored private var startupQueueKeys: [String: Bool] = [:]
    private(set) var queueReviewTokens: [String: String] = [:]

    func queueRecoveryPhase(for id: String) -> String? {
        if checkingRestartQueues || waitingForWorkspaceHistory, let key = canonicalQueueKey(for: id),
           startupQueueKeys[key] != nil { return "checking" }
        if continuingTaskIDs.contains(id) { return "continuing" }
        if queueReviewTokens[id] != nil { return "review" }
        return nil
    }

    /// Reviewing does not deliver anything. It only restores the ordinary,
    /// explicitly paused queue controls, for this exact recovery generation.
    func leaveInterruptedQueuePaused(taskID: String, token: String) {
        guard queueReviewTokens[taskID] == token, !isBusy(taskID: taskID), !checkingRestartQueues,
              !isShuttingDown, let index = tasks.firstIndex(where: { $0.id == taskID }) else { return }
        queueReviewTokens.removeValue(forKey: taskID)
        manualRestartCandidates.removeValue(forKey: taskID)
        tasks[index].restartInterruptedTurnID = nil
        pauseQueue(taskID: taskID)
    }
    // Only cold, backend-confirmed interrupted turns can offer manual continuation.
    // Keep the UI snapshot separate: local delivery notices aren't execution evidence.
    private struct RestartCandidate {
        let snapshot: AgentTask
        let evidence: AgentTask
    }
    private var manualRestartCandidates: [String: RestartCandidate] = [:]
    @ObservationIgnored private var queueSyncTasks: [String: Task<Void, Never>] = [:]
    @ObservationIgnored private var startupQueueSyncTask: Task<Void, Never>?
    private(set) var queuedPromptPersistenceFailed = false
    private static let queueLog = Logger(subsystem: "com.ahmedelamin.LocalCodex", category: "ChatQueueState")
    let voiceDictation: VoiceDictationController
    let workspaceAccount: WorkspaceAccountController
    @ObservationIgnored let cookieMaintenanceOnlyLaunch: Bool
    @ObservationIgnored private let cookieMaintenanceRunner: @MainActor (EmbeddedBrowserSession) async -> Void
    @ObservationIgnored private var embeddedModelTransport: EmbeddedWebModelTransport?
    @ObservationIgnored private let websiteModelDiscovery: (@MainActor (String) async throws -> [WebsiteModelChoice])?
    @ObservationIgnored private let websiteModeDiscovery: (@MainActor (String) async throws -> [WebsiteModeChoice])?
    @ObservationIgnored private var websiteModelRefreshTask: Task<Void, Never>?
    @ObservationIgnored private var websiteModelRefreshGeneration: UUID?
    private struct ProviderSignInRecovery {
        let candidate: EmbeddedBrowserSession.ProviderSignInRecoveryCandidate
        let gate: EmbeddedWebModelTransport.SignInRecoveryGate
    }
    private struct WebsiteModelRefreshIntent {
        let provider: String
        let retryBlocked: Bool
        let candidate: EmbeddedBrowserSession.HumanVerificationRecoveryCandidate?
        let signInRecovery: ProviderSignInRecovery?
        init(provider: String, retryBlocked: Bool,
             candidate: EmbeddedBrowserSession.HumanVerificationRecoveryCandidate?,
             signInRecovery: ProviderSignInRecovery? = nil) {
            self.provider = provider; self.retryBlocked = retryBlocked
            self.candidate = candidate; self.signInRecovery = signInRecovery
        }
    }
    @ObservationIgnored private var pendingProviderSignInRecovery: ProviderSignInRecovery?
    @ObservationIgnored private var providerSignInRecoveryIdleObservation: UUID?
    private var websiteModelRefreshIntents: [WebsiteModelRefreshIntent] = []
    private(set) var installedCLIOptions: [LocalModelOption] = []
    private(set) var installedCLICheckStatus: ModelProviderSetup.CheckStatus?
    private(set) var installedCLIError: String?
    private var codexCLIUsageReport = CodexCLIUsage.Report()
    var codexCLIUsage: [CodexCLIUsage.Bucket]? { codexCLIUsageReport.buckets }
    private(set) var codexCLIUsageRefreshing = false
    private var websiteModelCheckResults: [String: WebsiteModelSetupStatus] = [:]
    private var websiteModelRefreshCurrentIntent: WebsiteModelRefreshIntent?
    #if DEBUG
    @ObservationIgnored private var websiteModelRefreshObserverForTesting: (@MainActor (String, Bool) -> Void)?
    @ObservationIgnored private var websitePrewarmingObserverForTesting: (@MainActor (Bool, Bool) -> Void)?
    func setWebsitePrewarmingObserverForTesting(_ observer: (@MainActor (Bool, Bool) -> Void)?) {
        websitePrewarmingObserverForTesting = observer
    }
    func setWebsiteModelRefreshObserverForTesting(_ observer: (@MainActor (String, Bool) -> Void)?) {
        websiteModelRefreshObserverForTesting = observer
    }
    var websiteModelRefreshIntentsForTesting: [(provider: String, retryBlocked: Bool)] {
        websiteModelRefreshIntents.map { ($0.provider, $0.retryBlocked) }
    }
    var websiteTransportForTesting: EmbeddedWebModelTransport { websiteTransport() }
    var providerSignInRecoveryPendingForTesting: Bool { pendingProviderSignInRecovery != nil }
    #endif
    @ObservationIgnored private var didStartWebsiteModelDiscovery = false
    @ObservationIgnored private var startupWebsiteModelProviders: [String] = []
    @ObservationIgnored private var startupWebsiteModelAttemptedProviders: Set<String> = []
    @ObservationIgnored private var startupWebsiteModelInterruptedProviders: Set<String> = []
    @ObservationIgnored private var startupWebsiteModelRefreshTask: Task<Void, Never>?
    @ObservationIgnored private var startupWebsiteModelIdleObservation: UUID?
    @ObservationIgnored private var lastWebsitePrewarmDemand: (taskID: AgentTask.ID, time: ContinuousClock.Instant)?
    // Keep the persisted key across the Kolmogor rename.
    private static let defaultEffortPreferenceKey = "Kolmogor.defaultModelEffort"
    private static let defaultModelPreferenceKey = "LocalCodex.defaultModelID"
    private static let accessModePreferenceKey = "HeyDash.accessMode"

    // One canonical transcript. Structural edits invalidate normal observers; a
    // continuation of an already visible answer only invalidates its text sink.
    @ObservationIgnored var taskStorage: [AgentTask]
    private var taskGraphRevision: UInt64 = 0
    var tasks: [AgentTask] {
        get { _ = taskGraphRevision; return taskStorage }
        set { taskStorage = newValue; taskGraphRevision &+= 1 }
        _modify { defer { taskGraphRevision &+= 1 }; yield &taskStorage }
    }
    struct ReplyAppend {
        let task: String, item: String, text: String
        let index: Int
        let offset: Int // UTF-8 bytes in the canonical text before this append
    }
    @ObservationIgnored let replyAppends = PassthroughSubject<ReplyAppend, Never>()
    @ObservationIgnored var replyAnchor: [String: (item: String, index: Int)] = [:]
    private(set) var savedChats: [SavedChatSummary] = []
    func removeSavedChats(matching lowerIDs: Set<String>) {
        savedChats.removeAll { lowerIDs.contains($0.id.lowercased()) }
    }
    var savedChatSelection: SavedChatSelection? {
        get { workspaceTabs.savedChatSelection }
        set { workspaceTabs.savedChatSelection = newValue }
    }
    var selectedTaskID: AgentTask.ID? {
        get { workspaceTabs.presentedTaskID }
        set { workspaceTabs.selectedTaskID = newValue }
    }
    var selectedEntryID: TimelineEntry.ID? {
        get { workspaceTabs.selectedEntryID }
        set { workspaceTabs.selectedEntryID = newValue }
    }
    var composerText = ""
    var isInspectorPresented = false
    private static let sidebarCollapsedKey = "taskSidebarCollapsed"
    private static let addressPlacementKey = "Kolmogor.browserAddressPlacement"
    private static let verticalBrowserTabsKey = "Kolmogor.verticalBrowserTabs"
    private static let verticalBrowserTabsExpandedKey = "Kolmogor.verticalBrowserTabsExpanded"
    var usesVerticalBrowserTabs: Bool {
        didSet { preferences.set(usesVerticalBrowserTabs, forKey: Self.verticalBrowserTabsKey) }
    }
    var keepsVerticalBrowserTabsExpanded: Bool {
        didSet { preferences.set(keepsVerticalBrowserTabsExpanded, forKey: Self.verticalBrowserTabsExpandedKey) }
    }
    var browserAddressPlacement: BrowserAddressPlacement {
        didSet { preferences.set(browserAddressPlacement.rawValue, forKey: Self.addressPlacementKey) }
    }
    var isTaskSidebarCollapsed: Bool {
        get { workspaceTabs.effectiveSidebarCollapsed }
        set {
            if workspaceTabs.isBrowserExpanded {
                if workspaceTabs.expandedBrowserRailCollapsed != nil { workspaceTabs.expandedBrowserRailCollapsed = newValue }
                else { workspaceTabs.compactBrowserRailCollapsed = newValue }
                return
            }
            workspaceTabs.isSidebarCollapsed = newValue
            if workspaceTabs === workspaceWindows.primary { preferences.set(newValue, forKey: Self.sidebarCollapsedKey) }
        }
    }
    var browserTabOpenError: String? {
        get { workspaceTabs.browserTabOpenError }
        set { workspaceTabs.browserTabOpenError = newValue }
    }
    var chromeProfileImportStatus: String?
    var importingChromeProfile = false
    @ObservationIgnored var chromeImportSourceRoot = ChromeProfileLibrary.chromeRoot
    let workspaceLayout: WorkspaceLayout
    var mixesBrowserTabsInSidebar: Bool { workspaceLayout.mixesBrowserTabs }
    let workspaceWindows: WorkspaceWindows
    var workspaceTabs: WorkspaceTabs { workspaceWindows.current }
    @ObservationIgnored lazy var windowHosting = WorkspaceWindowHosting(state: self)
    var isBrowserPresented: Bool {
        get { workspaceTabs.presentsBrowserSidePane }
        set {
            guard workspaceLayout.allowsBrowserSidePane, newValue != workspaceTabs.presentsBrowserSidePane else { return }
            if !newValue { workspaceTabs.expandedBrowserRailCollapsed = nil }
            guard newValue != workspaceTabs.browserSidePaneOpen else { return }
            workspaceTabs.browserSidePaneOpen = newValue
            workspaceTabs.onChange?()
        }
    }
    @ObservationIgnored var transferringWorkspaceTabs = false
    // Unsubmitted editor text can cross windows, but never enters workspace preferences or the runtime.
    @ObservationIgnored var composerDrafts: [String: String] = [:]
    private(set) var waitingForWorkspaceHistory = false
    @ObservationIgnored private var restoredWorkspaceDraftIDs = Set<String>()
    @ObservationIgnored private var firstMessages: [String: FirstMessageStore.Record] = [:]
    @ObservationIgnored private var missingRuntimeThreads = Set<String>()
    var isReviewPresented: Bool {
        get { workspaceTabs.isReviewPresented }
        set { workspaceTabs.isReviewPresented = newValue }
    }
    private(set) var review: AppReviewState? {
        get { workspaceTabs.review }
        set { workspaceTabs.review = newValue }
    }
    @ObservationIgnored private let reviewService = WorkspaceReviewService()
    private var reviewGeneration: UInt64 {
        get { workspaceTabs.reviewGeneration }
        set { workspaceTabs.reviewGeneration = newValue }
    }
    private var reviewRefresh: Task<Void, Never>? {
        get { workspaceTabs.reviewRefresh }
        set { workspaceTabs.reviewRefresh = newValue }
    }
    private var reviewMutationTaskIDs: Set<String> = []
    @ObservationIgnored private var reviewNeedsRefresh: Set<String> = []
    let browserSession: EmbeddedBrowserSession
    let agentAvatarStore: AgentAvatarStore
    let chatImageStore: ChatImageStore
    let agentMemory: AgentMemoryStore
    var memoryNotice: (taskID: String, text: String)?
    let modelSwitchTranscriptStore: ModelSwitchTranscriptStore
    @ObservationIgnored var boundModelByTask: [AgentTask.ID: String] = [:]
    @ObservationIgnored var backendTaskIDByTask: [AgentTask.ID: String] = [:]
    @ObservationIgnored var taskIDByBackendTaskID: [String: AgentTask.ID] = [:]
    @ObservationIgnored var modelSwitchRecordsByKey: [String: ModelSwitchTranscriptStore.Record] = [:]
    @ObservationIgnored lazy var embeddedBrowserTools = EmbeddedBrowserToolController(
        transport: EmbeddedBrowserTabTransport(session: browserSession))
    @ObservationIgnored private lazy var workspaceBrowserTools = WorkspaceBrowserToolController { [weak self] tool, argumentsData, callingTaskID in
        guard let self else {
            throw WorkspaceBrowserTools.ValidationError.invalidArguments("Kolmogor workspace is unavailable.")
        }
        let logicalID = callingTaskID.map { self.logicalTaskID(forBackendTaskID: $0) }
        return try await self.executeWorkspaceBrowserTool(tool, argumentsData: argumentsData, callingTaskID: logicalID)
    }
    @ObservationIgnored private lazy var agentManagementTools = AgentManagementToolController { [weak self] tool, argumentsData, callingTaskID in
        guard let self else {
            throw AgentManagementTools.ValidationError.invalidArguments("Kolmogor workspace is unavailable.")
        }
        let logicalID = callingTaskID.map { self.logicalTaskID(forBackendTaskID: $0) }
        return try await self.executeAgentManagementTool(tool, argumentsData: argumentsData, callingTaskID: logicalID)
    }
    var presentedSheet: SheetDestination? {
        get { workspaceTabs.presentedSheet }
        set { workspaceTabs.presentedSheet = approvalGateBlocksInteraction ? nil : newValue }
    }

    var appearance: AppAppearance = .system
    var defaultModel: String
    private(set) var defaultThinkingEffort: String?
    private var threadThinkingSelections: [String: SavedWorkspace.ThinkingSelection] = [:]
    private var threadModelSelections: [String: SavedWorkspace.ModelSelection] = [:]
    private(set) var websiteModelChoices: [WebsiteModelChoice]
    private(set) var websiteModeChoices: [WebsiteModeChoice]
    private(set) var apiProviders: [APIProviderDefinition] = []
    @ObservationIgnored private(set) var apiProviderSettings: APIProviderSettings!
    private(set) var alibabaSetupID: String?
    var isAPIProvidersPresented: Bool {
        get { workspaceTabs.isAPIProvidersPresented }
        set { workspaceTabs.isAPIProvidersPresented = newValue }
    }
    private(set) var websiteModelsRefreshing = false
    private(set) var websiteModelsError: String?
    var showToolPayloads = false
    var connectionState: RuntimeConnectionState = .disconnected
    var automationPermissions: AutomationPermissionSnapshot
    var contextUsageByTask: [AgentTask.ID: RuntimeContextUsage] = [:]
    var compactionStateByTask: [AgentTask.ID: RuntimeCompactionState] = [:]
    private(set) var accessMode: AccessMode = .askEveryTime
    var automaticApprovalError: String?
    var pendingApprovals: [ActionApprovalRequest] = [] {
        didSet { dismissSettingsIfApprovalBlocksInteraction() }
    }
    var resolvingApprovalIDs: Set<String> = [] {
        didSet { dismissSettingsIfApprovalBlocksInteraction() }
    }
    var activeTurnTaskIDs: Set<AgentTask.ID> = []
    private var activeTurnTimings: [AgentTask.ID: ActiveTurnTiming] = [:]
    var remoteActiveTurnTimings: [AgentTask.ID: RemoteActiveTurnTiming] = [:]
    private var provisionalAssistantItemIDs: [AgentTask.ID: Set<TimelineEntry.ID>] = [:]
    private var assistantItemPhases: [AgentTask.ID: [TimelineEntry.ID: String]] = [:]
    // A delayed event must not recreate output discarded by cancellation or
    // the runtime's evidence/compaction guard, even if a newer turn is running.
    private var discardedAssistantItemIDs: [AgentTask.ID: Set<TimelineEntry.ID>] = [:]
    private var provisionalReasoningItemIDs: [AgentTask.ID: Set<TimelineEntry.ID>] = [:]
    private var discardedReasoningItemIDs: [AgentTask.ID: Set<TimelineEntry.ID>] = [:]
    var interruptingTaskIDs: Set<AgentTask.ID> = []
    private(set) var websiteSessionCleanupTaskIDs: Set<AgentTask.ID> = []
    private(set) var websiteSessionCleanupReceipts: [AgentTask.ID: WebsiteSessionCleanupReceipt] = [:]
    var queuedPrompts: [AgentTask.ID: [QueuedPrompt]] = [:]
    @ObservationIgnored private var queueEditDrafts: [String: String] = [:]
    var pausedQueueTaskIDs: Set<AgentTask.ID> = []
    var promptReceipts: [PromptReceipt] = []
    @ObservationIgnored private var promptReceiptRevision: UInt64 = 0
    @ObservationIgnored private var imageRequests = Set<UUID>()
    // Ephemeral AppState instances without a queue store (e.g. previews and tests).
    @ObservationIgnored private var transientQueueImages = [UUID: ChatInputImage]()
    @ObservationIgnored private var memoryRequests = Set<UUID>()
    @ObservationIgnored private var acceptedPromptRequests: [String: (taskID: String, digest: Data, steeringInto: String?)] = [:]
    // Diagnostic metadata belongs to an exact FIFO item, never to whichever
    // request happens to schedule its drain. Missing/evicted metadata simply
    // yields a separately labelled runtime-origin trace. It grants no authority.
    @ObservationIgnored private var queuedDispatchProfiles: [String: WebsiteDispatchProfile] = [:]
    private var dispatchingQueueTaskIDs: Set<AgentTask.ID> = []
    private var steeringTaskIDs: Set<AgentTask.ID> = []
    @ObservationIgnored private var resolvedDuringApprovalAttemptIDs: Set<String> = []
    @ObservationIgnored private var approvalAttemptRequests: [String: ActionApprovalRequest] = [:]
    @ObservationIgnored private var approvalRequestsAwaitingResolvedEvents: [String: [ActionApprovalRequest]] = [:]
    @ObservationIgnored private var latestApprovalRequestsByID: [String: ActionApprovalRequest] = [:]
    @ObservationIgnored private var approvalIDsRequiringManualReview: Set<String> = []
    @ObservationIgnored private var automaticApprovalAttemptedRequests: Set<ActionApprovalRequest> = []
    @ObservationIgnored private var accessModeGeneration: UInt64 = 0

    init(
        tasks: [AgentTask] = SampleData.tasks,
        runtime: (any AgentRuntimeClient)? = nil,
        permissionClient: any AutomationPermissionClient = PermissionInspector(),
        preferences: UserDefaults = .standard,
        unreadCompletionStore: ChatUnreadCompletionStore? = nil,
        queuedPromptStore: QueuedPromptStore? = nil,
        queueSyncTransport: (any WorkspaceQueueSyncTransport)? = nil,
        agentSyncTransport: (any RemoteAgentSyncTransport)? = nil,
        syncedAgentLocalStore: SyncedAgentLocalStore? = nil,
        browserSession: EmbeddedBrowserSession? = nil,
        voiceDictation: VoiceDictationController? = nil,
        workspaceAccount: WorkspaceAccountController? = nil,
        agentAvatarStore: AgentAvatarStore = .shared,
        chatImageStore: ChatImageStore = .shared,
        modelSwitchTranscriptStore: ModelSwitchTranscriptStore = .shared,
        workspaceLayout: WorkspaceLayout = .chatListWithSidePane,
        spacesEnabled: Bool = WorkspaceFeatures.spaces,
        websiteModelDiscovery: (@MainActor (String) async throws -> [WebsiteModelChoice])? = nil,
        websiteModeDiscovery: (@MainActor (String) async throws -> [WebsiteModeChoice])? = nil,
        cookieMaintenanceOnlyLaunch: Bool? = nil,
        cookieMaintenanceRunner: @escaping @MainActor (EmbeddedBrowserSession) async -> Void = { browser in
            _ = await ChatGPTCookieMaintenanceDiagnostic.runAtStartupIfArmed(in: browser)
        }
    ) {
        self.runtime = runtime
        self.permissionClient = permissionClient
        self.preferences = preferences
        runtimeHandoffOrigins = preferences.data(forKey: Self.runtimeOriginsKey)
            .flatMap { try? JSONDecoder().decode([String: RuntimeHandoffOrigin].self, from: $0) } ?? [:]
        self.agentAvatarStore = agentAvatarStore
        self.chatImageStore = chatImageStore
        self.agentMemory = AgentMemoryStore(preferences)
        self.modelSwitchTranscriptStore = modelSwitchTranscriptStore
        usesVerticalBrowserTabs = preferences.bool(forKey: Self.verticalBrowserTabsKey)
        keepsVerticalBrowserTabsExpanded = preferences.bool(forKey: Self.verticalBrowserTabsExpandedKey)
        browserAddressPlacement = preferences.string(forKey: Self.addressPlacementKey)
            .flatMap(BrowserAddressPlacement.init(rawValue:)) ?? .titleBar
        self.workspaceLayout = workspaceLayout
        var localRecords: [FirstMessageStore.Record] = []
        do { localRecords = try runtime?.firstMessageStore?.load() ?? [] }
        catch { FirstMessageStore.log.error("Local first-message history could not be loaded.") }
        workspaceWindows = WorkspaceWindows(defaults: preferences, firstMessages: localRecords, spacesEnabled: spacesEnabled)
        workspaceWindows.primary.isSidebarCollapsed = preferences.bool(forKey: Self.sidebarCollapsedKey)
        self.unreadCompletionStore = unreadCompletionStore
        do { unreadCompletions = try unreadCompletionStore?.load() ?? [:] }
        catch {
            unreadCompletionStoreLoaded = false
            unreadCompletionPersistenceFailed = true
            Self.unreadLog.error("chatReadState operation=load result=failed")
        }
        self.queuedPromptStore = queuedPromptStore
        self.queueSyncTransport = queueSyncTransport
        self.agentSyncTransport = agentSyncTransport
        self.syncedAgentLocalStore = syncedAgentLocalStore
        do {
            let loadedQueues = try queuedPromptStore?.load() ?? [:]
            let recoveredQueues = QueuedPromptStore.normalizeForRecovery(loadedQueues)
            persistedQueueRecords = recoveredQueues.records
            restoredUnpausedQueueKeys = recoveredQueues.unpausedKeys
            startupQueueKeys = recoveredQueues.records.filter { !$0.value.prompts.isEmpty }
                .mapValues { !$0.paused || $0.needsTurnReview == true }
        } catch {
            queuedPromptStoreLoaded = false
            queuedPromptPersistenceFailed = true
            Self.queueLog.error("chatQueueState operation=load result=failed")
        }
        let maintenanceHome = URL(fileURLWithPath: CodexAppServerRuntime.Configuration.localQwen.codexHomePath, isDirectory: true)
        self.cookieMaintenanceOnlyLaunch = cookieMaintenanceOnlyLaunch
            ?? ChatGPTCookieMaintenanceDiagnostic.hasArm(codexHome: maintenanceHome)
        self.cookieMaintenanceRunner = cookieMaintenanceRunner
        self.websiteModelDiscovery = websiteModelDiscovery
        self.websiteModeDiscovery = websiteModeDiscovery
        self.browserSession = browserSession ?? EmbeddedBrowserSession(defaults: preferences)
        self.voiceDictation = voiceDictation ?? VoiceDictationController()
        self.workspaceAccount = workspaceAccount ?? WorkspaceAccountController()
        let storedAccessMode = preferences.object(forKey: Self.accessModePreferenceKey) as? String
        accessMode = storedAccessMode.flatMap(AccessMode.init(rawValue:)) ?? .askEveryTime
        let storedAPIProviders = APIProviderCatalog.load(from: preferences)
        apiProviders = storedAPIProviders
        let storedModel = preferences.string(forKey: Self.defaultModelPreferenceKey)
        let initialModel = storedModel.flatMap { id in
            guard !Self.isModelHiddenFromPicker(id, apiProviders: storedAPIProviders) else { return nil }
            // Saved website choices remain selected if an account/menu changes.
            // Invalid ones are visible and rejected, never replaced with Qwen.
            return id.hasPrefix("browser/") || id.hasPrefix("api/") || ProviderCLI(modelID: id) != nil || InstalledCodexCLI.slug(id) != nil ? id : LocalModelCatalog.option(for: id)?.id
        } ?? WebsiteModelCatalog.freshProfileDefaultModelID
        defaultModel = initialModel
        defaultThinkingEffort = (preferences.dictionary(forKey: Self.defaultEffortPreferenceKey) as? [String: String])?[initialModel]
        websiteModelChoices = WebsiteModelCatalog.load(from: preferences)
        websiteModeChoices = WebsiteModeCatalog.load(from: preferences)
        automationPermissions = permissionClient.current()
        let deleted = workspaceWindows.primary.deletedAgentIDs
        localRecords.removeAll { deleted.contains($0.id.lowercased()) }
        let tasks = tasks.filter { !$0.matchesAnyAgentID(in: deleted) }
        for record in localRecords {
            if let thread = record.threadID {
                for window in workspaceWindows.all { window.restoreBinding(draft: record.localID.uuidString, thread: thread) }
                missingRuntimeThreads.insert(record.id)
            }
            firstMessages[record.id.lowercased()] = record
        }
        let recovered = localRecords.map(\.restoredTask).filter { local in !tasks.contains { $0.id == local.id } }
        let snapshot = workspaceWindows.primary.saved
        threadThinkingSelections = snapshot?.thinkingSelections ?? [:]
        threadModelSelections = snapshot?.modelSelections ?? [:]
        let existingIDs = Set((tasks + recovered).map(\.id))
        let savedDrafts = snapshot?.drafts ?? [:]
        let openIDs = workspaceWindows.all.flatMap(\.order).filter { $0.kind == .agent }.map(\.id)
        let closedIDs = Set(savedDrafts.keys).subtracting(openIDs).sorted()
        let drafts = (openIDs + closedIDs).compactMap { id -> AgentTask? in
            guard !existingIDs.contains(id), let draft = savedDrafts[id] else { return nil }
            return draft.task(id: id)
        }
        restoredWorkspaceDraftIDs = Set(drafts.map(\.id))
        self.taskStorage = tasks + recovered + drafts
        waitingForWorkspaceHistory = tasks.isEmpty
        for window in workspaceWindows.all {
            if !tasks.isEmpty {
                let foreign = Set(workspaceWindows.all.filter { $0 !== window }.flatMap(\.order))
                window.selectedTaskID = window.initialAgent(in: self.tasks.filter { !foreign.contains(.agent($0.id)) })
            } else if snapshot?.windows == nil {
                if let id = snapshot?.selectedAgent, window.order.contains(.agent(id)) { window.selectedTaskID = id }
            }
            window.selectedEntryID = self.tasks.first { $0.id == window.selectedTaskID }?.entries.last?.id
        }
        rehydratePersistedQueues(preservingExisting: false)
        for index in self.tasks.indices where self.tasks[index].runtimeThreadID != nil {
            var task = self.tasks[index]
            restoreThreadSelection(&task)
            self.tasks[index] = task
        }
        retireWebsiteModelSelections()
        apiProviderSettings = APIProviderSettings(preferences: preferences,
            listModels: { provider, key in
                try await APIProviderHTTPClient().listModels(provider: provider, key: key)
            }, canEdit: { [weak self] in self?.canEditAPIProviders == true },
            onChanged: { [weak self] providers, credentialMutation in
                guard let self, self.canEditAPIProviders else { throw APIProviderSettings.Failure.busy }
                if let runtime = self.runtime {
                    try await runtime.configureAPIProviders(providers, credentialMutation: credentialMutation)
                } else {
                    try credentialMutation()
                }
                self.apiProviders = providers
                if Self.isModelHiddenFromPicker(self.defaultModel, apiProviders: providers) {
                    self.rememberDefaultModel(WebsiteModelCatalog.freshProfileDefaultModelID)
                }
            })
        if var snapshot, !self.cookieMaintenanceOnlyLaunch {
            let window = workspaceWindows.all.first { $0.id == snapshot.focusedWindow } ?? workspaceWindows.primary
            if snapshot.windows?.first(where: { $0.id == window.id })?.spaces != nil {
                snapshot.selectedPage = window.selectedPage
            }
            self.browserSession.restoreWorkspacePages(snapshot)
            let restoredPrimary = snapshot.browserIsPrimary && self.browserSession.selectedTabID != nil
            if snapshot.windows == nil { workspaceTabs.browserIsPrimary = restoredPrimary }
            if !mixesBrowserTabsInSidebar {
                for window in workspaceWindows.all {
                    if window.browserIsPrimary { window.browserSidePaneOpen = true }
                    window.browserIsPrimary = false
                }
            }
            if snapshot.windows == nil {
                isBrowserPresented = snapshot.showsBrowserPane || (!mixesBrowserTabsInSidebar && restoredPrimary)
            }
        }
        let pages = self.browserSession.workspaceBrowserTabs
        let livePages = Set(pages.map { WorkspaceTabID.browser($0.workspaceID) })
        for window in workspaceWindows.all {
            window.removeTransferred(Set(window.order.filter { $0.kind == .browser && !livePages.contains($0) }))
            if let page = window.selectedPage, !livePages.contains(.browser(page)) {
                window.selectedPage = window.visibleOrder.first { $0.kind == .browser }.flatMap { UUID(uuidString: $0.id) }
                if window.selectedPage == nil { window.browserIsPrimary = false }
            }
        }
        for tab in pages where workspaceWindows.owner(of: .browser(tab.workspaceID)) == nil {
            workspaceTabs.open(.browser(tab.workspaceID), atEnd: !mixesBrowserTabsInSidebar)
        }
        if snapshot?.windows == nil {
            workspaceTabs.selectedPage = pages.first { $0.id == self.browserSession.selectedTabID }?.workspaceID
        }
        if let focused = workspaceWindows.all.first(where: { $0.id == snapshot?.focusedWindow }) {
            focusWorkspace(focused)
        }
        if !self.cookieMaintenanceOnlyLaunch {
            let save: () -> Void = { [weak self] in self?.saveWorkspace() }
            for window in workspaceWindows.all { window.onChange = save }
            self.browserSession.onWorkspacePageChanged = save
        }
        if runtime != nil || agentSyncTransport != nil {
            self.workspaceAccount.onStatusChanged = { [weak self] status in
                self?.handleWorkspaceAccountStatusChange(status)
            }
            WorkspaceAccountWindow.shared.onSessionChanged = { [weak self] in
                guard let self else { return }
                Task { @MainActor in
                    await self.workspaceAccount.refresh()
                    if self.workspaceAccount.snapshot.status == .signedIn {
                        self.startRemoteAgentSync()
                    }
                }
            }
            Task { @MainActor [weak self] in
                await self?.workspaceAccount.refresh()
            }
        }
        self.browserSession.onWorkspaceTabOpened = { [weak self] page, opener in
            guard let self else { return }
            let owner = opener.flatMap { workspaceWindows.owner(of: .browser($0)) } ?? workspaceTabs
            owner.open(.browser(page), atEnd: !mixesBrowserTabsInSidebar, in: opener.map { owner.spaceIndex(for: .browser($0)) })
        }
        self.browserSession.onWorkspacePageSelected = { [weak self] page in
            guard let self, let owner = workspaceWindows.owner(of: .browser(page)), owner.visibleOrder.contains(.browser(page)), owner.selectedPage != page else { return }
            owner.selectedPage = page
            saveWorkspace()
        }
        self.browserSession.onWorkspaceTabClosed = { [weak self] id, opener in
            guard let self, let owner = workspaceWindows.owner(of: .browser(id)) else { return }
            workspaceWindows.withWindow(owner) {
                let closingSelection = owner.selectedPage == id
                let browserOrder = owner.visibleOrder.compactMap { $0.kind == .browser ? UUID(uuidString: $0.id) : nil }
                let closingBrowserIndex = browserOrder.firstIndex(of: id) ?? 0
                let localOpener = opener.flatMap { owner.visibleOrder.contains(.browser($0)) ? $0 : nil }
                if closingSelection { owner.selectedPage = localOpener }
                removeWorkspaceTab(.browser(id), wasSelected: closingSelection && owner.browserIsPrimary && localOpener == nil)
                if owner.selectedPage == nil {
                    let remainingBrowsers = owner.visibleOrder.compactMap { $0.kind == .browser ? UUID(uuidString: $0.id) : nil }
                    if !remainingBrowsers.isEmpty {
                        owner.selectedPage = remainingBrowsers[min(closingBrowserIndex, remainingBrowsers.count - 1)]
                    }
                }
                if closingSelection, (!mixesBrowserTabsInSidebar || owner.browserIsPrimary),
                   let nextPage = owner.selectedPage,
                   let tab = self.browserSession.workspaceBrowserTabs.first(where: { $0.workspaceID == nextPage }),
                   self.browserSession.selectedTabID != tab.id {
                    self.browserSession.selectTab(tab.id, notifyWorkspace: false)
                }
                saveWorkspace()
            }
        }
        self.browserSession.onHumanVerificationRecoveryCandidate = { [weak self] candidate in
            Task { @MainActor [weak self] in await self?.recoverWebsiteModels(candidate) }
        }
        self.browserSession.onSetupPageReady = { [weak self] tabID, generation in
            guard self?.websiteSetupTabs.values.contains(tabID) == true else { return }
            Task { @MainActor [weak self] in
                guard let self, let tab = self.browserSession.humanTab(id: tabID),
                      tab.documentGeneration == generation, let provider = tab.setupProvider,
                      websiteSetupTabs[provider] == tabID else { return }
                await loadSignedInModels(tabID: tabID)
                if case .loaded = websiteModelSetupStatus(for: provider.rawValue), websiteSetupTabs[provider] == tabID { websiteSetupTabs[provider] = nil }
            }
        }
        self.browserSession.onProviderSignInRecoveryCandidate = { [weak self] candidate in
            self?.requestProviderSignInRecovery(candidate)
        }
        self.browserSession.onCLISignInTabClosed = { [weak self] route, tabID in
            guard let self, self.cliSignInTabs[route] == tabID else { return }
            self.cliSignInTabs.removeValue(forKey: route)
            self.setupOperations[route]?.task.cancel()
        }
        self.performCLISetup = { [weak self] route, intent in
            try await ProviderCLISetup.run(route: route, intent: intent) { url, ephemeral in
                guard let self else { throw EmbeddedBrowserSession.Failure.sessionClosed }
                try self.openCLISignInTab(route: route, url: url, ephemeral: ephemeral)
            }
        }
        loadModelSwitchRecords()
        loadCachedRemoteSyncedAgents()
        if !tasks.isEmpty { saveWorkspace() }
    }

    func saveWorkspace() {
        guard !isShuttingDown, !cookieMaintenanceOnlyLaunch, !transferringWorkspaceTabs else { return }
        let workspaceTabs = workspaceWindows.primary
        let byID = Dictionary(uniqueKeysWithValues: tasks.map { ($0.id, $0) })
        let windows = workspaceWindows.openWindows
        // Attaching the first native window reports its frame before agent history arrives.
        // Preserve the fresh-profile history bootstrap until there is a real layout to save.
        if waitingForWorkspaceHistory, workspaceTabs.saved == nil, windows.count == 1,
           workspaceTabs.deletedAgentIDs.isEmpty, workspaceTabs.deletedRemoteAgentIDs.isEmpty, threadModelSelections.isEmpty,
           windows[0].order.isEmpty, windows[0].spaces.count == 1, windows[0].activeSpace.name == "Main" { return }
        let regularTabs = windows.flatMap { $0.order.dropFirst($0.pinnedCount) }
        let pinnedTabs = windows.flatMap(\.pinnedTabs)
        let pinSet = Set(pinnedTabs)
        let restorableTabs = Set(regularTabs).union(pinSet)
        let temporaryDrafts = Set(workspaceWindows.temporary.flatMap(\.temporaryDraftIDs))
            .subtracting(restorableTabs.filter { $0.kind == .agent }.map(\.id))
        let pages = browserSession.restorablePages(pinnedIn: pinSet)
            .filter { restorableTabs.contains(.browser($0.id)) }
        let pageIDs = Set(pages.map { $0.id.uuidString })
        var drafts: [String: SavedWorkspace.Draft] = [:]
        for task in tasks where task.status == .draft && task.runtimeThreadID == nil && task.entries.isEmpty
            && workspaceTabs.agent(for: task) != nil && !temporaryDrafts.contains(task.id) {
            drafts[task.id] = SavedWorkspace.Draft(task)
        }
        func restorableTab(_ tab: WorkspaceTabID) -> WorkspaceTabID? {
            if tab.kind == .browser { return pageIDs.contains(tab.id) ? tab : nil }
            guard let task = byID[tab.id] else {
                // Browser changes may arrive before the runtime has loaded conversation history.
                guard waitingForWorkspaceHistory else { return nil }
                drafts[tab.id] = workspaceTabs.saved?.drafts[tab.id]
                return tab
            }
            if task.status == .draft, task.runtimeThreadID == nil, task.entries.isEmpty {
                drafts[tab.id] = SavedWorkspace.Draft(task)
            }
            return .agent(task.runtimeThreadID ?? tab.id)
        }
        var references: [WorkspaceTabID: WorkspaceTabID] = [:]
        for tab in restorableTabs { references[tab] = restorableTab(tab) }
        let pins = pinnedTabs.compactMap { references[$0] }
        let order = pins + regularTabs.compactMap { references[$0] }
        let layouts = windows.map { window in
            if !mixesBrowserTabsInSidebar {
                window.rememberAgentRows(tasks: tasks, savedChats: savedChats)
            }
            let order = window.order.compactMap { references[$0] }
            let visible = window.visibleOrder.compactMap { references[$0] }
            let agent = window.selectedTaskID.flatMap { references[.agent($0)] }
                .flatMap { visible.contains($0) ? $0.id : nil }
                ?? visible.first { $0.kind == .agent }?.id
            let page = window.selectedPage.flatMap { visible.contains(.browser($0)) ? $0 : nil }
                ?? visible.first { $0.kind == .browser }.flatMap { UUID(uuidString: $0.id) }
            let temporaryIDs = window.temporaryDraftIDs.intersection(order.filter { $0.kind == .agent }.map(\.id))
            return SavedWorkspace.Window(id: window.id, order: order, selectedAgent: agent, selectedPage: page,
                                         browserIsPrimary: page != nil && (window.browserIsPrimary || (agent == nil && !window.isBrowserExpanded)),
                                         frame: window.frame, showsBrowserPane: window.browserSidePaneOpen,
                                         expandedBrowserRailCollapsed: window.expandedBrowserRailCollapsed,
                                         temporaryDraftIDs: temporaryIDs.isEmpty ? nil : temporaryIDs,
                                         spaces: window.savedSpaces(references), activeSpace: window.spaces.count > 1 ? window.activeSpace.id : nil,
                                         agentRailOrder: window.agentRailOrder.isEmpty ? nil : window.agentRailOrder.map { byID[$0]?.runtimeThreadID ?? $0 })
        }
        let active = layouts.first { $0.id == workspaceWindows.focused.id } ?? layouts.first
        let temporaryKeys = Set(temporaryDrafts.map { $0.lowercased() })
        let profiles = workspaceTabs.agents.filter { !temporaryKeys.contains($0.key) }
        var titles: [String: String] = [:]
        for (tab, ref) in references where tab.kind == .agent {
            if let title = byID[tab.id]?.title {
                titles[ref.id] = String(title.prefix(256))
            } else if waitingForWorkspaceHistory {
                titles[ref.id] = workspaceTabs.saved?.openAgentTitles?[ref.id]
            }
        }
        let deletedIDs = workspaceTabs.deletedAgentIDs.sorted()
        workspaceTabs.save(SavedWorkspace(windows: layouts, focusedWindow: active?.id, thinkingSelections: threadThinkingSelections.isEmpty ? nil : threadThinkingSelections, modelSelections: threadModelSelections.isEmpty ? nil : threadModelSelections, agents: profiles.isEmpty ? nil : profiles, openAgentTitles: titles.isEmpty ? nil : titles, deletedRemoteAgentIDs: workspaceTabs.deletedRemoteAgentIDs.isEmpty ? nil : workspaceTabs.deletedRemoteAgentIDs.sorted(), deletedAgentIDs: deletedIDs.isEmpty ? nil : deletedIDs, order: order,
            pinnedCount: pins.isEmpty ? nil : pins.count, selectedAgent: active?.selectedAgent, drafts: drafts,
            browserProfile: pages.isEmpty ? nil : browserSession.workspaceProfileID,
            pages: pages, selectedPage: active?.selectedPage, browserIsPrimary: active?.browserIsPrimary == true,
            showsBrowserPane: active?.showsBrowserPane == true))
    }

    var selectedTask: AgentTask? {
        if workspaceTabs.showsNewAgent { return workspaceTabs.newAgentDraft?.task }
        guard let selectedTaskID else { return nil }
        return tasks.first { $0.id == selectedTaskID }
    }

    private var providerCLIOptions: [ProviderCLI: [LocalModelOption]] = [:]
    private var providerCLIErrors: [ProviderCLI: String] = [:]
    private var checkingProviderCLIs = Set<ProviderCLI>()
    private var providerCLIStatus: [ProviderCLI: ModelProviderSetup.CheckStatus] = [:]
    private struct CLISetupOperation {
        let id: UUID
        let intent: ProviderCLISetup.Intent
        let task: Task<Void, Never>
    }
    private var setupOperations: [String: CLISetupOperation] = [:]
    @ObservationIgnored var performCLISetup: (String, ProviderCLISetup.Intent) async throws -> Void = { route, intent in
        try await ProviderCLISetup.run(route: route, intent: intent)
    }
    @ObservationIgnored private var websiteSetupTabs: [EmbeddedWebModelTransport.Provider: UUID] = [:]
    @ObservationIgnored private var cliSignInTabs: [String: UUID] = [:]

    func cliSetupInProgress(_ route: String) -> Bool { setupOperations[route] != nil }

    func cliSetupCheckStatus(_ route: String) -> ModelProviderSetup.CheckStatus? {
        guard let operation = setupOperations[route] else { return nil }
        return operation.intent == .signOut ? .checking : .settingUp
    }

    var providerCLISetups: [ModelProviderSetup] {
        ProviderCLI.allCases.map { provider in
            ModelProviderSetup(route: provider.route, name: provider.name, connected: providerCLIOptions[provider] != nil,
                checkStatus: cliSetupInProgress(provider.route) ? .settingUp : checkingProviderCLIs.contains(provider) ? .checking : providerCLIStatus[provider],
                detail: providerCLIErrors[provider])
        }
    }

    @ObservationIgnored private var pendingCLIInstallations = Set<String>()

    var modelOptions: [LocalModelOption] {
        var options = LocalModelCatalog.options.flatMap { option -> [LocalModelOption] in
            guard let provider = LocalModelCatalog.webProvider(for: option.id) else { return [option] }
            let observed = websiteModelChoices.filter { $0.provider == provider && $0.isObservedChoice }.map { WebsiteModelCatalog.option(for: $0) }
            return provider == "chatgpt" ? observed : [option] + observed
        }
        options += websiteModeChoices.map { WebsiteModelCatalog.option(for: $0, available: true) }
        for provider in ProviderCLI.allCases {
            guard let discovered = providerCLIOptions[provider] else { continue }
            options.append(provider.option)
            options += discovered
        }
        options += installedCLIOptions
        options += APIProviderCatalog.options(for: apiProviders)
        for id in [defaultModel, selectedTask?.model].compactMap({ $0 })
            where id.hasPrefix("api/") && !options.contains(where: { $0.id == id }) {
            let selectable: Bool?
            if let identity = APIProviderCatalog.identity(for: id),
               let provider = apiProviders.first(where: { $0.id == identity.providerID }),
               !APIProviderCatalog.showsModel(identity.modelID, for: provider) {
                selectable = false
            } else { selectable = nil }
            options.append(LocalModelOption(id: id, label: "Unavailable API model",
                detail: "Reconnect this model's API provider in Settings. The saved model has not been substituted.",
                highMemory: false, available: false, selectable: selectable))
        }
        for id in [defaultModel, selectedTask?.model].compactMap({ $0 })
            where id.hasPrefix("browser/") && !options.contains(where: { $0.id == id }) {
            if id == "browser/chatgpt" {
                options.append(LocalModelOption(id: id, label: "ChatGPT / Choose a Chat preset",
                    detail: "Refresh website models after signing in, then choose a Chat power preset. The saved website default cannot send a prompt.",
                    highMemory: false, available: false))
            } else if let mode = WebsiteModeChoice.parse(requestID: id) {
                options.append(WebsiteModelCatalog.option(for: mode, available: false))
            } else if let choice = WebsiteModelCatalog.choice(for: id) {
                guard !choice.isRetired else { continue }
                options.append(WebsiteModelCatalog.option(for: choice, available: false))
            } else {
                options.append(LocalModelOption(id: id, label: "Unavailable website choice",
                    detail: WebsiteModelCatalog.Failure.invalidModelID.localizedDescription,
                    highMemory: false, available: false))
            }
        }
        return options.map { option in
            guard Self.isModelHiddenFromPicker(option.id, apiProviders: apiProviders) else { return option }
            var hidden = option
            hidden.selectable = false
            return hidden
        }
    }

    private static let showsAlibabaInModelPicker = false

    /// Paused providers keep their configuration and saved task identities.
    private static func isModelHiddenFromPicker(_ id: String, apiProviders: [APIProviderDefinition]) -> Bool {
        if id == LocalModelCatalog.groqBrowserModelID || id.hasPrefix(LocalModelCatalog.groqBrowserModelID + "/") {
            return true
        }
        guard let identity = APIProviderCatalog.identity(for: id) else { return false }
        if let provider = apiProviders.first(where: { $0.id == identity.providerID }) {
            return provider.isCerebrasInference || (!showsAlibabaInModelPicker && provider.isAlibabaModelStudioInference)
        }
        return identity.providerID == APIProviderDefinition.cerebras.id
            || (!showsAlibabaInModelPicker && identity.providerID == "alibaba")
    }

    private var canEditAPIProviders: Bool {
        !isShuttingDown && activeTurnTaskIDs.isEmpty && steeringTaskIDs.isEmpty
            && !approvalGateBlocksInteraction
            && dispatchingQueueTaskIDs.isEmpty
            && !compactionStateByTask.values.contains(where: { $0 == .running })
    }

    // A custom endpoint may already own the preferred identifier. Never replace
    // its credentials or mistake its catalog for the built-in provider.
    var alibabaPickerID: String? {
        guard Self.showsAlibabaInModelPicker else { return nil }
        if let existing = apiProviders.first(where: \.isAlibabaModelStudioInference) { return existing.id }
        var id = "alibaba"
        var suffix = 2
        while apiProviders.contains(where: { $0.id == id }) {
            id = "alibaba-\(suffix)"
            suffix += 1
        }
        return id
    }

    func connectModelProvider(route: String) {
        if let provider = ProviderCLI.allCases.first(where: { $0.route == route }) {
            guard canDiscoverCLIModels else { return }
            Task { await refreshProviderCLI(provider) }
            return
        }
        if route == InstalledCodexCLI.route {
            guard canDiscoverCLIModels else { return }
            Task { await refreshInstalledCLIModels() }
            return
        }
        guard canRefreshWebsiteModels else { return }
        if let id = alibabaPickerID, route == "api/" + id {
            presentAPIProviders(alibabaID: id)
            return
        }
        guard route.hasPrefix("browser/"),
              let provider = EmbeddedWebModelTransport.Provider(rawValue: String(route.dropFirst("browser/".count))),
              WebsiteModelCatalog.discoveryProviders.contains(provider.rawValue) else { return }
        presentedSheet = nil
        do {
            try browserSession.openProviderSignIn(provider)
            if let tab = browserSession.setupTab(for: provider) { websiteSetupTabs[provider] = tab.id }
            if workspaceLayout.allowsBrowserSidePane {
                isBrowserPresented = true
            } else if let tab = browserSession.setupTab(for: provider) {
                selectWorkspaceTab(.browser(tab.workspaceID))
            }
            if let id = websiteSetupTabs[provider] { browserSession.checkSetupLanding(tabID: id) }
        } catch {
            websiteModelsError = error.localizedDescription
            presentBrowserTabOpenError(error)
        }
    }

    func openCLISignInTab(route: String, url: URL, ephemeral: Bool) throws {
        presentedSheet = nil
        let name = ProviderCLI.allCases.first { $0.route == route }?.name
            ?? (route == InstalledCodexCLI.route ? "Codex CLI" : "provider")
        let tabID = try browserSession.openCLISignIn(route: route, name: name, url: url, ephemeral: ephemeral)
        cliSignInTabs[route] = tabID
        if workspaceLayout.allowsBrowserSidePane {
            isBrowserPresented = true
        } else if let tab = browserSession.humanTab(id: tabID) {
            selectWorkspaceTab(.browser(tab.workspaceID))
        }
    }

    private func closeCLISignInTab(route: String) {
        guard let tabID = cliSignInTabs.removeValue(forKey: route) else { return }
        browserSession.closeTab(tabID)
    }

    func manageCLISetup(route: String, operation: String) {
        guard !isShuttingDown else { return }
        if operation == "stopWaiting" {
            closeCLISignInTab(route: route)
            setupOperations[route]?.task.cancel()
            return
        }
        guard canRefreshWebsiteModels, !cliSetupInProgress(route),
              let intent = ProviderCLISetup.Intent(rawValue: operation) else { return }
        let provider = ProviderCLI.allCases.first { $0.route == route }
        guard provider != nil || route == InstalledCodexCLI.route else { return }
        let status = provider.flatMap { providerCLIStatus[$0] } ?? (provider == nil ? installedCLICheckStatus : nil)
        let allowed: Bool
        switch intent {
        case .install:
            allowed = status == .installRequired
        case .signIn:
            allowed = status == .signInRequired || status == .unavailable
        case .signOut:
            allowed = provider == nil && (!installedCLIOptions.isEmpty || status == .unavailable)
        case .switchAccount:
            allowed = provider == nil && status != .installRequired
        }
        guard allowed else { return }
        if provider == nil && (intent == .signOut || intent == .switchAccount) {
            clearCodexCLIQuotaState()
            if intent == .switchAccount {
                installedCLIOptions = []
                installedCLIError = nil
            }
        }
        let id = UUID()
        let task = Task { [weak self] in
            guard let self else { return }
            var failure: String?
            do { try await performCLISetup(route, intent) }
            catch { failure = error is CancellationError ? ProviderCLISetup.Failure.cancelled.localizedDescription : error.localizedDescription }
            if intent != .install { closeCLISignInTab(route: route) }
            guard !isShuttingDown, setupOperations[route]?.id == id else { return }
            setupOperations[route] = nil
            let cancelled = Task.isCancelled
            if cancelled && intent != .signOut && intent != .switchAccount {
                if let provider { providerCLIErrors[provider] = ProviderCLISetup.Failure.cancelled.localizedDescription }
                else { installedCLIError = ProviderCLISetup.Failure.cancelled.localizedDescription }
                return
            }
            if let provider { await refreshProviderCLI(provider) }
            else { await refreshInstalledCLIModels() }
            guard !isShuttingDown else { return }
            if cancelled {
                if provider == nil && installedCLIOptions.isEmpty {
                    installedCLIError = ProviderCLISetup.Failure.cancelled.localizedDescription
                }
                return
            }
            if let failure {
                if let provider, providerCLIOptions[provider] == nil { providerCLIErrors[provider] = failure }
                else if provider == nil && (installedCLIOptions.isEmpty || intent == .signOut) { installedCLIError = failure }
            }
        }
        setupOperations[route] = CLISetupOperation(id: id, intent: intent, task: task)
    }

    private func clearCodexCLIQuotaState() {
        codexCLIUsageReport.buckets = nil
        for (key, task) in quotaReads where key.first.flatMap(InstalledCodexCLI.slug) != nil {
            task.cancel()
            quotaReads.removeValue(forKey: key)
        }
    }

    func recheckPendingCLIInstallations() {
        let activeRoutes = setupOperations.compactMap { route, operation in
            operation.intent == .signOut ? nil : route
        }
        for route in pendingCLIInstallations.union(activeRoutes) { connectModelProvider(route: route) }
    }

    private func refreshProviderCLI(_ provider: ProviderCLI) async {
        guard let runtime, !isShuttingDown, checkingProviderCLIs.insert(provider).inserted else { return }
        pendingCLIInstallations.remove(provider.route)
        defer { checkingProviderCLIs.remove(provider) }
        do {
            let options = try await runtime.providerCLIModels(provider)
            guard !isShuttingDown else { return }
            closeCLISignInTab(route: provider.route)
            setupOperations.removeValue(forKey: provider.route)?.task.cancel()
            providerCLIStatus[provider] = nil
            providerCLIOptions[provider] = options
            providerCLIErrors[provider] = nil
        } catch {
            guard !isShuttingDown else { return }
            switch error {
            case AgentCLIError.installationRequired:
                providerCLIStatus[provider] = .installRequired
                pendingCLIInstallations.insert(provider.route)
            case AgentCLIError.signInRequired:
                providerCLIStatus[provider] = .signInRequired
                pendingCLIInstallations.insert(provider.route)
            default: providerCLIStatus[provider] = .unavailable
            }
            providerCLIOptions[provider] = nil
            providerCLIErrors[provider] = error.localizedDescription
        }
    }

    func refreshInstalledCLIModels() async {
        guard let runtime, !isShuttingDown, installedCLICheckStatus != .checking else { return }
        pendingCLIInstallations.remove(InstalledCodexCLI.route)
        installedCLICheckStatus = .checking
        installedCLIError = nil
        do {
            let options = try await runtime.installedCLIModels()
            guard !isShuttingDown else { return }
            if !options.isEmpty, setupOperations[InstalledCodexCLI.route]?.intent != .signOut {
                closeCLISignInTab(route: InstalledCodexCLI.route)
                setupOperations.removeValue(forKey: InstalledCodexCLI.route)?.task.cancel()
            }
            installedCLIOptions = options
            installedCLICheckStatus = nil
            if options.isEmpty {
                installedCLICheckStatus = .unavailable
                installedCLIError = "The signed-in CLI returned no visible models."
            } else if codexCLIUsage == nil, let task = selectedTask, InstalledCodexCLI.slug(task.model) != nil {
                Task { [weak self] in await self?.refreshCodexCLIUsage(taskID: task.id) }
            }
        } catch {
            guard !isShuttingDown else { return }
            switch error as? InstalledCodexCLI.Failure {
            case .missing, .incompatible: installedCLICheckStatus = .installRequired
            case .signedOut: installedCLICheckStatus = .signInRequired
            default: installedCLICheckStatus = .unavailable
            }
            if installedCLICheckStatus != .unavailable { pendingCLIInstallations.insert(InstalledCodexCLI.route) }
            clearCodexCLIQuotaState()
            installedCLIOptions = []
            installedCLIError = error.localizedDescription
        }
    }

    // Simultaneous views share only an in-flight read for the same selection and workspace.
    // Completed reads are never reused across sign-ins.
    @ObservationIgnored private var quotaReads: [[String]: Task<[CodexCLIUsage.Bucket], Error>] = [:]

    func readSelectedCLIQuota(_ model: String, directory: String?) async throws -> [CodexCLIUsage.Bucket] {
        guard !isShuttingDown, !approvalGateBlocksInteraction else { throw CLIQuotaReader.Failure.unavailable }
        let key = [model, directory ?? ""]
        if let active = quotaReads[key] { return try await active.value }
        guard quotaReads.count < 6 else { throw CLIQuotaReader.Failure.unavailable }
        let read = Task { () throws -> [CodexCLIUsage.Bucket] in
            if InstalledCodexCLI.slug(model) != nil {
                // A passive meter must never restart the agent runtime or interrupt a turn.
                let client = PrivateCodexCLIClient(candidates: InstalledCodexCLI.candidateURLs,
                    home: FileManager.default.homeDirectoryForCurrentUser,
                    codexHome: InstalledCodexCLI.privateProfile(appHome: CodexAppServerRuntime.Configuration.localQwen.codexHomePath),
                    authSourceProfile: InstalledCodexCLI.userProfile)
                do {
                    let buckets = try await client.usage()
                    await client.close()
                    return buckets
                } catch { await client.close(); throw error }
            }
            return try await CLIQuotaReader.read(model, directory: directory)
        }
        quotaReads[key] = read
        defer { quotaReads[key] = nil }
        return try await read.value
    }

    func refreshCodexCLIUsage(taskID: String) async {
        guard let runtime, !isShuttingDown, !codexCLIUsageRefreshing,
              !approvalGateBlocksInteraction, presentedSheet == nil, !isAPIProvidersPresented,
              let task = selectedTask, task.id == taskID,
              InstalledCodexCLI.slug(task.model) != nil else { return }
        codexCLIUsageRefreshing = true
        defer { codexCLIUsageRefreshing = false }
        let report = await runtime.readCodexCLIUsage()
        guard !isShuttingDown else { return }
        acceptCodexCLIUsage(report)
    }

    private func acceptCodexCLIUsage(_ report: CodexCLIUsage.Report) {
        guard report.revision > codexCLIUsageReport.revision else { return }
        codexCLIUsageReport = report
    }

    func websiteModelSetupStatus(for provider: String) -> WebsiteModelSetupStatus {
        if websiteModelRefreshCurrentIntent?.provider == provider
            || websiteModelRefreshIntents.contains(where: { $0.provider == provider }) {
            return .checking
        }
        if let result = websiteModelCheckResults[provider] { return result }
        let count = websiteModelChoices.filter { $0.provider == provider }.count
            + websiteModeChoices.filter { $0.provider == provider }.count
        return count > 0 ? .loaded(count) : .unchecked
    }

    func loadSignedInModels(tabID: UUID) async {
        guard canRefreshWebsiteModels, browserSession.selectedTabID == tabID,
              let tab = browserSession.humanTab(id: tabID), let provider = tab.setupProvider,
              browserSession.setupTab(for: provider)?.id == tabID,
              websiteModelSetupStatus(for: provider.rawValue) != .checking else { return }
        await refreshWebsiteModels(provider: provider.rawValue)
    }

    func presentAPIProviders(alibabaID: String? = nil) {
        guard !isShuttingDown, !approvalGateBlocksInteraction else { return }
        presentedSheet = nil
        alibabaSetupID = alibabaID
        isAPIProvidersPresented = true
    }

    /// Explicitly removed choices migrate only the next inference's selection.
    /// Recorded messages and active/queued turns retain their original identity.
    private func retireWebsiteModelSelections() {
        let choices = websiteModelChoices.filter { $0.provider == "chatgpt" && $0.isObservedChoice }
        let replacement = choices.first { $0.chatGPTPower == .medium }?.modelID
            ?? choices.first { $0.chatGPTPower == .instant }?.modelID
            ?? choices.first?.modelID ?? "browser/chatgpt"
        func retired(_ model: String) -> Bool {
            WebsiteModelCatalog.selection(for: model)?.provider == "chatgpt"
                && WebsiteModelCatalog.inferenceSelection(for: model) == nil
        }
        if retired(defaultModel), defaultModel != replacement {
            rememberDefaultModel(replacement)
        }
        for index in tasks.indices where retired(tasks[index].model) && tasks[index].model != replacement {
            let taskID = tasks[index].id
            guard canChangeModel(for: taskID) else { continue }
            tasks[index].model = replacement
            contextUsageByTask.removeValue(forKey: taskID)
            compactionStateByTask.removeValue(forKey: taskID)
        }
    }

    private func websiteTransport() -> EmbeddedWebModelTransport {
        if let embeddedModelTransport { return embeddedModelTransport }
        let transport = EmbeddedWebModelTransport(browser: browserSession)
        embeddedModelTransport = transport
        return transport
    }

    private var websitePrewarmingIsReady: Bool {
        didStartWebsiteModelDiscovery && !cookieMaintenanceOnlyLaunch && !isShuttingDown
            && !websiteModelsRefreshing && runtime != nil && websiteModelDiscovery == nil && websiteModeDiscovery == nil
    }

    /// A content-free composition hint can refresh an expired unused page.
    /// It never forwards draft text, starts a model Session or submits input.
    func prepareWebsiteModel(taskID: AgentTask.ID) {
        guard websitePrewarmingIsReady, taskID == selectedTaskID,
              let model = selectedTask?.model,
              WebsiteModelCatalog.inferenceSelection(for: model)?.provider == "chatgpt" else { return }
        let now = ContinuousClock.now
        if let last = lastWebsitePrewarmDemand, last.taskID == taskID, now - last.time < .seconds(5) { return }
        lastWebsitePrewarmDemand = (taskID, now)
        updateWebsitePrewarming()
    }

    /// Start only after the render host is attached and ChatGPT is selected.
    /// Explicit provider changes and shutdown dispose of the unused blank page;
    /// only a newly created draft may pause it while its model is being chosen.
    private func updateWebsitePrewarming(preserveUnusedRootOnDeselection: Bool = false) {
        let model = selectedTask?.model ?? defaultModel
        let enabled = websitePrewarmingIsReady && WebsiteModelCatalog.inferenceSelection(for: model)?.provider == "chatgpt"
        let preserveUnusedRoot = preserveUnusedRootOnDeselection && websitePrewarmingIsReady && !enabled
        #if DEBUG
        if let observer = websitePrewarmingObserverForTesting { observer(enabled, preserveUnusedRoot); return }
        #endif
        if enabled { websiteTransport().setChatGPTPrewarmingEnabled(true) }
        else { embeddedModelTransport?.setChatGPTPrewarmingEnabled(false, preserveUnusedRoot: preserveUnusedRoot) }
    }

    /// Keep missing-provider discovery, then revalidate the selected provider's
    /// cached menu except Gemini. Cached Gemini choices wait for explicit
    /// discovery or verified human recovery; inference still verifies its model.
    /// Each provider gets one automatic attempt per launch, with one idle
    /// retry if native work interrupts discovery that is still needed.
    func refreshWebsiteModelsIfNeeded() {
        guard !cookieMaintenanceOnlyLaunch, !didStartWebsiteModelDiscovery,
              runtime != nil || websiteModelDiscovery != nil || websiteModeDiscovery != nil else { return }
        didStartWebsiteModelDiscovery = true
        updateWebsitePrewarming()
        let missing = WebsiteModelCatalog.discoveryProviders.filter { provider in
            !websiteModelChoices.contains { $0.provider == provider }
                && !websiteModeChoices.contains { $0.provider == provider }
        }
        startupWebsiteModelProviders = missing.filter { !startupWebsiteModelAttemptedProviders.contains($0) }
        requestAutomaticWebsiteModelRefresh(for: selectedTask?.model ?? defaultModel)
        scheduleStartupWebsiteModelRefresh()
    }

    func requestAutomaticWebsiteModelRefresh(for modelID: String) {
        guard didStartWebsiteModelDiscovery, !cookieMaintenanceOnlyLaunch, !isShuttingDown,
              let provider = WebsiteModelCatalog.selection(for: modelID)?.provider,
              WebsiteModelCatalog.discoveryProviders.contains(provider),
              !startupWebsiteModelAttemptedProviders.contains(provider),
              !startupWebsiteModelProviders.contains(provider) else { return }
        // A cached Gemini menu needs no extra page just because the app starts,
        // restores a chat, or changes selection. Keep those displayed choices
        // until explicit discovery or human recovery refreshes them. Every
        // inference still selects and verifies its model on its live owned page.
        if provider == "gemini", websiteModelChoices.contains(where: { $0.provider == provider }) { return }
        startupWebsiteModelProviders.append(provider)
        scheduleStartupWebsiteModelRefresh()
    }

    private func requeueInterruptedWebsiteModelDiscovery(_ intent: WebsiteModelRefreshIntent) {
        guard !intent.retryBlocked, intent.candidate == nil, intent.signInRecovery == nil, !isShuttingDown else { return }
        let provider = intent.provider
        let demanded = WebsiteModelCatalog.selection(for: selectedTask?.model ?? defaultModel)?.provider
        let cached = websiteModelChoices.contains { $0.provider == provider }
            || websiteModeChoices.contains { $0.provider == provider }
        guard demanded == provider || !cached,
              startupWebsiteModelInterruptedProviders.insert(provider).inserted else { return }
        startupWebsiteModelAttemptedProviders.remove(provider)
        if !startupWebsiteModelProviders.contains(provider) { startupWebsiteModelProviders.append(provider) }
    }

    private func scheduleStartupWebsiteModelRefresh() {
        guard didStartWebsiteModelDiscovery, !isShuttingDown,
              !startupWebsiteModelProviders.isEmpty, startupWebsiteModelRefreshTask == nil,
              startupWebsiteModelIdleObservation == nil else { return }
        let observation = UUID()
        startupWebsiteModelIdleObservation = observation
        let idle = withObservationTracking {
            humanWebsiteRecoveryIsIdle && !websiteModelsRefreshing
        } onChange: { [weak self] in
            // Observation fires before the mutation. The actor hop reads the
            // resulting state and a generation rejects superseded callbacks.
            Task { @MainActor [weak self] in
                guard let self, self.startupWebsiteModelIdleObservation == observation else { return }
                self.startupWebsiteModelIdleObservation = nil
                self.scheduleStartupWebsiteModelRefresh()
            }
        }
        guard idle else { return }
        startupWebsiteModelIdleObservation = nil
        startupWebsiteModelRefreshTask = Task { @MainActor [weak self] in
            guard let self else { return }
            defer {
                self.startupWebsiteModelRefreshTask = nil
                self.scheduleStartupWebsiteModelRefresh()
            }
            guard !Task.isCancelled, !self.isShuttingDown, self.humanWebsiteRecoveryIsIdle,
                  !self.websiteModelsRefreshing, !self.startupWebsiteModelProviders.isEmpty else { return }
            // Claim one pending demand. The discovery entry below spends its
            // launch attempt only after its current idle guard succeeds.
            let provider = self.startupWebsiteModelProviders.removeFirst()
            await self.refreshWebsiteModels(providers: [provider], retryBlocked: false)
            // Activity may begin before the refresh task enters discovery. Only
            // an actual attempt spends the launch budget; untouched demand waits.
            if !self.isShuttingDown, !self.startupWebsiteModelAttemptedProviders.contains(provider),
               !self.startupWebsiteModelProviders.contains(provider) {
                self.startupWebsiteModelProviders.insert(provider, at: 0)
            }
        }
    }

    /// Manual discovery shares recovery's idle boundary. A blocked request is
    /// dropped, not queued for automatic retry after the native turn ends.
    var canRefreshWebsiteModels: Bool { !cookieMaintenanceOnlyLaunch && humanWebsiteRecoveryIsIdle }

    /// CLI catalog reads use a separate session; they do not navigate a browser
    /// tab, open Terminal, change a chat's model, or interrupt an active turn.
    var canDiscoverCLIModels: Bool {
        runtime != nil && !cookieMaintenanceOnlyLaunch && !isShuttingDown && !approvalGateBlocksInteraction
    }

    var canConfigureKimiProfile: Bool { canRefreshWebsiteModels && !websiteModelsRefreshing }

    func switchKimiSignInProfile(from tabID: UUID) {
        guard canConfigureKimiProfile, browserSession.selectedTabID == tabID,
              browserSession.setupTab(for: .kimi)?.id == tabID else { return }
        do {
            try browserSession.openKimiSetup(usingDedicatedProfile: !browserSession.isKimiProfileTab(tabID))
            // The previous account's model choices do not verify this profile.
            websiteModelChoices.removeAll { $0.provider == "kimi" }
            WebsiteModelCatalog.save(websiteModelChoices, to: preferences)
            websiteModelCheckResults.removeValue(forKey: "kimi")
        } catch {
            websiteModelCheckResults["kimi"] = .failed(error.localizedDescription)
        }
    }

    func refreshWebsiteModels() async {
        guard canRefreshWebsiteModels else { return }
        await refreshWebsiteModels(providers: WebsiteModelCatalog.discoveryProviders, retryBlocked: true)
    }

    func refreshWebsiteModels(provider: String) async {
        guard WebsiteModelCatalog.discoveryProviders.contains(provider), canRefreshWebsiteModels else { return }
        await refreshWebsiteModels(providers: [provider], retryBlocked: true)
    }

    private var humanWebsiteRecoveryIsIdle: Bool {
        !cookieMaintenanceOnlyLaunch && !isShuttingDown && !approvalGateBlocksInteraction && activeTurnTaskIDs.isEmpty
            && !tasks.contains(where: { $0.status == .running })
            && steeringTaskIDs.isEmpty && dispatchingQueueTaskIDs.isEmpty
            && !compactionStateByTask.values.contains(where: { $0 == .running })
    }

    private func recoveryCandidateIsCurrent(_ candidate: EmbeddedBrowserSession.HumanVerificationRecoveryCandidate) -> Bool {
        humanWebsiteRecoveryIsIdle && browserSession.isHumanVerificationRecoveryCandidateCurrent(candidate)
    }

    private func recoverWebsiteModels(_ candidate: EmbeddedBrowserSession.HumanVerificationRecoveryCandidate) async {
        guard didStartWebsiteModelDiscovery, runtime != nil || websiteModelDiscovery != nil || websiteModeDiscovery != nil,
              recoveryCandidateIsCurrent(candidate) else {
            browserSession.recordHumanVerificationRecovery(candidate, phase: .superseded,
                reason: humanWebsiteRecoveryIsIdle ? .candidateRevoked : .taskActive)
            return
        }
        await refreshWebsiteModels(intents: [.init(provider: candidate.provider, retryBlocked: true, candidate: candidate)])
    }

    private func providerSignInRecoveryIsCurrent(_ recovery: ProviderSignInRecovery,
                                                 afterDiscovery: Bool = false) -> Bool {
        guard humanWebsiteRecoveryIsIdle,
              browserSession.isProviderSignInRecoveryCandidateCurrent(recovery.candidate),
              let transport = embeddedModelTransport else { return false }
        return afterDiscovery ? transport.didClearSignInRecoveryGate(recovery.gate)
            : transport.canRecoverSignInGate(recovery.gate)
    }

    private func requestProviderSignInRecovery(_ candidate: EmbeddedBrowserSession.ProviderSignInRecoveryCandidate) {
        guard didStartWebsiteModelDiscovery, !cookieMaintenanceOnlyLaunch, !isShuttingDown,
              runtime != nil || websiteModelDiscovery != nil || websiteModeDiscovery != nil,
              browserSession.isProviderSignInRecoveryCandidateCurrent(candidate),
              let gate = embeddedModelTransport?.signInRecoveryGate(provider: candidate.provider) else { return }
        // One coalesced source survives a busy AppState. No timer or failed
        // discovery can regenerate this navigation event.
        pendingProviderSignInRecovery = ProviderSignInRecovery(candidate: candidate, gate: gate)
        scheduleProviderSignInRecovery()
    }

    private func scheduleProviderSignInRecovery() {
        guard let recovery = pendingProviderSignInRecovery else { return }
        guard !isShuttingDown, browserSession.isProviderSignInRecoveryCandidateCurrent(recovery.candidate),
              embeddedModelTransport?.isSignInRecoveryGateCurrent(recovery.gate) == true else {
            pendingProviderSignInRecovery = nil
            providerSignInRecoveryIdleObservation = nil
            return
        }
        guard providerSignInRecoveryIdleObservation == nil else { return }
        if !humanWebsiteRecoveryIsIdle || websiteModelsRefreshing {
            let observation = UUID()
            providerSignInRecoveryIdleObservation = observation
            _ = withObservationTracking {
                humanWebsiteRecoveryIsIdle && !websiteModelsRefreshing
            } onChange: { [weak self] in
                Task { @MainActor [weak self] in
                    guard let self, self.providerSignInRecoveryIdleObservation == observation else { return }
                    self.providerSignInRecoveryIdleObservation = nil
                    self.scheduleProviderSignInRecovery()
                }
            }
            return
        }
        pendingProviderSignInRecovery = nil
        // Retained or uncertain owned sessions are not recovery authority.
        guard providerSignInRecoveryIsCurrent(recovery) else { return }
        Task { @MainActor [weak self] in
            guard let self,
                  self.browserSession.isProviderSignInRecoveryCandidateCurrent(recovery.candidate),
                  self.embeddedModelTransport?.isSignInRecoveryGateCurrent(recovery.gate) == true else { return }
            // No discovery has begun. Preserve an untouched event if activity
            // starts at this actor hop; a failed discovery never requeues it.
            if !self.humanWebsiteRecoveryIsIdle || self.websiteModelsRefreshing {
                if self.pendingProviderSignInRecovery == nil { self.pendingProviderSignInRecovery = recovery }
                self.scheduleProviderSignInRecovery()
                return
            }
            guard self.providerSignInRecoveryIsCurrent(recovery) else { return }
            await self.refreshWebsiteModels(intents: [.init(provider: recovery.candidate.provider,
                retryBlocked: true, candidate: nil, signInRecovery: recovery)])
        }
    }

    private func refreshWebsiteModels(providers: [String], retryBlocked: Bool) async {
        await refreshWebsiteModels(intents: providers.map { .init(provider: $0, retryBlocked: retryBlocked, candidate: nil) })
    }

    private func enqueueWebsiteModelRefresh(_ intent: WebsiteModelRefreshIntent) {
        if intent.signInRecovery != nil {
            let alreadyRecovering = websiteModelRefreshCurrentIntent.map {
                $0.provider == intent.provider && $0.retryBlocked
            } == true || websiteModelRefreshIntents.contains {
                $0.provider == intent.provider && $0.retryBlocked
            }
            if alreadyRecovering { return }
        }
        // Only this provider's intent can bypass its saved gate. A manual
        // request remains queued behind an automatic probe that may be revoked.
        if let current = websiteModelRefreshCurrentIntent, current.provider == intent.provider, current.retryBlocked {
            if let candidate = intent.candidate {
                browserSession.recordHumanVerificationRecovery(candidate, phase: .superseded,
                    reason: current.candidate == nil ? .manualRefresh : .recoveryInProgress)
                return
            }
            if !intent.retryBlocked || current.candidate == nil && current.signInRecovery == nil { return }
        }
        if let index = websiteModelRefreshIntents.firstIndex(where: { $0.provider == intent.provider }) {
            let previous = websiteModelRefreshIntents[index]
            if previous.retryBlocked {
                if let candidate = intent.candidate {
                    browserSession.recordHumanVerificationRecovery(candidate, phase: .superseded,
                        reason: previous.candidate == nil ? .manualRefresh : .recoveryInProgress)
                    return
                }
                if !intent.retryBlocked || previous.candidate == nil && previous.signInRecovery == nil { return }
            }
            guard intent.retryBlocked else { return }
            if let candidate = previous.candidate {
                browserSession.recordHumanVerificationRecovery(candidate, phase: .superseded, reason: .manualRefresh)
            }
            websiteModelRefreshIntents[index] = intent
        } else { websiteModelRefreshIntents.append(intent) }
    }

    private func humanVerificationRecoveryFailureReason(_ error: Error) -> EmbeddedHumanVerificationStore.RecoveryReport.Reason {
        guard let failure = error as? EmbeddedWebModelTransport.Failure else { return .discoveryFailed }
        switch failure {
        case .discoveryCleanupFailed: return .cleanupUnconfirmed
        case .humanVerificationRequired(.gemini): return .verificationRequired
        default: return .discoveryFailed
        }
    }

    private func refreshWebsiteModels(intents: [WebsiteModelRefreshIntent]) async {
        guard !isShuttingDown, !approvalGateBlocksInteraction else { return }
        for intent in intents { enqueueWebsiteModelRefresh(intent) }
        if let websiteModelRefreshTask {
            await websiteModelRefreshTask.value
            return
        }
        let generation = UUID()
        websiteModelRefreshGeneration = generation
        websiteModelsRefreshing = true
        updateWebsitePrewarming()
        // A launch revalidates providers one at a time. Keep prior automatic
        // failures visible while later providers succeed; an explicit refresh
        // retains its existing fresh error aggregation semantics.
        let priorErrors = intents.allSatisfy { !$0.retryBlocked }
            ? websiteModelsError?.components(separatedBy: "\n") ?? [] : []
        websiteModelsError = priorErrors.isEmpty ? nil : priorErrors.joined(separator: "\n")
        let refresh = Task<Void, Never> { @MainActor [weak self] in
            guard let self else { return }
            var errors = priorErrors
            while !self.websiteModelRefreshIntents.isEmpty {
                guard !Task.isCancelled, !self.isShuttingDown else { break }
                let intent = self.websiteModelRefreshIntents.removeFirst()
                self.websiteModelRefreshCurrentIntent = intent
                defer { self.websiteModelRefreshCurrentIntent = nil }
                let provider = intent.provider
                let requiresIdle = intent.candidate == nil
                if requiresIdle && !self.canRefreshWebsiteModels {
                    if let recovery = intent.signInRecovery, self.pendingProviderSignInRecovery == nil,
                       self.browserSession.isProviderSignInRecoveryCandidateCurrent(recovery.candidate),
                       self.embeddedModelTransport?.isSignInRecoveryGateCurrent(recovery.gate) == true {
                        self.pendingProviderSignInRecovery = recovery
                        self.scheduleProviderSignInRecovery()
                    }
                    continue
                }
                if let recovery = intent.signInRecovery,
                   !self.providerSignInRecoveryIsCurrent(recovery) { continue }
                if let candidate = intent.candidate {
                    guard self.recoveryCandidateIsCurrent(candidate) else {
                        self.browserSession.recordHumanVerificationRecovery(candidate, phase: .superseded,
                            reason: self.humanWebsiteRecoveryIsIdle ? .candidateRevoked : .taskActive)
                        continue
                    }
                    self.browserSession.recordHumanVerificationRecovery(candidate, phase: .probing, reason: .healthyHumanDocument)
                }
                var interruptedByNativeWork = false
                do {
                    // A real manual/recovery attempt also satisfies the launch
                    // budget, so a pending automatic probe cannot duplicate it.
                    self.startupWebsiteModelProviders.removeAll { $0 == provider }
                    self.startupWebsiteModelAttemptedProviders.insert(provider)
                    #if DEBUG
                    self.websiteModelRefreshObserverForTesting?(provider, intent.retryBlocked)
                    #endif
                    var validator: (@MainActor () -> Bool)?
                    if let recovery = intent.signInRecovery {
                        validator = { [weak self] in self?.providerSignInRecoveryIsCurrent(recovery) == true }
                    } else if let candidate = intent.candidate {
                        validator = { [weak self] in self?.recoveryCandidateIsCurrent(candidate) == true }
                    } else if requiresIdle {
                        // The shared idle/identity check runs before creation
                        // and immediately before a saved provider gate clears.
                        validator = { [weak self] in
                            guard self?.canRefreshWebsiteModels == true else {
                                interruptedByNativeWork = true
                                return false
                            }
                            return true
                        }
                    }
                    let choices: [WebsiteModelChoice]
                    let modes: [WebsiteModeChoice]
                    if provider == "deepseek" {
                        choices = []
                        if let discovery = self.websiteModeDiscovery { modes = try await discovery(provider) }
                        else if self.websiteModelDiscovery != nil {
                            // A synthetic named-model injection cannot authorize
                            // an unrelated live website-mode discovery.
                            throw WebsiteModelCatalog.Failure.invalidChoices
                        } else {
                            modes = try await self.websiteTransport().discoverModes(provider: provider,
                                retryBlocked: intent.retryBlocked, recoveryCandidateIsCurrent: validator)
                        }
                    } else {
                        modes = []
                        if let discovery = self.websiteModelDiscovery { choices = try await discovery(provider) }
                        else if self.websiteModeDiscovery != nil {
                            throw WebsiteModelCatalog.Failure.invalidChoices
                        } else {
                            choices = try await self.websiteTransport().discoverModels(provider: provider,
                                retryBlocked: intent.retryBlocked, recoveryCandidateIsCurrent: validator)
                        }
                    }
                    guard !Task.isCancelled, !self.isShuttingDown,
                          self.websiteModelRefreshGeneration == generation else { break }
                    guard !requiresIdle || self.canRefreshWebsiteModels else {
                        self.requeueInterruptedWebsiteModelDiscovery(intent)
                        continue
                    }
                    if let recovery = intent.signInRecovery,
                       !self.providerSignInRecoveryIsCurrent(recovery, afterDiscovery: true) { continue }
                    // Injection is not checkpoint-clearance authority. Production
                    // discovery clears only behind its cleanup/identity validator.
                    if let candidate = intent.candidate,
                       self.browserSession.savedHumanVerificationCheckpointIDs[provider] != nil {
                        self.browserSession.recordHumanVerificationRecovery(candidate, phase: .superseded, reason: .candidateRevoked)
                        continue
                    }
                    if provider == "deepseek" {
                        try WebsiteModeCatalog.validateObserved(modes, provider: provider)
                        self.websiteModeChoices = modes
                        WebsiteModeCatalog.save(modes, to: self.preferences)
                    } else {
                        try WebsiteModelCatalog.validateObserved(choices, provider: provider)
                        self.websiteModelChoices.removeAll { $0.provider == provider }
                        self.websiteModelChoices.append(contentsOf: choices)
                        WebsiteModelCatalog.save(self.websiteModelChoices, to: self.preferences)
                    }
                    self.websiteModelCheckResults.removeValue(forKey: provider)
                    errors.removeAll { $0.hasPrefix(WebsiteModelCatalog.providerLabel(provider) + ": ") }
                    self.retireWebsiteModelSelections()
                    if intent.signInRecovery != nil, self.canRefreshWebsiteModels {
                        self.websiteModelRefreshIntents.removeAll {
                            $0.provider == provider && $0.retryBlocked && $0.candidate == nil && $0.signInRecovery == nil
                        }
                    }
                    if let candidate = intent.candidate {
                        self.browserSession.recordHumanVerificationRecovery(candidate, phase: .verified, reason: .healthyHumanDocument)
                        // A verified recovery can satisfy an overlapping manual
                        // refresh without creating another provider page. Keep
                        // the request if its human source or idle state changed.
                        if intent.retryBlocked, self.canRefreshWebsiteModels,
                           self.browserSession.isHumanVerificationRecoverySourceCurrentAfterDiscovery(candidate) {
                            self.websiteModelRefreshIntents.removeAll {
                                $0.provider == provider && $0.retryBlocked && $0.candidate == nil
                            }
                        }
                    }
                } catch is CancellationError {
                    if !Task.isCancelled, requiresIdle, interruptedByNativeWork || !self.canRefreshWebsiteModels {
                        self.requeueInterruptedWebsiteModelDiscovery(intent)
                    }
                    if let candidate = intent.candidate {
                        self.browserSession.recordHumanVerificationRecovery(candidate,
                            phase: Task.isCancelled ? .cancelled : .superseded,
                            reason: Task.isCancelled ? .cancelled : .candidateRevoked)
                    }
                    if Task.isCancelled { break }
                } catch {
                    guard !self.isShuttingDown, self.websiteModelRefreshGeneration == generation else { break }
                    var message = error.localizedDescription
                    if (error as? EmbeddedWebModelTransport.Failure) == .signInRequired, self.canRefreshWebsiteModels {
                        // A verified sign-out ends this account's catalog. Preserve saved
                        // task IDs and retain the last good catalog for transient errors.
                        if provider == "deepseek" {
                            self.websiteModeChoices.removeAll { $0.provider == provider }
                            WebsiteModeCatalog.save(self.websiteModeChoices, to: self.preferences)
                        } else {
                            self.websiteModelChoices.removeAll { $0.provider == provider }
                            WebsiteModelCatalog.save(self.websiteModelChoices, to: self.preferences)
                        }
                    }
                    if provider == "kimi", (error as? EmbeddedWebModelTransport.Failure) == .signInRequired {
                        message = "Sign in to Kimi on the setup tab, then choose Load models."
                    }
                    if let candidate = intent.candidate {
                        self.browserSession.recordHumanVerificationRecovery(candidate, phase: .blocked,
                            reason: self.humanVerificationRecoveryFailureReason(error))
                    }
                    if !Task.isCancelled && (!requiresIdle || self.canRefreshWebsiteModels) {
                        self.websiteModelCheckResults[provider] = (error as? EmbeddedWebModelTransport.Failure) == .signInRequired
                            ? .signInRequired(message) : .failed(message)
                    }
                    errors.append("\(WebsiteModelCatalog.providerLabel(provider)): \(message)")
                }
            }
            guard self.websiteModelRefreshGeneration == generation else { return }
            self.websiteModelsError = errors.isEmpty ? nil : errors.joined(separator: "\n")
            self.websiteModelsRefreshing = false
            self.updateWebsitePrewarming()
            self.websiteModelRefreshTask = nil
            self.websiteModelRefreshGeneration = nil
            self.websiteModelRefreshIntents = []
            self.websiteModelRefreshCurrentIntent = nil
        }
        websiteModelRefreshTask = refresh
        await refresh.value
    }

    /// Settings is rendered inside the privileged UI document. Temporarily
    /// remove the sibling pane so it cannot cover or interact through Settings.
    var shouldPresentBrowserPane: Bool {
        (isBrowserPresented || primaryBrowserID != nil) && presentedSheet != .settings
    }

    var selectedEntry: TimelineEntry? {
        guard let selectedEntryID else { return nil }
        return selectedTask?.entries.first { $0.id == selectedEntryID }
    }

    /// Outbound document disclosure is always a human decision. Other Full
    /// Access approvals retain their normal automatic-delivery behavior.
    var presentedApproval: ActionApprovalRequest? {
        guard resolvingApprovalIDs.isEmpty else { return nil }
        return pendingApprovals.first { accessMode == .askEveryTime || $0.requiresExplicitReview }
    }

    var approvalGateBlocksInteraction: Bool {
        (accessMode == .askEveryTime && (!pendingApprovals.isEmpty || !resolvingApprovalIDs.isEmpty))
            || pendingApprovals.contains(where: \.requiresExplicitReview)
            || resolvingApprovalIDs.contains { approvalAttemptRequests[$0]?.requiresExplicitReview == true }
    }

    struct SavedChatSelection: Codable, Equatable {
        let id: String
        var error: String?
        var restoringTitle: String?
    }

    func selectSidebarChat(_ id: String) {
        guard !approvalGateBlocksInteraction, presentedSheet == nil, !isShuttingDown else { return }
        let destination = workspaceTabs
        let tab = WorkspaceTabID.agent(id)
        if let owner = workspaceWindows.owner(of: tab), owner !== destination {
            // The sidebar selects here. Keep one owner for the tab, but don't
            // reinterpret the click as a request to focus its previous window.
            guard transferTabs([tab], from: owner, to: destination) else { return }
        }
        if tasks.contains(where: { $0.id == id }) { selectTask(id); return }
        if waitingForWorkspaceHistory && workspaceTabs.order.contains(.agent(id)) {
            selectTask(id)
            if case .failed = connectionState { startRuntimeIfNeeded() }
            return
        }
        guard savedChats.contains(where: { $0.id == id }), let runtime,
              savedChatSelection?.id != id || savedChatSelection?.error != nil else { return }
        selectTask(nil)
        savedChatSelection = SavedChatSelection(id: id)
        let revision = taskSelectionRevision
        Task {
            do {
                var chat = try await runtime.readSavedChat(id)
                guard chat.id == id else { throw CocoaError(.coderReadCorrupt) }
                guard !isShuttingDown, taskSelectionRevision == revision, savedChatSelection?.id == id else { return }
                stitchModelSwitchHistory(onto: &chat)
                restoreThreadSelection(&chat)
                if !tasks.contains(where: { $0.id == id }) { tasks.append(chat) }
                savedChats.removeAll { $0.id == id }
                selectTask(id)
                syncTaskAndTurnsToServer(taskID: id)
            } catch {
                guard !isShuttingDown, taskSelectionRevision == revision, savedChatSelection?.id == id else { return }
                savedChatSelection?.error = error.localizedDescription
            }
        }
    }

    func selectTask(_ id: AgentTask.ID?) {
        guard !workspaceTabs.isClosed, id.flatMap({ workspaceWindows.owner(of: .agent($0)) }).map({ $0 === workspaceTabs }) != false else { return }
        if workspaceTabs.spacesEnabled, let id, workspaceTabs.order.contains(.agent(id)) {
            let index = workspaceTabs.spaceIndex(for: .agent(id))
            if index != workspaceTabs.activeIndex {
                guard canChangeSpace else { return }
                selectSpace(workspaceTabs.spaces[index].id)
            }
        }
        workspaceTabs.browserIsPrimary = false
        if let id { workspaceTabs.open(.agent(id), keepAgentSlot: !mixesBrowserTabsInSidebar) }
        updateSelectedConversation(id, acknowledging: true)
    }

    func updateSelectedConversation(_ id: AgentTask.ID?, acknowledging: Bool) {
        if acknowledging { revealChatPane() }
        else { workspaceTabs.expandedBrowserRailCollapsed = nil }
        workspaceTabs.showsNewAgent = false
        savedChatSelection = nil
        taskSelectionRevision &+= 1
        selectedTaskID = id
        if acknowledging, let id { markTaskCompletionRead(taskID: id) }
        requestAutomaticWebsiteModelRefresh(for: selectedTask?.model ?? defaultModel)
        updateWebsitePrewarming()
        selectedEntryID = selectedTask?.entries.last?.id
        reviewGeneration &+= 1
        reviewRefresh?.cancel()
        review = nil
        if isReviewPresented, let id { requestReviewRefresh(taskID: id) }
    }

    func unreadCompletionID(for taskID: AgentTask.ID) -> String? {
        guard let task = tasks.first(where: { $0.id == taskID }),
              let threadID = ChatUnreadCompletionStore.identity(task.runtimeThreadID),
              let record = unreadCompletions[threadID], record.hasUnreadCompletion else { return nil }
        return record.completionID
    }

    func hasUnreadCompletion(for taskID: AgentTask.ID) -> Bool {
        unreadCompletionID(for: taskID) != nil
    }

    /// The bridge additionally proves native window visibility/focus. Exact
    /// completion identity prevents an old rendered snapshot reading a new turn.
    @discardableResult
    func acknowledgeTaskCompletion(taskID: AgentTask.ID, completionID: String) -> Bool {
        guard primaryBrowserID == nil, !workspaceTabs.isBrowserExpanded, selectedTaskID == taskID, !isBusy(taskID: taskID),
              tasks.first(where: { $0.id == taskID })?.status == .completed,
              unreadCompletionID(for: taskID) == completionID else { return false }
        return markTaskCompletionRead(taskID: taskID)
    }

    @discardableResult
    private func markTaskCompletionRead(taskID: AgentTask.ID) -> Bool {
        guard let task = tasks.first(where: { $0.id == taskID }),
              let threadID = ChatUnreadCompletionStore.identity(task.runtimeThreadID),
              var record = unreadCompletions[threadID], record.hasUnreadCompletion else { return false }
        record.hasUnreadCompletion = false
        var next = unreadCompletions; next[threadID] = record
        // A failed write cannot pretend that a durable unread marker was read.
        guard persistUnreadCompletions(next) else { return false }
        unreadCompletions = next
        return true
    }

    private func persistUnreadCompletions(_ records: [String: ChatUnreadCompletionStore.Record]) -> Bool {
        do {
            guard unreadCompletionStoreLoaded else { throw ChatUnreadCompletionStore.Failure.invalid }
            try unreadCompletionStore?.save(records)
            unreadCompletionPersistenceFailed = false
            return true
        } catch {
            unreadCompletionPersistenceFailed = true
            Self.unreadLog.error("chatReadState operation=save result=failed")
            return false
        }
    }

    private func bindTaskThread(taskID: AgentTask.ID, threadID: String) -> Bool {
        guard let stable = ChatUnreadCompletionStore.identity(threadID),
              let index = tasks.firstIndex(where: { $0.id == taskID }),
              tasks[index].runtimeThreadID == nil
                || ChatUnreadCompletionStore.identity(tasks[index].runtimeThreadID) == stable else { return false }
        if let origin = runtimeHandoffOrigin(for: tasks[index]) {
            rememberRuntimeHandoff(origin, threadID: stable)
        }
        workspaceTabs.bindAgent(draft: taskID, thread: stable)
        tasks[index].runtimeThreadID = stable
        if boundModelByTask[taskID] == nil { boundModelByTask[taskID] = tasks[index].model }
        let previousQueueThread = modelSwitchRecord(for: tasks[index])?.pendingSourceThreadID
        rebindPersistedQueue(draftID: taskID, threadID: stable, from: previousQueueThread)
        rebindModelSwitchRecord(taskID: taskID, threadID: stable)
        rememberThreadSelection(tasks[index])
        bindFirstMessage(taskID: taskID, threadID: stable)
        syncChatRebindToServer(taskID: taskID, draftID: taskID, threadID: stable)
        saveWorkspace()
        return true
    }

    /// Remember the native user's choice across launches. Missing or invalid
    /// preferences start in Ask; the web bridge cannot change this preference.
    @discardableResult
    func setAccessMode(_ mode: AccessMode) -> Bool {
        guard !isShuttingDown, accessMode != mode else { return false }
        let approvalWasPresented = presentedApproval != nil
        accessMode = mode
        preferences.set(mode.rawValue, forKey: Self.accessModePreferenceKey)
        accessModeGeneration &+= 1
        automaticApprovalAttemptedRequests.removeAll()
        automaticApprovalError = nil
        dismissSettingsIfApprovalBlocksInteraction()
        if mode == .fullAccess {
            claimPendingAutomaticApprovals(settlePresentedApproval: approvalWasPresented)
        }
        return true
    }

    /// Settings must never cover or disable the native controls for an Ask-mode
    /// approval. Keep this guard in state so native commands and bridge actions
    /// cannot reopen Settings while an approval is pending or settling.
    @discardableResult
    func presentSettings() -> Bool {
        guard !approvalGateBlocksInteraction else {
            presentedSheet = nil
            return false
        }
        refreshAutomationPermissions()
        if runtime != nil {
            Task { @MainActor [weak self] in await self?.workspaceAccount.refresh() }
        }
        presentedSheet = .settings
        return true
    }

    private func dismissSettingsIfApprovalBlocksInteraction() {
        if approvalGateBlocksInteraction {
            for window in workspaceWindows.all {
                window.presentedSheet = nil
                window.isAPIProvidersPresented = false
            }
        }
    }

    func canStartFresh(_ task: AgentTask) -> Bool {
        task.id == selectedTaskID && primaryBrowserID == nil && !isShuttingDown && !approvalGateBlocksInteraction
            && presentedSheet == nil && task.runtimeThreadID != nil && !isBusy(taskID: task.id)
            && workspaceTabs.order.contains(.agent(task.id)) && queuedPrompts[task.id, default: []].isEmpty
            && currentWebsiteSessionCleanupReceipt(taskID: task.id)?.outcome != .unconfirmed
    }

    func startFresh(taskID: String) {
        guard let old = selectedTask, old.id == taskID, canStartFresh(old) else { return }
        let fresh = AgentTask(title: "Untitled task", summary: "", status: .draft, workspace: old.workspace, model: old.model, thinkingEffort: old.thinkingEffort)
        if workspaceTabs !== workspaceWindows.primary { workspaceTabs.temporaryDraftIDs.insert(fresh.id) }
        tasks.insert(fresh, at: 0)
        workspaceTabs.startConversation(after: old, newID: fresh.id)
        updateSelectedConversation(fresh.id, acknowledging: false)
        syncStartFreshToServer(oldTask: old, newTask: fresh)
    }

    func saveAgentSettings(taskID: String, name: String, instructions: String) {
        guard !isShuttingDown, !approvalGateBlocksInteraction, primaryBrowserID == nil,
              let task = selectedTask, task.id == taskID, name.utf8.count <= 256, instructions.utf8.count <= 4096 else { return }
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, !name.contains(where: { $0.isNewline }) else { return }
        var agent = workspaceTabs.agent(for: task) ?? .init(name: name)
        agent.name = name
        agent.instructions = instructions.trimmingCharacters(in: .whitespacesAndNewlines)
        workspaceTabs.setAgent(agent, for: task)
        syncAgentProfileToServer(taskID: task.id)
    }

    func openAgentHistory(taskID: String, conversationID: String) {
        guard let task = selectedTask, task.id == taskID, primaryBrowserID == nil,
              workspaceTabs.agent(for: task)?.history.contains(where: { $0.id == conversationID }) == true else { return }
        let local = tasks.first { $0.runtimeThreadID?.lowercased() == conversationID.lowercased() }?.id
        let saved = savedChats.first { $0.id.lowercased() == conversationID.lowercased() }?.id
        if let id = local ?? saved {
            selectSidebarChat(id)
        } else {
            openRemoteArchivedConversation(taskID: taskID, conversationID: conversationID)
        }
    }

    @discardableResult
    func presentNewAgent() -> AgentTask {
        revealChatPane()
        let draft = workspaceTabs.newAgentDraft ?? .init(task: AgentTask(
            title: "Untitled task", summary: "A new local task", status: .draft,
            workspace: "No workspace selected", model: defaultModel, thinkingEffort: defaultThinkingEffort
        ))
        workspaceTabs.newAgentDraft = draft
        workspaceTabs.launcherChat = .init(taskID: draft.task.id, unsentDraft: nil)
        workspaceTabs.showsNewAgent = true
        savedChatSelection = nil
        taskSelectionRevision &+= 1
        updateWebsitePrewarming(preserveUnusedRootOnDeselection: true)
        composerText = composerDrafts[draft.task.id] ?? ""
        reviewGeneration &+= 1
        reviewRefresh?.cancel()
        review = nil
        return draft.task
    }

    enum NewAgentLaunchError: LocalizedError {
        case unavailableModel, invalidPrompt
        var errorDescription: String? {
            switch self {
            case .unavailableModel: "Choose an available model in New Agent before sending. Your earlier draft is saved in this window."
            case .invalidPrompt: "Shorten the message before sending."
            }
        }
    }

    func launchNewAgent(prompt: String) throws -> LauncherChat {
        guard !prompt.isEmpty else { return LauncherChat(taskID: presentNewAgent().id, unsentDraft: nil) }
        // An explicit launcher request must never send or overwrite a different unsent message.
        let parked = workspaceTabs.newAgentDraft.flatMap { draft in
            composerDrafts[draft.task.id]?.isEmpty == false ? draft : nil
        }
        if parked != nil {
            guard validatedPrompt(prompt) != nil else { throw NewAgentLaunchError.invalidPrompt }
            guard LocalModelOption.availableForNewPrompt(defaultModel, thinkingEffort: defaultThinkingEffort, in: modelOptions) else {
                throw NewAgentLaunchError.unavailableModel
            }
            workspaceTabs.newAgentDraft = nil
        }
        let task = presentNewAgent()
        if LocalModelOption.availableForNewPrompt(task.model, thinkingEffort: task.thinkingEffort, in: modelOptions),
           acceptPrompt(prompt: prompt, taskID: task.id, requestID: UUID().uuidString) {
            workspaceTabs.newAgentDraft = parked
            return LauncherChat(taskID: task.id, unsentDraft: nil)
        }
        if let parked {
            workspaceTabs.newAgentDraft = parked
            throw NewAgentLaunchError.invalidPrompt
        }
        composerDrafts[task.id] = prompt
        return LauncherChat(taskID: task.id, unsentDraft: prompt)
    }

    /// Only an accepted first submission promotes the window's draft into the workspace.
    @discardableResult
    func registerSubmittedTask(_ id: String) -> Bool {
        if tasks.contains(where: { $0.id == id }) { return true }
        guard !workspaceTabs.isClosed, let draft = workspaceTabs.newAgentDraft, draft.task.id == id else { return false }
        let wasVisible = workspaceTabs.showsNewAgent
        workspaceTabs.newAgentDraft = nil
        workspaceTabs.showsNewAgent = false
        if workspaceTabs !== workspaceWindows.primary { workspaceTabs.temporaryDraftIDs.insert(id) }
        tasks.insert(draft.task, at: 0)
        if let profile = draft.profile { workspaceTabs.setAgent(profile, for: draft.task) }
        if wasVisible {
            workspaceTabs.selectedTaskID = id
            workspaceTabs.browserIsPrimary = false
            selectedEntryID = nil
        }
        workspaceTabs.open(.agent(id))
        return true
    }

    func toggleReview() {
        guard !approvalGateBlocksInteraction else { return }
        isReviewPresented.toggle()
        if isReviewPresented, let selectedTaskID { requestReviewRefresh(taskID: selectedTaskID) }
        else {
            reviewGeneration &+= 1
            reviewRefresh?.cancel()
        }
    }

    func setReviewScope(_ scope: FileReviewScope, taskID: String) {
        guard taskID == selectedTaskID else { return }
        let reference = review?.reference ?? "HEAD"
        review = AppReviewState(taskID: taskID, scope: scope, reference: reference)
        requestReviewRefresh(taskID: taskID)
    }

    func setReviewReference(_ reference: String, taskID: String) {
        guard taskID == selectedTaskID, reference.utf8.count <= 1_024 else { return }
        if review == nil { review = AppReviewState(taskID: taskID, scope: .branch, reference: "HEAD") }
        review?.reference = reference.trimmingCharacters(in: .whitespacesAndNewlines)
        requestReviewRefresh(taskID: taskID)
    }

    func requestReviewRefresh(taskID: String) {
        guard taskID == selectedTaskID, isReviewPresented else { return }
        reviewGeneration &+= 1
        if !reviewMutationTaskIDs.isEmpty {
            reviewNeedsRefresh.insert(taskID)
            return
        }
        let previous = reviewRefresh
        previous?.cancel()
        reviewRefresh = Task { @MainActor [weak self] in
            // Coalesce event wakeups without overlapping retained Git reads.
            await previous?.value
            guard !Task.isCancelled else { return }
            await self?.refreshReview(taskID: taskID)
        }
    }

    func refreshReview(taskID: String) async {
        guard !Task.isCancelled, !isShuttingDown, isReviewPresented, taskID == selectedTaskID,
              let task = tasks.first(where: { $0.id == taskID }) else { return }
        reviewGeneration &+= 1
        let generation = reviewGeneration
        var current = review?.taskID == taskID ? review! : AppReviewState(taskID: taskID, scope: .lastTurn, reference: "HEAD")
        current.loading = true
        current.error = nil
        current.snapshot = nil
        review = current
        do {
            let lastTurn = task.turnDiffs.last
            let completedChanges = task.entries.filter {
                lastTurn != nil && $0.turnID == lastTurn?.id && $0.toolEvent?.name == "fileChange"
                    && $0.toolEvent?.status == .succeeded
            }.flatMap { $0.fileChanges ?? [] }
            let snapshot = try await reviewService.load(workspace: task.workspace, scope: current.scope,
                reference: current.reference.isEmpty ? nil : current.reference,
                turnDiff: lastTurn?.diff, turnChanges: completedChanges)
            guard !Task.isCancelled, generation == reviewGeneration, selectedTaskID == taskID, isReviewPresented else { return }
            review?.snapshot = snapshot
            review?.loading = false
        } catch {
            guard !Task.isCancelled, generation == reviewGeneration, selectedTaskID == taskID else { return }
            review?.loading = false
            review?.error = error.localizedDescription
        }
    }

    /// Applies only the exact patch held by the native service. Web content
    /// supplies opaque receipt IDs, never paths, replacement text or Git flags.
    func mutateReview(taskID: String, snapshotID: String, operation: FileReviewOperation,
                      fileID: String?, hunkID: String?) async {
        guard !isShuttingDown, !approvalGateBlocksInteraction, !isBusy(taskID: taskID),
              taskID == selectedTaskID, review?.taskID == taskID, review?.snapshot?.id == snapshotID,
              review?.loading == false else { return }
        reviewMutationTaskIDs.insert(taskID)
        defer {
            reviewMutationTaskIDs.remove(taskID)
            if reviewMutationTaskIDs.isEmpty {
                let pending = reviewNeedsRefresh
                reviewNeedsRefresh.removeAll()
                if let selectedTaskID, pending.contains(selectedTaskID) {
                    requestReviewRefresh(taskID: selectedTaskID)
                }
            }
            Task { @MainActor [weak self] in await self?.drainQueue(taskID: taskID) }
        }
        reviewGeneration &+= 1
        let generation = reviewGeneration
        review?.loading = true
        review?.error = nil
        do {
            let snapshot = try await reviewService.mutate(snapshotID: snapshotID, operation: operation, fileID: fileID, hunkID: hunkID)
            guard generation == reviewGeneration, selectedTaskID == taskID else { return }
            review?.snapshot = snapshot
            review?.loading = false
        } catch {
            guard generation == reviewGeneration, selectedTaskID == taskID else { return }
            review?.loading = false
            review?.snapshot = nil
            review?.error = error.localizedDescription
        }
    }

    func reviewFileURL(taskID: String, snapshotID: String, fileID: String) async throws -> URL? {
        guard taskID == selectedTaskID, review?.taskID == taskID, review?.snapshot?.id == snapshotID,
              review?.loading == false else { return nil }
        return try await reviewService.fileURL(snapshotID: snapshotID, fileID: fileID)
    }

    func reportReviewError(_ message: String, taskID: String) {
        guard selectedTaskID == taskID else { return }
        review?.error = message
    }

    var canChooseTaskWorkspace: Bool {
        guard let task = selectedTask else { return false }
        return task.status == .draft && task.entries.isEmpty && !isBusy(taskID: task.id)
    }

    func setTaskWorkspace(_ url: URL, taskID: String) async throws {
        guard taskID == selectedTaskID, canChooseTaskWorkspace, url.isFileURL,
              let runtime else { return }
        try await runtime.configureWorkspace(path: url.path, forTaskID: backendTaskID(for: taskID))
        if workspaceTabs.newAgentDraft?.task.id == taskID {
            workspaceTabs.newAgentDraft?.task.workspace = url.path
            return
        }
        guard taskID == selectedTaskID, let index = tasks.firstIndex(where: { $0.id == taskID }), tasks[index].status == .draft,
              tasks[index].entries.isEmpty else { return }
        tasks[index].workspace = url.path
        saveWorkspace()
        if isReviewPresented { requestReviewRefresh(taskID: taskID) }
    }

    private func rememberDefaultModel(_ modelID: String, thinkingEffort: String? = nil) {
        defaultThinkingEffort = thinkingEffort
        preferences.set(thinkingEffort.map { [modelID: $0] }, forKey: Self.defaultEffortPreferenceKey)
        defaultModel = modelID
        preferences.set(modelID, forKey: Self.defaultModelPreferenceKey)
    }

    func rememberThreadSelection(_ task: AgentTask) {
        guard let thread = task.runtimeThreadID else { return }
        threadModelSelections[thread.lowercased()] = .init(model: task.model, threadModel: boundModelByTask[task.id] ?? task.model)
        threadThinkingSelections[thread.lowercased()] = task.thinkingEffort.map { .init(model: task.model, effort: $0) }
    }

    func restoreThreadSelection(_ task: inout AgentTask) {
        guard let key = task.runtimeThreadID?.lowercased() else { return }
        let choice = threadModelSelections[key], effort = threadThinkingSelections[key]
        // Picking another provider is not a thread migration. Only the next
        // submission may perform the handoff, using the original backend.
        if boundModelByTask[task.id] == nil { boundModelByTask[task.id] = choice?.threadModel ?? task.model }
        guard let selected = choice?.model ?? effort?.model else { return }
        task.model = selected
        task.thinkingEffort = effort?.model == selected ? effort?.effort : nil
    }

    @discardableResult
    func setDefaultModel(_ modelID: String, thinkingEffort: String? = nil) -> Bool {
        guard let option = modelOptions.first(where: { $0.id == modelID }),
              option.available != false, option.selectable != false, option.allowsThinkingEffort(thinkingEffort) else { return false }
        rememberDefaultModel(modelID, thinkingEffort: thinkingEffort)
        requestAutomaticWebsiteModelRefresh(for: modelID)
        updateWebsitePrewarming()
        return true
    }

    @discardableResult
    func setTaskModel(_ modelID: String, taskID: AgentTask.ID, thinkingEffort: String? = nil) -> Bool {
        guard let option = modelOptions.first(where: { $0.id == modelID }), option.available != false,
              option.selectable != false, option.allowsThinkingEffort(thinkingEffort), canChangeModel(for: taskID) else { return false }
        if workspaceTabs.newAgentDraft?.task.id == taskID {
            workspaceTabs.newAgentDraft?.task.model = modelID
            workspaceTabs.newAgentDraft?.task.thinkingEffort = thinkingEffort
            rememberDefaultModel(modelID, thinkingEffort: thinkingEffort)
            requestAutomaticWebsiteModelRefresh(for: modelID)
            updateWebsitePrewarming()
            return true
        }
        guard let index = tasks.firstIndex(where: { $0.id == taskID }) else { return false }
        pendingRemoteModelByTask.removeValue(forKey: taskID)
        if tasks[index].runtimeThreadID != nil, boundModelByTask[taskID] == nil {
            boundModelByTask[taskID] = tasks[index].model
        }
        rememberDefaultModel(modelID, thinkingEffort: thinkingEffort)
        let changedModel = tasks[index].model != modelID
        let changedEffort = tasks[index].thinkingEffort != thinkingEffort
        tasks[index].thinkingEffort = thinkingEffort
        tasks[index].model = modelID
        rememberThreadSelection(tasks[index])
        if !changedModel && !changedEffort {
            saveWorkspace()
            return true
        }
        if var record = firstMessages[taskID.lowercased()], tasks[index].runtimeThreadID == nil {
            record.metadata = .init(tasks[index])
            saveFirstMessage(record, taskID: taskID)
        }
        saveWorkspace()
        syncAgentProfileToServer(taskID: taskID, includeAvatar: false, bumpUpdatedAt: true)
        guard changedModel else { return true }
        requestAutomaticWebsiteModelRefresh(for: modelID)
        updateWebsitePrewarming()
        contextUsageByTask.removeValue(forKey: taskID)
        compactionStateByTask.removeValue(forKey: taskID)
        return true
    }

    func canChangeModel(for taskID: AgentTask.ID) -> Bool {
        (workspaceTabs.newAgentDraft?.task.id == taskID || tasks.contains(where: { $0.id == taskID }))
            && !isBusy(taskID: taskID)
            && queuedPrompts[taskID, default: []].allSatisfy {
                $0.status == .failed && $0.deliveryUncertain == false
            }
    }

    func isBusy(taskID: AgentTask.ID) -> Bool {
        tasks.contains(where: { $0.id == taskID && $0.status == .running })
            || activeTurnTaskIDs.contains(taskID)
            || compactionStateByTask[taskID] == .running
            || pendingApprovals.contains(where: { $0.taskID == nil || $0.taskID == taskID })
            || !resolvingApprovalIDs.isEmpty
            || steeringTaskIDs.contains(taskID)
            || reviewMutationTaskIDs.contains(taskID)
            || websiteSessionCleanupTaskIDs.contains(taskID)
    }

    /// A cleanup retry never resumes the failed turn or drains its prompt queue.
    func canRetryWebsiteSessionCleanup(taskID: AgentTask.ID) -> Bool {
        guard runtime != nil, !isShuttingDown,
              case .connected = connectionState,
              !approvalGateBlocksInteraction, pendingApprovals.isEmpty, resolvingApprovalIDs.isEmpty,
              !isBusy(taskID: taskID), !interruptingTaskIDs.contains(taskID),
              !dispatchingQueueTaskIDs.contains(taskID),
              !queuedPrompts[taskID, default: []].contains(where: { $0.status == .sending }),
              let task = tasks.first(where: { $0.id == taskID }),
              task.status == .waiting || task.status == .failed,
              let lastUser = task.entries.lastIndex(where: { $0.kind == .user })
        else { return false }
        if let receipt = currentWebsiteSessionCleanupReceipt(taskID: taskID) {
            guard receipt.outcome == .unconfirmed
                    || (receipt.outcome == .closed && receipt.isTransactionLinked && !receipt.receiptSaved)
                    || (receipt.isPrecreationRejectionLinked && receipt.isValid && !receipt.receiptSaved) else { return false }
            if receipt.provider != nil, receipt.route != nil,
               receipt.modelID.map(LocalModelCatalog.isWebBrowser) == true { return true }
        }
        guard LocalModelCatalog.isWebBrowser(task.model) else { return false }
        return task.entries[lastUser...].contains {
            $0.kind == .system && ["Agent error", "Website session cleanup unconfirmed"].contains($0.title)
        }
    }

    func currentWebsiteSessionCleanupReceipt(taskID: AgentTask.ID) -> WebsiteSessionCleanupReceipt? {
        guard let receipt = websiteSessionCleanupReceipts[taskID],
              let task = tasks.first(where: { $0.id == taskID }),
              let user = task.entries.last(where: { $0.kind == .user }) else { return nil }
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        guard let observedAt = formatter.date(from: receipt.timestamp), observedAt >= user.timestamp else { return nil }
        return receipt
    }

    /// Claim synchronously at the UI boundary so duplicate clicks and queued
    /// submissions cannot race the cleanup-only runtime call.
    @discardableResult
    func requestWebsiteSessionCleanup(taskID: AgentTask.ID) -> Bool {
        guard canRetryWebsiteSessionCleanup(taskID: taskID), let runtime else { return false }
        websiteSessionCleanupTaskIDs.insert(taskID)
        pauseQueue(taskID: taskID)
        let runtimeTaskID = backendTaskID(for: taskID)
        Task { @MainActor [weak self] in
            let receipt = await runtime.retryWebsiteSessionCleanup(taskID: runtimeTaskID)
            guard let self else { return }
            self.websiteSessionCleanupTaskIDs.remove(taskID)
            guard !self.isShuttingDown, receipt.isValid,
                  receipt.taskID == runtimeTaskID.lowercased() || receipt.taskID == taskID.lowercased(),
                  let index = self.tasks.firstIndex(where: { $0.id == taskID }) else { return }
            self.recordWebsiteSessionCleanupReceipt(receipt, taskID: taskID)
            // The runtime persists the finite receipt separately. This local
            // timeline copy displays that same attempt, without replaying it.
            let entryID = "website-session-cleanup-" + receipt.attemptID
            guard !self.tasks[index].entries.contains(where: { $0.id == entryID }) else { return }
            let body: String
            switch receipt.outcome {
            case .closed:
                body = "Kolmogor confirmed that this task's owned website session is closed. Your local chat is retained."
            case .noOwnedSession:
                body = "Kolmogor currently has no owned website session for this task. This does not confirm whether an earlier website conversation was deleted."
            case .unconfirmed:
                body = "Kolmogor could not confirm website session cleanup. The task remains paused."
            }
            let entry = TimelineEntry(id: entryID, kind: .system, title: "Website session cleanup",
                body: body + " No prompt was sent and the model was not restarted."
                    + (receipt.receiptSaved ? "" : " The cleanup receipt could not be saved locally."))
            self.tasks[index].entries.append(entry)
            self.tasks[index].updatedAt = max(self.tasks[index].updatedAt, entry.timestamp)
            if self.selectedTaskID == taskID { self.selectedEntryID = entry.id }
        }
        return true
    }

    private func recordWebsiteSessionCleanupReceipt(_ receipt: WebsiteSessionCleanupReceipt, taskID: AgentTask.ID) {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        guard let timestamp = formatter.date(from: receipt.timestamp) else { return }
        if let current = websiteSessionCleanupReceipts[taskID] {
            if current.attemptID == receipt.attemptID {
                var saved = current
                saved.receiptSaved = true
                guard !current.receiptSaved, receipt.receiptSaved, receipt == saved else { return }
            } else if let currentTimestamp = formatter.date(from: current.timestamp), timestamp <= currentTimestamp { return }
        }
        websiteSessionCleanupReceipts[taskID] = receipt
    }

    private func projectWebsiteSessionCleanupReceipt(_ receipt: WebsiteSessionCleanupReceipt) {
        guard receipt.isValid else { return }
        let logical = logicalTaskID(forBackendTaskID: receipt.taskID).lowercased()
        let task = tasks.first(where: { $0.id.lowercased() == receipt.taskID || $0.id.lowercased() == logical })
            ?? receipt.threadID.flatMap { thread in
                let mapped = logicalTaskID(forBackendTaskID: thread).lowercased()
                return tasks.first(where: { $0.id.lowercased() == thread || $0.id.lowercased() == mapped })
            }
        if let task {
            // A persisted thread match is presentation provenance, never a
            // recreation of the receipt's old live website-session association.
            recordWebsiteSessionCleanupReceipt(receipt, taskID: task.id)
        }
    }

    func activeTurnStartedAt(for taskID: AgentTask.ID) -> TimeInterval? {
        if activeTurnTaskIDs.contains(taskID), let timing = activeTurnTimings[taskID] {
            return timing.startedAt.timeIntervalSince1970
        }
        if tasks.contains(where: { $0.id == taskID && $0.status == .running }),
           let remote = remoteActiveTurnTimings[taskID] {
            return remote.startedAt.timeIntervalSince1970
        }
        return nil
    }

    func activeActivityGroupID(for taskID: AgentTask.ID) -> String? {
        if activeTurnTaskIDs.contains(taskID), let timing = activeTurnTimings[taskID] {
            return timing.userEntryID
        }
        if tasks.contains(where: { $0.id == taskID && $0.status == .running }),
           let remote = remoteActiveTurnTimings[taskID] {
            return remote.userEntryID
        }
        return nil
    }

    func currentLocalTurnStartedAt(for taskID: AgentTask.ID) -> Date? {
        activeTurnTimings[taskID]?.startedAt
    }

    func canStartQueuedTurn(taskID: String) -> Bool {
        guard queueRecoveryPhase(for: taskID) == nil,
              tasks.first(where: { $0.id == taskID })?.restartInterruptedTurnID == nil,
              queuedPrompts[taskID]?.isEmpty == false, case .connected = connectionState else { return false }
        return runtime != nil && !isShuttingDown && !approvalGateBlocksInteraction
            && !isBusy(taskID: taskID) && !interruptingTaskIDs.contains(taskID)
            && !dispatchingQueueTaskIDs.contains(taskID) && !missingRuntimeThreads.contains(taskID)
    }

    func canSteer(taskID: AgentTask.ID) -> Bool {
        runtime != nil && !isShuttingDown && queueRecoveryPhase(for: taskID) == nil
            && tasks.contains(where: { $0.id == taskID && $0.status == .running && ProviderCLI(modelID: $0.model) == nil })
            && activeTurnTaskIDs.contains(taskID)
            && compactionStateByTask[taskID] != .running
            && !interruptingTaskIDs.contains(taskID)
            && !steeringTaskIDs.contains(taskID) && !dispatchingQueueTaskIDs.contains(taskID)
            && !pendingApprovals.contains(where: { $0.taskID == nil || $0.taskID == taskID })
            && resolvingApprovalIDs.isEmpty
    }

    func supportsImageSteering(modelID: String) -> Bool {
        guard !LocalModelCatalog.isWebBrowser(modelID), ProviderCLI(modelID: modelID) == nil else { return false }
        guard let identity = APIProviderCatalog.identity(for: modelID) else { return true }
        return apiProviders.first { $0.id == identity.providerID }?.models.first { $0.id == identity.modelID }?.supportsImages == true
    }

    /// Stop is a human UI action for a running task. The App Server (or remote
    /// workspace for synced server/mobile turns) owns the resulting status; keep
    /// it running here until its turn event arrives.
    @discardableResult
    func interrupt(taskID: AgentTask.ID) async -> Bool {
        guard let task = tasks.first(where: { $0.id == taskID && $0.status == .running }),
              !interruptingTaskIDs.contains(taskID)
        else { return false }

        let isLocalTurn = activeTurnTaskIDs.contains(taskID)
        if !isLocalTurn, let remoteTarget = remotePauseTarget(for: task), let transport = agentSyncTransport {
            interruptingTaskIDs.insert(taskID)
            pauseQueue(taskID: taskID)
            let activityGroupID = activeActivityGroupID(for: taskID)
            do {
                try await transport.pauseTurn(
                    agentID: remoteTarget.agentID,
                    chatID: remoteTarget.chatID,
                    requestID: remoteTarget.requestID
                )
                Task { @MainActor [weak self] in
                    try? await Task.sleep(for: .seconds(2))
                    guard let self, !self.isShuttingDown,
                          self.interruptingTaskIDs.contains(taskID),
                          let agentID = remoteTarget.agentID else { return }
                    await self.hydrateRemoteConversation(agentID: agentID, chatID: remoteTarget.chatID)
                }
                return true
            } catch {
                interruptingTaskIDs.remove(taskID)
                guard let index = tasks.firstIndex(where: { $0.id == taskID }) else { return false }
                let failure = TimelineEntry(
                    kind: .system,
                    title: "Could not stop task",
                    body: error.localizedDescription,
                    activityGroupID: activityGroupID
                )
                tasks[index].entries.append(failure)
                if selectedTaskID == taskID {
                    selectedEntryID = failure.id
                }
                return false
            }
        }

        guard let runtime else { return false }

        interruptingTaskIDs.insert(taskID)
        pauseQueue(taskID: taskID)
        let activityGroupID = activeActivityGroupID(for: taskID)
        do {
            try await runtime.interrupt(taskID: backendTaskID(for: taskID))
            return true
        } catch {
            interruptingTaskIDs.remove(taskID)
            guard let index = tasks.firstIndex(where: { $0.id == taskID }) else { return false }
            let failure = TimelineEntry(
                kind: .system,
                title: "Could not stop task",
                body: error.localizedDescription,
                activityGroupID: activityGroupID
            )
            tasks[index].entries.append(failure)
            if selectedTaskID == taskID {
                selectedEntryID = failure.id
            }
            return false
        }
    }

    func refreshAutomationPermissions() {
        automationPermissions = permissionClient.current()
    }

    /// This is only called by the native bridge for the matching Settings
    /// button. Model/runtime code has no permission-request action.
    func requestAccessibilityPermission() {
        automationPermissions = permissionClient.requestAccessibility()
    }

    /// This is only called by the native bridge for the matching Settings
    /// button. Model/runtime code has no permission-request action.
    func requestScreenRecordingPermission() {
        automationPermissions = permissionClient.requestScreenRecording()
    }

    @ObservationIgnored private var approvalAttemptTaskIDs: [String: AgentTask.ID] = [:]
    @ObservationIgnored private var invalidatedApprovalAttemptIDs: Set<String> = []

    private enum ApprovalResolutionOrigin {
        case user
        case automatic(generation: UInt64, settlePresentedApproval: Bool)
    }

    private struct ApprovalResolutionAttempt {
        let request: ActionApprovalRequest
        let approved: Bool
        let originalIndex: Int
        let origin: ApprovalResolutionOrigin
    }

    private enum ApprovalClaimResult {
        case claimed(ApprovalResolutionAttempt)
        case rejected(reason: String)
    }

    @discardableResult
    func resolveApproval(
        _ request: ActionApprovalRequest,
        approved: Bool,
        settlePresentation: (@MainActor () async throws -> Void)? = nil
    ) async -> ApprovalResolutionResult {
        switch claimApproval(request, approved: approved, origin: .user) {
        case .rejected(let reason):
            return .init(requestID: request.id, status: .notAttempted, reason: reason)
        case .claimed(let attempt):
            return await deliverApproval(attempt, settlePresentation: settlePresentation)
        }
    }

    private func claimApproval(
        _ request: ActionApprovalRequest,
        approved: Bool,
        origin: ApprovalResolutionOrigin
    ) -> ApprovalClaimResult {
        guard runtime != nil else { return .rejected(reason: "runtime_missing") }
        guard !isShuttingDown else { return .rejected(reason: "runtime_shutting_down") }
        guard !resolvingApprovalIDs.contains(request.id) else {
            return .rejected(reason: "resolution_in_flight")
        }
        guard let approvalIndex = pendingApprovals.firstIndex(of: request) else {
            return .rejected(reason: "exact_request_not_pending")
        }

        resolvingApprovalIDs.insert(request.id)
        approvalAttemptTaskIDs[request.id] = request.taskID
        approvalAttemptRequests[request.id] = request
        latestApprovalRequestsByID[request.id] = request
        invalidatedApprovalAttemptIDs.remove(request.id)
        resolvedDuringApprovalAttemptIDs.remove(request.id)
        pendingApprovals.remove(at: approvalIndex)
        return .claimed(ApprovalResolutionAttempt(
            request: request,
            approved: approved,
            originalIndex: approvalIndex,
            origin: origin
        ))
    }

    private func deliverApproval(
        _ attempt: ApprovalResolutionAttempt,
        settlePresentation: (@MainActor () async throws -> Void)?
    ) async -> ApprovalResolutionResult {
        let request = attempt.request
        defer {
            resolvingApprovalIDs.remove(request.id)
            approvalAttemptTaskIDs.removeValue(forKey: request.id)
            if approvalAttemptRequests[request.id] == request {
                approvalAttemptRequests.removeValue(forKey: request.id)
            }
            invalidatedApprovalAttemptIDs.remove(request.id)
            resolvedDuringApprovalAttemptIDs.remove(request.id)
            for taskID in queuedPrompts.keys { scheduleQueueDrain(taskID: taskID) }
            claimPendingAutomaticApprovals()
        }

        @MainActor func restoreIfStillPending() -> Bool {
            guard !isShuttingDown,
                  !invalidatedApprovalAttemptIDs.contains(request.id),
                  !resolvedDuringApprovalAttemptIDs.contains(request.id),
                  !pendingApprovals.contains(where: { $0.id == request.id }) else { return false }
            pendingApprovals.insert(request, at: min(attempt.originalIndex, pendingApprovals.endIndex))
            return true
        }

        switch attempt.origin {
        case .user:
            // Preserve native approval-overlay teardown before resuming computer
            // input. The injected operation is only a deterministic test seam.
            do {
                if let settlePresentation {
                    try await settlePresentation()
                } else {
                    await nextMainRunLoopTurn()
                    try await Task.sleep(for: .milliseconds(100))
                }
                try Task.checkCancellation()
            } catch {
                return .init(
                    requestID: request.id, status: .notAttempted,
                    reason: "presentation_settle_failed: \(error.localizedDescription)",
                    requestRestored: restoreIfStillPending(),
                    resolvedEventObserved: resolvedDuringApprovalAttemptIDs.contains(request.id)
                )
            }
        case .automatic(let generation, let settlePresentedApproval):
            guard accessMode == .fullAccess, generation == accessModeGeneration else {
                return .init(
                    requestID: request.id, status: .notAttempted,
                    reason: "access_mode_changed_before_delivery",
                    requestRestored: restoreIfStillPending(),
                    resolvedEventObserved: resolvedDuringApprovalAttemptIDs.contains(request.id)
                )
            }
            do {
                if settlePresentedApproval {
                    await nextMainRunLoopTurn()
                    try await Task.sleep(for: .milliseconds(100))
                }
                try Task.checkCancellation()
            } catch {
                return .init(
                    requestID: request.id, status: .notAttempted,
                    reason: "automatic_resolution_cancelled_before_delivery",
                    requestRestored: restoreIfStillPending(),
                    resolvedEventObserved: resolvedDuringApprovalAttemptIDs.contains(request.id)
                )
            }
        }

        if case .automatic(let generation, _) = attempt.origin,
           !(accessMode == .fullAccess && generation == accessModeGeneration) {
            return .init(
                requestID: request.id, status: .notAttempted,
                reason: "access_mode_changed_before_delivery",
                requestRestored: restoreIfStillPending(),
                resolvedEventObserved: resolvedDuringApprovalAttemptIDs.contains(request.id)
            )
        }

        guard !isShuttingDown,
              !invalidatedApprovalAttemptIDs.contains(request.id),
              !resolvedDuringApprovalAttemptIDs.contains(request.id),
              approvalAttemptRequests[request.id] == request,
              !pendingApprovals.contains(where: { $0.id == request.id }) else {
            return .init(
                requestID: request.id, status: .notAttempted,
                reason: "request_invalidated_or_superseded_before_delivery",
                resolvedEventObserved: resolvedDuringApprovalAttemptIDs.contains(request.id)
            )
        }

        let dispatchStartedAt = DispatchTime.now().uptimeNanoseconds
        let activityGroupID = request.taskID.flatMap { activeActivityGroupID(for: $0) }
        approvalRequestsAwaitingResolvedEvents[request.id, default: []].append(request)
        do {
            guard let runtime else {
                return .init(requestID: request.id, status: .notAttempted, reason: "runtime_missing")
            }
            try await runtime.resolveApproval(requestID: request.id, approved: attempt.approved)
            return .init(
                requestID: request.id, status: .delivered, reason: "runtime_returned_success",
                approved: attempt.approved, dispatchStartedAt: dispatchStartedAt,
                resolvedEventObserved: resolvedDuringApprovalAttemptIDs.contains(request.id)
            )
        } catch {
            let eventObserved = resolvedDuringApprovalAttemptIDs.contains(request.id)
            if case .automatic = attempt.origin {
                // Once an automatic delivery reaches the runtime and fails, its
                // outcome is uncertain. A later mode-generation change must not
                // turn restoration into another automatic approved=true attempt.
                automaticApprovalAttemptedRequests.insert(request)
                approvalIDsRequiringManualReview.insert(request.id)
            }
            let restored = restoreIfStillPending()
            if let taskID = request.taskID,
               let index = tasks.firstIndex(where: { $0.id == taskID }) {
                let failure = TimelineEntry(
                    kind: .system,
                    title: "Approval could not be resolved",
                    body: error.localizedDescription,
                    activityGroupID: activityGroupID
                )
                tasks[index].entries.append(failure)
                selectedEntryID = failure.id
            }
            if case .automatic = attempt.origin,
               accessMode == .fullAccess,
               !isShuttingDown,
               restored {
                automaticApprovalError = "Full access could not approve “\(request.title)”. Switch to Ask every time to review and retry."
            }
            // In particular, approvalResolved followed by an error is NOT proof
            // that this caller's approved=true/false decision was delivered.
            return .init(
                requestID: request.id, status: .failed, reason: error.localizedDescription,
                dispatchStartedAt: dispatchStartedAt, requestRestored: restored,
                resolvedEventObserved: eventObserved
            )
        }
    }

    /// Claims every eligible request synchronously so Full access never flashes or
    /// focuses the native approval UI. Failures and reused IDs remain pending for
    /// explicit human review, without an automatic retry loop.
    private func claimPendingAutomaticApprovals(settlePresentedApproval: Bool = false) {
        guard accessMode == .fullAccess, !isShuttingDown else { return }
        let generation = accessModeGeneration
        for request in pendingApprovals where !request.requiresExplicitReview && !automaticApprovalAttemptedRequests.contains(request) {
            automaticApprovalAttemptedRequests.insert(request)

            if approvalIDsRequiringManualReview.contains(request.id) {
                automaticApprovalError = "Full access did not retry an approval whose prior response is ambiguous. Switch to Ask every time to review it."
                continue
            }

            if approvalRequestsAwaitingResolvedEvents[request.id]?.isEmpty == false {
                approvalIDsRequiringManualReview.insert(request.id)
                automaticApprovalError = "Full access did not approve a request whose approval ID still has an unresolved prior response. Switch to Ask every time to review it."
                continue
            }

            if let inFlight = approvalAttemptRequests[request.id] {
                if inFlight != request {
                    approvalIDsRequiringManualReview.insert(request.id)
                    automaticApprovalError = "Full access did not approve a replacement request that reused an in-flight approval ID. Switch to Ask every time to review it."
                }
                continue
            }

            switch claimApproval(
                request,
                approved: true,
                origin: .automatic(
                    generation: generation,
                    settlePresentedApproval: settlePresentedApproval
                )
            ) {
            case .rejected(let reason):
                automaticApprovalError = "Full access could not claim “\(request.title)” (\(reason)). Switch to Ask every time to review it."
            case .claimed(let attempt):
                Task { @MainActor [weak self] in
                    _ = await self?.deliverApproval(attempt, settlePresentation: nil)
                }
            }
        }
    }

    private func nextMainRunLoopTurn() async {
        await withCheckedContinuation { continuation in
            DispatchQueue.main.async {
                continuation.resume()
            }
        }
    }

    /// Window appearance starts one AppState-owned consumer. Its lifetime is
    /// independent of any SwiftUI view task and ends only at runtime shutdown.
    func startRuntimeIfNeeded() {
        _ = ensureRuntimeEventConsumer()
    }

    /// Awaiting this handle preserves deterministic finite-stream test/startup
    /// callers. Cancelling a caller never cancels the owned runtime consumer.
    func startRuntime() async {
        guard let consumer = ensureRuntimeEventConsumer() else { return }
        await consumer.value
    }

    private func ensureRuntimeEventConsumer() -> Task<Void, Never>? {
        guard !isShuttingDown, runtime != nil else { return nil }
        if let runtimeEventConsumer { return runtimeEventConsumer }
        let consumer = Task { @MainActor [weak self] in
            guard let self else { return }
            await self.consumeRuntimeEvents()
        }
        runtimeEventConsumer = consumer
        return consumer
    }

    private func consumeRuntimeEvents() async {
        guard !isShuttingDown, let runtime else { return }
        let tasksBeforeLoading = tasks
        let selectionRevisionBeforeLoading = taskSelectionRevision
        let snapshotRevisionBeforeLoading = taskSnapshotRevision
        checkingRestartQueues = true
        defer { checkingRestartQueues = false }
        connectionState = .connecting
        if cookieMaintenanceOnlyLaunch {
            await cookieMaintenanceRunner(browserSession)
            guard !isShuttingDown else { return }
            connectionState = .failed(message: "Browser maintenance launch finished. Restart Kolmogor to connect the runtime.")
            return
        }

        do {
            try await runtime.configureAPIProviders(apiProviders)
            await runtime.configureEmbeddedWebModelTransport(websiteTransport())
            await runtime.configureEmbeddedBrowserTools(embeddedBrowserTools)
            await runtime.configureWorkspaceBrowserTools(workspaceBrowserTools)
            await runtime.configureAgentManagementTools(agentManagementTools)
            guard !Task.isCancelled, !isShuttingDown else { return }
            let openThreads = workspaceWindows.all.flatMap(\.order).compactMap { tab -> String? in
                guard tab.kind == .agent, workspaceWindows.primary.saved?.drafts[tab.id] == nil else { return nil }
                return tab.id
            }
            let unreadThreads = unreadCompletions.compactMap { $1.hasUnreadCompletion ? $0 : nil }
            let queuedThreads = persistedQueueRecords.compactMap { key, queue -> String? in
                guard !queue.prompts.isEmpty, UUID(uuidString: key) != nil else { return nil }
                return key
            }
            let restartReceipts: [AgentRestartStore.Receipt]
            let receiptsReadable: Bool
            do { restartReceipts = try runtime.restartStore?.pending() ?? []; receiptsReadable = true }
            catch {
                Self.unreadLog.error("Agent restart receipts could not be read")
                restartReceipts = []
                receiptsReadable = false
            }
            let savedSwitches = modelSwitchTranscriptStore.loadAll()
            let committedSuperseded = Set(savedSwitches.filter { $0.pendingSourceThreadID == nil }
                .flatMap(\.supersededThreadIDs).map { $0.lowercased() })
            let openKeys = Set(openThreads.map { $0.lowercased() })
            let activeSwitchedThreads = savedSwitches.compactMap { record -> String? in
                let ids = [record.localID, record.activeThreadID] + record.supersededThreadIDs
                return ids.contains(where: { openKeys.contains($0.lowercased()) }) ? record.activeThreadID : nil
            }
            let hasPendingModelSwitch = savedSwitches.contains { $0.pendingSourceThreadID != nil }
            let eagerFirstPage = !workspaceWindows.primary.hasSavedAgents || hasPendingModelSwitch
            let history = try await runtime.loadWorkspaceHistory(
                including: Set(openThreads).union(activeSwitchedThreads).union(unreadThreads).union(queuedThreads).union(restartReceipts.map(\.threadID)),
                excluding: workspaceWindows.primary.deletedAgentIDs.union(committedSuperseded),
                eagerFirstPage: eagerFirstPage)
            guard !Task.isCancelled, !isShuttingDown else { return }
            var candidates: [String: RestartCandidate] = [:]
            if taskSnapshotRevision == snapshotRevisionBeforeLoading {
                loadModelSwitchRecords(history: history.tasks)
                let hidden = workspaceWindows.primary.deletedAgentIDs.union(modelSwitchSupersededIDs())
                savedChats = history.savedChats.filter { !hidden.contains($0.id.lowercased()) }
                let filteredTasks = history.tasks.compactMap { rawTask -> AgentTask? in
                    guard !rawTask.matchesAnyAgentID(in: hidden) else { return nil }
                    var stitched = rawTask
                    stitchModelSwitchHistory(onto: &stitched)
                    return stitched
                }
                let unchanged = restoreStartupTasks(filteredTasks, replacing: tasksBeforeLoading,
                                    selectionRevisionBeforeLoading: selectionRevisionBeforeLoading)
                for evidence in filteredTasks where evidence.restartInterruptedTurnID != nil && unchanged.contains(evidence.id) {
                    guard let thread = evidence.runtimeThreadID, evidence.historyLoadError == nil,
                          let snapshot = tasks.first(where: { $0.id == evidence.id }) else { continue }
                    candidates[AgentTask.identityKey(thread)] = RestartCandidate(snapshot: snapshot, evidence: evidence)
                }
            }
            guard !Task.isCancelled, !isShuttingDown else { return }
            connectionState = .connected(provider: runtime.providerName)
            // Restore each eligible turn before idle model discovery can recycle a CLI.
            let receiptThreads = Set(restartReceipts.map { AgentTask.identityKey($0.threadID) })
            var accessEscalationManualThreads = Set<String>()
            if let store = runtime.restartStore {
                for receipt in restartReceipts {
                    guard !isShuttingDown, !Task.isCancelled else { return }
                    let threadKey = AgentTask.identityKey(receipt.threadID)
                    // A temporary read failure isn't evidence that the turn is stale.
                    if history.tasks.contains(where: { $0.runtimeThreadID.map(AgentTask.identityKey) == threadKey && $0.historyLoadError != nil }) { continue }
                    let outcome = await resumeInterruptedAgent(receipt, store: store, candidate: candidates[threadKey])
                    if outcome == .blockedByAccessEscalation {
                        accessEscalationManualThreads.insert(threadKey)
                    }
                }
            }
            for (threadKey, candidate) in candidates where receiptsReadable
                && (!receiptThreads.contains(threadKey) || accessEscalationManualThreads.contains(threadKey))
                && candidate.evidence.restartModelFromReceipt != true
                && candidate.evidence.restartRequiresReceipt != true && candidate.snapshot.model == candidate.evidence.model
                && candidate.snapshot.status == .waiting && Self.interruptedWork(in: candidate.evidence, digest: nil) != nil {
                manualRestartCandidates[candidate.snapshot.id] = candidate
            }
            for task in tasks where queuedPrompts[task.id]?.isEmpty == false && !continuingTaskIDs.contains(task.id) {
                let key = canonicalQueueKey(for: task.id) ?? ""
                if task.restartInterruptedTurnID != nil || startupQueueKeys[key] == true || persistedQueueRecords[key]?.needsTurnReview == true {
                    queueReviewTokens[task.id] = UUID().uuidString
                }
            }
            checkingRestartQueues = false
            startupQueueKeys.removeAll()
            restoredUnpausedQueueKeys.removeAll()
            startRemoteQueueSync()
            triggerRemoteAgentReconcileAfterHistoryLoad()
            for provider in Set([defaultModel, selectedTask?.model].compactMap { $0 }.compactMap(ProviderCLI.init(modelID:))) {
                Task { await refreshProviderCLI(provider) }
            }
            if InstalledCodexCLI.slug(defaultModel) != nil || selectedTask.flatMap({ InstalledCodexCLI.slug($0.model) }) != nil {
                Task { await refreshInstalledCLIModels() }
            }

            for await event in runtime.events() {
                guard !Task.isCancelled, !isShuttingDown else { return }
                apply(event)
            }
        } catch is CancellationError {
            // A backend can reject startup with cancellation independently of
            // our owner. Only a later explicit appearance/start may retry it.
            if !Task.isCancelled, !isShuttingDown { runtimeEventConsumer = nil }
            return
        } catch {
            guard !isShuttingDown else { return }
            // Configuration/history failed before subscribing. Release this
            // attempt so a later explicit start can retry the still-open stream.
            runtimeEventConsumer = nil
            apply(.connectionChanged(.failed(message: error.localizedDescription)))
        }
        // An exhausted event stream cannot be recreated by iterating it again.
        // Retain that completed owner; production finishes it only at shutdown.
    }

    private enum RestartResumeOutcome {
        case resumed, skipped, blockedByAccessEscalation
    }

    private func resumeInterruptedAgent(_ receipt: AgentRestartStore.Receipt, store: AgentRestartStore,
                                        candidate: RestartCandidate?) async -> RestartResumeOutcome {
        do { guard try store.claim(receipt) else { return .skipped } }
        catch {
            Self.restartLog.error("Agent restart receipt could not be claimed")
            return .skipped
        }
        guard let candidate else {
            Self.restartLog.notice("Agent restart skipped: no loaded candidate for thread=\(receipt.threadID, privacy: .public)")
            return .skipped
        }
        let restored = candidate.evidence
        guard let index = tasks.firstIndex(where: { $0.id == restored.id }),
              tasks[index] == candidate.snapshot, candidate.snapshot.status == .waiting, restored.status == .waiting,
              restored.restartInterruptedTurnID == receipt.turnID, !isBusy(taskID: restored.id) else {
            Self.restartLog.notice("Agent restart skipped: stale status/turn for thread=\(receipt.threadID, privacy: .public)")
            return .skipped
        }
        guard candidate.snapshot.model == receipt.model || (restored.restartModelFromReceipt == true
                && threadModelSelections[receipt.threadID.lowercased()] == nil && threadThinkingSelections[receipt.threadID.lowercased()] == nil) else {
            Self.restartLog.notice("Agent restart skipped: model changed for thread=\(receipt.threadID, privacy: .public)")
            return .skipped
        }
        guard let work = Self.interruptedWork(in: restored, digest: receipt.requestDigest) else {
            Self.restartLog.notice("Agent restart skipped: request digest or tool evidence mismatch for thread=\(receipt.threadID, privacy: .public)")
            return .skipped
        }
        guard receipt.accessMode == .fullAccess || accessMode == .askEveryTime else {
            Self.restartLog.notice("Agent restart requires manual confirmation: access mode escalated for thread=\(receipt.threadID, privacy: .public)")
            return .blockedByAccessEscalation
        }
        tasks[index].model = receipt.model
        continuingTaskIDs.insert(restored.id)
        let accepted = await AgentRestartStore.$originalRequest.withValue(work.request.body) {
            await AgentRestartStore.$recoveringExternalTurn.withValue(receipt.cliProcessGroup == nil ? nil : receipt.turnID) {
                await submitDelivery(prompt: work.continuation, toTaskID: restored.id, continuing: work.request.id).wasDelivered
            }
        }
        if !accepted {
            continuingTaskIDs.remove(restored.id)
            Self.restartLog.error("Agent restart delivery was not accepted for thread=\(receipt.threadID, privacy: .public)")
            return .skipped
        }
        // A busy status alone is not proof that this particular turn resumed.
        // Queue mutations while awaiting acceptance invalidate the startup key.
        guard !Task.isCancelled, !isShuttingDown, activeTurnTaskIDs.contains(restored.id),
              let key = QueuedPromptStore.canonicalKey(receipt.threadID), restoredUnpausedQueueKeys.contains(key),
              queuedPrompts[restored.id]?.isEmpty == false else { return .resumed }
        pausedQueueTaskIDs.remove(restored.id)
        persistQueuedPrompts(for: restored.id)
        return .resumed
    }

    private static func matchesRequestDigest(_ body: String, digest: String) -> Bool {
        if AgentRestartStore.digest(body) == digest { return true }
        // Backward compatibility for update receipts saved with or without "\n[Image]" suffix.
        if body.hasSuffix("\n[Image]") {
            let withoutImageMarker = String(body.dropLast("\n[Image]".count))
            if AgentRestartStore.digest(withoutImageMarker) == digest { return true }
        } else if AgentRestartStore.digest(body + "\n[Image]") == digest {
            return true
        }
        return false
    }

    private static func interruptedWork(in evidence: AgentTask, digest: String?) -> (request: TimelineEntry, continuation: String)? {
        guard let turn = evidence.restartInterruptedTurnID,
              let latest = evidence.entries.lastIndex(where: { $0.kind == .user }),
              evidence.entries[latest].turnID == turn else { return nil }
        var original = latest
        if let digest {
            // Across repeated relaunches only a chain of our exact continuation
            // instructions may intervene, never a different human request.
            guard let authority = evidence.entries.lastIndex(where: {
                $0.kind == .user && matchesRequestDigest($0.body, digest: digest)
            }) else { return nil }
            original = authority
            for i in (authority + 1)..<(latest + 1) where evidence.entries[i].kind == .user {
                guard evidence.entries[i].body == AgentRestartStore.continuation(for: evidence.entries[authority..<i]) else { return nil }
            }
        } else if evidence.entries[original].body.hasPrefix(AgentRestartStore.continuation) { return nil }
        guard let continuation = AgentRestartStore.continuation(for: evidence.entries[original...]) else { return nil }
        return (evidence.entries[original], continuation)
    }

    func manualRestartTurnID(for id: String) -> String? {
        guard let candidate = manualRestartCandidates[id], !isShuttingDown, !isBusy(taskID: id),
              case .connected = connectionState,
              tasks.first(where: { $0.id == id }) == candidate.snapshot else { return nil }
        return candidate.evidence.restartInterruptedTurnID
    }

    @discardableResult
    func continueInterruptedRequest(taskID: String, turnID: String) async -> Bool {
        guard manualRestartTurnID(for: taskID) == turnID, let candidate = manualRestartCandidates.removeValue(forKey: taskID),
              let work = Self.interruptedWork(in: candidate.evidence, digest: nil) else { return false }
        let key = canonicalQueueKey(for: taskID)
        let before = key.flatMap { persistedQueueRecords[$0] }
        let previousReview = queueReviewTokens.removeValue(forKey: taskID)
        continuingTaskIDs.insert(taskID)
        // Without a durable receipt we don't know the previous permission mode.
        // A human can continue the request, but cannot silently inherit Full Access.
        let accepted = await AgentRestartStore.$originalRequest.withValue(work.request.body) {
            await submitDelivery(prompt: work.continuation, toTaskID: taskID, continuing: work.request.id,
                                 recoveryAccess: .askEveryTime).wasDelivered
        }
        if !accepted {
            continuingTaskIDs.remove(taskID)
            if queueReviewTokens[taskID] == nil { queueReviewTokens[taskID] = previousReview }
        }
        if accepted, !isShuttingDown, activeTurnTaskIDs.contains(taskID), let key, let before,
           !before.paused, !before.prompts.isEmpty, before == persistedQueueRecords[key],
           before.prompts.allSatisfy({ $0.status == .queued }) {
            pausedQueueTaskIDs.remove(taskID)
            persistQueuedPrompts(for: taskID)
        }
        return accepted
    }

    func prepareWorkspaceForQuit() {
        guard !isShuttingDown else { return }
        saveWorkspace()
        isShuttingDown = true
        stopRemoteAgentSync()
        startupQueueSyncTask?.cancel()
        voiceDictation.cancel()
        workspaceAccount.shutdown()
    }

    func shutdownRuntime() async -> RuntimeShutdownReport {
        for operation in setupOperations.values { operation.task.cancel() }
        setupOperations.removeAll()
        if let runtimeShutdown { return await runtimeShutdown.value }
        prepareWorkspaceForQuit()
        var eligible: [String: (model: String, timing: ActiveTurnTiming)] = [:]
        for task in tasks {
            guard let timing = activeTurnTimings[task.id], activeTurnTaskIDs.contains(task.id),
                  !interruptingTaskIDs.contains(task.id), !steeringTaskIDs.contains(task.id),
                  !pendingApprovals.contains(where: { $0.taskID == nil || $0.taskID == task.id }),
                  !approvalAttemptTaskIDs.values.contains(task.id),
                  compactionStateByTask[task.id] != .running,
                  websiteSessionCleanupReceipts[task.id]?.outcome != .unconfirmed else { continue }
            eligible[AgentTask.identityKey(backendTaskID(for: task.id))] = (task.model, timing)
        }
        let eventConsumer = runtimeEventConsumer
        eventConsumer?.cancel()
        startupWebsiteModelIdleObservation = nil
        pendingProviderSignInRecovery = nil
        providerSignInRecoveryIdleObservation = nil
        startupWebsiteModelProviders.removeAll()
        startupWebsiteModelRefreshTask?.cancel()
        browserSession.observeGeminiCookieShutdownRequested()
        queuedDispatchProfiles.removeAll()
        updateWebsitePrewarming()
        websiteModelRefreshTask?.cancel()
        let websiteRefresh = websiteModelRefreshTask
        websiteModelRefreshGeneration = nil
        websiteModelsRefreshing = false
        reviewGeneration &+= 1
        reviewRefresh?.cancel()
        reviewNeedsRefresh.removeAll()
        discardAllMessageDrafts()
        invalidatedApprovalAttemptIDs.formUnion(resolvingApprovalIDs)
        pendingApprovals.removeAll()
        automaticApprovalAttemptedRequests.removeAll()
        latestApprovalRequestsByID.removeAll()
        approvalIDsRequiringManualReview.removeAll()
        approvalRequestsAwaitingResolvedEvents.removeAll()
        pausedQueueTaskIDs.formUnion(queuedPrompts.keys)
        let runtime = self.runtime
        let browserSession = self.browserSession
        let task = Task {
            await websiteRefresh?.value
            let report = await runtime?.shutdown() ?? RuntimeShutdownReport(issues: [])
            await eventConsumer?.value
            browserSession.shutdown()
            guard report.succeeded, let store = runtime?.restartStore else { return report }
            do {
                for turn in report.interruptedTurns {
                    guard let owner = eligible[AgentTask.identityKey(turn.taskID)] else { continue }
                    if var proof = turn.cliCheckpoint {
                        guard AgentTask.identityKey(proof.threadID) == AgentTask.identityKey(turn.threadID),
                              proof.turnID == turn.turnID,
                              proof.model == owner.model, proof.accessMode == owner.timing.accessMode,
                              proof.requestDigest == owner.timing.requestDigest else { continue }
                        proof.inferenceID = nil
                        try store.save(proof)
                    } else {
                        try store.save(.init(threadID: turn.threadID, turnID: turn.turnID,
                            model: owner.model, accessMode: owner.timing.accessMode, requestDigest: owner.timing.requestDigest))
                    }
                }
            } catch { return RuntimeShutdownReport(issues: ["An interrupted agent could not be saved for relaunch."]) }
            return report
        }
        runtimeShutdown = task
        let report = await task.value
        runtimeEventConsumer = nil
        websiteModelRefreshTask = nil
        websiteModelRefreshIntents = []
        websiteModelRefreshCurrentIntent = nil
        pendingApprovals.removeAll()
        resolvingApprovalIDs.removeAll()
        approvalAttemptTaskIDs.removeAll()
        approvalAttemptRequests.removeAll()
        approvalRequestsAwaitingResolvedEvents.removeAll()
        latestApprovalRequestsByID.removeAll()
        approvalIDsRequiringManualReview.removeAll()
        automaticApprovalAttemptedRequests.removeAll()
        automaticApprovalError = nil
        activeTurnTaskIDs.removeAll()
        activeTurnTimings.removeAll()
        interruptingTaskIDs.removeAll()
        contextUsageByTask.removeAll()
        compactionStateByTask.removeAll()
        connectionState = .disconnected
        return report
    }

    private func bindFirstMessage(taskID: String, threadID: String) {
        guard var record = firstMessages[taskID.lowercased()], record.threadID != threadID else { return }
        record.threadID = threadID
        saveFirstMessage(record, taskID: taskID)
    }

    /// A restored task may be known to the UI only by its thread ID. Tombstone its
    /// original draft ID as well, before retiring the on-disk handoff.
    func markDeletedAgentsAndRetireHandoffs(_ ids: [String]) {
        let deleted = Set(ids.map { $0.lowercased() })
        let matches = firstMessages.filter {
            deleted.contains($0.value.localID.uuidString.lowercased()) || deleted.contains($0.value.id.lowercased())
        }
        workspaceTabs.markAgentsDeleted(ids + matches.values.flatMap { [$0.localID.uuidString, $0.id] })
        for key in workspaceTabs.deletedAgentIDs {
            threadModelSelections.removeValue(forKey: key)
            threadThinkingSelections.removeValue(forKey: key)
        }
        for key in matches.keys { firstMessages.removeValue(forKey: key) }
        for localID in Set(matches.values.map(\.localID)) {
            do { try runtime?.firstMessageStore?.remove(localID) }
            catch { FirstMessageStore.log.error("A deleted agent's first-message record could not be retired.") }
        }
    }

    @discardableResult
    private func saveFirstMessage(_ record: FirstMessageStore.Record, taskID: String) -> Bool {
        do {
            try runtime?.firstMessageStore?.save(record)
            firstMessages[taskID.lowercased()] = record
            return true
        } catch {
            FirstMessageStore.log.error("A first-message record could not be written.")
            return false
        }
    }

    private func reconcileFirstMessage(with history: AgentTask) -> AgentTask {
        let identity = (history.runtimeThreadID ?? history.id).lowercased()
        guard let record = firstMessages[identity] else { return history }
        missingRuntimeThreads.remove(record.id)
        let prefix = record.entriesMissing(from: history)
        if prefix.isEmpty {
            firstMessages.removeValue(forKey: identity)
            do { try runtime?.firstMessageStore?.remove(record.localID) }
            catch { FirstMessageStore.log.error("A confirmed first-message record could not be retired.") }
            return history
        }
        var visible = history
        visible.entries.insert(contentsOf: prefix, at: 0)
        if history.entries.isEmpty { visible.status = record.restoredTask.status }
        return visible
    }

    private func restoreStartupTasks(_ loadedTasks: [AgentTask], replacing baseline: [AgentTask],
                                     selectionRevisionBeforeLoading: UInt64) -> Set<String> {
        let baselineByID = Dictionary(uniqueKeysWithValues: baseline.map { ($0.id, $0) })
        let currentIDs = Set(tasks.map(\.id))
        let removedIDs = Set(baselineByID.keys).subtracting(currentIDs)
        // The MainActor can accept New Task, model edits, or runtime updates
        // while startup awaits disk history. Those newer task values win.
        let loadedTasks = loadedTasks.map { reconcileFirstMessage(with: $0) }
        let loadedIDs = Set(loadedTasks.map { AgentTask.identityKey($0.runtimeThreadID ?? $0.id) })
        // If remote server reconciliation hydrated a shell copy of a local task before disk history
        // finished loading, let the authoritative local disk task win (preserving runtimeThreadID,
        // workspace, and full local history); post-history reconciliation immediately merges any
        // newer remote turns and pushes missing local avatars/turns back up.
        let supersededRemoteShellIDs = Set(tasks.compactMap { task -> String? in
            guard remoteSyncedTaskIDs.contains(task.id) else { return nil }
            let key = AgentTask.identityKey(task.runtimeThreadID ?? task.id)
            return loadedIDs.contains(key) ? task.id : nil
        })
        if !supersededRemoteShellIDs.isEmpty {
            remoteSyncedTaskIDs.subtract(supersededRemoteShellIDs)
        }
        let changedTasks = tasks.filter { task in
            if supersededRemoteShellIDs.contains(task.id) { return false }
            return baselineByID[task.id] != task || (!loadedIDs.contains(AgentTask.identityKey(task.runtimeThreadID ?? task.id))
                && (firstMessages[task.id.lowercased()] != nil || restoredWorkspaceDraftIDs.contains(task.id)))
        }
        let changedIDs = Set(changedTasks.map(\.id))
        let restoredTasks = changedTasks + loadedTasks.filter {
            !changedIDs.contains($0.id) && !removedIDs.contains($0.id)
        }
        replaceTasks(with: restoredTasks, preservingMessageDraftsFor: changedIDs,
                     preserveEmptySelection: selectedTaskID == nil
                        && taskSelectionRevision != selectionRevisionBeforeLoading)
        return Set(loadedTasks.map(\.id)).subtracting(changedIDs).subtracting(removedIDs)
    }

    func replaceTasks(with newTasks: [AgentTask]) {
        savedChatSelection = nil
        savedChats = []
        replaceTasks(with: newTasks, preservingMessageDraftsFor: [], preserveEmptySelection: false)
    }

    private func replaceTasks(with newTasks: [AgentTask],
                              preservingMessageDraftsFor retainedTaskIDs: Set<AgentTask.ID>,
                              preserveEmptySelection: Bool) {
        replyAnchor.removeAll()
        // A newer authoritative snapshot supersedes any pending startup load,
        // including deletions of IDs absent from that load's original baseline.
        taskSnapshotRevision &+= 1
        let cleanupReceipts = websiteSessionCleanupReceipts.values.sorted {
            $0.timestamp == $1.timestamp ? $0.attemptID < $1.attemptID : $0.timestamp < $1.timestamp
        }
        discardAllMessageDrafts(except: retainedTaskIDs)
        let priorThreads = Dictionary(uniqueKeysWithValues: tasks.compactMap { task in
            task.runtimeThreadID.map { (task.id, $0) }
        })
        let priorArtifacts = Dictionary(uniqueKeysWithValues: tasks.compactMap { task in
            task.artifactDirectory.map { (task.id, $0) }
        })
        let deleted = workspaceWindows.primary.deletedAgentIDs
        let newTasks = newTasks.filter { !$0.matchesAnyAgentID(in: deleted) }
        let preservedRemote = remoteOnlyTasksPreserved(over: newTasks)
        tasks = newTasks.map { task in
            var restored = task
            if restored.runtimeThreadID == nil { restored.runtimeThreadID = priorThreads[task.id] }
            if restored.artifactDirectory == nil { restored.artifactDirectory = priorArtifacts[task.id] }
            stitchModelSwitchHistory(onto: &restored)
            restoreThreadSelection(&restored)
            return restored
        } + preservedRemote
        waitingForWorkspaceHistory = false
        restoredWorkspaceDraftIDs.removeAll()
        for window in workspaceWindows.all {
            let prior = window.selectedTaskID
            let foreign = Set(workspaceWindows.all.filter { $0 !== window }.flatMap(\.order))
            let first = window.initialAgent(in: tasks.filter { !foreign.contains(.agent($0.id)) })
            if !(preserveEmptySelection && prior == nil) && !tasks.contains(where: { $0.id == prior }) {
                window.selectedTaskID = first
            }
            let selected = tasks.first { $0.id == window.selectedTaskID }
            if let selected, retainedTaskIDs.contains(selected.id),
               selected.entries.contains(where: { $0.id == window.selectedEntryID }) { continue }
            window.selectedEntryID = selected?.entries.last?.id
        }
        saveWorkspace()
        updateWebsitePrewarming()
        interruptingTaskIDs.formIntersection(
            Set(newTasks.filter { $0.status == .running }.map(\.id))
        )
        let liveTaskIDs = Set(newTasks.map(\.id))
        discardedAssistantItemIDs = discardedAssistantItemIDs.filter { liveTaskIDs.contains($0.key) }
        discardedReasoningItemIDs = discardedReasoningItemIDs.filter { liveTaskIDs.contains($0.key) }
        activeTurnTimings = activeTurnTimings.filter { taskID, timing in
            liveTaskIDs.contains(taskID)
                && newTasks.first(where: { $0.id == taskID })?.entries.contains(where: {
                    $0.id == timing.userEntryID
                }) == true
        }
        contextUsageByTask = contextUsageByTask.filter { liveTaskIDs.contains($0.key) }
        compactionStateByTask = compactionStateByTask.filter { liveTaskIDs.contains($0.key) }
        websiteSessionCleanupReceipts = websiteSessionCleanupReceipts.filter { liveTaskIDs.contains($0.key) }
        for receipt in cleanupReceipts { projectWebsiteSessionCleanupReceipt(receipt) }
        rehydratePersistedQueues(preservingExisting: true)
        retireWebsiteModelSelections()
        // Disk restoration and runtime snapshots can select a provider after
        // the WebUI ready event. Reuse selected-provider demand and its launch
        // budget instead of requiring another explicit model selection.
        requestAutomaticWebsiteModelRefresh(for: selectedTask?.model ?? defaultModel)
    }

    func apply(_ rawEvent: AgentRuntimeEvent) {
        let event = rawEvent.remappingTaskID { logicalTaskID(forBackendTaskID: $0) }
        guard !workspaceWindows.temporary.isEmpty, let taskID = event.workspaceTaskID,
              let owner = workspaceWindows.owner(of: .agent(taskID))
        else { applyRuntimeEvent(event); return }
        workspaceWindows.withWindow(owner) { applyRuntimeEvent(event) }
    }

    private func applyRuntimeEvent(_ event: AgentRuntimeEvent) {
        // Independent turns may interleave. Only a boundary in this task
        // invalidates its lane (e.g. a reasoning segment restarting).
        if case .assistantMessageDelta = event {} else if let id = event.workspaceTaskID {
            replyAnchor.removeValue(forKey: id)
        }
        switch event {
        case .websiteSessionCleanupUpdated(let receipt):
            guard !isShuttingDown, receipt.isValid else { return }
            projectWebsiteSessionCleanupReceipt(receipt)

        case .tasksSnapshot(let snapshot):
            replaceTasks(with: snapshot)

        case .taskThreadBound(let taskID, let threadID):
            _ = bindTaskThread(taskID: taskID, threadID: threadID)

        case .taskArtifactDirectoryBound(let taskID, let directory):
            guard let index = tasks.firstIndex(where: { $0.id == taskID }) else { return }
            if tasks[index].artifactDirectory != directory {
                tasks[index].artifactDirectory = directory
            }

        case .taskCompletionObserved(let taskID, let threadID, let turnID):
            guard let stable = ChatUnreadCompletionStore.identity(threadID),
                  let completionID = ChatUnreadCompletionStore.identity(turnID),
                  bindTaskThread(taskID: taskID, threadID: stable),
                  unreadCompletions[stable]?.completionID != completionID else { return }
            var next = unreadCompletions
            next[stable] = .init(completionID: completionID, hasUnreadCompletion: true)
            // Completion must still be visible if local persistence fails. Do
            // not change task status, discard the old file, or block completion.
            _ = persistUnreadCompletions(next)
            unreadCompletions = next

        case .taskUpserted(let task):
            guard !task.matchesAnyAgentID(in: workspaceWindows.primary.deletedAgentIDs) else { return }
            discardAssistantDrafts(taskID: task.id)
            discardReasoningDrafts(taskID: task.id)
            if let index = tasks.firstIndex(where: { $0.id == task.id }) {
                var replacement = task
                if replacement.runtimeThreadID == nil { replacement.runtimeThreadID = tasks[index].runtimeThreadID }
                if replacement.artifactDirectory == nil { replacement.artifactDirectory = tasks[index].artifactDirectory }
                if tasks[index].runtimeThreadID == nil, let thread = replacement.runtimeThreadID {
                    workspaceTabs.bindAgent(draft: task.id, thread: thread)
                    bindFirstMessage(taskID: task.id, threadID: thread)
                    rebindPersistedQueue(draftID: task.id, threadID: thread,
                                         from: modelSwitchRecord(for: tasks[index])?.pendingSourceThreadID)
                    rebindModelSwitchRecord(taskID: task.id, threadID: thread)
                }
                stitchModelSwitchHistory(onto: &replacement)
                restoreThreadSelection(&replacement)
                tasks[index] = replacement
            } else {
                guard !task.matchesAnyAgentID(in: modelSwitchSupersededIDs()) else { return }
                var inserted = task
                stitchModelSwitchHistory(onto: &inserted)
                restoreThreadSelection(&inserted)
                tasks.insert(inserted, at: 0)
                rehydratePersistedQueues(preservingExisting: true)
                if !mixesBrowserTabsInSidebar && !workspaceTabs.order.contains(.agent(task.id)) { saveWorkspace() }
            }
            retireWebsiteModelSelections()
            if workspaceTabs.order.contains(.agent(task.id)) { saveWorkspace() }

        case .turnDiffUpdated(let taskID, let turnID, let diff):
            guard let index = tasks.firstIndex(where: { $0.id == taskID }), !turnID.isEmpty else { return }
            let value = AgentTurnDiff(id: turnID, diff: diff)
            if let existing = tasks[index].turnDiffs.firstIndex(where: { $0.id == turnID }) {
                tasks[index].turnDiffs[existing] = value
            } else { tasks[index].turnDiffs.append(value) }
            if isReviewPresented, selectedTaskID == taskID, review?.scope == .lastTurn {
                requestReviewRefresh(taskID: taskID)
            }

        case .timelineEntryAppended(let taskID, let entry):
            guard let index = tasks.firstIndex(where: { $0.id == taskID }) else { return }
            if entry.kind == .user { websiteSessionCleanupReceipts.removeValue(forKey: taskID) }
            var completedEntry = entry
            completedEntry.activityGroupID = activeActivityGroupID(for: taskID) ?? entry.activityGroupID
            if entry.kind == .assistant {
                completedEntry.isStreaming = false
                completedEntry.assistantPhase = TimelineEntry.validAssistantPhase(entry.assistantPhase)
                    ?? assistantItemPhases[taskID]?[entry.id]
                guard !discardedAssistantItemIDs[taskID, default: []].contains(entry.id) else { return }
                if let entryIndex = tasks[index].entries.firstIndex(where: { $0.id == entry.id }) {
                    // Completion is authoritative, but duplicate completions or
                    // late deltas must not rewrite an already finalized reply.
                    guard provisionalAssistantItemIDs[taskID, default: []].contains(entry.id),
                          tasks[index].entries[entryIndex].kind == .assistant else { return }
                    completedEntry.timestamp = tasks[index].entries[entryIndex].timestamp
                    completedEntry.activityGroupID = tasks[index].entries[entryIndex].activityGroupID
                        ?? completedEntry.activityGroupID
                    completedEntry.assistantPhase = completedEntry.assistantPhase
                        ?? tasks[index].entries[entryIndex].assistantPhase
                    tasks[index].entries[entryIndex] = completedEntry
                } else {
                    tasks[index].entries.append(completedEntry)
                }
                provisionalAssistantItemIDs[taskID]?.remove(entry.id)
                if provisionalAssistantItemIDs[taskID]?.isEmpty == true {
                    provisionalAssistantItemIDs.removeValue(forKey: taskID)
                }
                assistantItemPhases[taskID]?.removeValue(forKey: entry.id)
                if assistantItemPhases[taskID]?.isEmpty == true {
                    assistantItemPhases.removeValue(forKey: taskID)
                }
                pauseReasoningStreaming(taskID: taskID, taskIndex: index)
                observeLocalAssistantEntry(taskID: taskID, body: completedEntry.body)
            } else if entry.kind == .reasoning {
                guard !discardedReasoningItemIDs[taskID, default: []].contains(entry.id) else { return }
                completedEntry.isStreaming = false
                completedEntry.assistantPhase = nil
                // Reasoning is never the public answer or its completion clock.
                completedEntry.workedForSeconds = nil
                if let entryIndex = tasks[index].entries.firstIndex(where: { $0.id == entry.id }) {
                    guard provisionalReasoningItemIDs[taskID, default: []].contains(entry.id),
                          tasks[index].entries[entryIndex].kind == .reasoning else { return }
                    completedEntry.timestamp = tasks[index].entries[entryIndex].timestamp
                    completedEntry.activityGroupID = tasks[index].entries[entryIndex].activityGroupID
                        ?? completedEntry.activityGroupID
                    tasks[index].entries[entryIndex] = completedEntry
                } else {
                    guard !entry.body.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
                    tasks[index].entries.append(completedEntry)
                }
                provisionalReasoningItemIDs[taskID]?.remove(entry.id)
                if provisionalReasoningItemIDs[taskID]?.isEmpty == true {
                    provisionalReasoningItemIDs.removeValue(forKey: taskID)
                }
            } else {
                completedEntry.assistantPhase = nil
                if entry.kind == .tool, let name = entry.toolEvent?.name, ["commandExecution", "fileChange", "providerTool"].contains(name),
                   let existing = tasks[index].entries.firstIndex(where: {
                       $0.id == entry.id && $0.kind == .tool && $0.toolEvent?.name == name
                   }) {
                    if name == "fileChange" {
                        guard tasks[index].entries[existing].turnID == entry.turnID else { return }
                        if tasks[index].entries[existing].toolEvent?.status != .running, entry.toolEvent?.status == .running { return }
                    }
                    completedEntry.timestamp = tasks[index].entries[existing].timestamp
                    completedEntry.activityGroupID = tasks[index].entries[existing].activityGroupID
                        ?? completedEntry.activityGroupID
                    tasks[index].entries[existing] = completedEntry
                } else { tasks[index].entries.append(completedEntry) }
            }
            tasks[index].updatedAt = max(tasks[index].updatedAt, entry.timestamp)
            if selectedTaskID == taskID {
                selectedEntryID = entry.id
            }
            if completedEntry.kind == .reasoning || completedEntry.kind == .tool {
                mirrorLocalTurnActivity(taskID: taskID)
            }
            if completedEntry.kind == .tool, completedEntry.toolEvent?.name == "fileChange",
               completedEntry.toolEvent?.status == .succeeded,
               isReviewPresented, selectedTaskID == taskID, review?.scope == .lastTurn {
                // A metadata-only move may have no aggregate-diff notification.
                requestReviewRefresh(taskID: taskID)
            }

        case .assistantMessagePhaseUpdated(let taskID, let itemID, let phase):
            guard !isShuttingDown, !itemID.isEmpty,
                  let validPhase = TimelineEntry.validAssistantPhase(phase),
                  !discardedAssistantItemIDs[taskID, default: []].contains(itemID),
                  let index = tasks.firstIndex(where: { $0.id == taskID }),
                  activeTurnTaskIDs.contains(taskID) || tasks[index].status == .running else { return }
            if let entryIndex = tasks[index].entries.firstIndex(where: { $0.id == itemID }) {
                guard provisionalAssistantItemIDs[taskID, default: []].contains(itemID),
                      tasks[index].entries[entryIndex].kind == .assistant else { return }
                tasks[index].entries[entryIndex].assistantPhase = validPhase
            }
            assistantItemPhases[taskID, default: [:]][itemID] = validPhase

        case .assistantMessageDelta(let taskID, let itemID, let delta):
            guard !isShuttingDown, !itemID.isEmpty, !delta.isEmpty,
                  !discardedAssistantItemIDs[taskID, default: []].contains(itemID),
                  let index = tasks.firstIndex(where: { $0.id == taskID }),
                  activeTurnTaskIDs.contains(taskID) || tasks[index].status == .running else { return }
            if let anchor = replyAnchor[taskID], anchor.item == itemID, provisionalAssistantItemIDs[taskID]?.contains(itemID) == true,
               selectedTaskID != taskID || selectedEntryID == itemID,
               taskStorage[index].entries.indices.contains(anchor.index),
               taskStorage[index].entries[anchor.index].id == itemID, taskStorage[index].entries[anchor.index].isStreaming {
                let offset = taskStorage[index].entries[anchor.index].body.utf8.count
                taskStorage[index].entries[anchor.index].body.append(contentsOf: delta)
                taskStorage[index].updatedAt = .now
                replyAppends.send(.init(task: taskID, item: itemID, text: delta, index: anchor.index, offset: offset))
                mirrorLocalTurnDelta(taskID: taskID, delta: delta, fullText: taskStorage[index].entries[anchor.index].body)
                return
            }
            let slot: Int
            if let entryIndex = tasks[index].entries.firstIndex(where: { $0.id == itemID }) {
                guard provisionalAssistantItemIDs[taskID, default: []].contains(itemID),
                      tasks[index].entries[entryIndex].kind == .assistant else { return }
                tasks[index].entries[entryIndex].body += delta
                slot = entryIndex
            } else {
                slot = tasks[index].entries.count
                tasks[index].entries.append(TimelineEntry(
                    id: itemID, kind: .assistant, title: "Kolmogor", body: delta, isStreaming: true,
                    activityGroupID: activeActivityGroupID(for: taskID), assistantPhase: assistantItemPhases[taskID]?[itemID]
                ))
                provisionalAssistantItemIDs[taskID, default: []].insert(itemID)
            }
            pauseReasoningStreaming(taskID: taskID, taskIndex: index)
            tasks[index].updatedAt = .now
            if selectedTaskID == taskID { selectedEntryID = itemID }
            // A whitespace-only draft has no row yet. Its first visible chunk,
            // item boundaries, phase changes and reasoning transitions are structural.
            if !taskStorage[index].entries[slot].body.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                replyAnchor[taskID] = (itemID, slot)
            }
            mirrorLocalTurnDelta(taskID: taskID, delta: delta, fullText: taskStorage[index].entries[slot].body)

        case .assistantMessagesDiscarded(let taskID):
            discardAssistantDrafts(taskID: taskID)

        case .reasoningMessageUpdated(let taskID, let itemID, let text):
            guard !isShuttingDown, !itemID.isEmpty,
                  !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  !discardedReasoningItemIDs[taskID, default: []].contains(itemID),
                  let index = tasks.firstIndex(where: { $0.id == taskID }),
                  activeTurnTaskIDs.contains(taskID) || tasks[index].status == .running else { return }
            if let entryIndex = tasks[index].entries.firstIndex(where: { $0.id == itemID }) {
                guard provisionalReasoningItemIDs[taskID, default: []].contains(itemID),
                      tasks[index].entries[entryIndex].kind == .reasoning else { return }
                tasks[index].entries[entryIndex].body = text
                tasks[index].entries[entryIndex].isStreaming = true
            } else {
                tasks[index].entries.append(TimelineEntry(
                    id: itemID, kind: .reasoning, title: "Thinking", body: text, isStreaming: true,
                    activityGroupID: activeActivityGroupID(for: taskID)
                ))
                provisionalReasoningItemIDs[taskID, default: []].insert(itemID)
            }
            tasks[index].updatedAt = .now
            if selectedTaskID == taskID { selectedEntryID = itemID }
            mirrorLocalTurnActivity(taskID: taskID)

        case .reasoningMessagesDiscarded(let taskID):
            discardReasoningDrafts(taskID: taskID)

        case .taskStatusChanged(let taskID, let status):
            if status == .running { markTaskCompletionRead(taskID: taskID) }
            if status == .running,
               case .failed? = compactionStateByTask[taskID] {
                compactionStateByTask.removeValue(forKey: taskID)
            }
            if status != .running {
                for (requestID, owner) in approvalAttemptTaskIDs where owner == taskID {
                    invalidatedApprovalAttemptIDs.insert(requestID)
                }
            }
            guard let index = tasks.firstIndex(where: { $0.id == taskID }) else { return }
            tasks[index].status = status
            let eventTime = Date.now
            tasks[index].updatedAt = eventTime
            if status != .running {
                // A completed turn with an unfinished item is not a completed
                // answer. Remove the draft before looking for a timed reply.
                if discardAssistantDrafts(taskID: taskID) {
                    activeTurnTimings.removeValue(forKey: taskID)
                }
                discardReasoningDrafts(taskID: taskID)
                if status == .completed {
                    finishTurnTiming(taskID: taskID, taskIndex: index, completedAt: eventTime)
                } else {
                    activeTurnTimings.removeValue(forKey: taskID)
                }
                activeTurnTaskIDs.remove(taskID)
                if continuingTaskIDs.remove(taskID) != nil, status != .completed,
                   !interruptingTaskIDs.contains(taskID), queuedPrompts[taskID]?.isEmpty == false {
                    queueReviewTokens[taskID] = UUID().uuidString
                }
                let wasPaused = interruptingTaskIDs.remove(taskID) != nil
                pendingApprovals.removeAll { $0.taskID == taskID }
                retireWebsiteModelSelections()
                automaticApprovalAttemptedRequests = automaticApprovalAttemptedRequests.filter {
                    $0.taskID != taskID
                }
                if status == .completed {
                    if queuedPrompts[taskID, default: []].isEmpty {
                        applyPendingRemoteModelIfEligible(taskID: taskID)
                    }
                    scheduleQueueDrain(taskID: taskID)
                } else if !queuedPrompts[taskID, default: []].isEmpty {
                    pauseQueue(taskID: taskID)
                } else {
                    applyPendingRemoteModelIfEligible(taskID: taskID)
                }
                if isReviewPresented, selectedTaskID == taskID {
                    // Shell edits have no native patch item. Refresh current Git
                    // scopes when the turn finishes, including interrupted work.
                    requestReviewRefresh(taskID: taskID)
                }
                mirrorLocalTurnFinished(taskID: taskID, status: status, wasPaused: wasPaused)
            }

        case .contextUsageUpdated(let taskID, let usage):
            guard tasks.contains(where: { $0.id == taskID }) else { return }
            if let usage {
                contextUsageByTask[taskID] = usage
            } else {
                contextUsageByTask.removeValue(forKey: taskID)
            }

        case .contextCompactionChanged(let taskID, let state):
            guard tasks.contains(where: { $0.id == taskID }) else { return }
            compactionStateByTask[taskID] = state
            if case .failed = state {
                pauseQueue(taskID: taskID)
            }

        case .approvalRequested(let request):
            if let latest = latestApprovalRequestsByID[request.id] {
                let isCurrentDuplicate = latest == request
                    && (pendingApprovals.contains(request)
                        || approvalAttemptRequests[request.id] == request
                        || approvalRequestsAwaitingResolvedEvents[request.id]?.contains(request) == true)
                guard !isCurrentDuplicate else { return }

                latestApprovalRequestsByID[request.id] = request
                approvalIDsRequiringManualReview.insert(request.id)
                if let index = pendingApprovals.firstIndex(where: { $0.id == request.id }) {
                    pendingApprovals[index] = request
                } else {
                    pendingApprovals.append(request)
                }
                if accessMode == .fullAccess {
                    // A reused ID cannot prove that resolving the ID would approve
                    // the payload we inspected. Require an explicit mode change and
                    // human review instead of silently approving the replacement.
                    automaticApprovalAttemptedRequests.insert(request)
                    automaticApprovalError = "Full access did not approve a request that reused an approval ID. Switch to Ask every time to review it."
                }
                return
            }

            latestApprovalRequestsByID[request.id] = request
            guard !pendingApprovals.contains(where: { $0.id == request.id }) else { return }
            pendingApprovals.append(request)
            claimPendingAutomaticApprovals()

        case .approvalResolved(let requestID):
            let eventRequest: ActionApprovalRequest?
            if var waiting = approvalRequestsAwaitingResolvedEvents[requestID], !waiting.isEmpty {
                eventRequest = waiting.removeFirst()
                if waiting.isEmpty {
                    approvalRequestsAwaitingResolvedEvents.removeValue(forKey: requestID)
                } else {
                    approvalRequestsAwaitingResolvedEvents[requestID] = waiting
                }
            } else {
                eventRequest = approvalAttemptRequests[requestID]
            }

            if let eventRequest {
                pendingApprovals.removeAll { $0 == eventRequest }
                automaticApprovalAttemptedRequests.remove(eventRequest)
            } else {
                pendingApprovals.removeAll { $0.id == requestID }
                automaticApprovalAttemptedRequests = automaticApprovalAttemptedRequests.filter {
                    $0.id != requestID
                }
            }
            if resolvingApprovalIDs.contains(requestID),
               eventRequest == approvalAttemptRequests[requestID] {
                resolvedDuringApprovalAttemptIDs.insert(requestID)
            }

        case .codexCLIUsageUpdated(let report):
            acceptCodexCLIUsage(report)

        case .connectionChanged(let state):
            connectionState = state
            if case .failed = state {
                // Browser lifetime is independent of model/runtime readiness.
                // Core separately reports a browser failure after its bounded
                // quiescence check; a model error alone is not revoked consent.
                invalidateApprovalsForDisconnectedRuntime()
                invalidateContextForDisconnectedRuntime()
                discardAllMessageDrafts()
                activeTurnTaskIDs.removeAll()
                holdDisconnectedContinuations()
                activeTurnTimings.removeAll()
                interruptingTaskIDs.removeAll()
                pausedQueueTaskIDs.formUnion(queuedPrompts.keys)
                persistAllActiveQueues()
                markDisconnectedTurnsWaiting()
            } else if case .disconnected = state {
                holdDisconnectedContinuations()
                invalidateApprovalsForDisconnectedRuntime()
                invalidateContextForDisconnectedRuntime()
                discardAllMessageDrafts()
                pausedQueueTaskIDs.formUnion(queuedPrompts.keys)
                persistAllActiveQueues()
                activeTurnTaskIDs.removeAll()
                activeTurnTimings.removeAll()
                interruptingTaskIDs.removeAll()
                markDisconnectedTurnsWaiting()
            }
        }
    }

    @discardableResult
    func submitComposer() async -> Bool {
        let profile = selectedTaskID.flatMap { taskID in
            WebsiteDispatchProfile.begin(taskID: taskID,
                modelID: tasks.first(where: { $0.id == taskID })?.model ?? "", origin: .nativeComposer)
        }
        profile?.mark(.nativeComposerReceived)
        let original = composerText
        let prompt = composerText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !prompt.isEmpty, let selectedTaskID else {
            return false
        }
        let accepted = await WebsiteDispatchProfile.$current.withValue(profile) {
            await submitOrQueue(prompt: prompt, toTaskID: selectedTaskID)
        }
        if accepted && composerText == original { composerText = "" }
        return accepted
    }

    /// Submits immutable prompt and task values captured at the UI boundary.
    /// This prevents selection or composer changes from retargeting a queued turn.
    @discardableResult
    func submit(prompt rawPrompt: String, toTaskID taskID: AgentTask.ID) async -> Bool {
        await submitDelivery(prompt: rawPrompt, toTaskID: taskID).wasDelivered
    }

    private enum PromptDelivery {
        case delivered, notDelivered(String), uncertain(String)
        var wasDelivered: Bool { if case .delivered = self { true } else { false } }
    }

    private func submitDelivery(prompt rawPrompt: String, toTaskID taskID: AgentTask.ID, image: ChatInputImage? = nil,
                                imageModel: String? = nil, continuing originalEntryID: String? = nil,
                                recoveryAccess: AccessMode? = nil) async -> PromptDelivery {
        let profile = WebsiteDispatchProfile.matching(taskID: taskID)
        profile?.mark(.deliveryEntered)
        let cleanupStarted = ContinuousClock.now
        profile?.mark(.appCleanupFinished, since: cleanupStarted)
        guard !Task.isCancelled else { return .notDelivered("Submission was cancelled before delivery.") }
        retireWebsiteModelSelections()
        guard let userText = validatedPrompt(rawPrompt), !isShuttingDown, !isBusy(taskID: taskID),
              registerSubmittedTask(taskID), let initial = tasks.firstIndex(where: { $0.id == taskID })
        else {
            return .notDelivered("Submission was rejected before delivery.")
        }

        guard !missingRuntimeThreads.contains(taskID) else {
            return .notDelivered("This chat’s runtime history must load before sending another message.")
        }
        if tasks[initial].historyLoadError != nil, let runtime {
            let threadID = tasks[initial].runtimeThreadID ?? taskID
            do {
                let loaded = try await runtime.readSavedChat(threadID)
                guard !isShuttingDown, !Task.isCancelled, !isBusy(taskID: taskID),
                      let current = tasks.firstIndex(where: { $0.id == taskID }),
                      tasks[current].runtimeThreadID == threadID,
                      tasks[current].historyLoadError != nil, loaded.historyLoadError == nil else {
                    return .notDelivered("The chat changed while its history was loading. Try again.")
                }
                var restored = loaded.withID(taskID)
                boundModelByTask[taskID] = loaded.model
                restored.model = tasks[current].model
                restored.thinkingEffort = tasks[current].thinkingEffort
                stitchModelSwitchHistory(onto: &restored)
                tasks[current] = restored
            } catch { return .notDelivered(error.localizedDescription) }
        }
        guard let index = tasks.firstIndex(where: { $0.id == taskID }), tasks[index].historyLoadError == nil else {
            return .notDelivered("Load this conversation’s history before sending.")
        }
        let task = tasks[index]
        guard image == nil || task.model == imageModel else { return .notDelivered("The selected model changed. Review the image before sending.") }
        let isHandoff = needsCrossProviderHandoff(for: task)
        let isRemoteSyncHandoff = !isHandoff && originalEntryID == nil && needsRemoteSyncContextHandoff(for: task)
        let handoffOrigin: RuntimeHandoffOrigin?
        if isHandoff || isRemoteSyncHandoff {
            let owner = resolveSyncIdentity(for: task)
            handoffOrigin = RuntimeHandoffOrigin(agentID: owner.agentID, chatID: owner.chatID)
        } else {
            handoffOrigin = runtimeHandoffOrigin(for: task)
        }
        if originalEntryID != nil, isHandoff || task.runtimeThreadID == nil {
            return .notDelivered("Cannot continue the interrupted request in a different thread.")
        }
        let savedUserImage: TimelineImage? = image.flatMap { try? chatImageStore.save($0) }
        let persistedImages: [TimelineImage]? = savedUserImage.map { [$0] }
        let submitTaskID: String
        let displayPrompt: String
        let wirePrompt: String
        let newThread: Bool
        if isHandoff {
            let prepared: PreparedCrossProviderHandoff
            do { prepared = try prepareCrossProviderModelSwitch(taskIndex: index, userText: userText, hasImage: image != nil, firstUserImages: persistedImages) }
            catch { return .notDelivered("Could not save this conversation before switching models. " + error.localizedDescription) }
            submitTaskID = prepared.backendTaskID
            displayPrompt = prepared.displayPrompt
            wirePrompt = prepared.wirePrompt
            newThread = true
        } else if isRemoteSyncHandoff {
            let prepared = prepareRemoteSyncContextHandoff(taskIndex: index, userText: userText)
            submitTaskID = prepared.backendTaskID
            displayPrompt = prepared.displayPrompt
            wirePrompt = prepared.wirePrompt
            newThread = true
        } else {
            submitTaskID = backendTaskID(for: taskID)
            newThread = task.runtimeThreadID == nil
            let instructions = newThread ? workspaceTabs.agent(for: task)?.instructions ?? "" : ""
            // Persist exactly what is sent as user input so a resumed turn keeps the same scope and digest.
            let combined = instructions.isEmpty ? userText : userText + "\n\nSaved agent instructions\n" + instructions
            displayPrompt = combined
            wirePrompt = combined
        }
        if let handoffOrigin {
            // Save the ownership before the provider can persist or emit a fresh thread.
            rememberRuntimeHandoff(handoffOrigin, threadID: submitTaskID)
            tasks[index].handoffOrigin = handoffOrigin
        }
        var entry = TimelineEntry(
            kind: .user,
            title: "You",
            body: (image == nil || savedUserImage != nil) ? displayPrompt : displayPrompt + "\n[Image]",
            images: persistedImages
        )
        entry.activityGroupID = entry.id
        if newThread, !isHandoff, runtime?.firstMessageStore != nil, let id = UUID(uuidString: taskID) {
            var record = firstMessages[taskID.lowercased()] ?? .init(localID: id, threadID: nil,
                metadata: .init(task), entries: [])
            record.metadata = .init(task)
            record.entries.append(entry)
            guard saveFirstMessage(record, taskID: taskID) else {
                return .notDelivered("The message could not be saved on this Mac. Check the available disk space and try again.")
            }
        }
        websiteSessionCleanupReceipts.removeValue(forKey: taskID)
        manualRestartCandidates.removeValue(forKey: taskID)
        tasks[index].restartInterruptedTurnID = nil
        if originalEntryID == nil { tasks[index].entries.append(entry) }
        if AgentRestartStore.originalRequest == nil { tasks[index].summary = userText }
        tasks[index].status = .waiting
        tasks[index].updatedAt = .now
        if selectedTaskID == taskID {
            selectedEntryID = originalEntryID ?? entry.id
        }
        mirrorLocalTurnStarted(
            taskID: taskID,
            requestID: originalEntryID ?? entry.id,
            prompt: userText,
            model: tasks[index].model,
            startedAt: entry.timestamp,
            images: persistedImages
        )

        if let runtime {
            let modelID = tasks[index].model
            let submissionAccess = recoveryAccess ?? accessMode
            activeTurnTimings[taskID] = ActiveTurnTiming(
                userEntryID: originalEntryID ?? entry.id, accessMode: submissionAccess,
                requestDigest: AgentRestartStore.digest(AgentRestartStore.originalRequest ?? entry.body),
                startedAt: entry.timestamp
            )
            activeTurnTaskIDs.insert(taskID)
            do {
                // Bind the persisted native choice to this submission, rather
                // than racing a global mode update against another task.
                if newThread, (isHandoff || workspaceTabs.agent(for: task)?.history.isEmpty == false), task.workspace.hasPrefix("/") {
                    do { try await runtime.configureWorkspace(path: task.workspace, forTaskID: submitTaskID) }
                    catch is CancellationError { throw CancellationError() }
                    catch { throw CodexAppServerRuntime.PromptNotDispatched(preparationError: error) }
                }
                if boundModelByTask[taskID] == nil || isHandoff {
                    boundModelByTask[taskID] = modelID
                }
                profile?.mark(.runtimeSubmitRequested)
                let memory = memories(for: task).context
                try await AgentMemorySnapshot.$turnContext.withValue(memory) {
                    try await AgentRestartStore.$originalRequest.withValue(AgentRestartStore.originalRequest ?? ((isHandoff || isRemoteSyncHandoff) ? entry.body : nil)) {
                        try await RuntimeHandoffOrigin.$submitting.withValue(handoffOrigin) {
                            try await runtime.submit(prompt: wirePrompt, image: image, toTaskID: submitTaskID, modelID: modelID, accessMode: submissionAccess, thinkingEffort: task.thinkingEffort)
                        }
                    }
                }
                profile?.mark(.runtimeSubmitFinished)
            } catch {
                profile?.mark(.runtimeSubmitFailed)
                discardAssistantDrafts(taskID: taskID)
                discardReasoningDrafts(taskID: taskID)
                activeTurnTaskIDs.remove(taskID)
                activeTurnTimings.removeValue(forKey: taskID)
                if case .connected = connectionState {
                    // A rejected turn (for example, a missing local model) does
                    // not mean the App Server transport itself disconnected.
                } else {
                    apply(.connectionChanged(.failed(message: error.localizedDescription)))
                }
                guard let currentIndex = tasks.firstIndex(where: { $0.id == taskID }) else {
                    return .uncertain(error.localizedDescription)
                }
                // Submission can fail before a native turn exists, so no later
                // taskStatusChanged event will necessarily correct this state.
                // A user cancellation remains paused; other terminal errors
                // must not look like a task that is still waiting to run.
                let cancelled = error is CancellationError
                tasks[currentIndex].status = cancelled ? .waiting : .failed
                let rejectedBeforeDispatch: Bool
                if error is CodexAppServerRuntime.PromptNotDispatched {
                    rejectedBeforeDispatch = true
                } else if case .embeddedRequired? = error as? WebModelServer.Failure {
                    rejectedBeforeDispatch = true
                } else if case .invalidModelID? = error as? WebsiteModelCatalog.Failure {
                    rejectedBeforeDispatch = true
                } else if error is InstalledCodexCLI.Failure || error is LocalModelServerPreflight.Failure {
                    rejectedBeforeDispatch = true
                } else if error is AgentRuntimeCapabilityError {
                    rejectedBeforeDispatch = true
                } else { rejectedBeforeDispatch = false }
                let failure = TimelineEntry(
                    kind: .system,
                    title: rejectedBeforeDispatch ? "Prompt was not delivered"
                        : cancelled ? "Prompt delivery unconfirmed" : "Agent error",
                    body: error.localizedDescription,
                    activityGroupID: entry.id
                )
                tasks[currentIndex].entries.append(failure)
                if var record = firstMessages[taskID.lowercased()], record.entries.last?.id == entry.id {
                    record.entries.append(failure)
                    saveFirstMessage(record, taskID: taskID)
                }
                if selectedTaskID == taskID {
                    selectedEntryID = failure.id
                }
                mirrorLocalTurnFinished(taskID: taskID, status: cancelled ? .waiting : .failed, explicitError: error.localizedDescription)
                return rejectedBeforeDispatch ? .notDelivered(error.localizedDescription) : .uncertain(error.localizedDescription)
            }
        }

        return .delivered
    }

    @discardableResult
    private func discardAssistantDrafts(taskID: AgentTask.ID) -> Bool {
        if let phases = assistantItemPhases.removeValue(forKey: taskID) {
            discardedAssistantItemIDs[taskID, default: []].formUnion(phases.keys)
        }
        guard let itemIDs = provisionalAssistantItemIDs.removeValue(forKey: taskID),
              !itemIDs.isEmpty else { return false }
        discardedAssistantItemIDs[taskID, default: []].formUnion(itemIDs)
        if let index = tasks.firstIndex(where: { $0.id == taskID }) {
            tasks[index].entries.removeAll { itemIDs.contains($0.id) && $0.kind == .assistant }
            if selectedTaskID == taskID, let selectedEntryID, itemIDs.contains(selectedEntryID) {
                self.selectedEntryID = tasks[index].entries.last?.id
            }
        }
        return true
    }

    private func pauseReasoningStreaming(taskID: AgentTask.ID, taskIndex: Int) {
        guard let itemIDs = provisionalReasoningItemIDs[taskID], !itemIDs.isEmpty else { return }
        // Public answer text means the model moved beyond thinking, even when
        // the provider holds item completion until EOF. Keep ownership so the
        // eventual authoritative reasoning completion can still reconcile.
        for index in tasks[taskIndex].entries.indices {
            if itemIDs.contains(tasks[taskIndex].entries[index].id),
               tasks[taskIndex].entries[index].kind == .reasoning {
                tasks[taskIndex].entries[index].isStreaming = false
            }
        }
    }

    private func discardReasoningDrafts(taskID: AgentTask.ID) {
        guard let itemIDs = provisionalReasoningItemIDs.removeValue(forKey: taskID),
              !itemIDs.isEmpty else { return }
        discardedReasoningItemIDs[taskID, default: []].formUnion(itemIDs)
        if let index = tasks.firstIndex(where: { $0.id == taskID }) {
            tasks[index].entries.removeAll { itemIDs.contains($0.id) && $0.kind == .reasoning }
            if selectedTaskID == taskID, let selectedEntryID, itemIDs.contains(selectedEntryID) {
                self.selectedEntryID = tasks[index].entries.last?.id
            }
        }
    }

    private func discardAllMessageDrafts(except retainedTaskIDs: Set<AgentTask.ID> = []) {
        for taskID in Set(provisionalAssistantItemIDs.keys).union(assistantItemPhases.keys)
            where !retainedTaskIDs.contains(taskID) {
            discardAssistantDrafts(taskID: taskID)
        }
        for taskID in Array(provisionalReasoningItemIDs.keys) where !retainedTaskIDs.contains(taskID) {
            discardReasoningDrafts(taskID: taskID)
        }
    }

    private func finishTurnTiming(
        taskID: AgentTask.ID,
        taskIndex: Int,
        completedAt: Date
    ) {
        guard let timing = activeTurnTimings.removeValue(forKey: taskID),
              let userIndex = tasks[taskIndex].entries.firstIndex(where: {
                  $0.id == timing.userEntryID && $0.kind == .user
              }),
              userIndex + 1 < tasks[taskIndex].entries.count
        else { return }

        guard let replyIndex = tasks[taskIndex].entries.indices.reversed().first(where: { index in
            index > userIndex
                && tasks[taskIndex].entries[index].kind == .assistant
                && !tasks[taskIndex].entries[index].body.trimmingCharacters(
                    in: .whitespacesAndNewlines
                ).isEmpty
        }) else { return }

        tasks[taskIndex].entries[replyIndex].workedForSeconds = max(
            0,
            completedAt.timeIntervalSince(timing.startedAt)
        )
    }

    /// Accept once into native state, before any asynchronous transport work.
    /// The task ID is captured by the composer; selection never retargets it.
    @discardableResult
    func submitOrQueue(prompt rawPrompt: String, toTaskID taskID: AgentTask.ID) async -> Bool {
        guard enqueuePrompt(prompt: rawPrompt, taskID: taskID) else { return false }
        await drainQueue(taskID: taskID)
        return true
    }

    /// The web composer waits for this receipt before clearing its draft. A
    /// retransmitted request ID can acknowledge the same prompt, never send twice.
    @discardableResult
    func acceptPrompt(prompt: String, taskID: String, requestID: String, steeringInto group: String? = nil) -> Bool {
        let profile = WebsiteDispatchProfile.matching(taskID: taskID, requestID: requestID)
        guard !requestID.isEmpty, requestID.utf8.count <= 128 else { return false }
        let digest = Data(SHA256.hash(data: Data(prompt.utf8)))
        let accepted: Bool
        if let prior = acceptedPromptRequests[requestID] {
            accepted = prior.taskID == taskID && prior.digest == digest && prior.steeringInto == group
        } else {
            accepted = WebsiteDispatchProfile.$current.withValue(profile) {
                if let group { return requestDraftSteer(prompt, taskID: taskID, group: group) }
                return enqueuePrompt(prompt: prompt, taskID: taskID)
            }
            if accepted { acceptedPromptRequests[requestID] = (taskID, digest, group) }
        }
        recordPromptReceipt(requestID, taskID: taskID, accepted: accepted)
        profile?.mark(accepted ? .promptAccepted : .promptRejected)
        if accepted {
            if composerDrafts[taskID]?.trimmingCharacters(in: .whitespacesAndNewlines) == prompt.trimmingCharacters(in: .whitespacesAndNewlines) {
                composerDrafts.removeValue(forKey: taskID)
            }
            if group == nil { scheduleQueueDrain(taskID: taskID, profile: profile) }
        }
        return accepted
    }

    func acceptMemoryChange(taskID: String, requestID: String, scope: AgentMemoryStore.Scope,
                            note: String, forget: Bool, draft: String?) {
        guard let id = UUID(uuidString: requestID), memoryRequests.insert(id).inserted else { return }
        let accepted = changeMemory(taskID: taskID, scope: scope, note: note, forget: forget)
        let error = "Memory not changed. Use the current chat and a single-line note up to 512 bytes (12 notes and 2 KiB per scope)."
        if !accepted { memoryNotice = (taskID, error) }
        if accepted, let draft, composerDrafts[taskID] == draft { composerDrafts.removeValue(forKey: taskID) }
        recordPromptReceipt(requestID, taskID: taskID, accepted: accepted, error: accepted ? nil : error)
    }

    private func recordPromptReceipt(_ id: String, taskID: String, accepted: Bool, error: String? = nil) {
        promptReceipts.removeAll { $0.id == id }
        promptReceiptRevision &+= 1
        promptReceipts.append(.init(id: id, taskID: taskID, accepted: accepted, revision: promptReceiptRevision, error: error))
        if promptReceipts.count > 64 { promptReceipts.removeFirst(promptReceipts.count - 64) }
    }

    // The same validated action serves Send and Queue. Busy state is authoritative
    // here, not in the (possibly one revision behind) composer.
    func acceptImagePrompt(prompt: String, dataURL: String, taskID: String, modelID: String, requestID: String) async {
        guard let id = UUID(uuidString: requestID), imageRequests.insert(id).inserted else { return }
        if LocalModelCatalog.isWebBrowser(modelID) {
            recordPromptReceipt(requestID, taskID: taskID, accepted: false, error: AgentRuntimeCapabilityError.imageUnsupported.localizedDescription)
            return
        }
        let selectedModel = workspaceTabs.newAgentDraft?.task.id == taskID ? workspaceTabs.newAgentDraft?.task.model : selectedTask?.model
        guard runtime != nil, selectedTaskID == taskID, selectedModel == modelID,
              !isShuttingDown, !approvalGateBlocksInteraction, !isReviewPresented, presentedSheet == nil,
              !isAPIProvidersPresented, primaryBrowserID == nil, !workspaceTabs.isBrowserExpanded,
              validatedPrompt(prompt) != nil, let image = ChatInputImage(dataURL: dataURL) else {
            recordPromptReceipt(requestID, taskID: taskID, accepted: false,
                error: "Image not sent. Check the selected chat and use a PNG or JPEG up to 8 MB and 32 megapixels.")
            return
        }
        if isBusy(taskID: taskID) || queuedPrompts[taskID]?.isEmpty == false ||
            pausedQueueTaskIDs.contains(taskID) || dispatchingQueueTaskIDs.contains(taskID) {
            let attachment = QueuedPrompt.ImageAttachment(id: id, mime: image.mimeType, modelID: modelID)
            do {
                if let store = queuedPromptStore {
                    try store.stageImage(image, id: id)
                } else {
                    guard transientQueueImages.values.reduce(image.data.count, { $0 + $1.data.count }) <= QueuedPromptStore.maximumImageBytes
                    else { throw QueuedPromptStore.Failure.invalid }
                    transientQueueImages[id] = image
                }
                guard enqueuePrompt(prompt: prompt, taskID: taskID, attachment: attachment) else {
                    throw QueuedPromptStore.Failure.invalid
                }
            } catch {
                transientQueueImages.removeValue(forKey: id)
                recordPromptReceipt(requestID, taskID: taskID, accepted: false,
                    error: "Could not save the image to this Mac’s queue. Check free space or remove a queued attachment and try again.")
                return
            }
            if composerDrafts[taskID]?.trimmingCharacters(in: .whitespacesAndNewlines) == prompt { composerDrafts.removeValue(forKey: taskID) }
            recordPromptReceipt(requestID, taskID: taskID, accepted: true)
            scheduleQueueDrain(taskID: taskID)
            return
        }
        dispatchingQueueTaskIDs.insert(taskID)
        let result = await submitDelivery(prompt: prompt, toTaskID: taskID, image: image, imageModel: modelID)
        dispatchingQueueTaskIDs.remove(taskID)
        switch result {
        case .delivered:
            if composerDrafts[taskID]?.trimmingCharacters(in: .whitespacesAndNewlines) == prompt { composerDrafts.removeValue(forKey: taskID) }
            recordPromptReceipt(requestID, taskID: taskID, accepted: true)
        case .notDelivered(let reason): recordPromptReceipt(requestID, taskID: taskID, accepted: false, error: reason)
        case .uncertain: recordPromptReceipt(requestID, taskID: taskID, accepted: false,
            error: "Image delivery was not confirmed. Check the conversation before resending.")
        }
        if result.wasDelivered { scheduleQueueDrain(taskID: taskID) }
    }

    private func enqueuePrompt(prompt rawPrompt: String, taskID: String, attachment: QueuedPrompt.ImageAttachment? = nil) -> Bool {
        guard let prompt = validatedPrompt(rawPrompt), !isShuttingDown, registerSubmittedTask(taskID) else { return false }
        retireWebsiteModelSelections()
        if attachment == nil && queuedPrompts[taskID, default: []].isEmpty && !isBusy(taskID: taskID) {
            pausedQueueTaskIDs.remove(taskID)
        }
        var item = QueuedPrompt(text: prompt)
        item.imageAttachment = attachment
        queuedPrompts[taskID, default: []].append(item)
        if queuedDispatchProfiles.count < 64, let profile = WebsiteDispatchProfile.matching(taskID: taskID) {
            queuedDispatchProfiles[item.id] = profile
        }
        if !persistQueuedPrompts(for: taskID), attachment != nil {
            queuedPrompts[taskID]?.removeAll { $0.id == item.id }
            queuedDispatchProfiles.removeValue(forKey: item.id)
            return false
        }
        return true
    }

    private func holdDisconnectedContinuations() {
        for id in continuingTaskIDs where queuedPrompts[id]?.isEmpty == false {
            queueReviewTokens[id] = UUID().uuidString
        }
        continuingTaskIDs.removeAll()
    }

    private func markDisconnectedTurnsWaiting() {
        for index in tasks.indices where tasks[index].status == .running {
            tasks[index].status = .waiting
        }
    }

    private func invalidateApprovalsForDisconnectedRuntime() {
        invalidatedApprovalAttemptIDs.formUnion(resolvingApprovalIDs)
        pendingApprovals.removeAll()
        latestApprovalRequestsByID.removeAll()
        approvalIDsRequiringManualReview.removeAll()
        automaticApprovalAttemptedRequests.removeAll()
        automaticApprovalError = nil
    }

    private func invalidateContextForDisconnectedRuntime() {
        contextUsageByTask.removeAll()
        let interruptedTaskIDs = compactionStateByTask.compactMap { taskID, state in
            state == .running ? taskID : nil
        }
        for taskID in interruptedTaskIDs {
            compactionStateByTask[taskID] = .failed(
                message: "The runtime disconnected before context compaction was confirmed."
            )
        }
    }

    // The original queue item remains the only dispatchable text until Save.
    func updateQueueEditDraft(taskID: String, id: String, text: String) {
        guard text.utf16.count <= 200_000, let item = queuedPrompts[taskID]?.first(where: { $0.id == id }),
              item.status == .editing else { return }
        queueEditDrafts[id] = text
    }

    func queuedPromptsForDisplay(taskID: String) -> [QueuedPrompt] {
        queuedPrompts[taskID, default: []].map { item in
            guard item.status == .editing, let draft = queueEditDrafts[item.id] else { return item }
            var display = item
            display.text = draft
            return display
        }
    }

    @discardableResult
    func beginQueueEdit(taskID: String, id: String) -> Bool {
        guard let index = editableQueueIndex(taskID: taskID, id: id) else { return false }
        queuedDispatchProfiles.removeValue(forKey: id)
        queuedPrompts[taskID]?[index].status = .editing
        return true
    }

    @discardableResult
    func editQueuedPrompt(taskID: String, id: String, prompt: String) -> Bool {
        guard let text = validatedPrompt(prompt),
              let index = editableQueueIndex(taskID: taskID, id: id) else { return false }
        queuedDispatchProfiles.removeValue(forKey: id)
        queueEditDrafts.removeValue(forKey: id)
        queuedPrompts[taskID]?[index].text = text
        if let item = queuedPrompts[taskID]?[index], item.error != nil, item.deliveryUncertain != false {
            // Editing the text cannot establish whether the previous send arrived.
            queuedPrompts[taskID]?[index].status = .failed
            persistQueuedPrompts(for: taskID)
            return true
        }
        queuedPrompts[taskID]?[index].status = .queued
        queuedPrompts[taskID]?[index].error = nil
        persistQueuedPrompts(for: taskID)
        scheduleQueueDrain(taskID: taskID)
        return true
    }

    @discardableResult
    func cancelQueueEdit(taskID: String, id: String) -> Bool {
        guard let index = editableQueueIndex(taskID: taskID, id: id),
              queuedPrompts[taskID]?[index].status == .editing else { return false }
        queueEditDrafts.removeValue(forKey: id)
        let restoredStatus: QueuedPrompt.Status = queuedPrompts[taskID]?[index].error == nil ? .queued : .failed
        queuedPrompts[taskID]?[index].status = restoredStatus
        persistQueuedPrompts(for: taskID)
        scheduleQueueDrain(taskID: taskID)
        return true
    }

    @discardableResult
    func deleteQueuedPrompt(taskID: String, id: String) -> Bool {
        guard let index = editableQueueIndex(taskID: taskID, id: id) else { return false }
        queuedDispatchProfiles.removeValue(forKey: id)
        queueEditDrafts.removeValue(forKey: id)
        queuedPrompts[taskID]?.remove(at: index)
        persistQueuedPrompts(for: taskID)
        retireWebsiteModelSelections()
        scheduleQueueDrain(taskID: taskID)
        return true
    }

    @discardableResult
    func moveQueuedPrompt(taskID: String, id: String, beforeID: String?) -> Bool {
        guard let index = editableQueueIndex(taskID: taskID, id: id), id != beforeID,
              var items = queuedPrompts[taskID] else { return false }
        if let beforeID {
            guard items.contains(where: { $0.id == beforeID && $0.status != .sending }) else { return false }
        }
        let item = items.remove(at: index)
        let destination = beforeID.flatMap { target in items.firstIndex { $0.id == target } } ?? items.endIndex
        items.insert(item, at: destination)
        queuedPrompts[taskID] = items
        persistQueuedPrompts(for: taskID)
        scheduleQueueDrain(taskID: taskID)
        return true
    }

    @discardableResult
    func resumeQueue(taskID: String) async -> Bool {
        guard !isShuttingDown, let task = tasks.first(where: { $0.id == taskID }), task.restartInterruptedTurnID == nil,
              queueRecoveryPhase(for: taskID) == nil, !isBusy(taskID: taskID),
              !dispatchingQueueTaskIDs.contains(taskID), !steeringTaskIDs.contains(taskID)
        else { return false }
        pausedQueueTaskIDs.remove(taskID)
        for index in queuedPrompts[taskID, default: []].indices
            where queuedPrompts[taskID]?[index].status == .failed {
            queuedPrompts[taskID]?[index].status = .queued
            queuedPrompts[taskID]?[index].error = nil
            queuedPrompts[taskID]?[index].deliveryUncertain = nil
        }
        persistQueuedPrompts(for: taskID)
        await drainQueue(taskID: taskID)
        return true
    }

    @discardableResult
    func steerQueuedPrompt(taskID: String, id: String) async -> Bool {
        guard let submission = claimSteer(taskID: taskID, id: id) else { return false }
        return await deliverSteer(submission)
    }

    /// Reserve synchronously when the bridge receives the human's action. A
    /// completion cannot dispatch this prompt as a new turn before steering runs.
    @discardableResult
    func requestSteerQueuedPrompt(taskID: String, id: String) -> Bool {
        guard let submission = claimSteer(taskID: taskID, id: id) else { return false }
        scheduleSteer(submission)
        return true
    }

    private func scheduleSteer(_ submission: SteerSubmission) {
        Task { @MainActor [weak self] in await self?.deliverSteer(submission) }
    }

    /// Bind the shortcut to the turn shown in the composer. Persist the new row
    /// as sending, never as a FIFO message eligible to run after that turn.
    private func requestDraftSteer(_ raw: String, taskID: String, group: String) -> Bool {
        guard canSteer(taskID: taskID), activeActivityGroupID(for: taskID) == group,
              let text = validatedPrompt(raw) else { return false }
        let item = QueuedPrompt(text: text)
        let index = queuedPrompts[taskID]?.count ?? 0
        queuedPrompts[taskID, default: []].append(item)
        guard let submission = reserveSteer(taskID: taskID, item: item, index: index) else { return false }
        scheduleSteer(submission)
        return true
    }

    /// Decide how to send from the current turn state and reserve this exact row
    /// before yielding. A manual send leaves the rest of a paused queue alone.
    @discardableResult
    func requestSendQueuedPrompt(taskID: String, id: String) -> Bool {
        guard let index = editableQueueIndex(taskID: taskID, id: id),
              let item = queuedPrompts[taskID]?[index], item.deliveryUncertain != true else { return false }
        if canSteer(taskID: taskID) {
            return requestSteerQueuedPrompt(taskID: taskID, id: id)
        }
        guard canStartQueuedTurn(taskID: taskID),
              item.status == .queued || (item.status == .failed && item.deliveryUncertain == false)
        else { return false }
        guard claimQueuedTurn(taskID: taskID, index: index) else { return false }
        Task { @MainActor in await deliverQueuedTurn(taskID: taskID, item: item) }
        return true
    }

    private struct SteerSubmission {
        let taskID: String
        let item: QueuedPrompt
        let transcriptPosition: Int
        let submittedAt: Date
        let activityGroupID: String?
    }

    private func claimSteer(taskID: String, id: String) -> SteerSubmission? {
        guard canSteer(taskID: taskID),
              let index = editableQueueIndex(taskID: taskID, id: id),
              let item = queuedPrompts[taskID]?[index], item.status == .queued else { return nil }
        if let attachment = item.imageAttachment {
            guard tasks.first(where: { $0.id == taskID })?.model == attachment.modelID,
                  supportsImageSteering(modelID: attachment.modelID) else { return nil }
        }
        return reserveSteer(taskID: taskID, item: item, index: index)
    }

    private func reserveSteer(taskID: String, item: QueuedPrompt, index: Int) -> SteerSubmission? {
        queuedDispatchProfiles.removeValue(forKey: item.id)
        steeringTaskIDs.insert(taskID)
        queuedPrompts[taskID]?[index].status = .sending
        if !persistQueuedPrompts(for: taskID, syncRemote: false), item.imageAttachment != nil {
            steeringTaskIDs.remove(taskID)
            failQueuedPrompt(taskID: taskID, id: item.id, message: "Could not save the queue. The image was not sent.", deliveryUncertain: false)
            return nil
        }
        return SteerSubmission(taskID: taskID, item: item,
            transcriptPosition: tasks.first(where: { $0.id == taskID })?.entries.count ?? 0,
            submittedAt: .now, activityGroupID: activeActivityGroupID(for: taskID))
    }

    private func deliverSteer(_ submission: SteerSubmission) async -> Bool {
        let taskID = submission.taskID
        let item = submission.item
        let id = item.id
        defer {
            steeringTaskIDs.remove(taskID)
            retireWebsiteModelSelections()
        }
        guard let runtime, !isShuttingDown else {
            failQueuedPrompt(taskID: taskID, id: id, message: "Steering was cancelled before delivery.", deliveryUncertain: false)
            return false
        }
        do {
            var steeredImage: TimelineImage?
            if let attachment = item.imageAttachment {
                guard activeTurnTaskIDs.contains(taskID), activeActivityGroupID(for: taskID) == submission.activityGroupID,
                      tasks.first(where: { $0.id == taskID })?.model == attachment.modelID else {
                    throw AppServerSteerRequest.ValidationError.noActiveTurn
                }
                guard let image = queuedImage(attachment) else {
                    failQueuedPrompt(taskID: taskID, id: id, message: "The queued image is missing or unreadable. Reattach it in a new message.", deliveryUncertain: false)
                    return false
                }
                steeredImage = try? chatImageStore.save(image)
                try await runtime.steer(prompt: item.text, image: image, toTaskID: backendTaskID(for: taskID), modelID: attachment.modelID)
            } else {
                try await runtime.steer(prompt: item.text, toTaskID: backendTaskID(for: taskID))
            }
            queuedPrompts[taskID]?.removeAll { $0.id == id }
            persistQueuedPrompts(for: taskID)
            if let taskIndex = tasks.firstIndex(where: { $0.id == taskID }) {
                let entry = TimelineEntry(
                    kind: .user,
                    title: "You",
                    body: (item.imageAttachment == nil || steeredImage != nil) ? item.text : item.text + "\n[Image]",
                    timestamp: submission.submittedAt,
                    activityGroupID: submission.activityGroupID,
                    images: steeredImage.map { [$0] }
                )
                tasks[taskIndex].entries.insert(entry, at: min(submission.transcriptPosition, tasks[taskIndex].entries.count))
                tasks[taskIndex].updatedAt = .now
                if selectedTaskID == taskID { selectedEntryID = entry.id }
            }
            // A completion can arrive while the steering acknowledgement is in
            // flight. Resume the queue only after acceptance has been resolved.
            if tasks.first(where: { $0.id == taskID })?.status == .completed {
                scheduleQueueDrain(taskID: taskID)
            }
            return true
        } catch {
            if case AppServerSteerRequest.ValidationError.noActiveTurn = error {
                failQueuedPrompt(taskID: taskID, id: id, message: error.localizedDescription, deliveryUncertain: false)
            } else if let capability = error as? AgentRuntimeCapabilityError,
                      capability == .imageUnsupported || capability == .steeringUnsupported {
                failQueuedPrompt(taskID: taskID, id: id, message: capability.localizedDescription, deliveryUncertain: false)
            } else {
                failQueuedPrompt(taskID: taskID, id: id, message: "Steering was not confirmed. Review the conversation before resending. \(error.localizedDescription)")
            }
            return false
        }
    }

    private func validatedPrompt(_ raw: String) -> String? {
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return !text.isEmpty && text.utf8.count <= 200_000 ? text : nil
    }

    private func editableQueueIndex(taskID: String, id: String) -> Int? {
        guard !isShuttingDown, tasks.contains(where: { $0.id == taskID }) else { return nil }
        return queuedPrompts[taskID]?.firstIndex { $0.id == id && $0.status != .sending }
    }

    private func scheduleQueueDrain(taskID: String, profile: WebsiteDispatchProfile? = nil) {
        profile?.mark(.queueScheduled)
        Task { @MainActor [weak self] in
            // A newer request may schedule delivery of an older FIFO item.
            // The drain selects that item's metadata, not this Task's parent.
            await WebsiteDispatchProfile.$current.withValue(nil) {
                await self?.drainQueue(taskID: taskID)
            }
        }
    }

    private func drainQueue(taskID: String) async {
        guard !isShuttingDown, !isBusy(taskID: taskID),
              queueRecoveryPhase(for: taskID) == nil,
              tasks.first(where: { $0.id == taskID })?.restartInterruptedTurnID == nil,
              !dispatchingQueueTaskIDs.contains(taskID),
              !pausedQueueTaskIDs.contains(taskID),
              let item = queuedPrompts[taskID]?.first, item.status == .queued else { return }
        guard claimQueuedTurn(taskID: taskID, index: 0) else { return }
        await deliverQueuedTurn(taskID: taskID, item: item)
    }

    private func claimQueuedTurn(taskID: String, index: Int) -> Bool {
        guard let item = queuedPrompts[taskID]?[index] else { return false }
        dispatchingQueueTaskIDs.insert(taskID)
        queuedPrompts[taskID]?[index].status = .sending
        queuedPrompts[taskID]?[index].error = nil
        if !persistQueuedPrompts(for: taskID, syncRemote: false), item.imageAttachment != nil {
            dispatchingQueueTaskIDs.remove(taskID)
            failQueuedPrompt(taskID: taskID, id: item.id, message: "Could not save the queue. The image was not sent.", deliveryUncertain: false)
            return false
        }
        return true
    }

    private func queuedImage(_ attachment: QueuedPrompt.ImageAttachment) -> ChatInputImage? {
        queuedPromptStore?.readImage(attachment) ?? transientQueueImages[attachment.id]
    }

    private func deliverQueuedTurn(taskID: String, item: QueuedPrompt) async {
        let profile = queuedDispatchProfiles.removeValue(forKey: item.id)
        profile?.mark(.queueEntered)
        defer { profile?.mark(.queueExited) }
        if item.imageAttachment == nil {
            let requestedRemoteModel = item.model ?? pendingRemoteModelByTask[taskID]
            pendingRemoteModelByTask.removeValue(forKey: taskID)
            if let requestedRemoteModel, !requestedRemoteModel.isEmpty,
               applyRemoteModelSelectionIfValid(requestedRemoteModel, taskID: taskID) {
                saveWorkspace()
            }
        }
        let delivery: PromptDelivery = await WebsiteDispatchProfile.$current.withValue(profile) {
            if let attachment = item.imageAttachment {
                guard let image = queuedImage(attachment) else {
                    return .notDelivered("The queued image is missing or unreadable. Reattach it in a new message.")
                }
                return await submitDelivery(prompt: item.text, toTaskID: taskID, image: image, imageModel: attachment.modelID)
            }
            return await submitDelivery(prompt: item.text, toTaskID: taskID)
        }
        let delivered = delivery.wasDelivered
        if delivered {
            queuedPrompts[taskID]?.removeAll { $0.id == item.id }
            persistQueuedPrompts(for: taskID)
        } else {
            switch delivery {
            case .notDelivered(let reason):
                failQueuedPrompt(taskID: taskID, id: item.id,
                    message: "The prompt was not delivered. \(reason)", deliveryUncertain: false)
            case .uncertain:
                failQueuedPrompt(taskID: taskID, id: item.id, message: "Delivery was not confirmed. Review the conversation before resending.")
            case .delivered: break
            }
        }
        dispatchingQueueTaskIDs.remove(taskID)
        retireWebsiteModelSelections()
        if delivered, tasks.first(where: { $0.id == taskID })?.status == .completed {
            scheduleQueueDrain(taskID: taskID)
        }
    }

    private func failQueuedPrompt(taskID: String, id: String, message: String, deliveryUncertain: Bool = true) {
        if let index = queuedPrompts[taskID]?.firstIndex(where: { $0.id == id }) {
            queuedPrompts[taskID]?[index].status = .failed
            queuedPrompts[taskID]?[index].error = message
            queuedPrompts[taskID]?[index].deliveryUncertain = deliveryUncertain
        }
        pausedQueueTaskIDs.insert(taskID)
        persistQueuedPrompts(for: taskID)
    }

    func pauseQueue(taskID: AgentTask.ID) {
        pausedQueueTaskIDs.insert(taskID)
        if !queuedPrompts[taskID, default: []].isEmpty {
            persistQueuedPrompts(for: taskID)
        }
    }

    private func canonicalQueueKey(for taskID: AgentTask.ID) -> String? {
        let task = tasks.first { $0.id == taskID }
        let previous = task.flatMap { modelSwitchRecord(for: $0)?.pendingSourceThreadID }
        let resolved = task?.runtimeThreadID ?? previous ?? taskID
        return QueuedPromptStore.canonicalKey(resolved)
    }

    private func persistAllActiveQueues() {
        for taskID in queuedPrompts.keys where !queuedPrompts[taskID, default: []].isEmpty {
            persistQueuedPrompts(for: taskID)
        }
    }

    @discardableResult
    private func persistQueuedPrompts(for taskID: AgentTask.ID, syncRemote: Bool = true) -> Bool {
        guard let key = canonicalQueueKey(for: taskID) else { return false }
        restoredUnpausedQueueKeys.remove(key)
        let prompts = queuedPrompts[taskID] ?? []
        let paused = !prompts.isEmpty && pausedQueueTaskIDs.contains(taskID)
        let nowMs = Int64(Date().timeIntervalSince1970 * 1000)
        let previousMs = persistedQueueRecords[key]?.updatedAtMs ?? 0
        let record = QueuedPromptStore.TaskQueue(
            prompts: prompts,
            paused: paused,
            updatedAtMs: max(nowMs, previousMs + 1),
            needsTurnReview: !prompts.isEmpty && queueReviewTokens[taskID] != nil ? true : nil
        )
        let previous = persistedQueueRecords
        persistedQueueRecords[key] = record
        persistedQueueRecords = QueuedPromptStore.pruned(persistedQueueRecords)
        guard writePersistedQueueStore() else {
            persistedQueueRecords = previous
            return false
        }
        if !transientQueueImages.isEmpty {
            let kept = Set(persistedQueueRecords.values.flatMap { $0.prompts.compactMap { $0.imageAttachment?.id } })
            transientQueueImages = transientQueueImages.filter { kept.contains($0.key) }
        }
        if syncRemote {
            scheduleServerQueueSync(canonicalKey: key)
        }
        return true
    }

    func rebindPersistedQueue(draftID: AgentTask.ID, threadID: String, from previousThread: String? = nil) {
        guard let oldKey = QueuedPromptStore.canonicalKey(previousThread ?? draftID),
              let newKey = QueuedPromptStore.canonicalKey(threadID),
              oldKey != newKey else { return }
        // A prior bind may already have written the destination and retired
        // the old queue before the handoff record was committed.
        if previousThread != nil, persistedQueueRecords[newKey] != nil,
           persistedQueueRecords[oldKey]?.prompts.isEmpty != false { return }
        let oldRecord = persistedQueueRecords.removeValue(forKey: oldKey)
        if restoredUnpausedQueueKeys.remove(oldKey) != nil {
            restoredUnpausedQueueKeys.insert(newKey)
        }
        guard oldRecord != nil || !queuedPrompts[draftID, default: []].isEmpty else { return }
        let prompts = queuedPrompts[draftID] ?? oldRecord?.prompts ?? []
        let paused = !prompts.isEmpty && (pausedQueueTaskIDs.contains(draftID) || (oldRecord?.paused ?? false))
        let nowMs = Int64(Date().timeIntervalSince1970 * 1000)
        let previousMs = max(oldRecord?.updatedAtMs ?? 0, persistedQueueRecords[newKey]?.updatedAtMs ?? 0)
        persistedQueueRecords[newKey] = QueuedPromptStore.TaskQueue(
            prompts: prompts,
            paused: paused,
            updatedAtMs: max(nowMs, previousMs + 1)
        )
        if previousThread != nil, let oldRecord {
            // Superseded provider threads are still visible to workspace sync.
            // Retire their old queue before it can be downloaded a second time.
            persistedQueueRecords[oldKey] = .init(prompts: [], paused: false, updatedAtMs: max(nowMs, oldRecord.updatedAtMs + 1))
        }
        persistedQueueRecords = QueuedPromptStore.pruned(persistedQueueRecords)
        writePersistedQueueStore()
        if previousThread != nil { scheduleServerQueueSync(canonicalKey: oldKey) }
        scheduleServerQueueSync(canonicalKey: newKey)
    }

    private func rehydratePersistedQueues(preservingExisting: Bool) {
        for task in tasks {
            guard let key = QueuedPromptStore.canonicalKey(task.runtimeThreadID ?? task.id),
                  let record = persistedQueueRecords[key], !record.prompts.isEmpty else { continue }
            if preservingExisting && queuedPrompts[task.id]?.isEmpty == false { continue }
            queuedPrompts[task.id] = record.prompts
            // Restored queues start safely paused until startup either resumes the
            // task's interrupted turn or the user explicitly clicks Resume / Send.
            pausedQueueTaskIDs.insert(task.id)
        }
    }

    @discardableResult
    private func writePersistedQueueStore() -> Bool {
        guard let store = queuedPromptStore else { return true }
        do {
            guard queuedPromptStoreLoaded else { throw QueuedPromptStore.Failure.invalid }
            try store.save(persistedQueueRecords)
            queuedPromptPersistenceFailed = false
            return true
        } catch {
            queuedPromptPersistenceFailed = true
            Self.queueLog.error("chatQueueState operation=save result=failed")
            return false
        }
    }

    private func scheduleServerQueueSync(canonicalKey: String) {
        guard queueSyncTransport != nil, UUID(uuidString: canonicalKey) != nil else { return }
        let previous = queueSyncTasks[canonicalKey]
        queueSyncTasks[canonicalKey] = Task { @MainActor [weak self] in
            _ = await previous?.value
            guard let self, let transport = self.queueSyncTransport,
                  let latest = self.persistedQueueRecords[canonicalKey],
                  !latest.prompts.contains(where: { $0.status == .sending }) else { return }
            do {
                try await transport.syncQueue(
                    chatID: canonicalKey,
                    queue: latest.forWorkspaceSync,
                    clientID: self.agentSyncTransport?.clientID
                )
            } catch is CancellationError {
                return
            } catch WorkspaceQueueSyncError.signedOut, WorkspaceQueueSyncError.sessionExpired {
                return
            } catch {
                Self.queueLog.error("chatQueueState operation=remoteSync result=failed")
            }
        }
    }

    func syncQueuesWithServer() async {
        guard let transport = queueSyncTransport, !isShuttingDown else { return }
        let remote: [String: QueuedPromptStore.TaskQueue]
        do {
            remote = try await transport.fetchQueues()
        } catch is CancellationError {
            return
        } catch WorkspaceQueueSyncError.signedOut, WorkspaceQueueSyncError.sessionExpired {
            return
        } catch {
            Self.queueLog.error("chatQueueState operation=remoteFetch result=failed")
            return
        }
        guard !Task.isCancelled, !isShuttingDown else { return }

        var localChanged = false
        var keysToPush: [String] = []
        let recovered = QueuedPromptStore.normalizeForRecovery(remote).records
        for (remoteKey, remoteQueue) in recovered {
            let matchedIdx = findLocalTask(agentID: nil, chatID: remoteKey, aliasID: remoteKey)
            let matchingTask = matchedIdx.map { tasks[$0] }
                ?? tasks.first { QueuedPromptStore.canonicalKey($0.runtimeThreadID ?? $0.id) == remoteKey }
            let key = matchingTask.flatMap { QueuedPromptStore.canonicalKey($0.runtimeThreadID ?? $0.id) } ?? remoteKey
            let localRecord = persistedQueueRecords[key]
            // Remote clients have only a text-only projection. Do not
            // replace the authoritative local queue while it owns an attachment.
            if localRecord?.prompts.contains(where: { $0.imageAttachment != nil }) == true
                || localRecord?.needsTurnReview == true { continue }
            let localUpdated = localRecord?.updatedAtMs ?? 0
            if remoteQueue.updatedAtMs > localUpdated {
                if let matchingTask,
                   dispatchingQueueTaskIDs.contains(matchingTask.id) || steeringTaskIDs.contains(matchingTask.id)
                    || queueRecoveryPhase(for: matchingTask.id) != nil {
                    continue
                }
                let hasUncertain = remoteQueue.prompts.contains { $0.status == .failed || $0.deliveryUncertain == true }
                let taskIsBusy = matchingTask.map { isBusy(taskID: $0.id) } ?? false
                let effectivePaused = !remoteQueue.prompts.isEmpty && (remoteQueue.paused || hasUncertain || !taskIsBusy)
                let syncedRecord = QueuedPromptStore.TaskQueue(
                    prompts: remoteQueue.prompts,
                    paused: effectivePaused,
                    updatedAtMs: remoteQueue.updatedAtMs
                )
                persistedQueueRecords[key] = syncedRecord
                localChanged = true
                if let matchingTask {
                    if syncedRecord.prompts.isEmpty {
                        queuedPrompts.removeValue(forKey: matchingTask.id)
                        pausedQueueTaskIDs.remove(matchingTask.id)
                    } else {
                        queuedPrompts[matchingTask.id] = syncedRecord.prompts
                        if effectivePaused {
                            pausedQueueTaskIDs.insert(matchingTask.id)
                        } else {
                            pausedQueueTaskIDs.remove(matchingTask.id)
                        }
                    }
                }
            } else if let matchingTask,
                      queuedPrompts[matchingTask.id, default: []].isEmpty,
                      let localRecord, !localRecord.prompts.isEmpty {
                queuedPrompts[matchingTask.id] = localRecord.prompts
                if localRecord.paused || !isBusy(taskID: matchingTask.id) {
                    pausedQueueTaskIDs.insert(matchingTask.id)
                }
            } else if let localRecord, localRecord.updatedAtMs > remoteQueue.updatedAtMs {
                keysToPush.append(key)
            }
        }
        for (key, localRecord) in persistedQueueRecords where recovered[key] == nil {
            if !localRecord.prompts.isEmpty || localRecord.updatedAtMs > 0 {
                keysToPush.append(key)
            }
        }
        if localChanged {
            persistedQueueRecords = QueuedPromptStore.pruned(persistedQueueRecords)
            writePersistedQueueStore()
        }
        for key in keysToPush {
            scheduleServerQueueSync(canonicalKey: key)
        }
    }

    func applyRemoteQueueUpdate(
        taskID: AgentTask.ID?,
        queueKey: String,
        paused remotePaused: Bool,
        updatedAtMs: Int64,
        items: [RemoteSyncedQueueItem]
    ) {
        guard !isShuttingDown else { return }
        let canonicalRemoteKey = QueuedPromptStore.canonicalKey(queueKey)
        let matchedTask = taskID.flatMap { id in tasks.first(where: { $0.id == id }) }
            ?? canonicalRemoteKey.flatMap { remoteKey in
                tasks.first(where: { QueuedPromptStore.canonicalKey($0.runtimeThreadID ?? $0.id) == remoteKey })
            }
        guard let key = matchedTask.flatMap({ QueuedPromptStore.canonicalKey($0.runtimeThreadID ?? $0.id) })
            ?? canonicalRemoteKey else { return }

        let localRecord = persistedQueueRecords[key]
        // Remote clients have a text-only projection; do not clobber a local queue
        // that owns an image attachment or is awaiting restart turn review.
        if localRecord?.prompts.contains(where: { $0.imageAttachment != nil }) == true
            || localRecord?.needsTurnReview == true {
            return
        }
        if let matchedTask,
           dispatchingQueueTaskIDs.contains(matchedTask.id)
            || steeringTaskIDs.contains(matchedTask.id)
            || queueRecoveryPhase(for: matchedTask.id) != nil
            || queuedPrompts[matchedTask.id]?.contains(where: { $0.status == .sending || $0.status == .editing }) == true {
            return
        }
        let localUpdated = localRecord?.updatedAtMs ?? 0
        guard updatedAtMs > localUpdated else { return }

        var seenIDs = Set<String>()
        var prompts: [QueuedPrompt] = []
        prompts.reserveCapacity(min(items.count, QueuedPromptStore.maximumItemsPerTask))
        for item in items where prompts.count < QueuedPromptStore.maximumItemsPerTask {
            let trimmed = item.text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !item.id.isEmpty, item.id.utf8.count <= 128,
                  seenIDs.insert(item.id).inserted,
                  !trimmed.isEmpty, trimmed.utf8.count <= QueuedPromptStore.maximumPromptBytes else {
                continue
            }
            var prompt = QueuedPrompt(id: item.id, text: trimmed, model: item.model)
            prompt.status = item.status == "failed" ? .failed : .queued
            if let error = item.error, !error.isEmpty {
                if error.utf8.count <= QueuedPromptStore.maximumErrorBytes {
                    prompt.error = error
                } else {
                    var truncated = ""
                    var byteCount = 0
                    for scalar in error.unicodeScalars {
                        let scalarBytes = scalar.utf8.count
                        if byteCount + scalarBytes > QueuedPromptStore.maximumErrorBytes { break }
                        truncated.unicodeScalars.append(scalar)
                        byteCount += scalarBytes
                    }
                    prompt.error = truncated
                }
            }
            prompt.deliveryUncertain = item.deliveryUncertain == true ? true : (prompt.status == .failed ? false : nil)
            prompts.append(prompt)
        }

        let hasUncertain = prompts.contains { $0.status == .failed || $0.deliveryUncertain == true }
        let taskIsBusy = matchedTask.map { isBusy(taskID: $0.id) } ?? false
        // While Mac is actively running a turn, honor remote unpause so mobile-queued
        // follow-ups drain automatically once the turn completes. When idle, keep
        // non-empty remotely updated queues paused until explicitly started.
        let effectivePaused = !prompts.isEmpty && (remotePaused || hasUncertain || !taskIsBusy)

        persistedQueueRecords[key] = QueuedPromptStore.TaskQueue(
            prompts: prompts,
            paused: effectivePaused,
            updatedAtMs: updatedAtMs
        )
        if let matchedTask {
            if prompts.isEmpty {
                queuedPrompts.removeValue(forKey: matchedTask.id)
                pausedQueueTaskIDs.remove(matchedTask.id)
            } else {
                queuedPrompts[matchedTask.id] = prompts
                if effectivePaused {
                    pausedQueueTaskIDs.insert(matchedTask.id)
                } else {
                    pausedQueueTaskIDs.remove(matchedTask.id)
                }
            }
        }
        persistedQueueRecords = QueuedPromptStore.pruned(persistedQueueRecords)
        writePersistedQueueStore()
    }

    func startRemoteQueueSync() {
        guard queueSyncTransport != nil else { return }
        startupQueueSyncTask?.cancel()
        startupQueueSyncTask = Task { @MainActor [weak self] in
            await self?.syncQueuesWithServer()
        }
    }
}
