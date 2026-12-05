import Foundation

/// Routes each chat to one app-server process for the lifetime of its thread.
actor SelectableCodexRuntime: AgentRuntimeClient {
    nonisolated let firstMessageStore: FirstMessageStore?
    nonisolated let restartStore: AgentRestartStore?
    nonisolated let providerName: String
    private let bundled: CodexAppServerRuntime
    private let cli: CodexAppServerRuntime
    private let providerChats: ProviderCLIChats
    private var providerOwners: [String: ProviderCLI] = [:]
    private let cliThreads: InstalledCodexCLI.Threads
    private var owners: [String: Bool] = [:]
    private var submitting = Set<String>()
    private var cliApprovals = Set<String>()
    private var listeners: [Task<Void, Never>] = []
    private let channel = AsyncStream<AgentRuntimeEvent>.makeStream()

    init(configuration: CodexAppServerRuntime.Configuration = .localQwen,
         providerCLISearchDirectories: [String] = ProviderCLI.directories()) {
        firstMessageStore = FirstMessageStore(directory: URL(fileURLWithPath: configuration.codexHomePath)
            .appendingPathComponent("FirstMessages-v1", isDirectory: true))
        restartStore = AgentRestartStore(directory: URL(fileURLWithPath: configuration.codexHomePath)
            .appendingPathComponent("InterruptedAgents-v1", isDirectory: true))
        let events = channel.continuation
        providerChats = ProviderCLIChats(root: URL(fileURLWithPath: configuration.codexHomePath)
            .appendingPathComponent("ProviderCLIChats", isDirectory: true), searchDirectories: providerCLISearchDirectories,
            restartStore: restartStore) { events.yield($0) }
        var hosted = configuration
        hosted.crashRestartStore = restartStore
        bundled = CodexAppServerRuntime(configuration: hosted)
        providerName = bundled.providerName
        var native = configuration
        native.crashRestartStore = restartStore
        #if DEBUG
        // As in production, installed CLI and bundled engine must own distinct
        // inference servers and their respective tool-ownership callbacks.
        native.apiModelServerForTesting = nil
        // Two processes cannot append independent wire sequences to the same test trace.
        native.protocolTracePath = configuration.protocolTracePath.map { $0 + ".installed-cli" }
        #endif
        native.executable = .installedCLI()
        native.installedCLIProfile = configuration.installedCLIProfile ?? InstalledCodexCLI.privateProfile(appHome: configuration.codexHomePath)
        native.backend = .external
        native.modelProvider = "openai"
        native.model = ""
        native.codexHomePath = URL(fileURLWithPath: configuration.codexHomePath)
            .appendingPathComponent("InstalledCLI", isDirectory: true).path
        cliThreads = .init(home: native.codexHomePath)
        cli = CodexAppServerRuntime(configuration: native)
    }

    nonisolated func events() -> AsyncStream<AgentRuntimeEvent> { channel.stream }

    private func listen() {
        guard listeners.isEmpty else { return }
        for (runtime, isCLI) in [(bundled, false), (cli, true)] {
            listeners.append(Task { [weak self] in
                for await event in runtime.events() {
                    guard !Task.isCancelled, let self else { return }
                    await self.forward(event, fromCLI: isCLI)
                }
            })
        }
    }

    private func forward(_ event: AgentRuntimeEvent, fromCLI: Bool) {
        switch event {
        case .connectionChanged where fromCLI: return
        case .codexCLIUsageUpdated where !fromCLI: return
        case .approvalRequested(let request) where fromCLI: cliApprovals.insert(request.id)
        case .approvalResolved(let id) where fromCLI: cliApprovals.remove(id)
        default: break
        }
        channel.continuation.yield(event)
    }

    func loadTasks() async throws -> [AgentTask] { try await loadWorkspaceHistory(including: [], excluding: [], eagerFirstPage: true).tasks }

    func loadWorkspaceHistory(including openThreadIDs: Set<String>, excluding deletedIDs: Set<String>) async throws -> WorkspaceHistory {
        try await loadWorkspaceHistory(including: openThreadIDs, excluding: deletedIDs, eagerFirstPage: true)
    }

    func loadWorkspaceHistory(including openThreadIDs: Set<String>, excluding deletedIDs: Set<String>, eagerFirstPage: Bool) async throws -> WorkspaceHistory {
        listen()
        let external = try await providerChats.load()
        for chat in external { providerOwners[chat.id] = ProviderCLI(modelID: chat.model) }
        let deletedKeys = Set(deletedIDs.map { $0.lowercased() })
        let saved = try cliThreads.entries().filter { !deletedKeys.contains($0.key.lowercased()) }
        let savedKeys = Set(saved.keys.map { $0.lowercased() })
        let externalKeys = Set(external.map { $0.id.lowercased() })
        let cliIDs = Set(openThreadIDs.filter { savedKeys.contains($0.lowercased()) })
        let bundledIDs = Set(openThreadIDs.filter {
            let key = $0.lowercased()
            return !savedKeys.contains(key) && !externalKeys.contains(key)
        })
        async let bundledHistory = bundled.loadWorkspaceHistory(
            including: bundledIDs, excluding: deletedIDs, eagerFirstPage: eagerFirstPage)
        async let cliHistory: WorkspaceHistory? = { [cli] in
            guard !saved.isEmpty else { return nil }
            do {
                return try await cli.loadWorkspaceHistory(
                    including: cliIDs, excluding: deletedIDs, eagerFirstPage: eagerFirstPage)
            } catch {
                return WorkspaceHistory(tasks: saved.map {
                    InstalledCodexCLI.unavailableTask(threadID: $0.key, modelID: $0.value, error: error)
                })
            }
        }()
        var history = try await bundledHistory
        for chat in history.tasks { owners[chat.id] = false }
        history.tasks += external
        if let native = await cliHistory {
            for chat in native.tasks { owners[chat.id] = true }
            history.tasks += native.tasks
            history.savedChats += native.savedChats
        }
        history.tasks.sort { $0.updatedAt > $1.updatedAt }
        history.savedChats.sort { $0.updatedAt > $1.updatedAt }
        return history
    }

    func readSavedChat(_ id: String) async throws -> AgentTask {
        if try cliThreads.model(threadID: id) != nil {
            let task = try await cli.readSavedChat(id)
            owners[task.id] = true
            return task
        }
        let task = try await bundled.readSavedChat(id)
        owners[task.id] = false
        return task
    }

    func providerCLIModels(_ provider: ProviderCLI) async throws -> [LocalModelOption] { try await providerChats.models(provider) }

    func installedCLIModels() async throws -> [LocalModelOption] { try await cli.installedCLIModels() }

    func readCodexCLIUsage() async -> CodexCLIUsage.Report {
        listen()
        return await cli.readCodexCLIUsage()
    }

    func submit(prompt: String, toTaskID taskID: String, modelID: String) async throws {
        try await submit(prompt: prompt, toTaskID: taskID, modelID: modelID, accessMode: .askEveryTime)
    }

    func submit(prompt: String, toTaskID taskID: String, modelID: String, accessMode: AccessMode) async throws {
        try await submit(prompt: prompt, toTaskID: taskID, modelID: modelID, accessMode: accessMode, thinkingEffort: nil)
    }

    func submit(prompt: String, toTaskID taskID: String, modelID: String, accessMode: AccessMode, thinkingEffort: String?) async throws {
        try await submit(prompt: prompt, image: nil, toTaskID: taskID, modelID: modelID, accessMode: accessMode, thinkingEffort: thinkingEffort)
    }

    func submit(prompt: String, image: ChatInputImage?, toTaskID taskID: String, modelID: String, accessMode: AccessMode, thinkingEffort: String?) async throws {
        if thinkingEffort != nil, InstalledCodexCLI.slug(modelID) == nil, ProviderCLI.slug(modelID) == nil {
            throw AgentRuntimeCapabilityError.thinkingEffortUnsupported
        }
        listen()
        if let provider = ProviderCLI(modelID: modelID) {
            guard owners[taskID] == nil, providerOwners[taskID].map({ $0 == provider }) != false else { throw InstalledCodexCLI.Failure.differentRuntime }
            guard submitting.insert(taskID).inserted else { throw InstalledCodexCLI.Failure.busy }
            defer { submitting.remove(taskID) }
            let previous = providerOwners[taskID]
            providerOwners[taskID] = provider
            do { try await providerChats.submit(prompt, image: image, id: taskID, provider: provider, modelID: modelID, thinkingEffort: thinkingEffort, accessMode: accessMode) }
            catch {
                providerOwners[taskID] = previous
                // ProviderCLIChats.submit only launches session/prompt asynchronously after all
                // setup succeeds, so any error thrown here occurred strictly before prompt dispatch.
                if error is CancellationError || error is AgentRuntimeCapabilityError
                    || error is InstalledCodexCLI.Failure || error is CodexAppServerRuntime.PromptNotDispatched {
                    throw error
                }
                throw CodexAppServerRuntime.PromptNotDispatched(preparationError: error)
            }
            return
        }
        guard providerOwners[taskID] == nil else { throw InstalledCodexCLI.Failure.differentRuntime }
        let isCLI = InstalledCodexCLI.slug(modelID) != nil
        if let existing = owners[taskID], existing != isCLI { throw InstalledCodexCLI.Failure.differentRuntime }
        guard submitting.insert(taskID).inserted else { throw InstalledCodexCLI.Failure.busy }
        defer { submitting.remove(taskID) }
        owners[taskID] = isCLI
        let target = runtime(for: taskID)
        do { try await target.submit(prompt: prompt, image: image, toTaskID: taskID, modelID: modelID, accessMode: accessMode, thinkingEffort: thinkingEffort) }
        catch {
            if !(await target.hasBoundThread(taskID: taskID)) { owners.removeValue(forKey: taskID) }
            throw error
        }
    }

    private func runtime(for id: String) -> CodexAppServerRuntime { owners[id] == true ? cli : bundled }
    func configureWorkspace(path: String, forTaskID id: String) async throws {
        await providerChats.setDirectory(path, for: id)
        if providerOwners[id] != nil { return }
        if owners[id] != nil {
            try await runtime(for: id).configureWorkspace(path: path, forTaskID: id)
        } else {
            try await bundled.configureWorkspace(path: path, forTaskID: id)
            try await cli.configureWorkspace(path: path, forTaskID: id)
        }
    }
    func steer(prompt: String, toTaskID id: String) async throws {
        guard providerOwners[id] == nil else { throw AgentRuntimeCapabilityError.steeringUnsupported }
        try await runtime(for: id).steer(prompt: prompt, toTaskID: id)
    }
    func steer(prompt: String, image: ChatInputImage, toTaskID id: String, modelID: String) async throws {
        guard providerOwners[id] == nil else { throw AgentRuntimeCapabilityError.steeringUnsupported }
        try await runtime(for: id).steer(prompt: prompt, image: image, toTaskID: id, modelID: modelID)
    }
    func compact(taskID: String) async throws {
        guard providerOwners[taskID] == nil else { throw AgentRuntimeCapabilityError.compactionUnsupported }
        try await runtime(for: taskID).compact(taskID: taskID)
    }
    func interrupt(taskID: String) async throws {
        if providerOwners[taskID] != nil { await providerChats.interrupt(taskID); return }
        try await runtime(for: taskID).interrupt(taskID: taskID)
    }
    func deleteTask(id: AgentTask.ID, preserveInFlightTurn: Bool) async {
        await providerChats.deleteTask(id, preserveInFlightTurn: preserveInFlightTurn)
        if !preserveInFlightTurn {
            providerOwners.removeValue(forKey: id)
            owners.removeValue(forKey: id)
        }
    }
    func retryWebsiteSessionCleanup(taskID: String) async -> WebsiteSessionCleanupReceipt {
        await runtime(for: taskID).retryWebsiteSessionCleanup(taskID: taskID)
    }
    func resolveApproval(requestID: String, approved: Bool) async throws {
        if requestID.hasPrefix("provider-cli/") { try await providerChats.approve(requestID, approved); return }
        try await (cliApprovals.contains(requestID) ? cli : bundled).resolveApproval(requestID: requestID, approved: approved)
    }
    func configureAPIProviders(_ providers: [APIProviderDefinition], credentialMutation: @escaping @Sendable () throws -> Void) async throws {
        try await bundled.configureAPIProviders(providers, credentialMutation: credentialMutation)
    }
    func configureEmbeddedWebModelTransport(_ transport: any WebModelTransport) async {
        await bundled.configureEmbeddedWebModelTransport(transport)
    }
    func configureEmbeddedBrowserTools(_ controller: EmbeddedBrowserToolController) async {
        await providerChats.configureEmbeddedBrowserTools(controller)
        await bundled.configureEmbeddedBrowserTools(controller)
        await cli.configureEmbeddedBrowserTools(controller)
    }
    func configureWorkspaceBrowserTools(_ controller: WorkspaceBrowserToolController) async {
        await providerChats.configureWorkspaceBrowserTools(controller)
        await bundled.configureWorkspaceBrowserTools(controller)
        await cli.configureWorkspaceBrowserTools(controller)
    }
    func configureAgentManagementTools(_ controller: AgentManagementToolController) async {
        await providerChats.configureAgentManagementTools(controller)
        await bundled.configureAgentManagementTools(controller)
        await cli.configureAgentManagementTools(controller)
    }
    func shutdown() async -> RuntimeShutdownReport {
        // Retire MCP callers before either app-server shuts down the shared browser.
        let providerReport = await providerChats.shutdownReport()
        async let mainReport = bundled.shutdown()
        async let cliReport = cli.shutdown()
        let reports = await [mainReport, cliReport]
        for listener in listeners { await listener.value }
        channel.continuation.finish()
        let all = reports + [providerReport]
        return RuntimeShutdownReport(issues: all.flatMap(\.issues), interruptedTurns: all.flatMap(\.interruptedTurns))
    }
}
