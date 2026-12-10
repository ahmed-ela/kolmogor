import Foundation
import XCTest
@testable import Computa

final class CrossProviderModelSwitchTests: XCTestCase {
    @MainActor
    func testBackgroundAgentGetsItsOwnMemoryNotTheSelectedAgents() async throws {
        let a = AgentTask(title: "Helper", summary: "", status: .draft, workspace: "", model: "local")
        let b = AgentTask(title: "Helper", summary: "", status: .draft, workspace: "", model: "local")
        let runtime = SwitchRecordingRuntime()
        let state = AppState(tasks: [a,b], runtime: runtime, preferences: isolatedTestPreferences())
        defer { state.browserSession.shutdown() }
        for (task, note) in [(a, "Profile A only"), (b, "Profile B only")] {
            state.selectTask(task.id)
            XCTAssertTrue(state.changeMemory(taskID: task.id, scope: .agent, note: note, forget: false))
        }
        XCTAssertTrue(state.changeMemory(taskID: b.id, scope: .shared, note: "Shared preference", forget: false))
        // B stays on screen while A's next turn starts.
        for (task, mine, other) in [(a, "Profile A only", "Profile B only"), (b, "Profile B only", "Profile A only")] {
            let ok = await state.submit(prompt: "Actual request", toTaskID: task.id)
            XCTAssertTrue(ok)
            let last = await runtime.lastSubmission()
            let submission = try XCTUnwrap(last)
            XCTAssertEqual(submission.prompt, "Actual request")
            XCTAssertNil(submission.originalRequest)
            XCTAssertTrue(submission.memory?.contains(mine) == true)
            XCTAssertTrue(submission.memory?.contains("Shared preference") == true)
            XCTAssertFalse(submission.memory?.contains(other) == true)
        }
    }

    private func temporaryHandoffStore() throws -> (ModelSwitchTranscriptStore, URL) {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("ComputaModelSwitchTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return (ModelSwitchTranscriptStore(directory: dir), dir)
    }

    func testCompatibilityMatrixMatchesBackendThreadBoundaries() {
        let alibabaProvider = APIProviderDefinition(
            id: "alibaba",
            name: "Alibaba",
            baseURL: URL(string: "https://dashscope-intl.aliyuncs.com/compatible-mode/v1")!,
            wireAPI: .chatCompletions,
            models: [
                APIModelDefinition(id: "qwen-max", name: "Qwen Max", contextWindow: 131_072),
                APIModelDefinition(id: "qwen-plus", name: "Qwen Plus", contextWindow: 131_072),
            ]
        )
        let openaiProvider = APIProviderDefinition(
            id: "openai",
            name: "OpenAI",
            baseURL: URL(string: "https://api.openai.com/v1")!,
            wireAPI: .responses,
            models: [
                APIModelDefinition(id: "gpt-5", name: "GPT-5", contextWindow: 200_000),
            ]
        )
        let providers = [alibabaProvider, openaiProvider]

        // Same-runtime compatible pairs stay on the same backend thread:
        XCTAssertTrue(ModelSwitchCompatibility.sharesBackendThread(
            from: "cli/claude/model/sonnet", to: "cli/claude/model/opus", apiProviders: providers))
        XCTAssertTrue(ModelSwitchCompatibility.sharesBackendThread(
            from: "cli/codex/model/gpt-5.3-codex", to: "cli/codex/model/gpt-5.4-codex", apiProviders: providers))
        XCTAssertTrue(ModelSwitchCompatibility.sharesBackendThread(
            from: LocalModelCatalog.chatGPTBrowserModelID, to: LocalModelCatalog.claudeBrowserModelID, apiProviders: providers))
        XCTAssertTrue(ModelSwitchCompatibility.sharesBackendThread(
            from: "lmstudio-community/Qwen3.5-4B-MLX-4bit", to: "lmstudio-community/Qwen3.5-9B-MLX-4bit", apiProviders: providers))

        let alibabaMax = APIProviderCatalog.appModelID(providerID: "alibaba", modelID: "qwen-max")
        let alibabaPlus = APIProviderCatalog.appModelID(providerID: "alibaba", modelID: "qwen-plus")
        let openaiGPT5 = APIProviderCatalog.appModelID(providerID: "openai", modelID: "gpt-5")

        // Cross-provider / cross-runtime / incompatible-context switches require handoff:
        XCTAssertFalse(ModelSwitchCompatibility.sharesBackendThread(
            from: "cli/claude/model/sonnet", to: "cli/opencode/model/gpt-5", apiProviders: providers))
        XCTAssertFalse(ModelSwitchCompatibility.sharesBackendThread(
            from: "cli/claude/model/sonnet", to: "cli/codex/model/gpt-5.3-codex", apiProviders: providers))
        XCTAssertFalse(ModelSwitchCompatibility.sharesBackendThread(
            from: "cli/codex/model/gpt-5.3-codex", to: LocalModelCatalog.chatGPTBrowserModelID, apiProviders: providers))
        XCTAssertFalse(ModelSwitchCompatibility.sharesBackendThread(
            from: alibabaMax, to: openaiGPT5, apiProviders: providers))
        XCTAssertFalse(ModelSwitchCompatibility.sharesBackendThread(
            from: alibabaMax, to: alibabaPlus, apiProviders: providers))
        XCTAssertFalse(ModelSwitchCompatibility.sharesBackendThread(
            from: alibabaMax, to: LocalModelCatalog.chatGPTBrowserModelID, apiProviders: providers))
        XCTAssertFalse(ModelSwitchCompatibility.sharesBackendThread(
            from: "lmstudio-community/Qwen3.5-4B-MLX-4bit", to: "mlx-community/Qwen3.8-27B-4bit", apiProviders: providers))
    }

    func testHandoffPromptWrapsTruncatesAndStripsCleanly() {
        var entries: [TimelineEntry] = [
            TimelineEntry(kind: .user, title: "You", body: "Original project goal: build a parser."),
            TimelineEntry(kind: .assistant, title: "Kolmogor", body: "Created parser skeleton."),
            TimelineEntry(kind: .system, title: ModelSwitchHandoff.switchSystemTitle, body: "Switched from A to B."),
            TimelineEntry(kind: .reasoning, title: "Thinking", body: "Internal hidden reasoning."),
            TimelineEntry(kind: .tool, title: "Edit files", body: "", toolEvent: ToolEvent(
                name: "apply_patch", summary: "Updated Parser.swift", status: .succeeded, input: "", output: nil, duration: nil
            )),
        ]
        for i in 1...12 {
            entries.append(TimelineEntry(kind: .user, title: "You", body: "Turn \(i) " + String(repeating: "details ", count: 60)))
            entries.append(TimelineEntry(kind: .assistant, title: "Kolmogor", body: "Reply \(i) " + String(repeating: "answer ", count: 60)))
        }

        let prompt = ModelSwitchHandoff.buildWirePrompt(
            userPrompt: "Now add unit tests.",
            priorEntries: entries,
            previousModelLabel: "Claude Code / Sonnet",
            targetModelLabel: "Codex CLI / GPT-5.3",
            agentInstructions: "Always run swift test.",
            byteBudget: 5_000
        )

        XCTAssertTrue(prompt.hasPrefix(ModelSwitchHandoff.startMarker))
        XCTAssertTrue(prompt.contains(ModelSwitchHandoff.endMarker))
        XCTAssertTrue(prompt.contains("Original project goal: build a parser."))
        XCTAssertTrue(prompt.contains("Reply 12"))
        XCTAssertTrue(prompt.contains("Always run swift test."))
        XCTAssertFalse(prompt.contains("Internal hidden reasoning."))
        XCTAssertFalse(prompt.contains("Switched from A to B."))
        XCTAssertEqual(ModelSwitchHandoff.stripHandoffPrefix(prompt), "Now add unit tests.")
    }

    @MainActor
    func testCrossProviderModelSwitchChainsPersistsAcrossRestartAndTombstonesOnDelete() async throws {
        let (store, dir) = try temporaryHandoffStore()
        defer { try? FileManager.default.removeItem(at: dir) }

        let claudeModel = "cli/claude/model/sonnet"
        let codexModel = "cli/codex/model/gpt-5.3-codex"
        let openCodeModel = "cli/opencode/model/gpt-5"
        let chatGPTChoice = WebsiteModelChoice(provider: "chatgpt", key: "chat/latest/medium", label: "Medium")
        let chatGPTModel = chatGPTChoice.modelID

        let prefs = isolatedTestPreferences()
        WebsiteModelCatalog.save([chatGPTChoice], to: prefs)
        let session = EmbeddedBrowserSession(persistent: false, defaults: prefs)
        defer { session.shutdown() }

        let runtime = SwitchRecordingRuntime(
            providerModels: [
                .claude: [LocalModelOption(id: claudeModel, label: "Claude Code / Sonnet", detail: "", highMemory: false)],
                .opencode: [LocalModelOption(id: openCodeModel, label: "OpenCode / GPT-5", detail: "", highMemory: false)],
            ],
            installedCodexModels: [
                LocalModelOption(id: codexModel, label: "Codex CLI / GPT-5.3", detail: "", highMemory: false),
            ]
        )

        let initialTaskID = UUID().uuidString.lowercased()
        let initialTurnUser = TimelineEntry(id: "u1", kind: .user, title: "You", body: "Start investigating bug #42")
        let initialTurnAssistant = TimelineEntry(id: "a1", kind: .assistant, title: "Kolmogor", body: "Found the root cause in Parser.swift.")
        let initialTask = AgentTask(
            id: initialTaskID,
            runtimeThreadID: initialTaskID,
            title: "Bug #42 investigation",
            summary: "Start investigating bug #42",
            status: .completed,
            workspace: "/tmp/project-repo",
            model: claudeModel,
            entries: [initialTurnUser, initialTurnAssistant]
        )

        let queueStore = QueuedPromptStore(fileURL: dir.appendingPathComponent("Queues/queue-state"))
        let state = AppState(
            tasks: [initialTask],
            runtime: runtime,
            preferences: prefs,
            queuedPromptStore: queueStore,
            browserSession: session,
            modelSwitchTranscriptStore: store
        )
        state.selectTask(initialTaskID)
        state.saveAgentSettings(taskID: initialTaskID, name: "Debugger Bot", instructions: "Keep fixes minimal.")
        XCTAssertTrue(state.changeMemory(taskID: initialTaskID, scope: .agent, note: "Use the red fixture.", forget: false))
        let memoryOwner = try XCTUnwrap(state.memoryOwner(initialTask)?.id)

        // Populate CLI model catalogs so all providers are selectable in AppState.
        await state.refreshInstalledCLIModels()
        state.connectModelProvider(route: ProviderCLI.claude.route)
        state.connectModelProvider(route: ProviderCLI.opencode.route)
        let catalogDeadline = ContinuousClock.now + .seconds(5)
        while !(state.modelOptions.contains { $0.id == claudeModel } && state.modelOptions.contains { $0.id == openCodeModel }),
              ContinuousClock.now < catalogDeadline {
            try await Task.sleep(for: .milliseconds(15))
        }

        // 1. Switch from Claude -> Codex -> back to Claude before sending: NO handoff needed!
        XCTAssertTrue(state.setTaskModel(codexModel, taskID: initialTaskID))
        XCTAssertTrue(state.setTaskModel(claudeModel, taskID: initialTaskID))
        XCTAssertFalse(state.needsCrossProviderHandoff(for: try XCTUnwrap(state.tasks.first)))

        // 2. Switch from Claude Code -> Codex CLI and submit Turn 2!
        XCTAssertTrue(state.setTaskModel(codexModel, taskID: initialTaskID))
        XCTAssertTrue(state.needsCrossProviderHandoff(for: try XCTUnwrap(state.tasks.first)))
        let deliveredCodex = await state.submit(prompt: "Write a regression test for bug #42", toTaskID: initialTaskID)
        XCTAssertTrue(deliveredCodex)

        let rawCodexSubmission = await runtime.lastSubmission()
        let codexSubmission = try XCTUnwrap(rawCodexSubmission)
        XCTAssertNotEqual(codexSubmission.taskID, initialTaskID, "Cross-provider switch must use a fresh backend task ID")
        XCTAssertEqual(codexSubmission.modelID, codexModel)
        let origin = try XCTUnwrap(codexSubmission.origin)
        XCTAssertEqual(origin.chatID, initialTaskID)
        XCTAssertEqual(state.runtimeHandoffOrigins[codexSubmission.taskID], origin)
        XCTAssertTrue(codexSubmission.memory?.contains("Use the red fixture.") == true)
        XCTAssertFalse(codexSubmission.prompt.contains("Use the red fixture."))
        XCTAssertEqual(codexSubmission.originalRequest, "Write a regression test for bug #42")
        XCTAssertTrue(codexSubmission.prompt.hasPrefix(ModelSwitchHandoff.startMarker))
        XCTAssertTrue(codexSubmission.prompt.contains("Found the root cause in Parser.swift."))
        XCTAssertTrue(codexSubmission.prompt.contains("Keep fixes minimal."))
        let configuredWorkspace = await runtime.configuredWorkspaces[codexSubmission.taskID]
        XCTAssertEqual(configuredWorkspace, "/tmp/project-repo")

        // Timeline keeps original logical task.id, prior turns, switch marker, and CLEAN user text (no sentinel)!
        let liveAfterCodexSubmit = try XCTUnwrap(state.tasks.first { $0.id == initialTaskID })
        let oldUserID = try XCTUnwrap(liveAfterCodexSubmit.entries.first { $0.body == initialTurnUser.body }?.id)
        let oldReplyID = try XCTUnwrap(liveAfterCodexSubmit.entries.first { $0.body == initialTurnAssistant.body }?.id)
        XCTAssertNotEqual(oldUserID, "u1")
        XCTAssertNotEqual(oldReplyID, "a1")
        XCTAssertTrue(liveAfterCodexSubmit.entries.contains { $0.kind == .system && $0.title == ModelSwitchHandoff.switchSystemTitle })
        XCTAssertEqual(liveAfterCodexSubmit.entries.last?.body, "Write a regression test for bug #42")

        // Backend binds real Codex thread ID and finishes turn via taskUpserted (with wrapped wire prompt!).
        let codexThreadID = UUID().uuidString.lowercased()
        state.apply(.taskThreadBound(taskID: codexSubmission.taskID, threadID: codexThreadID))
        XCTAssertEqual(state.tasks.first?.runtimeThreadID, codexThreadID)
        XCTAssertEqual(state.workspaceTabs.agent(for: try XCTUnwrap(state.tasks.first))?.name, "Debugger Bot")

        let codexUserEntry = TimelineEntry(id: "u1", kind: .user, title: "You", body: codexSubmission.prompt)
        let codexAssistantEntry = TimelineEntry(id: "a1", kind: .assistant, title: "Kolmogor", body: "Added ParserRegressionTests.swift.")
        let codexBackendTask = AgentTask(
            id: codexSubmission.taskID,
            runtimeThreadID: codexThreadID,
            title: String(codexSubmission.prompt.prefix(72)),
            summary: codexSubmission.prompt,
            status: .completed,
            workspace: "/tmp/project-repo",
            model: codexModel,
            entries: [codexUserEntry, codexAssistantEntry]
        )
        state.apply(.taskUpserted(codexBackendTask))
        state.apply(.taskStatusChanged(taskID: codexSubmission.taskID, status: .completed))

        let afterCodexUpsert = try XCTUnwrap(state.tasks.first { $0.id == initialTaskID })
        XCTAssertEqual(afterCodexUpsert.title, "Bug #42 investigation", "Preserved title must survive handoff")
        XCTAssertTrue(afterCodexUpsert.entries.contains { $0.id == oldUserID })
        XCTAssertTrue(afterCodexUpsert.entries.contains { $0.id == oldReplyID })
        XCTAssertEqual(afterCodexUpsert.entries.first(where: { $0.id == "u1" })?.body, "Write a regression test for bug #42")
        XCTAssertTrue(afterCodexUpsert.entries.contains { $0.id == "a1" })
        XCTAssertFalse(afterCodexUpsert.entries.contains { $0.body.contains(ModelSwitchHandoff.startMarker) })

        // 3. Chain a SECOND cross-provider switch: Codex CLI -> ChatGPT website model!
        XCTAssertTrue(state.setTaskModel(chatGPTModel, taskID: initialTaskID))
        state.apply(.taskStatusChanged(taskID: codexSubmission.taskID, status: .running))
        let acceptedQueue = await state.submitOrQueue(prompt: "Keep this follow-up paused", toTaskID: initialTaskID)
        XCTAssertTrue(acceptedQueue)
        state.pauseQueue(taskID: initialTaskID)
        state.apply(.taskStatusChanged(taskID: codexSubmission.taskID, status: .completed))
        let deliveredChatGPT = await state.submit(prompt: "Summarize our findings for the PR", toTaskID: initialTaskID)
        XCTAssertTrue(deliveredChatGPT)
        let rawChatGPTSubmission = await runtime.lastSubmission()
        let chatGPTSubmission = try XCTUnwrap(rawChatGPTSubmission)
        XCTAssertNotEqual(chatGPTSubmission.taskID, codexSubmission.taskID)
        XCTAssertTrue(chatGPTSubmission.prompt.contains("Found the root cause in Parser.swift."))
        XCTAssertTrue(chatGPTSubmission.prompt.contains("Added ParserRegressionTests.swift."))

        let chatGPTThreadID = UUID().uuidString.lowercased()
        let chatGPTUser = TimelineEntry(id: "u3", kind: .user, title: "You", body: chatGPTSubmission.prompt)
        let chatGPTAssistant = TimelineEntry(id: "a3", kind: .assistant, title: "Kolmogor", body: "PR summary ready.")
        let chatGPTBackendTask = AgentTask(
            id: chatGPTThreadID,
            runtimeThreadID: chatGPTThreadID,
            title: String(chatGPTSubmission.prompt.prefix(72)),
            summary: chatGPTSubmission.prompt,
            status: .completed,
            workspace: "/tmp/project-repo",
            model: chatGPTModel,
            entries: [chatGPTUser, chatGPTAssistant]
        )
        // Simulate interruption after dispatch, before the binding event. Use
        // separate stores so neither recovery path can depend on live state.
        let (recoveryStore, recoveryDir) = try temporaryHandoffStore()
        defer { try? FileManager.default.removeItem(at: recoveryDir) }
        for record in store.loadAll() { try recoveryStore.save(record) }
        let recoveryQueue = QueuedPromptStore(fileURL: recoveryDir.appendingPathComponent("Queues/queue-state"))
        try recoveryQueue.save(queueStore.load())
        let recoveryPrefs = isolatedTestPreferences()
        let recoverySession = EmbeddedBrowserSession(persistent: false, defaults: recoveryPrefs)
        defer { recoverySession.shutdown() }
        let recovering = AppState(tasks: [], runtime: runtime, preferences: recoveryPrefs,
                                  queuedPromptStore: recoveryQueue, browserSession: recoverySession,
                                  modelSwitchTranscriptStore: recoveryStore)
        recovering.loadModelSwitchRecords(history: [initialTask, codexBackendTask])
        XCTAssertNotNil(recovering.modelSwitchRecord(for: codexBackendTask))
        XCTAssertEqual(try recoveryQueue.load()[codexThreadID]?.prompts.count, 1)
        recovering.loadModelSwitchRecords(history: [initialTask, codexBackendTask, chatGPTBackendTask])
        recovering.loadModelSwitchRecords(history: [initialTask, codexBackendTask, chatGPTBackendTask])
        XCTAssertNotNil(recovering.modelSwitchRecord(for: chatGPTBackendTask))
        let queues = try recoveryQueue.load()
        XCTAssertEqual(queues[codexThreadID]?.prompts.count, 0)
        XCTAssertEqual(queues[chatGPTThreadID]?.prompts.count, 1)
        XCTAssertEqual(queues[chatGPTThreadID]?.paused, true)

        state.apply(.taskThreadBound(taskID: chatGPTSubmission.taskID, threadID: chatGPTThreadID))
        state.apply(.taskUpserted(AgentTask(
            id: chatGPTSubmission.taskID,
            runtimeThreadID: chatGPTThreadID,
            title: chatGPTBackendTask.title,
            summary: chatGPTBackendTask.summary,
            status: .completed,
            workspace: "/tmp/project-repo",
            model: chatGPTModel,
            entries: [chatGPTUser, chatGPTAssistant]
        )))
        state.apply(.taskStatusChanged(taskID: chatGPTSubmission.taskID, status: .completed))

        // 4. Simulate full app restart where the runtime returns ALL 3 backend threads!
        let restartRuntime = SwitchRecordingRuntime(
            providerModels: [.claude: [LocalModelOption(id: claudeModel, label: "Claude Code", detail: "", highMemory: false)]],
            history: WorkspaceHistory(
                tasks: [initialTask, codexBackendTask, chatGPTBackendTask],
                savedChats: [
                    SavedChatSummary(id: initialTaskID, title: "Old Claude", workspace: "/tmp/project-repo", updatedAt: 1),
                    SavedChatSummary(id: codexThreadID, title: "Old Codex", workspace: "/tmp/project-repo", updatedAt: 2),
                ]
            )
        )
        let restartedSession = EmbeddedBrowserSession(persistent: false, defaults: prefs)
        defer { restartedSession.shutdown() }
        let restarted = AppState(
            tasks: [],
            runtime: restartRuntime,
            preferences: prefs,
            queuedPromptStore: queueStore,
            browserSession: restartedSession,
            modelSwitchTranscriptStore: store
        )
        restarted.startRuntimeIfNeeded()
        let deadline = ContinuousClock.now + .seconds(5)
        while restarted.tasks.isEmpty, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }

        XCTAssertEqual(restarted.tasks.count, 1, "Superseded Claude and Codex threads must be hidden to avoid duplicate chats")
        XCTAssertEqual(restarted.savedChats.count, 0, "Superseded saved chats must be hidden")
        let restored = try XCTUnwrap(restarted.tasks.first)
        XCTAssertEqual(restored.id, chatGPTThreadID)
        XCTAssertEqual(restored.title, "Bug #42 investigation")
        XCTAssertEqual(restarted.workspaceTabs.agent(for: restored)?.name, "Debugger Bot")
        XCTAssertEqual(restarted.memoryOwner(restored)?.id, memoryOwner)
        XCTAssertEqual(restarted.agentMemory.snapshot(memoryOwner).agent, ["Use the red fixture."])
        XCTAssertTrue(restored.entries.contains { $0.id == oldUserID })
        XCTAssertTrue(restored.entries.contains { $0.id == oldReplyID })
        XCTAssertTrue(restored.entries.contains { $0.body == codexAssistantEntry.body })
        XCTAssertEqual(restored.entries.first(where: { $0.id == "u3" })?.body, "Summarize our findings for the PR")
        XCTAssertTrue(restored.entries.contains { $0.id == "a3" })
        XCTAssertFalse(restored.entries.contains { $0.body.contains(ModelSwitchHandoff.startMarker) })

        let queued = try XCTUnwrap(restarted.queuedPrompts[restored.id]?.first)
        XCTAssertEqual(queued.text, "Keep this follow-up paused")
        XCTAssertTrue(restarted.pausedQueueTaskIDs.contains(restored.id))
        XCTAssertTrue(try queueStore.load()[codexThreadID]?.prompts.isEmpty == true)
        XCTAssertTrue(restarted.deleteQueuedPrompt(taskID: restored.id, id: queued.id))

        restarted.connectModelProvider(route: ProviderCLI.claude.route)
        let refreshDeadline = ContinuousClock.now + .seconds(5)
        while !restarted.modelOptions.contains(where: { $0.id == claudeModel }), ContinuousClock.now < refreshDeadline {
            try await Task.sleep(for: .milliseconds(15))
        }
        XCTAssertTrue(restarted.setTaskModel(claudeModel, taskID: restored.id))
        let returned = await restarted.submit(prompt: "Continue on the original provider", toTaskID: restored.id)
        XCTAssertTrue(returned)
        let last = await restartRuntime.lastSubmission()
        let back = try XCTUnwrap(last)
        XCTAssertTrue(back.memory?.contains("Use the red fixture.") == true)
        for text in ["Start investigating bug #42", "Added ParserRegressionTests.swift.", "PR summary ready."] {
            XCTAssertTrue(back.prompt.contains(text))
        }
        restarted.apply(.taskThreadBound(taskID: back.taskID, threadID: back.taskID))
        restarted.apply(.taskStatusChanged(taskID: back.taskID, status: .completed))
        XCTAssertEqual(restarted.tasks.count, 1)

        // 5. Deleting the stitched agent cleans up the handoff record and tombstones ALL superseded threads!
        _ = try restarted.deleteAgent(id: restored.id)
        XCTAssertEqual(AgentMemoryStore(prefs).snapshot(memoryOwner).agent, [])
        XCTAssertTrue(store.loadAll().isEmpty)
        XCTAssertTrue(restarted.workspaceTabs.deletedAgentIDs.contains(initialTaskID.lowercased()))
        XCTAssertTrue(restarted.workspaceTabs.deletedAgentIDs.contains(codexThreadID.lowercased()))
        XCTAssertTrue(restarted.workspaceTabs.deletedAgentIDs.contains(chatGPTThreadID.lowercased()))
        _ = await restarted.shutdownRuntime()
    }
}

actor SwitchRecordingRuntime: AgentRuntimeClient {
    struct Submission: Sendable {
        let taskID: String
        let modelID: String
        let prompt: String
        let origin: RuntimeHandoffOrigin?
        let originalRequest: String?
        let memory: String?
    }

    nonisolated let providerName = "SwitchRecordingRuntime"
    private let stream = AsyncStream<AgentRuntimeEvent>.makeStream()
    private let providerModels: [ProviderCLI: [LocalModelOption]]
    private let installedCodexModels: [LocalModelOption]
    private let history: WorkspaceHistory
    var submissions: [Submission] = []
    var configuredWorkspaces: [String: String] = [:]

    init(
        providerModels: [ProviderCLI: [LocalModelOption]] = [:],
        installedCodexModels: [LocalModelOption] = [],
        history: WorkspaceHistory = WorkspaceHistory(tasks: [])
    ) {
        self.providerModels = providerModels
        self.installedCodexModels = installedCodexModels
        self.history = history
    }

    func lastSubmission() -> Submission? { submissions.last }

    nonisolated func events() -> AsyncStream<AgentRuntimeEvent> { stream.stream }
    func loadTasks() async throws -> [AgentTask] { history.tasks }
    func loadWorkspaceHistory(including _: Set<String>, excluding deletedIDs: Set<String>) async throws -> WorkspaceHistory { history }
    func providerCLIModels(_ provider: ProviderCLI) async throws -> [LocalModelOption] { providerModels[provider] ?? [] }
    func installedCLIModels() async throws -> [LocalModelOption] { installedCodexModels }
    func configureWorkspace(path: String, forTaskID taskID: AgentTask.ID) async throws {
        configuredWorkspaces[taskID] = path
    }
    func submit(prompt: String, toTaskID taskID: AgentTask.ID, modelID: String) async throws {
        try await submit(prompt: prompt, toTaskID: taskID, modelID: modelID, accessMode: .askEveryTime, thinkingEffort: nil)
    }
    func submit(prompt: String, toTaskID taskID: AgentTask.ID, modelID: String, accessMode: AccessMode) async throws {
        try await submit(prompt: prompt, toTaskID: taskID, modelID: modelID, accessMode: accessMode, thinkingEffort: nil)
    }
    func submit(prompt: String, toTaskID taskID: AgentTask.ID, modelID: String, accessMode _: AccessMode, thinkingEffort _: String?) async throws {
        submissions.append(Submission(
            taskID: taskID,
            modelID: modelID,
            prompt: prompt,
            origin: RuntimeHandoffOrigin.submitting, originalRequest: AgentRestartStore.originalRequest, memory: AgentMemorySnapshot.turnContext
        ))
    }
    func interrupt(taskID _: AgentTask.ID) async throws {}
    func resolveApproval(requestID _: String, approved _: Bool) async throws {}
    func shutdown() async -> RuntimeShutdownReport {
        stream.continuation.finish()
        return RuntimeShutdownReport(issues: [])
    }
}
