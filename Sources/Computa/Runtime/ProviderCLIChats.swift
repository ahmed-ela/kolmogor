import Foundation

/// ACP session identifiers belong to the agent. The transcript and the task ID belong to Kolmogor.
actor ProviderCLIChats {
    struct Record: Codable {
        var task: AgentTask
        var session: String
        var defaultThinkingEffort: String? = nil
        var appliedThinkingEffort: String? = nil
        var crashTools: [String: TimelineEntry]? = nil
        var replayPromptDigest: String? = nil
    }
    private struct CrashToolsSidecar: Codable {
        let turnID: String
        let tools: [String: TimelineEntry]
    }
    struct ToolFlags: Equatable {
        let browser: Bool
        let workspaceBrowser: Bool
        let agentManagement: Bool
        var any: Bool { browser || workspaceBrowser || agentManagement }
    }

    private struct WarmSession {
        let token: UUID
        let provider: ProviderCLI
        let directoryPath: String
        let session: String
        let connection: AgentCLIConnection
        let bridge: OpenCodeBrowserBridge?
        let canLoadSession: Bool
        let supportsImage: Bool
        let toolFlags: ToolFlags
        var sessionConfig: [String: Any]
        var configOptions: [[String: Any]]
        var appliedModelID: String
        var appliedThinkingEffort: String?
        var lastUsed: ContinuousClock.Instant
        var idleTimer: Task<Void, Never>?
    }

    struct Turn {
        var id = UUID().uuidString
        var connection: AgentCLIConnection?
        var connectionToken = UUID()
        var provider: ProviderCLI?
        var directoryPath: String?
        var session: String?
        var answer = ""
        var tools: [String: TimelineEntry] = [:]
        var item = UUID().uuidString
        var acceptingUpdates = false
        var canLoadSession = false
        var supportsImage = false
        var toolFlags = ToolFlags(browser: false, workspaceBrowser: false, agentManagement: false)
        var sessionConfig: [String: Any] = [:]
        var configOptions: [[String: Any]] = []
        var appliedModelID: String?
        var appliedThinkingEffort: String?
        var restartCancellation: AsyncStream<Void>.Continuation?
        var inFlightAtRestart: Set<String> = []
        var failedDuringRestartCancel = false
        var browserCalls = 0
        var ending = false
        var browser: OpenCodeBrowserBridge?
        var browserController: EmbeddedBrowserToolController?
        var crashReceipt: AgentRestartStore.Receipt?
        var checkpoint: AgentRestartStore.Inference?
        var replay: RecoveryReplay?
    }

    /// A successful loadSession must replay the same pending request and tool
    /// results before a crash continuation can be sent to this ACP session.
    struct RecoveryReplay {
        var user = "", collecting = false, uncertain = true, possibleAnswer = false
        var statuses: [String: String] = [:]
        mutating func observe(_ update: SIMDJSONScanner.ACPUpdateKind) {
            switch update {
            case .userMessageChunk(let text):
                if !collecting { user = ""; statuses = [:]; uncertain = false; possibleAnswer = false }
                collecting = true
                guard let text, text.utf8.count <= 262144 - user.utf8.count else { uncertain = true; return }
                user += text
                return
            case .ignorable:
                collecting = false
            case .agentMessageChunk, .agentMessageChunkNonText:
                collecting = false
                possibleAnswer = true
            case .toolCall(let isUpdate, let id, _, let status):
                collecting = false
                guard !id.isEmpty, id.utf8.count <= 512,
                      statuses[id] != nil || statuses.count < 512 else { uncertain = true; return }
                if !isUpdate, statuses[id] == nil { possibleAnswer = false }
                if let status { statuses[id] = status }
                else if statuses[id] == nil { statuses[id] = "unknown" }
            case .other:
                collecting = false
                uncertain = true
            }
        }
        mutating func observe(_ update: [String: Any]) {
            let kind = update["sessionUpdate"] as? String
            if kind == "user_message_chunk" {
                if !collecting { user = ""; statuses = [:]; uncertain = false; possibleAnswer = false }
                collecting = true
                guard let c = update["content"] as? [String: Any], c["type"] as? String == "text",
                      let text = c["text"] as? String, text.utf8.count <= 262144 - user.utf8.count else { uncertain = true; return }
                user += text; return
            }
            collecting = false
            switch kind {
            case "agent_thought_chunk", "plan", "current_mode_update", "available_commands_update", "config_option_update", "session_info_update", "usage_update": break
            case "agent_message_chunk": possibleAnswer = true
            case "tool_call", "tool_call_update":
                guard let id = update["toolCallId"] as? String, !id.isEmpty, id.utf8.count <= 512,
                      statuses[id] != nil || statuses.count < 512 else { uncertain = true; return }
                if kind == "tool_call", statuses[id] == nil { possibleAnswer = false }
                if let status = update["status"] as? String { statuses[id] = status }
                else if statuses[id] == nil { statuses[id] = "unknown" }
            default: uncertain = true
            }
        }
        func confirms(prompt: String, tools: [String: TimelineEntry], combinedDigest: String? = nil) -> Bool {
            !uncertain && !possibleAnswer && !user.isEmpty && (user == prompt || AgentRestartStore.digest(user) == combinedDigest)
                && Set(statuses.keys) == Set(tools.keys)
                && tools.allSatisfy { id, entry in
                    guard let event = entry.toolEvent else { return false }
                    switch event.status {
                    case .succeeded: return statuses[id] == "completed"
                    case .failed: return event.recordedSettledFailure == true && statuses[id] == "failed"
                    default: return false
                    }
                }
        }
    }
    struct Permission {
        let taskID: String
        let turnID: String
        let rpcID: Data
        let allow: String?
        let deny: String?
    }

    let root: URL
    private let restartStore: AgentRestartStore?
    private let searchDirectories: [String]
    private let warmIdleTimeout: Duration
    private let maxWarmSessions: Int
    private let publish: @Sendable (AgentRuntimeEvent) -> Void
    private var records: [String: Record] = [:]
    private var directories: [String: String] = [:]
    private var active: [String: Turn] = [:]
    private var warmSessions: [String: WarmSession] = [:]
    private var permissions: [String: Permission] = [:]
    private var discoveries: [UUID: AgentCLIConnection] = [:]
    private var browserController: EmbeddedBrowserToolController?
    private var workspaceBrowserController: WorkspaceBrowserToolController?
    private var agentManagementController: AgentManagementToolController?
    private struct BrowserPermission {
        let task: String
        let turn: String
        let decision: CheckedContinuation<Bool, Never>
    }
    private var browserPermissions: [String: BrowserPermission] = [:]
    private var deletedTaskIDs = Set<String>()
    private var shuttingDown = false

    func configureEmbeddedBrowserTools(_ controller: EmbeddedBrowserToolController) {
        browserController = controller
    }

    func configureWorkspaceBrowserTools(_ controller: WorkspaceBrowserToolController) {
        workspaceBrowserController = controller
    }

    func configureAgentManagementTools(_ controller: AgentManagementToolController) {
        agentManagementController = controller
    }

    init(root: URL, searchDirectories: [String] = ProviderCLI.directories(), restartStore: AgentRestartStore? = nil,
         warmIdleTimeout: Duration = .seconds(600), maxWarmSessions: Int = 3,
         publish: @escaping @Sendable (AgentRuntimeEvent) -> Void) {
        self.root = root
        self.restartStore = restartStore
        self.searchDirectories = searchDirectories
        self.warmIdleTimeout = warmIdleTimeout
        self.maxWarmSessions = max(0, maxWarmSessions)
        self.publish = publish
    }

    private func save(_ record: Record) throws {
        let fm = FileManager.default
        try fm.createDirectory(at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let url = root.appendingPathComponent(record.task.id + ".json")
        try JSONEncoder().encode(record).write(to: url, options: .atomic)
        records[record.task.id] = record
    }

    private func crashToolsSidecarURL(for id: String) -> URL? {
        guard UUID(uuidString: id) != nil else { return nil }
        return root.appendingPathComponent(id + ".crashtools.json")
    }

    private func saveCrashToolsSidecar(_ tools: [String: TimelineEntry], taskID id: String, turnID: String) throws {
        guard let url = crashToolsSidecarURL(for: id) else { return }
        let fm = FileManager.default
        try fm.createDirectory(at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let data = try JSONEncoder().encode(CrashToolsSidecar(turnID: turnID, tools: tools))
        try data.write(to: url, options: .atomic)
        records[id]?.crashTools = tools
    }

    private func removeCrashToolsSidecar(for id: String) {
        guard let url = crashToolsSidecarURL(for: id) else { return }
        try? FileManager.default.removeItem(at: url)
    }

    private func loadCrashToolsSidecar(for id: String, turnID: String) -> [String: TimelineEntry]? {
        guard let url = crashToolsSidecarURL(for: id),
              let data = try? Data(contentsOf: url),
              let sidecar = try? JSONDecoder().decode(CrashToolsSidecar.self, from: data),
              sidecar.turnID == turnID else { return nil }
        return sidecar.tools
    }

    private static func artifactDirectory(provider: ProviderCLI, session: String) -> String? {
        guard provider == .antigravity, UUID(uuidString: session) != nil,
              !session.contains("/"), !session.contains("\\"), !session.contains("..") else { return nil }
        return FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".gemini/antigravity-cli/brain/" + session, isDirectory: true).path
    }

    func load() throws -> [AgentTask] {
        if !FileManager.default.fileExists(atPath: root.path) { return [] }
        let orphaned = try restartStore?.pending() ?? []
        let files = try FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)
        for file in files where file.pathExtension == "json" && UUID(uuidString: file.deletingPathExtension().lastPathComponent) != nil {
            var row = try JSONDecoder().decode(Record.self, from: Data(contentsOf: file))
            guard row.task.id == file.deletingPathExtension().lastPathComponent,
                  let provider = ProviderCLI(modelID: row.task.model),
                  active[row.task.id] == nil else { continue }
            if row.task.artifactDirectory == nil {
                row.task.artifactDirectory = Self.artifactDirectory(provider: provider, session: row.session)
            }
            if row.task.status == .running || (row.task.status == .waiting && row.task.restartInterruptedTurnID == nil) {
                if row.task.status == .running, let turn = row.task.entries.last(where: { $0.kind == .user })?.turnID,
                   orphaned.contains(where: { $0.cliProcessGroup != nil && $0.threadID == row.task.runtimeThreadID
                       && $0.turnID == turn && $0.model == row.task.model }) {
                    row.task.status = .waiting
                    row.task.restartInterruptedTurnID = turn
                    row.task.restartRequiresReceipt = true
                    if let sidecarTools = loadCrashToolsSidecar(for: row.task.id, turnID: turn) {
                        row.crashTools = sidecarTools
                    }
                    row.task.entries += (row.crashTools ?? [:]).values.sorted { $0.timestamp < $1.timestamp }
                } else {
                    row.task.status = .failed
                    row.task.entries.append(.init(kind: .system, title: "CLI session interrupted",
                        body: "Kolmogor closed before the CLI confirmed this turn."))
                }
                // Never overwrite a record another process might still own.
                records[row.task.id] = row
            } else { records[row.task.id] = row }
        }
        return records.values.map(\.task)
    }

    func setDirectory(_ path: String, for id: String) { directories[id] = path }

    private func check(_ id: String, _ turnID: String) throws {
        guard !shuttingDown, active[id]?.id == turnID, active[id]?.ending == false else { throw AgentCLIError.cancelled }
    }

    private func checkActiveUpdates(_ id: String, _ turnID: String) throws {
        try Task.checkCancellation()
        try check(id, turnID)
        guard active[id]?.acceptingUpdates == true else { throw AgentCLIError.cancelled }
    }

    private func rpc(_ conn: AgentCLIConnection, _ method: String, _ params: [String: Any],
                     timeout: Duration? = .seconds(40)) async throws -> [String: Any] {
        let result = try await conn.request(method, params: JSONSerialization.data(withJSONObject: params), timeout: timeout)
        guard let object = try JSONSerialization.jsonObject(with: result) as? [String: Any] else {
            throw AgentCLIError.protocolError("Invalid CLI response to " + method)
        }
        return object
    }

    private func connection(_ provider: ProviderCLI, directory: URL, onClose: (@Sendable () -> Void)? = nil,
                            handler: @escaping AgentCLIConnection.MessageHandler) throws -> AgentCLIConnection {
        guard let executable = ProviderCLI.locate(provider.executable, directories: searchDirectories) else {
            let required = provider == .claude ? "Claude Code and its @agentclientprotocol/claude-agent-acp adapter" : provider.name
            throw AgentCLIError.installationRequired("Install " + required + " in Terminal, then return to Kolmogor.")
        }
        var environment = AgentRuntimeIsolation.environment(inheriting: ProcessInfo.processInfo.environment,
            userHomePath: FileManager.default.homeDirectoryForCurrentUser.path, codexHomePath: root.path)
        environment.removeValue(forKey: "CODEX_HOME")
        environment["PATH"] = searchDirectories.joined(separator: ":")
        if provider == .claude {
            // Claude Code uses the macOS short user name to locate its Keychain login.
            environment["USER"] = NSUserName()
            // Let @agentclientprotocol/claude-agent-acp run its own version-matched bundled
            // Claude Code binary rather than overriding it with a separately-installed `claude`
            // on PATH that can lag behind SDK stdin/MCP protocol requirements.
            environment.removeValue(forKey: "CLAUDE_CODE_EXECUTABLE")
        }
        return try AgentCLIConnection(executable: executable, arguments: provider.arguments, directory: directory,
                                      environment: environment, onClose: onClose, handler: handler)
    }

    private func initialize(_ conn: AgentCLIConnection) async throws -> [String: Any] {
        let result = try await rpc(conn, "initialize", ["protocolVersion": 1, "clientCapabilities": [String: Any](),
            "clientInfo": ["name": "computa", "version": Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "dev"]])
        guard result["protocolVersion"] as? Int == 1 else { throw AgentCLIError.protocolError("Unsupported CLI protocol version.") }
        return result
    }

    func models(_ provider: ProviderCLI) async throws -> [LocalModelOption] {
        guard !shuttingDown else { throw AgentCLIError.cancelled }
        let directory = root.appendingPathComponent("Discovery", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let conn = try connection(provider, directory: directory) { _ in }
        let discovery = UUID()
        discoveries[discovery] = conn
        defer { discoveries.removeValue(forKey: discovery) }
        do {
            _ = try await initialize(conn)
            if provider == .claude {
                // The ACP adapter can advertise models even when Claude Code
                // refuses every prompt. Trust only an explicit signed-out status;
                // older publisher CLIs without this command retain the ACP path.
                struct Status: Decodable { let loggedIn: Bool; let authMethod: String? }
                let signedOut = try? await CLIQuotaCommand.withOutput("claude", ["auth", "status", "--json"],
                    searchDirectories: searchDirectories) { bytes in
                    let status = try JSONDecoder().decode(Status.self, from: bytes)
                    return !status.loggedIn && status.authMethod == "none"
                }
                if signedOut == true {
                    throw AgentCLIError.signInRequired("Sign in to Claude Code, then check available models again.")
                }
                guard !shuttingDown, !Task.isCancelled else { throw AgentCLIError.cancelled }
            }
            let config = try await rpc(conn, "session/new", ["cwd": directory.path, "mcpServers": [Any]()])
            guard let session = config["sessionId"] as? String, !session.isEmpty else {
                throw AgentCLIError.protocolError("The provider did not confirm a CLI session.")
            }
            let catalog = AgentCLIModels(session: config)
            let initialOptions = config["configOptions"] as? [[String: Any]] ?? []
            let initialEffort = AgentCLIThinkingEffort(configOptions: initialOptions)
            var currentModel = catalog.currentValue
            var currentEffort = initialEffort
            var needsDefaultRestore = false
            var probing = catalog.configID != nil && (initialEffort != nil || [.antigravity, .claude].contains(provider))
            var seen = Set<String>()
            var options: [LocalModelOption] = []
            for row in catalog.entries {
                let id = provider.route + "/model/" + row.id
                guard ProviderCLI.slug(id) != nil, seen.insert(id).inserted else { continue }
                var effort: AgentCLIThinkingEffort?
                if probing, let key = catalog.configID {
                    if row.id == currentModel && !needsDefaultRestore {
                        effort = currentEffort
                    } else {
                        do {
                            if needsDefaultRestore, let initialModel = catalog.currentValue, row.id != initialModel {
                                let restored = try await rpc(conn, "session/set_config_option", [
                                    "sessionId": session, "configId": key, "value": initialModel,
                                ], timeout: .seconds(10))
                                if let controls = restored["configOptions"] as? [[String: Any]],
                                   controls.first(where: { $0["id"] as? String == key })?["currentValue"] as? String == initialModel {
                                    currentModel = initialModel
                                    currentEffort = AgentCLIThinkingEffort(configOptions: controls)
                                    needsDefaultRestore = false
                                }
                            }
                            let changed = try await rpc(conn, "session/set_config_option", [
                                "sessionId": session, "configId": key, "value": row.id,
                            ], timeout: .seconds(10))
                            if let controls = changed["configOptions"] as? [[String: Any]],
                               controls.first(where: { $0["id"] as? String == key })?["currentValue"] as? String == row.id {
                                let parsed = AgentCLIThinkingEffort(configOptions: controls)
                                currentModel = row.id
                                currentEffort = parsed
                                effort = parsed
                                if parsed == nil, initialEffort != nil { needsDefaultRestore = true }
                            }
                        } catch {
                            if shuttingDown || Task.isCancelled { throw error }
                            if case AgentCLIError.cancelled = error { probing = false }
                        }
                    }
                }
                options.append(LocalModelOption(
                    id: id, label: provider.name + " / " + row.label, detail: row.id, highMemory: false,
                    thinkingEfforts: effort?.values, defaultThinkingEffort: effort?.defaultValue
                ))
            }
            await conn.close()
            return options
        } catch { await conn.close(); throw error }
    }

    @discardableResult
    private func selectModel(_ modelID: String, session: String, config: [String: Any], connection conn: AgentCLIConnection) async throws -> [[String: Any]] {
        let initial = config["configOptions"] as? [[String: Any]] ?? []
        guard let slug = ProviderCLI.slug(modelID) else { return initial }
        let catalog = AgentCLIModels(session: config)
        guard catalog.entries.contains(where: { $0.id == slug }) else {
            throw AgentCLIError.unavailable("The CLI no longer lists this model. Refresh its models and choose again.")
        }
        if let key = catalog.configID {
            let changed = try await rpc(conn, "session/set_config_option", ["sessionId": session, "configId": key, "value": slug])
            let controls = changed["configOptions"] as? [[String: Any]]
            guard let controls, controls.first(where: { $0["id"] as? String == key })?["currentValue"] as? String == slug else {
                throw AgentCLIError.protocolError("The CLI did not confirm the selected model.")
            }
            return controls
        } else {
            _ = try await rpc(conn, "session/set_model", ["sessionId": session, "modelId": slug])
            return initial
        }
    }

    @discardableResult
    private func selectThinkingEffort(_ effort: String?, wasOverridden: Bool, defaultEffort: String?,
                                      session: String, configOptions: [[String: Any]], connection conn: AgentCLIConnection) async throws -> [[String: Any]] {
        let control = AgentCLIThinkingEffort(configOptions: configOptions)
        if let effort {
            guard let control, control.values.contains(effort) else {
                throw AgentRuntimeCapabilityError.thinkingEffortUnsupported
            }
            let changed = try await rpc(conn, "session/set_config_option", [
                "sessionId": session, "configId": control.configID, "value": effort,
            ])
            let controls = changed["configOptions"] as? [[String: Any]]
            guard let controls, controls.first(where: { $0["id"] as? String == control.configID })?["currentValue"] as? String == effort else {
                throw AgentCLIError.protocolError("The CLI did not confirm the selected thinking effort.")
            }
            return controls
        }
        guard wasOverridden, let control else { return configOptions }
        let target: String?
        if let sentinel = control.providerDefaultValue {
            target = control.currentValue != sentinel ? sentinel : nil
        } else if let fallback = defaultEffort, control.values.contains(fallback), control.currentValue != fallback {
            target = fallback
        } else {
            target = nil
        }
        guard let target else { return configOptions }
        let changed = try await rpc(conn, "session/set_config_option", [
            "sessionId": session, "configId": control.configID, "value": target,
        ])
        let controls = changed["configOptions"] as? [[String: Any]]
        guard let controls, controls.first(where: { $0["id"] as? String == control.configID })?["currentValue"] as? String == target else {
            throw AgentCLIError.protocolError("The CLI did not confirm the default thinking effort.")
        }
        return controls
    }

    private func makeBridgeCall(
        id: String,
        turnID: String,
        prompt: String,
        directory: URL,
        controller: EmbeddedBrowserToolController?,
        workspaceBrowser: WorkspaceBrowserToolController?,
        agentTools: AgentManagementToolController?
    ) -> OpenCodeBrowserBridge.Call {
        let scope = ComputerTaskScope(userPrompt: AgentRestartStore.originalRequest ?? prompt)
        return { [weak self] tool, input in
            guard let self else { throw AgentCLIError.cancelled }
            try await self.admitBridge(id, turn: turnID)
            if AgentManagementTools.names.contains(tool), let agentTools {
                try await self.checkActiveUpdates(id, turnID)
                let response = try await agentTools.execute(tool: tool, argumentsData: input, callingTaskID: id)
                try await self.checkActiveUpdates(id, turnID)
                return [response]
            }
            if WorkspaceBrowserTools.names.contains(tool), let workspaceBrowser {
                return try await self.workspaceBrowserCall(tool, input: input, task: id, turn: turnID, controller: workspaceBrowser, scope: scope)
            }
            guard let controller else { throw AgentCLIError.unavailable("Browser tools are unavailable.") }
            return try await self.browserCall(tool, input: input, task: id, turn: turnID, controller: controller, scope: scope, workspace: directory)
        }
    }

    private func takeWarmSession(for id: String) -> WarmSession? {
        guard let warm = warmSessions.removeValue(forKey: id) else { return nil }
        warm.idleTimer?.cancel()
        return warm
    }

    @discardableResult
    private func closeWarmSession(_ warm: WarmSession) async -> [String] {
        warm.idleTimer?.cancel()
        await warm.bridge?.close()
        return await warm.connection.close()
    }

    private func closeAllWarmSessions() async -> [String] {
        let entries = Array(warmSessions.values)
        warmSessions.removeAll()
        var issues: [String] = []
        for warm in entries {
            issues += await closeWarmSession(warm)
        }
        return issues
    }

    private func evictWarmIfMatching(id: String, token: UUID) async {
        guard warmSessions[id]?.token == token, let warm = takeWarmSession(for: id) else { return }
        await closeWarmSession(warm)
    }

    private func parkWarmSession(id: String, turn: Turn) async -> Bool {
        guard !shuttingDown, !deletedTaskIDs.contains(id), active[id] == nil,
              maxWarmSessions > 0, warmIdleTimeout > .zero,
              let conn = turn.connection, let provider = turn.provider,
              let directoryPath = turn.directoryPath, let session = turn.session,
              let appliedModelID = turn.appliedModelID else {
            return false
        }
        if await conn.isStopped { return false }
        await conn.setHandler { [weak conn] data in
            guard let conn,
                  let msg = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let rpcID = msg["id"] else { return }
            if let reply = try? JSONSerialization.data(withJSONObject: [
                "jsonrpc": "2.0", "id": rpcID,
                "error": ["code": -32601, "message": "Unsupported client operation"],
            ]) {
                try? await conn.send(reply)
            }
        }
        guard !shuttingDown, !deletedTaskIDs.contains(id), active[id] == nil, !(await conn.isStopped) else {
            return false
        }
        if let existing = takeWarmSession(for: id) {
            await closeWarmSession(existing)
        }
        guard !shuttingDown, !deletedTaskIDs.contains(id), active[id] == nil, !(await conn.isStopped) else {
            return false
        }
        let token = turn.connectionToken
        let timeout = warmIdleTimeout
        let timer = Task { [weak self] in
            do { try await Task.sleep(for: timeout) } catch { return }
            await self?.evictWarmIfMatching(id: id, token: token)
        }
        var config = turn.sessionConfig
        if !turn.configOptions.isEmpty {
            config["configOptions"] = turn.configOptions
        }
        warmSessions[id] = WarmSession(
            token: token,
            provider: provider,
            directoryPath: directoryPath,
            session: session,
            connection: conn,
            bridge: turn.browser,
            canLoadSession: turn.canLoadSession,
            supportsImage: turn.supportsImage,
            toolFlags: turn.toolFlags,
            sessionConfig: config,
            configOptions: turn.configOptions,
            appliedModelID: appliedModelID,
            appliedThinkingEffort: turn.appliedThinkingEffort,
            lastUsed: .now,
            idleTimer: timer
        )
        while warmSessions.count > maxWarmSessions {
            guard let oldest = warmSessions.filter({ $0.key != id }).min(by: { $0.value.lastUsed < $1.value.lastUsed })?.key,
                  let evicted = takeWarmSession(for: oldest) else { break }
            await closeWarmSession(evicted)
        }
        return true
    }

    private func isWarmFallbackError(_ error: Error, connectionStopped: Bool) -> Bool {
        if error is LoopbackHTTP.Failure || error is POSIXError { return true }
        if case AgentCLIError.protocolError = error, connectionStopped { return true }
        return false
    }

    private func launchTurn(
        prompt: String,
        image: ChatInputImage?,
        id: String,
        turnID: String,
        session: String,
        modelID: String,
        thinkingEffort: String?,
        observedDefault: String?,
        accessMode: AccessMode,
        directory: URL,
        saved: Record?,
        sessionConfig: [String: Any],
        configOptions: [[String: Any]],
        conn: AgentCLIConnection
    ) throws {
        var task = saved?.task ?? AgentTask(id: id, runtimeThreadID: id, title: String(prompt.prefix(72)),
            summary: prompt, status: .running, workspace: directory.path, model: modelID, entries: [])
        if let origin = RuntimeHandoffOrigin.submitting { task.handoffOrigin = origin }
        task.restartInterruptedTurnID = nil
        task.restartRequiresReceipt = nil
        task.model = modelID
        if let provider = ProviderCLI(modelID: modelID),
           let artifact = Self.artifactDirectory(provider: provider, session: session) {
            task.artifactDirectory = artifact
        }
        task.status = .running
        task.updatedAt = .now
        let savedImage = image.flatMap { try? ChatImageStore.shared.save($0) }
        let entryBody = (image == nil || savedImage != nil) ? prompt : prompt + "\n[Image]"
        task.entries.append(.init(
            kind: .user,
            title: "You",
            body: entryBody,
            turnID: turnID,
            images: savedImage.map { [$0] }
        ))
        removeCrashToolsSidecar(for: id)
        try save(Record(task: task, session: session, defaultThinkingEffort: observedDefault, appliedThinkingEffort: thinkingEffort,
            replayPromptDigest: AgentMemorySnapshot.turnContext.map { AgentRestartStore.digest(prompt + $0) }))
        active[id]?.session = session
        active[id]?.sessionConfig = sessionConfig
        active[id]?.configOptions = configOptions
        active[id]?.appliedModelID = modelID
        active[id]?.appliedThinkingEffort = thinkingEffort
        active[id]?.acceptingUpdates = true
        if image == nil, active[id]?.canLoadSession == true, restartStore != nil {
            active[id]?.crashReceipt = .init(threadID: id, turnID: turnID, model: modelID, accessMode: accessMode,
                requestDigest: AgentRestartStore.digest(AgentRestartStore.originalRequest ?? entryBody), cliProcessGroup: conn.processIdentifier)
            checkpointIfSettled(id)
        }
        publish(.taskThreadBound(taskID: id, threadID: id))
        if let artifact = task.artifactDirectory {
            publish(.taskArtifactDirectoryBound(taskID: id, directory: artifact))
        }
        publish(.taskStatusChanged(taskID: id, status: .running))
        Task { await self.run(prompt, image: image, id: id, turn: turnID, session: session, conn: conn) }
    }

    /// A fresh ACP session gets only the messages from the selected thread.
    /// Client capabilities and approval scope belong to this connection.
    /// Completed sessions remain warm briefly across turns while their loopback
    /// MCP listener stays closed between turns.
    func submit(_ prompt: String, image: ChatInputImage? = nil, id: String, provider: ProviderCLI, modelID: String, thinkingEffort: String? = nil,
                accessMode: AccessMode = .askEveryTime) async throws {
        guard UUID(uuidString: id) != nil, !shuttingDown else { throw AgentCLIError.cancelled }
        guard active[id] == nil else { throw InstalledCodexCLI.Failure.busy }
        deletedTaskIDs.remove(id)
        let saved = records[id]
        guard saved.map({ ProviderCLI(modelID: $0.task.model) == provider }) != false else { throw InstalledCodexCLI.Failure.differentRuntime }
        let directory: URL
        if let path = saved?.task.workspace ?? directories[id] {
            directory = URL(fileURLWithPath: path, isDirectory: true)
        } else {
            directory = root.appendingPathComponent("Workspaces/" + id, isDirectory: true)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        }
        let desiredTools = ToolFlags(
            browser: browserController != nil,
            workspaceBrowser: workspaceBrowserController != nil,
            agentManagement: agentManagementController != nil
        )
        let hasKolmogorTools = desiredTools.any
        var turn = Turn()
        let turnID = turn.id
        turn.provider = provider
        turn.directoryPath = directory.path
        turn.toolFlags = desiredTools
        active[id] = turn
        let warmCandidate = takeWarmSession(for: id)
        var activeConn: AgentCLIConnection?
        do {
            if let candidate = warmCandidate {
                let candidateStopped = await candidate.connection.isStopped
                let compatible = AgentRestartStore.recoveringExternalTurn == nil
                    && saved?.session == candidate.session
                    && candidate.provider == provider
                    && candidate.directoryPath == directory.path
                    && candidate.toolFlags == desiredTools
                    && (candidate.bridge != nil) == hasKolmogorTools
                    && (image == nil || candidate.supportsImage)
                    && !candidateStopped
                if !compatible {
                    await closeWarmSession(candidate)
                    try check(id, turnID)
                } else {
                    try check(id, turnID)
                    activeConn = candidate.connection
                    active[id]?.connection = candidate.connection
                    active[id]?.connectionToken = candidate.token
                    active[id]?.canLoadSession = candidate.canLoadSession
                    active[id]?.supportsImage = candidate.supportsImage
                    active[id]?.session = candidate.session
                    active[id]?.sessionConfig = candidate.sessionConfig
                    active[id]?.configOptions = candidate.configOptions
                    active[id]?.browser = candidate.bridge
                    active[id]?.browserController = browserController
                    do {
                        await candidate.connection.setHandler { [weak self] data in
                            await self?.receive(data, id: id, turn: turnID)
                        }
                        try check(id, turnID)
                        if let bridge = candidate.bridge {
                            let bridgeCall = makeBridgeCall(
                                id: id, turnID: turnID, prompt: prompt, directory: directory,
                                controller: browserController,
                                workspaceBrowser: workspaceBrowserController,
                                agentTools: agentManagementController
                            )
                            try await bridge.resume(call: bridgeCall)
                            try check(id, turnID)
                        }
                        var configOptions = candidate.configOptions
                        var sessionConfig = candidate.sessionConfig
                        let modelChanged = modelID != candidate.appliedModelID
                        let effortChanged = thinkingEffort != candidate.appliedThinkingEffort
                        if modelChanged {
                            configOptions = try await selectModel(modelID, session: candidate.session, config: sessionConfig, connection: candidate.connection)
                            if !configOptions.isEmpty { sessionConfig["configOptions"] = configOptions }
                            try check(id, turnID)
                        }
                        let observedDefault = saved?.defaultThinkingEffort ?? AgentCLIThinkingEffort(configOptions: configOptions)?.defaultValue
                        if modelChanged || effortChanged {
                            configOptions = try await selectThinkingEffort(
                                thinkingEffort,
                                wasOverridden: saved?.appliedThinkingEffort != nil,
                                defaultEffort: observedDefault,
                                session: candidate.session,
                                configOptions: configOptions,
                                connection: candidate.connection
                            )
                            if !configOptions.isEmpty { sessionConfig["configOptions"] = configOptions }
                            try check(id, turnID)
                        }
                        try launchTurn(
                            prompt: prompt, image: image, id: id, turnID: turnID,
                            session: candidate.session, modelID: modelID, thinkingEffort: thinkingEffort,
                            observedDefault: observedDefault, accessMode: accessMode, directory: directory,
                            saved: saved, sessionConfig: sessionConfig, configOptions: configOptions,
                            conn: candidate.connection
                        )
                        return
                    } catch {
                        let stillOwned = active[id]?.id == turnID && active[id]?.ending == false && !shuttingDown
                        let stopped = await candidate.connection.isStopped
                        if stillOwned, isWarmFallbackError(error, connectionStopped: stopped) {
                            active[id]?.connection = nil
                            active[id]?.browser = nil
                            active[id]?.browserController = nil
                            active[id]?.session = nil
                            active[id]?.sessionConfig = [:]
                            active[id]?.configOptions = []
                            activeConn = nil
                            await closeWarmSession(candidate)
                            try check(id, turnID)
                        } else {
                            throw error
                        }
                    }
                }
            }

            let connToken = UUID()
            let conn = try connection(provider, directory: directory, onClose: { [weak self] in
                Task { await self?.evictWarmIfMatching(id: id, token: connToken) }
            }) { [weak self] data in await self?.receive(data, id: id, turn: turnID) }
            activeConn = conn
            active[id]?.connection = conn
            active[id]?.connectionToken = connToken
            let initResult = try await initialize(conn)
            try check(id, turnID)
            let capabilities = initResult["agentCapabilities"] as? [String: Any]
            let canLoad = capabilities?["loadSession"] as? Bool == true
            let supportsImage = (capabilities?["promptCapabilities"] as? [String: Any])?["image"] as? Bool == true
            active[id]?.canLoadSession = canLoad
            active[id]?.supportsImage = supportsImage
            var params: [String: Any] = ["cwd": directory.path, "mcpServers": [Any]()]
            if image != nil && !supportsImage {
                throw AgentRuntimeCapabilityError.imageUnsupported
            }
            let supportsHTTPMCP = (capabilities?["mcpCapabilities"] as? [String: Any])?["http"] as? Bool == true
            if provider == .opencode, hasKolmogorTools, !supportsHTTPMCP {
                throw AgentCLIError.unavailable("Update OpenCode to a version with HTTP MCP support to use Kolmogor’s built-in tools.")
            }
            if hasKolmogorTools {
                let controller = browserController
                let workspaceBrowser = workspaceBrowserController
                let agentTools = agentManagementController
                let bridgeCall = makeBridgeCall(
                    id: id, turnID: turnID, prompt: prompt, directory: directory,
                    controller: controller, workspaceBrowser: workspaceBrowser, agentTools: agentTools
                )
                let bridge = OpenCodeBrowserBridge(
                    includeBrowserTools: controller != nil,
                    includeWorkspaceBrowserTools: workspaceBrowser != nil,
                    includeAgentManagementTools: agentTools != nil,
                    call: bridgeCall
                )
                active[id]?.browser = bridge
                active[id]?.browserController = controller
                let endpoint = try await bridge.start()
                try check(id, turnID)
                params["mcpServers"] = [supportsHTTPMCP ? endpoint.descriptor : endpoint.stdioDescriptor]
            }
            let session: String
            var config: [String: Any]
            if let saved {
                guard canLoad else {
                    throw AgentCLIError.unavailable(provider.name + " cannot resume this session. Start a new chat.")
                }
                params["sessionId"] = saved.session
                if let recovering = AgentRestartStore.recoveringExternalTurn {
                    guard saved.task.restartInterruptedTurnID == recovering else { throw AgentCLIError.cancelled }
                    active[id]?.session = saved.session
                    active[id]?.replay = RecoveryReplay()
                }
                config = try await rpc(conn, "session/load", params)
                if AgentRestartStore.recoveringExternalTurn != nil {
                    guard let wire = saved.task.entries.last(where: { $0.kind == .user })?.body,
                          active[id]?.replay?.confirms(prompt: wire, tools: saved.crashTools ?? [:], combinedDigest: saved.replayPromptDigest) == true else {
                        throw AgentCLIError.unavailable("The CLI did not confirm the interrupted request and its tool history. Nothing was resent; review the chat before continuing.")
                    }
                    active[id]?.replay = nil
                }
                session = saved.session
            } else {
                config = try await rpc(conn, "session/new", params)
                guard let newID = config["sessionId"] as? String, !newID.isEmpty else {
                    throw AgentCLIError.protocolError("CLI omitted its session identifier.")
                }
                session = newID
            }
            try check(id, turnID)
            var configOptions = try await selectModel(modelID, session: session, config: config, connection: conn)
            if !configOptions.isEmpty { config["configOptions"] = configOptions }
            try check(id, turnID)
            let observedDefault = saved?.defaultThinkingEffort ?? AgentCLIThinkingEffort(configOptions: configOptions)?.defaultValue
            configOptions = try await selectThinkingEffort(thinkingEffort, wasOverridden: saved?.appliedThinkingEffort != nil,
                defaultEffort: observedDefault, session: session, configOptions: configOptions, connection: conn)
            if !configOptions.isEmpty { config["configOptions"] = configOptions }
            try check(id, turnID)
            try launchTurn(
                prompt: prompt, image: image, id: id, turnID: turnID,
                session: session, modelID: modelID, thinkingEffort: thinkingEffort,
                observedDefault: observedDefault, accessMode: accessMode, directory: directory,
                saved: saved, sessionConfig: config, configOptions: configOptions,
                conn: conn
            )
        } catch {
            if let current = active[id], current.id == turnID, !current.ending {
                active[id]?.ending = true
                _ = await retireBrowser(current, task: id, suspendBridge: false)
                active.removeValue(forKey: id)
            }
            if let activeConn {
                await activeConn.close()
            }
            throw error
        }
    }

    private func run(_ prompt: String, image: ChatInputImage?, id: String, turn: String, session: String, conn: AgentCLIConnection) async {
        var keptWarm = false
        do {
            // Unlike setup RPCs, this reply spans the entire interactive turn, including
            // quiet builds and human approvals. Stop, shutdown, and EOF still end the wait.
            let memory = AgentMemorySnapshot.turnContext.map { [["type": "text", "text": $0]] } ?? []
            let blocks = [["type": "text", "text": prompt]] + (image.map { [$0.acpInput] } ?? []) + memory
            let response = try await rpc(conn, "session/prompt", ["sessionId": session, "prompt": blocks], timeout: nil)
            guard let owner = active[id], owner.id == turn, !owner.ending else { throw AgentCLIError.cancelled }
            if response["stopReason"] as? String == "cancelled", owner.restartCancellation != nil {
                if canResume(owner, task: id) {
                    _ = await finish(id, turn: turn, entry: .init(kind: .system, title: "Paused for restart",
                        body: "Kolmogor closed during this turn.", turnID: turn), status: .waiting, restarting: true)
                } else {
                    _ = await finish(id, turn: turn, entry: .init(kind: .system, title: "CLI interrupted",
                        body: "The task was stopped."), status: .failed)
                }
                await conn.close()
                return
            }
            if owner.restartCancellation == nil { try check(id, turn) }
            guard response["stopReason"] as? String == "end_turn", let current = active[id],
                  !current.answer.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                throw AgentCLIError.protocolError("The CLI ended the turn without a completed answer.")
            }
            keptWarm = await finish(id, turn: turn, entry: .init(id: current.item, kind: .assistant, title: "Kolmogor",
                body: current.answer, assistantPhase: "final_answer"), status: .completed, allowWarmReuse: true)
        } catch {
            _ = await finish(id, turn: turn, entry: .init(kind: .system, title: "CLI task failed",
                body: error.localizedDescription), status: .failed)
        }
        if !keptWarm {
            await conn.close()
        }
    }

    @discardableResult
    private func finish(_ id: String, turn: String, entry: TimelineEntry, status: TaskStatus,
                        restarting: Bool = false, allowWarmReuse: Bool = false) async -> Bool {
        guard let current = active[id], current.id == turn, !current.ending else { return false }
        defer { current.restartCancellation?.finish() }
        active[id]?.ending = true
        try? stopCheckpoint(id)
        active[id]?.acceptingUpdates = false
        clearPermissions(id)
        let connStopped = await current.connection?.isStopped ?? true
        let eligibleForWarm = allowWarmReuse
            && status == .completed
            && !restarting
            && !shuttingDown
            && !deletedTaskIDs.contains(id)
            && current.restartCancellation == nil
            && !connStopped
            && maxWarmSessions > 0
            && warmIdleTimeout > .zero
        let issues = await retireBrowser(current, task: id, suspendBridge: eligibleForWarm)
        active.removeValue(forKey: id)
        if deletedTaskIDs.remove(id) != nil {
            if eligibleForWarm { await current.browser?.close() }
            records.removeValue(forKey: id)
            directories.removeValue(forKey: id)
            if UUID(uuidString: id) != nil {
                try? FileManager.default.removeItem(at: root.appendingPathComponent(id + ".json"))
                removeCrashToolsSidecar(for: id)
            }
            return false
        }
        guard var row = records[id] else {
            if eligibleForWarm { await current.browser?.close() }
            return false
        }
        let status = issues.isEmpty ? status : .failed
        row.task.updatedAt = .now
        row.task.status = status
        row.crashTools = nil
        row.task.restartInterruptedTurnID = restarting && issues.isEmpty ? turn : nil
        row.task.entries += current.tools.values.sorted { $0.timestamp < $1.timestamp }
        row.task.entries.append(entry)
        let cleanup = issues.isEmpty ? nil : TimelineEntry(kind: .system, title: "Browser cleanup unconfirmed", body: issues.joined(separator: " "))
        if let cleanup { row.task.entries.append(cleanup) }
        do {
            try save(row)
            removeCrashToolsSidecar(for: id)
        }
        catch {
            if eligibleForWarm { await current.browser?.close() }
            publish(.timelineEntryAppended(taskID: id, entry: .init(kind: .system, title: "CLI transcript could not be saved", body: error.localizedDescription)))
            publish(.taskStatusChanged(taskID: id, status: .failed))
            return false
        }
        var keptWarm = false
        if eligibleForWarm && issues.isEmpty {
            keptWarm = await parkWarmSession(id: id, turn: current)
            if !keptWarm {
                await current.browser?.close()
            }
        } else if eligibleForWarm {
            await current.browser?.close()
        }
        publish(.timelineEntryAppended(taskID: id, entry: entry))
        if let cleanup { publish(.timelineEntryAppended(taskID: id, entry: cleanup)) }
        if status == .completed { publish(.taskCompletionObserved(taskID: id, threadID: id, turnID: turn)) }
        publish(.taskStatusChanged(taskID: id, status: status))
        return keptWarm
    }

    private func retireBrowser(_ current: Turn, task: String, suspendBridge: Bool = false) async -> [String] {
        for (key, permission) in browserPermissions where permission.task == task && permission.turn == current.id {
            resolveBrowserPermission(key, allowed: false)
        }
        if suspendBridge {
            await current.browser?.suspend()
        } else {
            await current.browser?.close()
        }
        return await current.browserController?.release(taskKey: current.id) ?? []
    }

    private func browserCall(_ tool: String, input: Data, task: String, turn: String,
                             controller: EmbeddedBrowserToolController, scope: ComputerTaskScope, workspace: URL) async throws -> [String] {
        func checkTurn() throws {
            try Task.checkCancellation()
            try check(task, turn)
            guard active[task]?.acceptingUpdates == true else { throw AgentCLIError.cancelled }
        }
        try checkTurn()
        active[task]?.browserCalls += 1
        defer { if active[task]?.id == turn { active[task]?.browserCalls -= 1 } }
        guard let arguments = try JSONSerialization.jsonObject(with: input) as? [String: Any] else {
            throw AgentCLIError.protocolError("Invalid browser arguments.")
        }
        try EmbeddedBrowserTools.validate(tool: tool, arguments: arguments)
        if let violation = scope.embeddedBrowserToolViolation() { throw AgentCLIError.protocolError(violation) }
        if let raw = arguments["url"] as? String, let url = URL(string: raw), let violation = scope.siteViolation(url: url) {
            throw AgentCLIError.protocolError(violation)
        }
        var prepared: EmbeddedBrowserActionReferences.Prepared?
        if tool == "browser_click" || tool == "browser_fill" {
            prepared = try await controller.prepareMutation(taskKey: turn, tool: tool, arguments: input, workspace: workspace)
            try await controller.preflightMutation(taskKey: turn, tool: tool, arguments: input, scope: scope, prepared: prepared)
        }
        try checkTurn()
        if EmbeddedBrowserTools.requiresApproval(tool: tool) {
            let details = try JSONSerialization.data(withJSONObject: prepared?.canonicalArguments ?? arguments, options: [.prettyPrinted, .sortedKeys])
            let key = "provider-cli/" + UUID().uuidString
            let allowed = await withTaskCancellationHandler {
                await withCheckedContinuation { decision in
                    browserPermissions[key] = BrowserPermission(task: task, turn: turn, decision: decision)
                    let upload = prepared?.upload
                    publish(.approvalRequested(.init(id: key, taskID: task, kind: .computerUse,
                        title: upload == nil ? "Allow built-in browser action?" : "Share this document?",
                        summary: upload.map { "\($0.path) → \($0.origin)" } ?? tool,
                        details: String(decoding: details, as: UTF8.self), requiresExplicitReview: upload != nil)))
                }
            } onCancel: {
                Task { await self.resolveBrowserPermission(key, allowed: false) }
            }
            guard allowed else { throw AgentCLIError.unavailable("The built-in browser action was declined. No input was dispatched.") }
        }
        try checkTurn()
        let result = try await controller.executeResult(taskKey: turn, tool: tool, arguments: input, scope: scope,
            prepared: prepared, lifecycleObservationsEnabled: true, ownerTaskID: task)
        try checkTurn()
        return [result.completeObservation ? BrowserCompleteObservation.marker : nil,
                result.actionReceipt?.compactText ?? result.lifecycleReceipt?.compactText, result.response].compactMap { $0 }
    }

    private func workspaceBrowserCall(_ tool: String, input: Data, task: String, turn: String,
                                      controller: WorkspaceBrowserToolController, scope: ComputerTaskScope) async throws -> [String] {
        func checkTurn() throws {
            try Task.checkCancellation()
            try check(task, turn)
            guard active[task]?.acceptingUpdates == true else { throw AgentCLIError.cancelled }
        }
        try checkTurn()
        active[task]?.browserCalls += 1
        defer { if active[task]?.id == turn { active[task]?.browserCalls -= 1 } }
        guard let arguments = try JSONSerialization.jsonObject(with: input) as? [String: Any] else {
            throw AgentCLIError.protocolError("Invalid built-in browser UI arguments.")
        }
        try WorkspaceBrowserTools.validate(tool: tool, arguments: arguments)
        if let violation = scope.embeddedBrowserToolViolation() { throw AgentCLIError.protocolError(violation) }
        if let raw = arguments["url"] as? String, let url = URL(string: raw), let violation = scope.siteViolation(url: url) {
            throw AgentCLIError.protocolError(violation)
        }
        try checkTurn()
        if WorkspaceBrowserTools.requiresApproval(tool: tool) {
            let details = try JSONSerialization.data(withJSONObject: arguments, options: [.prettyPrinted, .sortedKeys])
            let key = "provider-cli/" + UUID().uuidString
            let allowed = await withTaskCancellationHandler {
                await withCheckedContinuation { decision in
                    browserPermissions[key] = BrowserPermission(task: task, turn: turn, decision: decision)
                    publish(.approvalRequested(.init(id: key, taskID: task, kind: .computerUse, title: "Allow built-in browser tab action?",
                        summary: tool, details: String(decoding: details, as: UTF8.self))))
                }
            } onCancel: {
                Task { await self.resolveBrowserPermission(key, allowed: false) }
            }
            guard allowed else { throw AgentCLIError.unavailable("The built-in browser tab action was declined.") }
        }
        try checkTurn()
        let response = try await controller.execute(tool: tool, argumentsData: input, callingTaskID: task)
        try checkTurn()
        return [response]
    }

    private func resolveBrowserPermission(_ key: String, allowed: Bool) {
        guard let request = browserPermissions.removeValue(forKey: key) else { return }
        request.decision.resume(returning: allowed)
        publish(.approvalResolved(requestID: key))
    }

    private func clearPermissions(_ id: String) {
        for key in permissions.filter({ $0.value.taskID == id }).keys {
            permissions.removeValue(forKey: key)
            publish(.approvalResolved(requestID: key))
        }
    }

    private func receive(_ data: Data, id: String, turn: String) async {
        guard let current = active[id], current.id == turn, let conn = current.connection else { return }
        switch SIMDJSONScanner.parseACPMessage(data) {
        case .invalid, .otherNotification, .sessionUpdateMissingOrMalformed:
            return
        case .requestWithID:
            guard let msg = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let method = msg["method"] as? String,
                  let rpcID = msg["id"] else { return }
            let params = msg["params"] as? [String: Any] ?? [:]
            let owned = current.acceptingUpdates && current.session != nil && params["sessionId"] as? String == current.session
            guard method == "session/request_permission", owned, let choices = params["options"] as? [[String: Any]],
                  let rawID = try? JSONSerialization.data(withJSONObject: rpcID, options: .fragmentsAllowed) else {
                if let reply = try? JSONSerialization.data(withJSONObject: ["jsonrpc": "2.0", "id": rpcID, "error": ["code": -32601, "message": "Unsupported client operation"]]) { try? await conn.send(reply) }
                return
            }
            let key = "provider-cli/" + UUID().uuidString
            do { try stopCheckpoint(id) }
            catch { await conn.close(); return }
            permissions[key] = Permission(taskID: id, turnID: turn, rpcID: rawID,
                allow: choices.first { $0["kind"] as? String == "allow_once" }?["optionId"] as? String,
                deny: choices.first { $0["kind"] as? String == "reject_once" }?["optionId"] as? String)
            let call = params["toolCall"] as? [String: Any]
            let title = call?["title"] as? String ?? "CLI tool request"
            let details = call?["rawInput"].flatMap { try? JSONSerialization.data(withJSONObject: $0, options: [.prettyPrinted, .fragmentsAllowed]) }
            publish(.approvalRequested(.init(id: key, taskID: id, kind: call?["kind"] as? String == "edit" ? .fileChange : .command,
                title: title, summary: title, details: details.flatMap { String(data: $0, encoding: .utf8) } ?? title)))
            return
        case .sessionUpdate(let sessionID, let update):
            if current.replay != nil, sessionID == current.session {
                active[id]?.replay?.observe(update)
                return
            }
            guard current.acceptingUpdates, current.session != nil, sessionID == current.session else { return }
            switch update {
            case .toolCall(_, let toolID, let rawTitle, let rawStatus):
                let previous = current.tools[toolID]
                let title = rawTitle ?? previous?.title ?? "CLI tool"
                let status: ToolRunStatus = switch rawStatus {
                case "failed": .failed
                case "completed": .succeeded
                default: previous?.toolEvent?.status ?? .running
                }
                let abortedByRestart = status == .failed
                    && current.restartCancellation != nil
                    && (current.inFlightAtRestart.contains(toolID) || previous == nil || previous?.toolEvent?.status == .running)
                if abortedByRestart {
                    active[id]?.failedDuringRestartCancel = true
                }
                let settledFailure: Bool? = switch status {
                case .failed:
                    abortedByRestart ? nil : (previous?.toolEvent?.status == .failed ? previous?.toolEvent?.recordedSettledFailure : true)
                default:
                    nil
                }
                let entry = TimelineEntry(id: previous?.id ?? UUID().uuidString, kind: .tool, title: title,
                    body: title, timestamp: previous?.timestamp ?? .now,
                    toolEvent: .init(name: "providerTool", summary: title, status: status, input: "", output: nil, duration: nil,
                        recordedSettledFailure: settledFailure),
                    turnID: turn)
                active[id]?.tools[toolID] = entry
                if active[id]?.crashReceipt != nil {
                    do {
                        try active[id]?.checkpoint?.retire()
                        active[id]?.checkpoint = nil
                        if records[id] != nil, let tools = active[id]?.tools, tools.count <= 512 {
                            try saveCrashToolsSidecar(tools, taskID: id, turnID: turn)
                            checkpointIfSettled(id)
                        } else { try stopCheckpoint(id) }
                    } catch { try? stopCheckpoint(id) }
                }
                publish(.timelineEntryAppended(taskID: id, entry: entry))
            case .agentMessageChunk(let text):
                active[id]?.answer.append(text)
                publish(.assistantMessageDelta(taskID: id, itemID: current.item, delta: text))
            case .agentMessageChunkNonText, .userMessageChunk, .ignorable, .other:
                return
            }
        }
    }

    func approve(_ key: String, _ allowed: Bool) async throws {
        if let request = browserPermissions[key] {
            try check(request.task, request.turn)
            resolveBrowserPermission(key, allowed: allowed)
            return
        }
        guard let p = permissions.removeValue(forKey: key), let turn = active[p.taskID], turn.id == p.turnID,
              let conn = turn.connection else { throw AgentCLIError.cancelled }
        let choice = allowed ? p.allow : p.deny
        let outcome = choice.map { ["outcome": "selected", "optionId": $0] } ?? ["outcome": "cancelled"]
        let data = try JSONSerialization.data(withJSONObject: ["jsonrpc": "2.0",
            "id": try JSONSerialization.jsonObject(with: p.rpcID, options: .fragmentsAllowed), "result": ["outcome": outcome]])
        try await conn.send(data)
        publish(.approvalResolved(requestID: key))
    }

    func interrupt(_ id: String) async {
        if let warm = takeWarmSession(for: id) {
            await closeWarmSession(warm)
        }
        guard let current = active[id] else { return }
        _ = await finish(id, turn: current.id, entry: .init(kind: .system, title: "CLI interrupted", body: "The task was stopped."), status: .failed)
        await current.connection?.close()
    }

    func deleteTask(_ id: String, preserveInFlightTurn: Bool) async {
        deletedTaskIDs.insert(id)
        if let warm = takeWarmSession(for: id) {
            await closeWarmSession(warm)
        }
        if !preserveInFlightTurn, active[id] != nil {
            await interrupt(id)
        }
        records.removeValue(forKey: id)
        directories.removeValue(forKey: id)
        if UUID(uuidString: id) != nil {
            try? FileManager.default.removeItem(at: root.appendingPathComponent(id + ".json"))
            removeCrashToolsSidecar(for: id)
        }
        if !preserveInFlightTurn {
            deletedTaskIDs.remove(id)
        }
    }

    func shutdown() async -> [String] { await shutdownReport().issues }

    private func checkpointIfSettled(_ id: String) {
        guard let store = restartStore, let turn = active[id], turn.checkpoint == nil,
              let receipt = turn.crashReceipt, canResume(turn, task: id) else { return }
        active[id]?.checkpoint = try? AgentRestartStore.Inference(store: store, receipt: receipt)
    }

    private func stopCheckpoint(_ id: String) throws {
        active[id]?.crashReceipt = nil
        try active[id]?.checkpoint?.retire()
        active[id]?.checkpoint = nil
    }

    private func admitBridge(_ id: String, turn: String) throws {
        try checkActiveUpdates(id, turn)
        try stopCheckpoint(id)
    }

    private func canAttemptRestartCancel(_ turn: Turn, task: String) -> Bool {
        turn.canLoadSession && turn.acceptingUpdates && !turn.ending && turn.session != nil && turn.browserCalls == 0
            && !permissions.values.contains { $0.taskID == task }
            && !browserPermissions.values.contains { $0.task == task }
    }

    private func canResume(_ turn: Turn, task: String) -> Bool {
        canAttemptRestartCancel(turn, task: task)
            && !turn.failedDuringRestartCancel
            && turn.tools.values.allSatisfy { entry in
                guard let event = entry.toolEvent else { return false }
                return event.status == .succeeded || (event.status == .failed && event.recordedSettledFailure == true)
            }
    }

    private func cancelForRestart(_ id: String, turnID: String) async {
        guard let turn = active[id], turn.id == turnID, canAttemptRestartCancel(turn, task: id),
              let session = turn.session, let conn = turn.connection else { return }
        let inFlight = Set(turn.tools.compactMap { toolID, entry -> String? in
            guard let status = entry.toolEvent?.status else { return toolID }
            return status == .succeeded || status == .failed ? nil : toolID
        })
        active[id]?.inFlightAtRestart = inFlight
        let (stream, finished) = AsyncStream<Void>.makeStream()
        active[id]?.restartCancellation = finished
        defer { finished.finish() }
        do {
            let message = try JSONSerialization.data(withJSONObject: ["jsonrpc": "2.0", "method": "session/cancel",
                "params": ["sessionId": session]])
            try await conn.send(message)
            // ACP acknowledges cancellation on the outstanding session/prompt.
            // A client that never acknowledges stays paused after its process exits.
            await withTaskGroup(of: Void.self) { group in
                group.addTask { for await _ in stream { } }
                group.addTask { try? await Task.sleep(for: .seconds(6)) }
                await group.next()
                group.cancelAll()
            }
        } catch { return }
    }

    func shutdownReport() async -> RuntimeShutdownReport {
        shuttingDown = true
        let turns = active
        var issues: [String] = []
        await withTaskGroup(of: Void.self) { group in
            for (id, turn) in turns {
                let turnID = turn.id
                group.addTask { await self.cancelForRestart(id, turnID: turnID) }
            }
        }
        for conn in Array(discoveries.values) { issues += await conn.close() }
        issues += await closeAllWarmSessions()
        var interrupted = [AgentRestartStore.Turn]()
        for (id, turn) in turns {
            if records[id]?.task.restartInterruptedTurnID == turn.id {
                interrupted.append(.init(taskID: id, threadID: id, turnID: turn.id))
            }
            await interrupt(id)
            if let conn = turn.connection { issues += await conn.close() }
        }
        issues += await closeAllWarmSessions()
        return RuntimeShutdownReport(issues: issues, interruptedTurns: interrupted)
    }
}
