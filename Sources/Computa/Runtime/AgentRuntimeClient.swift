import Foundation
import ImageIO

/// Pixels supplied by the human, never a path or a remote URL supplied by a web page.
struct ChatInputImage: Sendable {
    static let maximumBytes = 8 * 1024 * 1024
    let mimeType: String
    let data: Data
    var dataURL: String { "data:" + mimeType + ";base64," + data.base64EncodedString() }
    var codexInput: [String: String] { ["type": "image", "url": dataURL] }
    var acpInput: [String: String] { ["type": "image", "mimeType": mimeType, "data": data.base64EncodedString()] }

    init?(dataURL: String) {
        guard dataURL.utf8.count <= Self.maximumBytes * 4 / 3 + 32,
              let mime = ["image/png", "image/jpeg"].first(where: { dataURL.hasPrefix("data:" + $0 + ";base64,") }),
              let comma = dataURL.firstIndex(of: ","),
              let bytes = Data(base64Encoded: String(dataURL[dataURL.index(after: comma)...])) else { return nil }
        self.init(mime: mime, bytes: bytes)
    }

    init?(mime: String, bytes: Data) {
        guard ["image/png", "image/jpeg"].contains(mime), !bytes.isEmpty, bytes.count <= Self.maximumBytes,
              let source = CGImageSourceCreateWithData(bytes as CFData, nil),
              CGImageSourceGetType(source) as String? == (mime == "image/png" ? "public.png" : "public.jpeg"),
              CGImageSourceGetStatus(source) == .statusComplete,
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? Int,
              let height = properties[kCGImagePropertyPixelHeight] as? Int,
              (1...16384).contains(width), (1...16384).contains(height), width * height <= 32_000_000 else { return nil }
        mimeType = mime
        data = bytes
    }
}

struct SavedChatSummary: Codable, Equatable, Sendable {
    var id: String
    let title: String
    let workspace: String
    let updatedAt: TimeInterval
}

struct WorkspaceHistory: Sendable {
    var tasks: [AgentTask]
    var savedChats: [SavedChatSummary] = []
}

/// The UI's only knowledge of an agent backend. A future app-server adapter can
/// translate thread and item notifications into these domain events without
/// leaking JSON-RPC details into SwiftUI views.
protocol AgentRuntimeClient: Sendable {
    var providerName: String { get }
    var firstMessageStore: FirstMessageStore? { get }
    var restartStore: AgentRestartStore? { get }

    func providerCLIModels(_ provider: ProviderCLI) async throws -> [LocalModelOption]
    func installedCLIModels() async throws -> [LocalModelOption]
    func readCodexCLIUsage() async -> CodexCLIUsage.Report
    func loadTasks() async throws -> [AgentTask]
    func loadWorkspaceHistory(including threadIDs: Set<String>, excluding deletedIDs: Set<String>) async throws -> WorkspaceHistory
    func loadWorkspaceHistory(including threadIDs: Set<String>, excluding deletedIDs: Set<String>, eagerFirstPage: Bool) async throws -> WorkspaceHistory
    func readSavedChat(_ id: String) async throws -> AgentTask
    func events() -> AsyncStream<AgentRuntimeEvent>
    func submit(prompt: String, toTaskID taskID: AgentTask.ID, modelID: String) async throws
    func submit(prompt: String, toTaskID taskID: AgentTask.ID, modelID: String, accessMode: AccessMode) async throws
    func submit(prompt: String, toTaskID taskID: AgentTask.ID, modelID: String, accessMode: AccessMode, thinkingEffort: String?) async throws
    func submit(prompt: String, image: ChatInputImage?, toTaskID taskID: AgentTask.ID, modelID: String, accessMode: AccessMode, thinkingEffort: String?) async throws
    func configureWorkspace(path: String, forTaskID taskID: AgentTask.ID) async throws
    func steer(prompt: String, toTaskID taskID: AgentTask.ID) async throws
    func steer(prompt: String, image: ChatInputImage, toTaskID taskID: AgentTask.ID, modelID: String) async throws
    func compact(taskID: AgentTask.ID) async throws
    func interrupt(taskID: AgentTask.ID) async throws
    func deleteTask(id: AgentTask.ID, preserveInFlightTurn: Bool) async
    func retryWebsiteSessionCleanup(taskID: AgentTask.ID) async -> WebsiteSessionCleanupReceipt
    func resolveApproval(requestID: String, approved: Bool) async throws
    func configureEmbeddedWebModelTransport(_ transport: any WebModelTransport) async
    func configureEmbeddedBrowserTools(_ controller: EmbeddedBrowserToolController) async
    func configureWorkspaceBrowserTools(_ controller: WorkspaceBrowserToolController) async
    func configureAgentManagementTools(_ controller: AgentManagementToolController) async
    func configureAPIProviders(_ providers: [APIProviderDefinition],
                               credentialMutation: @escaping @Sendable () throws -> Void) async throws
    func shutdown() async -> RuntimeShutdownReport
}

/// An empty issue list means the runtime observed its owned cleanup complete.
struct RuntimeShutdownReport: Equatable, Sendable {
    let issues: [String]
    var interruptedTurns: [AgentRestartStore.Turn] = []
    var succeeded: Bool { issues.isEmpty }
}

extension AgentRuntimeClient {
    func submit(prompt: String, image: ChatInputImage?, toTaskID taskID: AgentTask.ID, modelID: String, accessMode: AccessMode, thinkingEffort: String?) async throws {
        guard image == nil else { throw AgentRuntimeCapabilityError.imageUnsupported }
        try await submit(prompt: prompt, toTaskID: taskID, modelID: modelID, accessMode: accessMode, thinkingEffort: thinkingEffort)
    }
    var firstMessageStore: FirstMessageStore? { nil }
    var restartStore: AgentRestartStore? { nil }
    func loadWorkspaceHistory(including threadIDs: Set<String>, excluding deletedIDs: Set<String>) async throws -> WorkspaceHistory {
        try await WorkspaceHistory(tasks: loadTasks())
    }
    func loadWorkspaceHistory(including threadIDs: Set<String>, excluding deletedIDs: Set<String>, eagerFirstPage: Bool) async throws -> WorkspaceHistory {
        try await loadWorkspaceHistory(including: threadIDs, excluding: deletedIDs)
    }
    func readSavedChat(_ id: String) async throws -> AgentTask { throw CocoaError(.fileNoSuchFile) }
    func providerCLIModels(_ provider: ProviderCLI) async throws -> [LocalModelOption] { throw AgentCLIError.unavailable("CLI catalog unavailable.") }
    func installedCLIModels() async throws -> [LocalModelOption] { throw InstalledCodexCLI.Failure.missing }
    func readCodexCLIUsage() async -> CodexCLIUsage.Report { .init() }
    func submit(prompt: String, toTaskID taskID: AgentTask.ID, modelID: String, accessMode: AccessMode, thinkingEffort: String?) async throws {
        guard thinkingEffort == nil else { throw AgentRuntimeCapabilityError.thinkingEffortUnsupported }
        try await submit(prompt: prompt, toTaskID: taskID, modelID: modelID, accessMode: accessMode)
    }
    /// Older adapters may keep their restricted submission path. They cannot
    /// silently claim Full access without implementing its execution policy.
    func submit(prompt: String, toTaskID taskID: AgentTask.ID, modelID: String, accessMode: AccessMode) async throws {
        guard accessMode == .askEveryTime else { throw AgentRuntimeCapabilityError.accessModeUnsupported }
        try await submit(prompt: prompt, toTaskID: taskID, modelID: modelID)
    }
    func retryWebsiteSessionCleanup(taskID: AgentTask.ID) async -> WebsiteSessionCleanupReceipt {
        WebsiteSessionCleanupReceipt(taskID: taskID, runtimeGeneration: UUID(), outcome: .unconfirmed,
            reason: .unsupportedRuntime, trigger: .manual)
    }
    func configureWorkspace(path: String, forTaskID taskID: AgentTask.ID) async throws {
        throw AgentRuntimeCapabilityError.workspaceSelectionUnsupported
    }
    /// Steering must be explicitly implemented by an adapter. Falling back to
    /// submit or interrupt would silently change the meaning of the user's input.
    func steer(prompt: String, toTaskID taskID: AgentTask.ID) async throws {
        throw AgentRuntimeCapabilityError.steeringUnsupported
    }

    func steer(prompt: String, image: ChatInputImage, toTaskID taskID: AgentTask.ID, modelID: String) async throws {
        throw AgentRuntimeCapabilityError.imageUnsupported
    }

    func compact(taskID: AgentTask.ID) async throws {
        throw AgentRuntimeCapabilityError.compactionUnsupported
    }

    func deleteTask(id _: AgentTask.ID, preserveInFlightTurn _: Bool) async {}

    func configureEmbeddedWebModelTransport(_ transport: any WebModelTransport) async {}
    func configureEmbeddedBrowserTools(_ controller: EmbeddedBrowserToolController) async {}
    func configureWorkspaceBrowserTools(_ controller: WorkspaceBrowserToolController) async {}
    func configureAgentManagementTools(_ controller: AgentManagementToolController) async {}

    func configureAPIProviders(_ providers: [APIProviderDefinition]) async throws {
        try await configureAPIProviders(providers, credentialMutation: {})
    }

    func configureAPIProviders(_ providers: [APIProviderDefinition],
                               credentialMutation: @escaping @Sendable () throws -> Void) async throws {
        guard providers.isEmpty else { throw AgentRuntimeCapabilityError.apiProvidersUnsupported }
        try credentialMutation()
    }

    /// Resource-free adapters can keep the default; the production runtime
    /// explicitly implements shutdown for its owned processes and capabilities.
    func shutdown() async -> RuntimeShutdownReport {
        RuntimeShutdownReport(issues: [])
    }
}

enum AgentRuntimeCapabilityError: LocalizedError, Equatable {
    case imageUnsupported
    case steeringUnsupported
    case compactionUnsupported
    case workspaceSelectionUnsupported
    case thinkingEffortUnsupported
    case accessModeUnsupported
    case apiProvidersUnsupported

    var errorDescription: String? {
        switch self {
        case .steeringUnsupported:
            "This runtime does not support steering an active turn. Your message was not sent."
        case .imageUnsupported:
            "This model connection does not accept image attachments. Choose an image-capable model. Nothing was sent."
        case .compactionUnsupported:
            "This runtime does not support context compaction."
        case .workspaceSelectionUnsupported:
            "This runtime does not support choosing a project folder."
        case .thinkingEffortUnsupported:
            "This thinking effort is unavailable for the selected model. Choose an available effort before sending."
        case .accessModeUnsupported:
            "This runtime does not support Full access. Your message was not sent."
        case .apiProvidersUnsupported:
            "This runtime does not support API providers."
        }
    }
}

enum AgentRuntimeEvent: Sendable {
    case websiteSessionCleanupUpdated(WebsiteSessionCleanupReceipt)
    case tasksSnapshot([AgentTask])
    case taskUpserted(AgentTask)
    case taskThreadBound(taskID: AgentTask.ID, threadID: String)
    case taskArtifactDirectoryBound(taskID: AgentTask.ID, directory: String)
    /// A newly observed successful user turn, never a restored history status.
    case taskCompletionObserved(taskID: AgentTask.ID, threadID: String, turnID: String)
    case timelineEntryAppended(taskID: AgentTask.ID, entry: TimelineEntry)
    case turnDiffUpdated(taskID: AgentTask.ID, turnID: String, diff: String)
    case assistantMessageDelta(taskID: AgentTask.ID, itemID: String, delta: String)
    case assistantMessagePhaseUpdated(taskID: AgentTask.ID, itemID: String, phase: String)
    case assistantMessagesDiscarded(taskID: AgentTask.ID)
    case reasoningMessageUpdated(taskID: AgentTask.ID, itemID: String, text: String)
    case reasoningMessagesDiscarded(taskID: AgentTask.ID)
    case taskStatusChanged(taskID: AgentTask.ID, status: TaskStatus)
    case contextUsageUpdated(taskID: AgentTask.ID, usage: RuntimeContextUsage?)
    case codexCLIUsageUpdated(CodexCLIUsage.Report)
    case contextCompactionChanged(taskID: AgentTask.ID, state: RuntimeCompactionState)
    case approvalRequested(ActionApprovalRequest)
    case approvalResolved(requestID: String)
    case connectionChanged(RuntimeConnectionState)
}

extension AgentRuntimeEvent {
    var workspaceTaskID: String? {
        switch self {
        case .websiteSessionCleanupUpdated(let receipt): receipt.taskID
        case .taskUpserted(let task): task.id
        case .taskThreadBound(let id, _), .taskArtifactDirectoryBound(let id, _), .taskCompletionObserved(let id, _, _),
             .timelineEntryAppended(let id, _), .turnDiffUpdated(let id, _, _),
             .assistantMessageDelta(let id, _, _), .assistantMessagePhaseUpdated(let id, _, _),
             .assistantMessagesDiscarded(let id), .reasoningMessageUpdated(let id, _, _),
             .reasoningMessagesDiscarded(let id), .taskStatusChanged(let id, _),
             .contextUsageUpdated(let id, _), .contextCompactionChanged(let id, _): id
        case .approvalRequested(let request): request.taskID
        case .tasksSnapshot, .codexCLIUsageUpdated, .approvalResolved, .connectionChanged: nil
        }
    }

    func remappingTaskID(_ transform: (String) -> String) -> AgentRuntimeEvent {
        switch self {
        case .websiteSessionCleanupUpdated, .tasksSnapshot, .codexCLIUsageUpdated,
             .approvalResolved, .connectionChanged:
            return self
        case .taskUpserted(let task):
            return .taskUpserted(task.withID(transform(task.id)))
        case .taskThreadBound(let id, let threadID):
            return .taskThreadBound(taskID: transform(id), threadID: threadID)
        case .taskArtifactDirectoryBound(let id, let directory):
            return .taskArtifactDirectoryBound(taskID: transform(id), directory: directory)
        case .taskCompletionObserved(let id, let threadID, let turnID):
            return .taskCompletionObserved(taskID: transform(id), threadID: threadID, turnID: turnID)
        case .timelineEntryAppended(let id, let entry):
            return .timelineEntryAppended(taskID: transform(id), entry: entry)
        case .turnDiffUpdated(let id, let turnID, let diff):
            return .turnDiffUpdated(taskID: transform(id), turnID: turnID, diff: diff)
        case .assistantMessageDelta(let id, let itemID, let delta):
            return .assistantMessageDelta(taskID: transform(id), itemID: itemID, delta: delta)
        case .assistantMessagePhaseUpdated(let id, let itemID, let phase):
            return .assistantMessagePhaseUpdated(taskID: transform(id), itemID: itemID, phase: phase)
        case .assistantMessagesDiscarded(let id):
            return .assistantMessagesDiscarded(taskID: transform(id))
        case .reasoningMessageUpdated(let id, let itemID, let text):
            return .reasoningMessageUpdated(taskID: transform(id), itemID: itemID, text: text)
        case .reasoningMessagesDiscarded(let id):
            return .reasoningMessagesDiscarded(taskID: transform(id))
        case .taskStatusChanged(let id, let status):
            return .taskStatusChanged(taskID: transform(id), status: status)
        case .contextUsageUpdated(let id, let usage):
            return .contextUsageUpdated(taskID: transform(id), usage: usage)
        case .contextCompactionChanged(let id, let state):
            return .contextCompactionChanged(taskID: transform(id), state: state)
        case .approvalRequested(let request):
            guard let taskID = request.taskID else { return self }
            let mapped = transform(taskID)
            guard mapped != taskID else { return self }
            return .approvalRequested(ActionApprovalRequest(
                id: request.id,
                taskID: mapped,
                kind: request.kind,
                title: request.title,
                summary: request.summary,
                details: request.details
            ))
        }
    }
}

enum RuntimeConnectionState: Equatable, Sendable {
    case disconnected
    case connecting
    case connected(provider: String)
    case failed(message: String)

    var label: String {
        switch self {
        case .disconnected:
            "Runtime disconnected"
        case .connecting:
            "Connecting to runtime"
        case .connected(let provider):
            "Connected to \(provider)"
        case .failed:
            "Runtime connection failed"
        }
    }
}
