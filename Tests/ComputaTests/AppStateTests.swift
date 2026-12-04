import AutomationCore
import XCTest
@testable import Computa

final class AppStateTests: XCTestCase {
    @MainActor
    func testDeletedAgentsStayDeletedAcrossWorkspaceAndRuntimeRecovery() async throws {
        let prefs = isolatedTestPreferences()
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let store = FirstMessageStore(directory: folder)
        let local = UUID(), thread = UUID().uuidString.lowercased()
        let deleted = AgentTask(id: local.uuidString, runtimeThreadID: thread, title: "Deleted", summary: "",
                                status: .waiting, workspace: "", model: "fixture")
        let live = AgentTask(id: "keep", title: "Keep", summary: "", status: .completed, workspace: "", model: "fixture")
        let draft = SavedWorkspace.Draft(deleted)
        try store.save(.init(localID: local, threadID: thread, metadata: draft,
                             entries: [.init(kind: .user, title: "You", body: "fixture")]))
        let closed = "deleted-closed-draft"
        let snapshot = SavedWorkspace(thinkingSelections: [thread: .init(model: "fixture", effort: "high")],
            agents: [closed: .init(name: "Deleted draft")], deletedAgentIDs: [thread.uppercased(), closed],
            order: [.agent(thread), .agent(live.id), .agent(local.uuidString)], pinnedCount: 2,
            selectedAgent: thread, drafts: [closed: draft], pages: [], browserIsPrimary: false, showsBrowserPane: false)
        let key = "Computa.Workspace.OpenTabs.v2"
        prefs.set(try JSONEncoder().encode(snapshot), forKey: key)
        let runtime = StubRuntime(tasks: [deleted, live], firstMessageStore: store)
        let state = AppState(tasks: [], runtime: runtime, preferences: prefs)
        XCTAssertTrue(state.tasks.isEmpty, "Recovery files and closed drafts cannot override deletion")
        XCTAssertEqual(state.workspaceTabs.order, [.agent(live.id)])
        XCTAssertEqual(state.workspaceTabs.pinnedCount, 1)
        await state.startRuntime()
        state.apply(.tasksSnapshot([deleted, live]))
        XCTAssertEqual(state.listAgents().map(\.id), [live.id])
        XCTAssertEqual(state.tasks.map(\.id), [live.id])
        XCTAssertEqual(state.selectedTaskID, live.id)
        let saved = try JSONDecoder().decode(SavedWorkspace.self, from: XCTUnwrap(prefs.data(forKey: key)))
        XCTAssertEqual(saved.order, [.agent(live.id)])
        XCTAssertEqual(saved.pinnedCount, 1)
        XCTAssertNil(saved.drafts[closed])
        XCTAssertNil(saved.agents?[closed])
        XCTAssertNil(saved.thinkingSelections?[thread])
        XCTAssertTrue(saved.deletedAgentIDs?.contains(thread) == true)
        XCTAssertTrue(saved.deletedAgentIDs?.contains(local.uuidString.lowercased()) == true)
    }

    @MainActor
    func testDeletingRecoveredAgentRetiresOnlyItsOwnHandoff() throws {
        let prefs = isolatedTestPreferences()
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let store = FirstMessageStore(directory: folder)
        let removed = UUID(), keep = UUID(), thread = UUID().uuidString.lowercased()
        let draft = SavedWorkspace.Draft(AgentTask(title: "Untitled task", summary: "", status: .draft,
                                                   workspace: "", model: "fixture"))
        for id in [removed, keep] {
            try store.save(.init(localID: id, threadID: id == removed ? thread : nil, metadata: draft,
                                 entries: [.init(kind: .user, title: "You", body: "fixture")]))
        }
        let runtime = StubRuntime(tasks: [], firstMessageStore: store)
        let state = AppState(tasks: [], runtime: runtime, preferences: prefs)
        _ = try state.deleteAgent(id: thread)
        XCTAssertEqual(try store.load().map(\.localID), [keep])
        let reopened = AppState(tasks: [], runtime: runtime, preferences: prefs)
        XCTAssertEqual(reopened.tasks.map(\.id), [keep.uuidString])
        XCTAssertTrue(reopened.workspaceTabs.deletedAgentIDs.isSuperset(of: [thread, removed.uuidString.lowercased()]))
    }

    @MainActor
    func testFirstRejectedMessageSurvivesRelaunchWithItsAgentTab() async throws {
        let prefs = isolatedTestPreferences()
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let runtime = RejectingRuntime(tasks: [], firstMessageStore: .init(directory: folder))
        let state = AppState(tasks: [], runtime: runtime, preferences: prefs)
        let id = state.presentNewAgent().id
        XCTAssertTrue(state.openWorkspaceTabs.isEmpty)
        XCTAssertTrue(try XCTUnwrap(runtime.firstMessageStore).load().isEmpty)
        let accepted = await state.submit(prompt: "first delivery fixture", toTaskID: id)
        XCTAssertFalse(accepted)
        let expected = try XCTUnwrap(state.selectedTask).entries
        XCTAssertEqual(expected.map(\.kind), [.user, .system])

        let reopened = AppState(tasks: [], runtime: runtime, preferences: prefs)
        await reopened.startRuntime()
        XCTAssertEqual(reopened.selectedTaskID, id)
        XCTAssertEqual(reopened.openWorkspaceTabs, [.agent(id)])
        XCTAssertEqual(reopened.selectedTask?.entries, expected)
        reopened.closeWorkspaceTab(.agent(id))
        let closed = AppState(tasks: [], runtime: runtime, preferences: prefs)
        await closed.startRuntime()
        XCTAssertTrue(closed.openWorkspaceTabs.isEmpty)
        XCTAssertNil(closed.selectedTaskID)
        XCTAssertEqual(closed.tasks.first(where: { $0.id == id })?.entries, expected)
    }

    @MainActor
    func testFirstMessageHandoffRequiresTheSavedThreadAndItsFirstUserMessage() async throws {
        let prefs = isolatedTestPreferences()
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = FirstMessageStore(directory: directory)
        let state = AppState(tasks: [], runtime: StubRuntime(tasks: [], firstMessageStore: store), preferences: prefs)
        state.createTask()
        let local = try XCTUnwrap(state.selectedTaskID)
        let workspaceKey = "Computa.Workspace.OpenTabs.v2"
        let beforeBinding = try XCTUnwrap(prefs.data(forKey: workspaceKey))
        let prompt = "identical text in two conversations"
        let sent = await state.submit(prompt: prompt, toTaskID: local)
        XCTAssertTrue(sent)
        let thread = UUID().uuidString.lowercased()
        state.apply(.taskThreadBound(taskID: local, threadID: thread))
        func history(_ id: String, _ entries: [TimelineEntry]) -> AgentTask {
            AgentTask(id: id, runtimeThreadID: id, title: "Saved", summary: "", status: .completed,
                      workspace: "", model: "fixture", entries: entries)
        }
        let turns = [TimelineEntry(kind: .user, title: "You", body: prompt),
                     TimelineEntry(kind: .assistant, title: "Assistant", body: "durable answer")]
        let other = history(UUID().uuidString.lowercased(), turns)
        // Simulate a kill after the binding reached the transcript file but before preferences caught up.
        prefs.set(beforeBinding, forKey: workspaceKey)
        let missing = AppState(tasks: [], runtime: StubRuntime(tasks: [other], firstMessageStore: store), preferences: prefs)
        await missing.startRuntime()
        XCTAssertEqual(missing.openWorkspaceTabs, [.agent(thread)])
        XCTAssertFalse(missing.tasks.contains { $0.id == local })
        XCTAssertEqual(missing.selectedTask?.entries.first?.body, prompt)
        XCTAssertEqual(missing.selectedTask?.entries.last?.title, "Prompt delivery unconfirmed")
        let misplaced = await missing.submit(prompt: "must not start a different thread", toTaskID: thread)
        XCTAssertFalse(misplaced)
        XCTAssertEqual(try store.load().count, 1)

        let restored = AppState(tasks: [], runtime: StubRuntime(tasks: [other, history(thread, turns)],
                                                                firstMessageStore: store), preferences: prefs)
        await restored.startRuntime()
        XCTAssertEqual(restored.openWorkspaceTabs, [.agent(thread)])
        XCTAssertEqual(restored.selectedTask?.entries, turns)
        XCTAssertTrue(try store.load().isEmpty)
    }

    @MainActor
    func testAdvancedInterfaceDetailsAreOptIn() {
        let state = AppState(tasks: [], preferences: isolatedTestPreferences())
        XCTAssertFalse(state.isInspectorPresented)
        XCTAssertFalse(state.showToolPayloads)

        state.isInspectorPresented = true
        state.showToolPayloads = true
        let snapshot = WebUISnapshot(state: state)
        XCTAssertTrue(snapshot.isInspectorPresented)
        XCTAssertTrue(snapshot.showToolPayloads)
    }

    @MainActor
    func testReusableAgentStartsIsolatedThreadInSameSlotAndRetainsHistoryAcrossLaunch() async throws {
        let prefs = isolatedTestPreferences()
        let runtime = FreshConversationFixture()
        let original = AgentTask(runtimeThreadID: UUID().uuidString.lowercased(), title: "First review", summary: "",
            status: .completed, workspace: "/tmp", model: LocalModelCatalog.defaultModelID,
            entries: [.init(kind: .user, title: "You", body: "old-private-marker")])
        let second = AgentTask(title: "Other", summary: "", status: .draft, workspace: "", model: "other")
        let state = AppState(tasks: [original, second], runtime: runtime, preferences: prefs)
        state.selectTask(second.id)
        state.selectTask(original.id)
        let order = state.openWorkspaceTabs
        state.saveAgentSettings(taskID: original.id, name: "Reviewer", instructions: "Prefer concise answers.")
        let identity = try XCTUnwrap(WebUISnapshot(state: state).selectedAgentProfile?.id)
        state.startFresh(taskID: second.id)
        XCTAssertEqual(state.selectedTaskID, original.id)
        state.startFresh(taskID: original.id)
        let fresh = try XCTUnwrap(state.selectedTask)
        XCTAssertNotEqual(fresh.id, original.id)
        XCTAssertEqual(state.openWorkspaceTabs, order.map { $0 == .agent(original.id) ? .agent(fresh.id) : $0 })
        XCTAssertTrue(fresh.entries.isEmpty)
        XCTAssertNil(fresh.runtimeThreadID)
        XCTAssertEqual(fresh.model, original.model)
        XCTAssertEqual(fresh.workspace, original.workspace)
        state.startFresh(taskID: original.id)
        XCTAssertEqual(state.tasks.count, 3)
        let restored = AppState(tasks: [original, second], runtime: runtime, preferences: prefs)
        XCTAssertEqual(restored.selectedTaskID, fresh.id)
        XCTAssertEqual(WebUISnapshot(state: restored).selectedAgentProfile?.id, identity)
        let sent = await restored.submit(prompt: "Review this", toTaskID: fresh.id)
        XCTAssertTrue(sent)
        let delivery = await runtime.delivery
        XCTAssertEqual(delivery?.id, fresh.id)
        XCTAssertEqual(delivery?.model, original.model)
        XCTAssertEqual(delivery?.prompt, "Review this\n\nSaved agent instructions\nPrefer concise answers.")
        let directory = await runtime.workspace
        XCTAssertEqual(directory?.path, original.workspace)
        XCTAssertEqual(directory?.id, fresh.id)
        let bound = UUID().uuidString.lowercased()
        restored.apply(.taskThreadBound(taskID: fresh.id, threadID: bound))
        let loaded = AgentTask(id: bound, runtimeThreadID: bound, title: "Review this", summary: "",
            status: .completed, workspace: fresh.workspace, model: fresh.model)
        let reopened = AppState(tasks: [original, loaded, second], runtime: runtime, preferences: prefs)
        let profile = try XCTUnwrap(WebUISnapshot(state: reopened).selectedAgentProfile)
        XCTAssertEqual(profile.id, identity)
        XCTAssertEqual(profile.name, "Reviewer")
        XCTAssertEqual(profile.history, [.init(id: try XCTUnwrap(original.runtimeThreadID), title: original.title)])
        reopened.openAgentHistory(taskID: bound, conversationID: "unrelated")
        XCTAssertEqual(reopened.selectedTaskID, bound)
        reopened.openAgentHistory(taskID: bound, conversationID: profile.history[0].id)
        XCTAssertEqual(reopened.selectedTask?.entries.first?.body, "old-private-marker")
        XCTAssertTrue(reopened.openWorkspaceTabs.contains(.agent(bound)))
        XCTAssertNil(WebUISnapshot(state: reopened).selectedAgentProfile)
    }

    @MainActor
    func testStartFreshRefusesActiveQueuedOrUnboundConversations() {
        let task = AgentTask(runtimeThreadID: UUID().uuidString.lowercased(), title: "Active", summary: "",
            status: .running, workspace: "", model: "fixture")
        let state = AppState(tasks: [task], preferences: isolatedTestPreferences())
        state.startFresh(taskID: task.id)
        XCTAssertEqual(state.selectedTaskID, task.id)
        state.apply(.taskStatusChanged(taskID: task.id, status: .completed))
        state.queuedPrompts[task.id] = [QueuedPrompt(text: "pending")]
        state.startFresh(taskID: task.id)
        XCTAssertEqual(state.selectedTaskID, task.id)
        state.queuedPrompts[task.id] = []
        state.startFresh(taskID: task.id)
        let fresh = state.selectedTaskID!
        state.startFresh(taskID: fresh)
        XCTAssertEqual(state.selectedTaskID, fresh)
        XCTAssertEqual(state.tasks.count, 2)
    }

    func testLocalQwenConfigurationFitsAConstrainedLocalContext() {
        let configuration = CodexAppServerRuntime.Configuration.localQwen

        XCTAssertEqual(configuration.modelProvider, "lmstudio")
        XCTAssertEqual(configuration.model, "lmstudio-community/Qwen3.5-4B-MLX-4bit")
        XCTAssertEqual(configuration.reasoningEffort, "medium")
        XCTAssertLessThan(configuration.baseInstructions.utf8.count, 1_024)
        XCTAssertTrue(configuration.codexHomePath.hasSuffix("/LocalCodex/CodexHome"))
        XCTAssertNotEqual(
            configuration.codexHomePath,
            FileManager.default.homeDirectoryForCurrentUser
                .appendingPathComponent(".codex", isDirectory: true)
                .path
        )
    }

    func testLocalThreadConfigUsesModelSpecificContextLimits() {
        let expectedLimits: [(modelID: String, window: Int, compactLimit: Int)] = [
            ("mlx-community/Qwen3.8-27B-4bit", 4096, 3072),
            ("lmstudio-community/Qwen3.6-35B-A3B-MLX-4bit", 4096, 3072),
            ("lmstudio-community/Qwen3.5-9B-MLX-4bit", 16384, 12288),
            ("lmstudio-community/Qwen3.5-4B-MLX-4bit", 16384, 12288),
            ("unlisted/model", 4096, 3072),
        ]

        for limits in expectedLimits {
            let config = CodexAppServerRuntime.localThreadConfig(for: limits.modelID)
            XCTAssertEqual(config["model_context_window"] as? Int, limits.window, limits.modelID)
            XCTAssertEqual(
                config["model_auto_compact_token_limit"] as? Int,
                limits.compactLimit,
                limits.modelID
            )
            XCTAssertEqual(config["web_search"] as? String, "disabled", limits.modelID)
        }
    }

    func testLoadedThreadCanSwitchOnlyBetweenModelsWithTheSameContextLimits() {
        let constrainedModel = "mlx-community/Qwen3.8-27B-4bit"
        let constrained = LocalThreadContext.forModel(constrainedModel)
        let nineB = LocalThreadContext.forModel("lmstudio-community/Qwen3.5-9B-MLX-4bit")
        let computerUse = LocalThreadContext.forModel("lmstudio-community/Qwen3.5-4B-MLX-4bit")

        XCTAssertEqual(nineB, computerUse)
        XCTAssertTrue(nineB.supportsModelSwitch(to: "lmstudio-community/Qwen3.5-9B-MLX-4bit"))
        XCTAssertTrue(computerUse.supportsModelSwitch(to: "lmstudio-community/Qwen3.5-4B-MLX-4bit"))
        XCTAssertTrue(nineB.supportsModelSwitch(to: "lmstudio-community/Qwen3.5-4B-MLX-4bit"))
        XCTAssertTrue(computerUse.supportsModelSwitch(to: "lmstudio-community/Qwen3.5-9B-MLX-4bit"))
        XCTAssertFalse(computerUse.supportsModelSwitch(to: constrainedModel))
        XCTAssertFalse(constrained.supportsModelSwitch(to: "lmstudio-community/Qwen3.5-4B-MLX-4bit"))
        XCTAssertFalse(constrained.supportsModelSwitch(to: "lmstudio-community/Qwen3.5-9B-MLX-4bit"))
        XCTAssertFalse(nineB.supportsModelSwitch(to: constrainedModel))
        // A still-loaded legacy 8K context is not silently relabeled 16K.
        // Cold resume after restarting the owned runtime applies the new config
        // to the same persisted thread, without requiring a new user task.
        XCTAssertFalse(LocalThreadContext.expanded.supportsModelSwitch(to: "lmstudio-community/Qwen3.5-4B-MLX-4bit"))
        XCTAssertFalse(LocalThreadContext.expanded.supportsModelSwitch(to: "lmstudio-community/Qwen3.5-9B-MLX-4bit"))
    }

    @MainActor
    func testSubmittingComposerAppendsLocalUserEntry() async {
        let state = AppState(tasks: [
            AgentTask(
                title: "Test task",
                summary: "Before",
                status: .draft,
                workspace: "/tmp",
                model: "Test model"
            )
        ], preferences: isolatedTestPreferences())

        state.composerText = "  Inspect the workspace  "

        let submitted = await state.submitComposer()

        XCTAssertTrue(submitted)
        XCTAssertEqual(state.selectedTask?.entries.count, 1)
        XCTAssertEqual(state.selectedTask?.entries.first?.body, "Inspect the workspace")
        XCTAssertEqual(state.selectedTask?.status, .waiting)
        XCTAssertTrue(state.composerText.isEmpty)
    }

    @MainActor
    func testRelaunchRestoresExactSelectedModelIndependentOfEffortAndThreadOwner() async throws {
        let choice = LocalModelOption(id: "cli/codex/model/fixture-exact", label: "Exact", detail: "", highMemory: false,
                                      thinkingEfforts: ["high"], defaultThinkingEffort: nil)
        let alternate = LocalModelOption(id: "cli/codex/model/other-exact", label: "Other", detail: "", highMemory: false,
                                         thinkingEfforts: ["high"], defaultThinkingEffort: nil)
        let recorder = ModelSubmissionRecorder()
        let prefs = isolatedTestPreferences()
        let cli = AgentTask(id: "cli", runtimeThreadID: UUID().uuidString, title: "CLI", summary: "", status: .completed,
                            workspace: "/tmp", model: "cli/codex/model/old")
        let local = AgentTask(id: "local", runtimeThreadID: UUID().uuidString, title: "Local", summary: "", status: .completed,
                              workspace: "/tmp", model: LocalModelCatalog.defaultModelID)
        let runtime = ModelRecordingRuntime(recorder: recorder, catalog: [choice, alternate], history: [cli, local])
        do {
            let state = AppState(tasks: [cli, local], runtime: runtime, preferences: prefs)
            await state.refreshInstalledCLIModels()
            XCTAssertTrue(state.setTaskModel(choice.id, taskID: cli.id, thinkingEffort: "high"))
            XCTAssertTrue(state.setTaskModel(choice.id, taskID: cli.id)) // clearing effort must not erase the model
            XCTAssertTrue(state.setTaskModel(alternate.id, taskID: local.id, thinkingEffort: "high"))
            _ = await state.shutdownRuntime() // quit before sending either change
        }
        let reopened = AppState(tasks: [], runtime: runtime, preferences: prefs)
        await reopened.startRuntime()
        XCTAssertEqual(reopened.tasks.map(\.model), [choice.id, alternate.id])
        XCTAssertEqual(reopened.tasks.map(\.thinkingEffort), [nil, "high"])
        XCTAssertFalse(reopened.needsCrossProviderHandoff(for: reopened.tasks[0]))
        XCTAssertTrue(reopened.needsCrossProviderHandoff(for: reopened.tasks[1]))
        reopened.apply(.taskUpserted(local))
        XCTAssertEqual(reopened.tasks.last?.model, alternate.id)
        XCTAssertEqual(reopened.boundModelByTask[local.id], local.model)
        let accepted = await reopened.submit(prompt: "Verify the saved selection", toTaskID: cli.id)
        XCTAssertTrue(accepted)
        let submitted = await recorder.lastSubmission()
        XCTAssertEqual(submitted?.modelID, choice.id)
        XCTAssertEqual(submitted?.taskID, cli.id)
        _ = await reopened.shutdownRuntime()
    }

    @MainActor
    func testThinkingEffortIsScopedToItsChatAndNewAgentsInheritTheLastChoice() async throws {
        let option = LocalModelOption(id: "cli/codex/model/fixture", label: "Fixture", detail: "", highMemory: false,
                                      thinkingEfforts: ["low", "high"], defaultThinkingEffort: "low")
        let runtime = ModelRecordingRuntime(recorder: ModelSubmissionRecorder(), catalog: [option])
        let prefs = isolatedTestPreferences()
        let task = AgentTask(id: "first", runtimeThreadID: UUID().uuidString, title: "First", summary: "", status: .completed,
                             workspace: "/tmp", model: option.id)
        let other = AgentTask(id: "second", runtimeThreadID: UUID().uuidString, title: "Second", summary: "", status: .completed,
                              workspace: "/tmp", model: option.id)
        let state = AppState(tasks: [task, other], runtime: runtime, preferences: prefs)
        await state.refreshInstalledCLIModels()
        XCTAssertTrue(state.setTaskModel(option.id, taskID: task.id, thinkingEffort: "high"))
        XCTAssertFalse(state.setTaskModel(option.id, taskID: task.id, thinkingEffort: "unavailable"))
        XCTAssertTrue(state.setTaskModel(option.id, taskID: other.id, thinkingEffort: "low"))
        let snapshot = WebUISnapshot(state: state)
        XCTAssertEqual(snapshot.tasks.map(\.thinkingEffort), ["high", "low"])
        XCTAssertEqual(state.presentNewAgent().thinkingEffort, "low")
        let relaunched = AppState(tasks: [], runtime: runtime, preferences: prefs)
        relaunched.replaceTasks(with: [task, other])
        XCTAssertEqual(relaunched.tasks.map(\.thinkingEffort), ["high", "low"])
        await relaunched.refreshInstalledCLIModels()
        XCTAssertTrue(relaunched.setTaskModel(option.id, taskID: task.id))
        XCTAssertNil(relaunched.tasks.first?.thinkingEffort)
        XCTAssertNil(relaunched.defaultThinkingEffort)
        XCTAssertEqual(relaunched.tasks.last?.thinkingEffort, "low")
    }

    @MainActor
    func testCodexSignOutAndSwitchAccountResetUsageAndReloadAccountModels() async throws {
        let modelA = LocalModelOption(id: "cli/codex/model/account-a", label: "Codex CLI / Account A", detail: "", highMemory: false)
        let modelB = LocalModelOption(id: "cli/codex/model/account-b", label: "Codex CLI / Account B", detail: "", highMemory: false)
        let runtime = SwitchableCodexRuntime(
            models: .success([modelA]),
            usage: CodexCLIUsage.Report(revision: 1, buckets: [.init(id: "codex", label: "Codex", primary: .init(usedPercent: 100, windowDurationMins: 300, resetsAt: nil), secondary: nil)])
        )
        let task = AgentTask(id: "codex-task", runtimeThreadID: UUID().uuidString, title: "Codex", summary: "",
                             status: .completed, workspace: "/tmp", model: modelA.id)
        let state = AppState(tasks: [task], runtime: runtime, preferences: isolatedTestPreferences())
        await state.refreshInstalledCLIModels()
        await state.refreshCodexCLIUsage(taskID: task.id)
        XCTAssertEqual(state.codexCLIUsage?.first?.primary?.usedPercent, 100)
        XCTAssertEqual(WebUISnapshot(state: state).providerSetups.first { $0.route == InstalledCodexCLI.route }?.connected, true)

        // Busy turns block account switching and sign-out; non-Codex routes reject them.
        var intents: [(String, ProviderCLISetup.Intent)] = []
        state.performCLISetup = { route, intent in
            intents.append((route, intent))
        }
        state.activeTurnTaskIDs.insert("busy-agent")
        state.manageCLISetup(route: InstalledCodexCLI.route, operation: "signOut")
        state.manageCLISetup(route: InstalledCodexCLI.route, operation: "switchAccount")
        XCTAssertTrue(intents.isEmpty)
        state.activeTurnTaskIDs.remove("busy-agent")
        state.manageCLISetup(route: ProviderCLI.claude.route, operation: "signOut")
        state.manageCLISetup(route: ProviderCLI.claude.route, operation: "switchAccount")
        XCTAssertTrue(intents.isEmpty)

        // Sign out clears cached usage, reports `.checking` (not Terminal `.settingUp`), and lands in `.signInRequired`.
        var finishSignOut: CheckedContinuation<Void, Never>?
        state.performCLISetup = { route, intent in
            intents.append((route, intent))
            await withCheckedContinuation { finishSignOut = $0 }
            await runtime.setState(models: .failure(InstalledCodexCLI.Failure.signedOut),
                                   usage: CodexCLIUsage.Report(revision: 2, buckets: nil))
        }
        state.manageCLISetup(route: InstalledCodexCLI.route, operation: "signOut")
        XCTAssertNil(state.codexCLIUsage)
        XCTAssertEqual(WebUISnapshot(state: state).providerSetups.first { $0.route == InstalledCodexCLI.route }?.checkStatus, .checking)
        let enteredSignOut = await eventLifetimeEventually { finishSignOut != nil }
        XCTAssertTrue(enteredSignOut)
        finishSignOut?.resume()
        let signedOut = await eventLifetimeEventually {
            !state.cliSetupInProgress(InstalledCodexCLI.route) && state.installedCLICheckStatus == .signInRequired
        }
        XCTAssertTrue(signedOut)
        XCTAssertTrue(state.installedCLIOptions.isEmpty)
        XCTAssertNil(state.codexCLIUsage)
        XCTAssertEqual(intents.map(\.1), [.signOut])

        // Already signed out: another signOut is ignored; switchAccount still works and reloads Account B's models + fresh quota.
        state.manageCLISetup(route: InstalledCodexCLI.route, operation: "signOut")
        XCTAssertEqual(intents.count, 1)

        var finishSwitch: CheckedContinuation<Void, Never>?
        state.performCLISetup = { route, intent in
            intents.append((route, intent))
            await withCheckedContinuation { finishSwitch = $0 }
            await runtime.setState(
                models: .success([modelB]),
                usage: CodexCLIUsage.Report(revision: 3, buckets: [.init(id: "codex", label: "Codex", primary: .init(usedPercent: 0, windowDurationMins: 300, resetsAt: nil), secondary: nil)])
            )
        }
        state.manageCLISetup(route: InstalledCodexCLI.route, operation: "switchAccount")
        XCTAssertEqual(WebUISnapshot(state: state).providerSetups.first { $0.route == InstalledCodexCLI.route }?.checkStatus, .settingUp)
        let enteredAccountSwitch = await eventLifetimeEventually { finishSwitch != nil }
        XCTAssertTrue(enteredAccountSwitch)
        finishSwitch?.resume()
        let switched = await eventLifetimeEventually {
            !state.cliSetupInProgress(InstalledCodexCLI.route)
                && state.installedCLIOptions == [modelB]
                && state.codexCLIUsage?.first?.primary?.usedPercent == 0
        }
        XCTAssertTrue(switched)
        XCTAssertNil(state.installedCLICheckStatus)
        XCTAssertEqual(intents.map(\.1), [.signOut, .switchAccount])

        // Cancelling switchAccount after logout still refreshes so old Account B models do not linger.
        state.performCLISetup = { route, intent in
            intents.append((route, intent))
            await runtime.setState(models: .failure(InstalledCodexCLI.Failure.signedOut),
                                   usage: CodexCLIUsage.Report(revision: 4, buckets: nil))
            try await Task.sleep(for: .seconds(30))
        }
        state.manageCLISetup(route: InstalledCodexCLI.route, operation: "switchAccount")
        XCTAssertTrue(state.installedCLIOptions.isEmpty)
        XCTAssertNil(state.codexCLIUsage)
        let enteredSwitch = await eventLifetimeEventually { intents.count == 3 }
        XCTAssertTrue(enteredSwitch)
        state.manageCLISetup(route: InstalledCodexCLI.route, operation: "stopWaiting")
        let cancelled = await eventLifetimeEventually {
            !state.cliSetupInProgress(InstalledCodexCLI.route) && state.installedCLICheckStatus == .signInRequired
        }
        XCTAssertTrue(cancelled)
        XCTAssertTrue(state.installedCLIOptions.isEmpty)
        XCTAssertEqual(state.installedCLIError, ProviderCLISetup.Failure.cancelled.localizedDescription)
    }

    @MainActor
    func testCLISignInTabIsolatesBrowserToolsAutoClosesOnSuccessAndCancelsOnUserClose() async throws {
        let modelA = LocalModelOption(id: "cli/codex/model/account-a", label: "Codex CLI / Account A", detail: "", highMemory: false)
        let modelB = LocalModelOption(id: "cli/codex/model/account-b", label: "Codex CLI / Account B", detail: "", highMemory: false)
        let runtime = SwitchableCodexRuntime(models: .success([modelA]), usage: .init())
        let state = AppState(tasks: [], runtime: runtime, preferences: isolatedTestPreferences())
        await state.refreshInstalledCLIModels()

        // 1. Account switch opens an ephemeral, tool-hidden, non-restorable tab and auto-closes it when login completes.
        var finishSwitch: CheckedContinuation<Void, Never>?
        let authURL = try XCTUnwrap(URL(string: "https://auth.openai.com/oauth/authorize?state=switch"))
        state.performCLISetup = { route, _ in
            try state.openCLISignInTab(route: route, url: authURL, ephemeral: true)
            await withCheckedContinuation { finishSwitch = $0 }
            await runtime.setState(models: .success([modelB]), usage: .init())
        }
        state.manageCLISetup(route: InstalledCodexCLI.route, operation: "switchAccount")
        let openedSwitch = await eventLifetimeEventually { finishSwitch != nil }
        XCTAssertTrue(openedSwitch)
        let switchTab = try XCTUnwrap(state.browserSession.cliSignInTab(for: InstalledCodexCLI.route))
        XCTAssertNil(state.browserSession.browserToolTab(id: switchTab.id))
        XCTAssertNil(state.browserSession.restorablePage(for: switchTab))
        let webView = try XCTUnwrap(state.browserSession.webView(for: switchTab.id))
        XCTAssertFalse(webView.configuration.websiteDataStore.isPersistent)

        finishSwitch?.resume()
        let completed = await eventLifetimeEventually {
            !state.cliSetupInProgress(InstalledCodexCLI.route)
                && state.installedCLIOptions == [modelB]
                && state.browserSession.cliSignInTab(for: InstalledCodexCLI.route) == nil
        }
        XCTAssertTrue(completed)

        // 2. Closing the sign-in tab manually cancels the in-flight CLI login cleanly.
        var sawCancellation = false
        state.performCLISetup = { route, _ in
            try state.openCLISignInTab(route: route, url: authURL, ephemeral: true)
            await runtime.setState(models: .failure(InstalledCodexCLI.Failure.signedOut), usage: .init())
            do {
                try await Task.sleep(for: .seconds(30))
            } catch is CancellationError {
                sawCancellation = true
                throw CancellationError()
            }
        }
        state.manageCLISetup(route: InstalledCodexCLI.route, operation: "switchAccount")
        let openedCancel = await eventLifetimeEventually { state.browserSession.cliSignInTab(for: InstalledCodexCLI.route) != nil }
        XCTAssertTrue(openedCancel)
        let tabToClose = try XCTUnwrap(state.browserSession.cliSignInTab(for: InstalledCodexCLI.route))
        state.browserSession.closeTab(tabToClose.id)
        let cancelled = await eventLifetimeEventually {
            sawCancellation && !state.cliSetupInProgress(InstalledCodexCLI.route) && state.installedCLICheckStatus == .signInRequired
        }
        XCTAssertTrue(cancelled)
    }

    @MainActor
    func testTurnDurationBelongsOnlyToFinalReplyAndStopsAtCompletion() async throws {
        let runtime = ModelRecordingRuntime(recorder: ModelSubmissionRecorder())
        let task = AgentTask(
            id: "timed-task", title: "Timed", summary: "", status: .draft,
            workspace: "/tmp", model: LocalModelCatalog.defaultModelID
        )
        let state = AppState(tasks: [task], runtime: runtime, preferences: isolatedTestPreferences())

        let submitted = await state.submit(prompt: "Explain the result", toTaskID: task.id)
        XCTAssertTrue(submitted)
        let startedAt = try XCTUnwrap(WebUISnapshot(state: state).tasks.first?.activeTurnStartedAt)
        XCTAssertGreaterThan(startedAt, 0)
        state.apply(.taskStatusChanged(taskID: task.id, status: .running))
        state.apply(.timelineEntryAppended(taskID: task.id, entry: TimelineEntry(
            kind: .assistant, title: "Kolmogor", body: "Intermediate thought"
        )))
        state.apply(.timelineEntryAppended(taskID: task.id, entry: TimelineEntry(
            kind: .assistant, title: "Kolmogor", body: "Final answer"
        )))
        state.apply(.taskStatusChanged(taskID: task.id, status: .completed))

        let replies = try XCTUnwrap(state.selectedTask?.entries.filter { $0.kind == .assistant })
        XCTAssertNil(replies.first?.workedForSeconds)
        let duration = try XCTUnwrap(replies.last?.workedForSeconds)
        XCTAssertGreaterThanOrEqual(duration, 0)
        XCTAssertLessThan(duration, 10)
        XCTAssertNil(WebUISnapshot(state: state).tasks.first?.activeTurnStartedAt)
        XCTAssertEqual(WebUISnapshot(state: state).tasks.first?.entries.last?.workedForSeconds, duration)

        state.apply(.taskStatusChanged(taskID: task.id, status: .completed))
        XCTAssertEqual(state.selectedTask?.entries.last?.workedForSeconds, duration)
    }

    @MainActor
    func testTurnDurationIsNotShownForFailedOrAnswerlessTurns() async {
        let runtime = ModelRecordingRuntime(recorder: ModelSubmissionRecorder())
        let task = AgentTask(
            id: "timed-task", title: "Timed", summary: "", status: .draft,
            workspace: "/tmp", model: LocalModelCatalog.defaultModelID
        )
        let state = AppState(tasks: [task], runtime: runtime, preferences: isolatedTestPreferences())

        let firstSubmitted = await state.submit(prompt: "First", toTaskID: task.id)
        XCTAssertTrue(firstSubmitted)
        state.apply(.timelineEntryAppended(taskID: task.id, entry: TimelineEntry(
            kind: .assistant, title: "Kolmogor", body: "Unverified reply"
        )))
        state.apply(.taskStatusChanged(taskID: task.id, status: .waiting))
        XCTAssertNil(state.selectedTask?.entries.last?.workedForSeconds)
        XCTAssertNil(WebUISnapshot(state: state).tasks.first?.activeTurnStartedAt)

        let secondSubmitted = await state.submit(prompt: "Second", toTaskID: task.id)
        XCTAssertTrue(secondSubmitted)
        state.apply(.taskStatusChanged(taskID: task.id, status: .completed))
        XCTAssertNil(state.selectedTask?.entries.last?.workedForSeconds)
        XCTAssertNil(WebUISnapshot(state: state).tasks.first?.activeTurnStartedAt)
    }

    @MainActor
    func testRuntimeDisconnectClearsLiveTurnClockWithoutInventingACompletion() async {
        let runtime = ModelRecordingRuntime(recorder: ModelSubmissionRecorder())
        let task = AgentTask(
            id: "timed-task", title: "Timed", summary: "", status: .draft,
            workspace: "/tmp", model: LocalModelCatalog.defaultModelID
        )
        let state = AppState(tasks: [task], runtime: runtime, preferences: isolatedTestPreferences())
        let submitted = await state.submit(prompt: "Answer me", toTaskID: task.id)
        XCTAssertTrue(submitted)
        state.apply(.taskStatusChanged(taskID: task.id, status: .running))
        XCTAssertNotNil(WebUISnapshot(state: state).tasks.first?.activeTurnStartedAt)

        state.apply(.connectionChanged(.failed(message: "Runtime disconnected")))
        XCTAssertNil(WebUISnapshot(state: state).tasks.first?.activeTurnStartedAt)
        XCTAssertTrue(state.selectedTask?.entries.allSatisfy { $0.workedForSeconds == nil } == true)
    }

    @MainActor
    func testWhitespaceOnlyPromptDoesNotAppendEntry() async {
        let state = AppState(preferences: isolatedTestPreferences())
        let originalCount = state.selectedTask?.entries.count

        state.composerText = "  \n "

        let submitted = await state.submitComposer()

        XCTAssertFalse(submitted)
        XCTAssertEqual(state.selectedTask?.entries.count, originalCount)
    }

    @MainActor
    func testExplicitPromptTargetDoesNotFollowLaterSelection() async {
        let first = AgentTask(
            id: "first",
            title: "First",
            summary: "",
            status: .draft,
            workspace: "/tmp/first",
            model: "Test model"
        )
        let second = AgentTask(
            id: "second",
            title: "Second",
            summary: "",
            status: .draft,
            workspace: "/tmp/second",
            model: "Test model"
        )
        let state = AppState(tasks: [first, second], preferences: isolatedTestPreferences())
        state.selectTask(second.id)

        let submitted = await state.submit(prompt: "For the first task", toTaskID: first.id)

        XCTAssertTrue(submitted)
        XCTAssertEqual(state.tasks.first(where: { $0.id == first.id })?.entries.last?.body, "For the first task")
        XCTAssertTrue(state.tasks.first(where: { $0.id == second.id })?.entries.isEmpty == true)
        XCTAssertEqual(state.selectedTaskID, second.id)
    }

    @MainActor
    func testCreatingTaskSelectsNewDraft() {
        let state = AppState(tasks: [], preferences: isolatedTestPreferences())

        state.createTask()

        XCTAssertEqual(state.tasks.count, 1)
        XCTAssertEqual(state.selectedTask?.status, .draft)
        XCTAssertEqual(state.selectedTask?.model, state.defaultModel)
    }

    @MainActor
    func testSelectedModelIsPassedToRuntimeWithoutChangingOtherTasks() async throws {
        let recorder = ModelSubmissionRecorder()
        let state = AppState(tasks: [], runtime: ModelRecordingRuntime(recorder: recorder), preferences: isolatedTestPreferences())
        state.createTask()
        let firstTaskID = try XCTUnwrap(state.selectedTaskID)
        let fourBID = "lmstudio-community/Qwen3.5-4B-MLX-4bit"
        let nineBID = "lmstudio-community/Qwen3.5-9B-MLX-4bit"

        XCTAssertTrue(state.setTaskModel(fourBID, taskID: firstTaskID))
        let submitted = await state.submit(prompt: "Use the selected model", toTaskID: firstTaskID)
        XCTAssertTrue(submitted)
        let submission = await recorder.lastSubmission()
        XCTAssertEqual(submission?.taskID, firstTaskID)
        XCTAssertEqual(submission?.modelID, fourBID)

        state.createTask()
        let secondTaskID = try XCTUnwrap(state.selectedTaskID)
        XCTAssertTrue(state.setTaskModel(nineBID, taskID: secondTaskID))
        let secondSubmitted = await state.submit(prompt: "Use the other small model", toTaskID: secondTaskID)
        XCTAssertTrue(secondSubmitted)
        let secondSubmission = await recorder.lastSubmission()
        XCTAssertEqual(secondSubmission?.taskID, secondTaskID)
        XCTAssertEqual(secondSubmission?.modelID, nineBID)

        state.createTask()
        XCTAssertEqual(state.selectedTask?.model, state.defaultModel)
        XCTAssertFalse(state.setTaskModel("unlisted/model", taskID: firstTaskID))
    }

    @MainActor
    func testNewChatsRememberLastExplicitPickAcrossTabsAndRelaunch() async throws {
        let preferences = isolatedTestPreferences()
        WebsiteModelCatalog.save([syntheticChatGPTChoice, syntheticQwenChoice], to: preferences)
        let state = AppState(tasks: [], preferences: preferences)
        state.createTask()
        let first = try XCTUnwrap(state.selectedTaskID)
        XCTAssertTrue(state.setTaskModel(syntheticChatGPTModelID, taskID: first))
        state.createTask()
        let second = try XCTUnwrap(state.selectedTaskID)
        XCTAssertEqual(state.selectedTask?.model, syntheticChatGPTModelID)
        XCTAssertTrue(state.setTaskModel(syntheticQwenChoice.modelID, taskID: second))

        state.selectTask(first)
        XCTAssertEqual(state.selectedTask?.model, syntheticChatGPTModelID)
        XCTAssertEqual(state.defaultModel, syntheticQwenChoice.modelID)
        XCTAssertFalse(state.setTaskModel("unlisted/model", taskID: first))
        state.createTask()
        XCTAssertEqual(state.selectedTask?.model, syntheticQwenChoice.modelID)

        state.selectTask(first)
        XCTAssertTrue(state.setTaskModel(syntheticChatGPTModelID, taskID: first))
        XCTAssertEqual(state.tasks.first { $0.id == second }?.model, syntheticQwenChoice.modelID)
        let recorder = ModelSubmissionRecorder()
        let reopened = AppState(tasks: [], runtime: ModelRecordingRuntime(recorder: recorder), preferences: preferences)
        reopened.createTask()
        let fresh = try XCTUnwrap(reopened.selectedTaskID)
        let accepted = await reopened.submit(prompt: "hi", toTaskID: fresh)
        XCTAssertTrue(accepted)
        let submission = await recorder.lastSubmission()
        XCTAssertEqual(submission?.taskID, fresh)
        XCTAssertEqual(submission?.modelID, syntheticChatGPTModelID)
    }

    func testCatalogIncludesBothQwen35MLX4BitModels() {
        let expectedIDs = [
            "lmstudio-community/Qwen3.5-9B-MLX-4bit",
            "lmstudio-community/Qwen3.5-4B-MLX-4bit",
        ]

        for modelID in expectedIDs {
            let option = LocalModelCatalog.option(for: modelID)
            XCTAssertNotNil(option)
            XCTAssertFalse(option?.highMemory ?? true)
        }
        XCTAssertEqual(LocalModelCatalog.defaultModelID, "lmstudio-community/Qwen3.5-4B-MLX-4bit")
    }

    func testResidentVisualGroundingIsLimitedToModelsWithMemoryHeadroom() {
        XCTAssertTrue(LocalModelCatalog.supportsResidentVisualGrounding(
            "lmstudio-community/Qwen3.5-4B-MLX-4bit"
        ))
        XCTAssertTrue(LocalModelCatalog.supportsResidentVisualGrounding(
            "lmstudio-community/Qwen3.5-9B-MLX-4bit"
        ))
        XCTAssertFalse(LocalModelCatalog.supportsResidentVisualGrounding(
            "mlx-community/Qwen3.8-27B-4bit"
        ))
        XCTAssertFalse(LocalModelCatalog.supportsResidentVisualGrounding(
            "lmstudio-community/Qwen3.6-35B-A3B-MLX-4bit"
        ))
    }

    @MainActor
    func testComputaRetainsLegacyModelPreference() throws {
        let suiteName = "ComputaTests.LegacyPreference.\(UUID().uuidString)"
        let preferences = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { preferences.removePersistentDomain(forName: suiteName) }
        let modelID = "mlx-community/Qwen3.8-27B-4bit"
        preferences.set(modelID, forKey: "LocalCodex.defaultModelID")

        let state = AppState(tasks: [], preferences: preferences)
        XCTAssertEqual(state.defaultModel, modelID)
        state.createTask()
        XCTAssertEqual(state.selectedTask?.model, modelID)
    }

    @MainActor
    func testDefaultModelSelectionPersistsForNewTasks() throws {
        let suiteName = "ComputaTests.ModelSelection.\(UUID().uuidString)"
        let preferences = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { preferences.removePersistentDomain(forName: suiteName) }
        let alternateID = "lmstudio-community/Qwen3.5-9B-MLX-4bit"

        let state = AppState(tasks: [], preferences: preferences)
        XCTAssertTrue(state.setDefaultModel(alternateID))
        state.createTask()
        XCTAssertEqual(state.selectedTask?.model, alternateID)

        let reopened = AppState(tasks: [], preferences: preferences)
        XCTAssertEqual(reopened.defaultModel, alternateID)
        XCTAssertFalse(reopened.setDefaultModel("unlisted/model"))
        XCTAssertEqual(reopened.defaultModel, alternateID)
    }

    @MainActor
    func testPausedProvidersCannotBeSelectedForNewTasksAndKeepSavedSelections() throws {
        let groq = WebsiteModelChoice(provider: "groq", key: "openai/gpt-oss-20b", label: "GPT OSS 20B")
        let cerebras = APIProviderDefinition(id: "alias", name: "My inference", baseURL: APIProviderDefinition.cerebras.baseURL,
            wireAPI: .chatCompletions, models: [.init(id: "gpt-oss-120b", name: "GPT OSS 120B")])
        let custom = APIProviderDefinition(id: "cerebras", name: "Custom endpoint",
            baseURL: try XCTUnwrap(URL(string: "https://example.test/v1")), wireAPI: .chatCompletions,
            models: [.init(id: "fixture", name: "Fixture")])
        let cerebrasID = APIProviderCatalog.appModelID(providerID: cerebras.id, modelID: "gpt-oss-120b")
        let customID = APIProviderCatalog.appModelID(providerID: custom.id, modelID: "fixture")
        let activeDefault = WebsiteModelCatalog.freshProfileDefaultModelID
        let chatGPT = try XCTUnwrap(WebsiteModelCatalog.choice(for: activeDefault))
        for hidden in [groq.modelID, cerebrasID] {
            let preferences = isolatedTestPreferences()
            WebsiteModelCatalog.save([groq, chatGPT], to: preferences)
            try APIProviderCatalog.save([cerebras, custom], to: preferences)
            preferences.set(hidden, forKey: "LocalCodex.defaultModelID")
            let saved = AgentTask(title: "Saved", summary: "", status: .completed, workspace: "/tmp", model: hidden)
            let state = AppState(tasks: [saved], preferences: preferences)
            XCTAssertEqual(state.defaultModel, activeDefault)
            XCTAssertEqual(state.selectedTask?.model, hidden)
            XCTAssertEqual(state.modelOptions.first { $0.id == hidden }?.selectable, false)
            XCTAssertEqual(state.modelOptions.first { $0.id == hidden }?.available, true)
            XCTAssertNotEqual(state.modelOptions.first { $0.id == customID }?.selectable, false)
            XCTAssertEqual(preferences.string(forKey: "LocalCodex.defaultModelID"), hidden)
            state.createTask()
            let draft = try XCTUnwrap(state.selectedTask)
            XCTAssertEqual(draft.model, activeDefault)
            for option in [groq.modelID, cerebrasID] {
                XCTAssertFalse(state.setTaskModel(option, taskID: draft.id))
                XCTAssertFalse(state.setDefaultModel(option))
            }
            XCTAssertTrue(state.setTaskModel(customID, taskID: draft.id))
            state.selectTask(saved.id)
            XCTAssertEqual(state.selectedTask?.model, hidden)
            XCTAssertTrue(state.setTaskModel(activeDefault, taskID: saved.id))
        }
    }

    @MainActor
    func testModelCannotChangeDuringActiveTurn() throws {
        let state = AppState(tasks: [], preferences: isolatedTestPreferences())
        state.createTask()
        let taskID = try XCTUnwrap(state.selectedTaskID)
        let alternateID = "lmstudio-community/Qwen3.5-9B-MLX-4bit"

        state.activeTurnTaskIDs.insert(taskID)
        XCTAssertFalse(state.setTaskModel(alternateID, taskID: taskID))
        XCTAssertFalse(WebUISnapshot(state: state).tasks.first?.modelSelectable ?? true)

        state.apply(.taskStatusChanged(taskID: taskID, status: .completed))
        XCTAssertTrue(state.setTaskModel(alternateID, taskID: taskID))
        XCTAssertTrue(WebUISnapshot(state: state).tasks.first?.modelSelectable ?? false)
    }

    @MainActor
    func testPermissionInitializationAndRefreshNeverRequestAccess() {
        let permissions = PermissionClientRecorder()
        let state = AppState(tasks: [], permissionClient: permissions, preferences: isolatedTestPreferences())

        state.refreshAutomationPermissions()

        XCTAssertEqual(permissions.currentCalls, 2)
        XCTAssertEqual(permissions.accessibilityRequestCalls, 0)
        XCTAssertEqual(permissions.screenRecordingRequestCalls, 0)
    }

    @MainActor
    func testExplicitPermissionRequestsStaySeparateAndRefreshState() {
        let permissions = PermissionClientRecorder()
        let state = AppState(tasks: [], permissionClient: permissions, preferences: isolatedTestPreferences())

        state.requestAccessibilityPermission()
        XCTAssertEqual(state.automationPermissions.accessibility, .granted)
        XCTAssertEqual(state.automationPermissions.screenRecording, .notGranted)

        state.requestScreenRecordingPermission()
        XCTAssertEqual(state.automationPermissions.accessibility, .granted)
        XCTAssertEqual(state.automationPermissions.screenRecording, .granted)
        XCTAssertEqual(permissions.accessibilityRequestCalls, 1)
        XCTAssertEqual(permissions.screenRecordingRequestCalls, 1)
    }

    @MainActor
    func testInjectedRuntimeReplacesSampleSnapshot() async {
        let liveTask = AgentTask(
            id: "thread-live-1",
            title: "Live app-server thread",
            summary: "Loaded through the swappable runtime boundary",
            status: .running,
            workspace: "/tmp/live",
            model: "Local provider"
        )
        let state = AppState(
            tasks: SampleData.tasks,
            runtime: StubRuntime(tasks: [liveTask]),
            preferences: isolatedTestPreferences()
        )

        await state.startRuntime()

        XCTAssertEqual(state.tasks.map(\.id), ["thread-live-1"])
        XCTAssertEqual(state.selectedTaskID, "thread-live-1")
        XCTAssertEqual(state.connectionState, .connected(provider: "Stub runtime"))
    }

    @MainActor
    func testStartupHistoryKeepsNewDraftPromptModelAndWebSelection() async throws {
        let restored = startupTask("saved")
        let gate = StartupTaskLoadGate()
        let state = AppState(tasks: [], runtime: HeldStartupRuntime(tasks: [restored], gate: gate),
                             preferences: isolatedTestPreferences())
        let startup = Task { await state.startRuntime() }
        await gate.waitUntilLoading()

        state.createTask()
        let firstDraftID = try XCTUnwrap(state.selectedTaskID)
        state.createTask()
        let draftID = try XCTUnwrap(state.selectedTaskID)
        let modelID = "lmstudio-community/Qwen3.5-9B-MLX-4bit"
        XCTAssertTrue(state.setTaskModel(modelID, taskID: draftID))
        let prompt = "Keep this unsent draft exactly.\nSecond line."
        state.composerText = prompt
        // The web composer stores text by task ID; restoration must keep the
        // same selected ID as well as the native composer's pending text.
        let webDrafts = [draftID: prompt]

        await gate.release()
        await startup.value

        XCTAssertEqual(state.tasks.map(\.id), [draftID, firstDraftID, restored.id])
        XCTAssertEqual(state.selectedTaskID, draftID)
        XCTAssertEqual(state.selectedTask?.model, modelID)
        XCTAssertEqual(state.selectedTask?.status, .draft)
        XCTAssertEqual(state.composerText, prompt)
        XCTAssertEqual(webDrafts[try XCTUnwrap(WebUISnapshot(state: state).selectedTaskID)], prompt)
        XCTAssertTrue(state.selectedTask?.entries.isEmpty == true)
        XCTAssertTrue(state.queuedPrompts.isEmpty)
        let submissions = await gate.submissions
        XCTAssertEqual(submissions, 0)
        XCTAssertEqual(state.connectionState, .connected(provider: "Held startup"))

        // Reconciliation applies only to the initial load. An authoritative
        // subsequent snapshot still removes tasks and their selection.
        state.apply(.tasksSnapshot([restored]))
        XCTAssertEqual(state.tasks, [restored])
        XCTAssertEqual(state.selectedTaskID, restored.id)
    }

    @MainActor
    func testStartupHistoryPreservesExistingSelectionAndHydratesUnchangedTasks() async {
        let first = startupTask("first")
        let second = startupTask("second")
        var hydratedSecond = second
        hydratedSecond.entries = [.init(kind: .assistant, title: "Saved reply", body: "Saved history")]
        let gate = StartupTaskLoadGate()
        let state = AppState(tasks: [first, second],
                             runtime: HeldStartupRuntime(tasks: [first, hydratedSecond], gate: gate),
                             preferences: isolatedTestPreferences())
        let startup = Task { await state.startRuntime() }
        await gate.waitUntilLoading()
        state.selectTask(second.id)
        state.composerText = "A follow-up for the selected task"
        await gate.release()
        await startup.value

        XCTAssertEqual(state.tasks, [first, hydratedSecond])
        XCTAssertEqual(state.selectedTaskID, second.id)
        XCTAssertEqual(state.selectedEntryID, hydratedSecond.entries.last?.id)
        XCTAssertEqual(state.composerText, "A follow-up for the selected task")
    }

    @MainActor
    func testStartupHistoryDoesNotOverwriteModelEditOrExplicitDeselection() async {
        let edited = startupTask("edited")
        let restored = startupTask("restored")
        let gate = StartupTaskLoadGate()
        let state = AppState(tasks: [edited],
                             runtime: HeldStartupRuntime(tasks: [edited, restored], gate: gate),
                             preferences: isolatedTestPreferences())
        let startup = Task { await state.startRuntime() }
        await gate.waitUntilLoading()
        let modelID = "lmstudio-community/Qwen3.5-9B-MLX-4bit"
        XCTAssertTrue(state.setTaskModel(modelID, taskID: edited.id))
        state.selectTask(nil)
        await gate.release()
        await startup.value

        XCTAssertEqual(state.tasks.map(\.id), [edited.id, restored.id])
        XCTAssertEqual(state.tasks.first?.model, modelID)
        XCTAssertNil(state.selectedTaskID)
        XCTAssertNil(state.selectedEntryID)
    }

    @MainActor
    func testStartupHistoryPreservesCreateThenDeselectFromEmptyBaseline() async throws {
        let restored = startupTask("saved")
        let gate = StartupTaskLoadGate()
        let state = AppState(tasks: [], runtime: HeldStartupRuntime(tasks: [restored], gate: gate),
                             preferences: isolatedTestPreferences())
        let startup = Task { await state.startRuntime() }
        await gate.waitUntilLoading()
        state.createTask()
        let draftID = try XCTUnwrap(state.selectedTaskID)
        state.selectTask(nil)
        await gate.release()
        await startup.value

        XCTAssertEqual(state.tasks.map(\.id), [draftID, restored.id])
        XCTAssertNil(state.selectedTaskID)
        XCTAssertNil(state.selectedEntryID)
        XCTAssertNil(WebUISnapshot(state: state).selectedTaskID)
        XCTAssertEqual(state.connectionState, .connected(provider: "Held startup"))
    }

    @MainActor
    func testNewerAuthoritativeSnapshotSupersedesStartupEvenWithEmptyBaseline() async {
        let removed = startupTask("removed")
        let newer = startupTask("newer")
        for baseline in [[], [removed]] {
            let gate = StartupTaskLoadGate()
            let state = AppState(tasks: baseline,
                                 runtime: HeldStartupRuntime(tasks: [removed], gate: gate),
                                 preferences: isolatedTestPreferences())
            let startup = Task { await state.startRuntime() }
            await gate.waitUntilLoading()
            // The existing authoritative snapshot path can remove a task that
            // was never in the startup baseline; it must still stay removed.
            state.apply(.tasksSnapshot([newer]))
            state.createTask()
            let expected = state.tasks
            let selected = state.selectedTaskID
            state.composerText = "Typed after the newer snapshot"
            await gate.release()
            await startup.value

            XCTAssertEqual(state.tasks, expected)
            XCTAssertEqual(state.selectedTaskID, selected)
            XCTAssertEqual(state.composerText, "Typed after the newer snapshot")
            XCTAssertFalse(state.tasks.contains { $0.id == removed.id })
            XCTAssertEqual(state.connectionState, .connected(provider: "Held startup"))
        }
    }

    @MainActor
    func testStartupHistoryPreservesNewTaskStreamingDraftOwnership() async throws {
        let restored = startupTask("saved")
        let gate = StartupTaskLoadGate()
        let state = AppState(tasks: [], runtime: HeldStartupRuntime(tasks: [restored], gate: gate),
                             preferences: isolatedTestPreferences())
        let startup = Task { await state.startRuntime() }
        await gate.waitUntilLoading()
        state.createTask()
        let taskID = try XCTUnwrap(state.selectedTaskID)
        state.apply(.taskStatusChanged(taskID: taskID, status: .running))
        state.apply(.assistantMessageDelta(taskID: taskID, itemID: "reply", delta: "First"))
        state.apply(.reasoningMessageUpdated(taskID: taskID, itemID: "reasoning", text: "Working"))
        await gate.release()
        await startup.value
        state.apply(.assistantMessageDelta(taskID: taskID, itemID: "reply", delta: " second"))
        state.apply(.reasoningMessageUpdated(taskID: taskID, itemID: "reasoning", text: "Still working"))

        XCTAssertEqual(state.selectedTaskID, taskID)
        XCTAssertEqual(state.selectedTask?.entries.first(where: { $0.id == "reply" })?.body, "First second")
        XCTAssertEqual(state.selectedTask?.entries.first(where: { $0.id == "reasoning" })?.body, "Still working")
        XCTAssertEqual(state.tasks.last, restored)
    }

    @MainActor
    func testCancelledStartupWaiterKeepsAppOwnedLoadAlive() async {
        let initial = startupTask("initial"), late = startupTask("late")
        let gate = StartupTaskLoadGate()
        let state = AppState(tasks: [initial],
                             runtime: HeldStartupRuntime(tasks: [late], gate: gate),
                             preferences: isolatedTestPreferences())
        let startup = Task { await state.startRuntime() }
        await gate.waitUntilLoading()
        startup.cancel()
        await gate.release()
        await startup.value

        XCTAssertEqual(state.tasks, [late])
        XCTAssertEqual(state.selectedTaskID, late.id)
        XCTAssertEqual(state.connectionState, .connected(provider: "Held startup"))
    }

    @MainActor
    func testShutdownStartupCannotApplyLateHistory() async {
        let initial = startupTask("initial")
        let gate = StartupTaskLoadGate()
        let state = AppState(tasks: [initial],
                             runtime: HeldStartupRuntime(tasks: [startupTask("late")], gate: gate),
                             preferences: isolatedTestPreferences())
        let startup = Task { await state.startRuntime() }
        await gate.waitUntilLoading()
        _ = await state.shutdownRuntime()
        await gate.release()
        await startup.value

        XCTAssertEqual(state.tasks, [initial])
        XCTAssertEqual(state.selectedTaskID, initial.id)
        XCTAssertEqual(state.connectionState, .disconnected)
    }

    private func startupTask(_ id: String) -> AgentTask {
        AgentTask(id: id, title: id, summary: "Saved task", status: .completed,
                  workspace: "No workspace selected", model: LocalModelCatalog.defaultModelID)
    }

    @MainActor
    func testRejectedTurnKeepsConnectedTransportAndMarksTaskFailedWithoutClaimingNonDelivery() async {
        let task = AgentTask(
            id: "thread-live-2",
            title: "Offline model",
            summary: "Before",
            status: .draft,
            workspace: "/tmp/live",
            model: "Local provider"
        )
        let state = AppState(tasks: [task], runtime: RejectingRuntime(tasks: [task]), preferences: isolatedTestPreferences())
        await state.startRuntime()
        state.composerText = "Try the local model"

        let submitted = await state.submitComposer()

        XCTAssertTrue(submitted, "The native queue retains the accepted prompt even when delivery fails")
        XCTAssertEqual(state.queuedPrompts[task.id]?.first?.status, .failed)
        XCTAssertTrue(state.pausedQueueTaskIDs.contains(task.id))
        XCTAssertEqual(state.connectionState, .connected(provider: "Rejecting runtime"))
        XCTAssertEqual(state.selectedTask?.status, .failed)
        XCTAssertEqual(state.selectedTask?.entries.last?.title, "Agent error")
        XCTAssertEqual(state.queuedPrompts[task.id]?.first?.deliveryUncertain, true,
                       "A generic runtime error does not prove that delivery never occurred")
    }

    @MainActor
    func testCancelledSubmissionRemainsWaitingAndRequiresExplicitQueueRecovery() async {
        let task = AgentTask(id: "cancelled-submission", title: "Cancelled", summary: "Before",
                             status: .draft, workspace: "/tmp", model: "Local provider")
        let runtime = RejectingRuntime(tasks: [task], cancelSubmission: true)
        let state = AppState(tasks: [task], runtime: runtime, preferences: isolatedTestPreferences())
        await state.startRuntime()

        let accepted = await state.submitOrQueue(prompt: "Cancel this submission", toTaskID: task.id)

        XCTAssertTrue(accepted, "The accepted local prompt is retained for explicit recovery")
        XCTAssertEqual(state.selectedTask?.status, .waiting)
        XCTAssertEqual(state.selectedTask?.entries.last?.title, "Prompt delivery unconfirmed")
        XCTAssertEqual(state.queuedPrompts[task.id]?.first?.status, .failed)
        XCTAssertEqual(state.queuedPrompts[task.id]?.first?.deliveryUncertain, true,
                       "Cancellation alone cannot prove the remote turn was never accepted")
        XCTAssertTrue(state.pausedQueueTaskIDs.contains(task.id))
        XCTAssertFalse(state.activeTurnTaskIDs.contains(task.id))
        XCTAssertFalse(state.isBusy(taskID: task.id))
        XCTAssertEqual(state.connectionState, .connected(provider: runtime.providerName))
    }

    @MainActor
    func testStopTargetsOnlyRunningTaskAndWaitsForAuthoritativeStatus() async {
        let first = AgentTask(
            id: "thread-running",
            title: "Running task",
            summary: "Before",
            status: .running,
            workspace: "/tmp/first",
            model: "Local provider"
        )
        let second = AgentTask(
            id: "thread-inactive",
            title: "Waiting task",
            summary: "Before",
            status: .waiting,
            workspace: "/tmp/second",
            model: "Local provider"
        )
        let recorder = InterruptionRecorder()
        let state = AppState(
            tasks: [first, second],
            runtime: InterruptionRecordingRuntime(recorder: recorder),
            preferences: isolatedTestPreferences()
        )
        let approval = ActionApprovalRequest(
            id: "pending-for-first",
            taskID: first.id,
            kind: .computerUse,
            title: "Pending action",
            summary: "Before stop",
            details: "Native decision"
        )
        state.apply(.approvalRequested(approval))

        let inactiveStop = await state.interrupt(taskID: second.id)
        let runningStop = await state.interrupt(taskID: first.id)
        XCTAssertFalse(inactiveStop)
        XCTAssertTrue(runningStop)
        XCTAssertEqual(state.tasks.first?.status, .running)
        XCTAssertTrue(state.interruptingTaskIDs.contains(first.id))
        let duplicateStop = await state.interrupt(taskID: first.id)
        let recordedTaskIDs = await recorder.recordedTaskIDs()
        XCTAssertFalse(duplicateStop)
        XCTAssertEqual(recordedTaskIDs, [first.id])

        state.apply(.taskStatusChanged(taskID: first.id, status: .waiting))
        XCTAssertFalse(state.interruptingTaskIDs.contains(first.id))
        XCTAssertTrue(state.pendingApprovals.isEmpty)
        XCTAssertEqual(state.tasks.first?.status, .waiting)
    }

    @MainActor
    func testFailedStopCanBeRetriedAndDoesNotChangeTaskStatus() async {
        let task = AgentTask(
            id: "thread-stop-failure",
            title: "Running task",
            summary: "Before",
            status: .running,
            workspace: "/tmp/workspace",
            model: "Local provider"
        )
        let recorder = InterruptionRecorder()
        let state = AppState(
            tasks: [task],
            runtime: InterruptionRecordingRuntime(recorder: recorder, shouldFail: true),
            preferences: isolatedTestPreferences()
        )

        let firstStop = await state.interrupt(taskID: task.id)
        XCTAssertFalse(firstStop)
        XCTAssertFalse(state.interruptingTaskIDs.contains(task.id))
        XCTAssertEqual(state.selectedTask?.status, .running)
        XCTAssertEqual(state.selectedTask?.entries.last?.title, "Could not stop task")
        XCTAssertTrue(state.selectedTask?.entries.last?.body.contains("Stop request was rejected") == true)
        let retryStop = await state.interrupt(taskID: task.id)
        let recordedTaskIDs = await recorder.recordedTaskIDs()
        XCTAssertFalse(retryStop)
        XCTAssertEqual(recordedTaskIDs, [task.id, task.id])
    }

    @MainActor
    func testApprovalRequestCanBeAllowedOnceThroughRuntime() async {
        let task = AgentTask(
            id: "thread-approval",
            title: "Approval",
            summary: "Waiting",
            status: .running,
            workspace: "/tmp/live",
            model: "Local provider"
        )
        let recorder = ApprovalRecorder()
        let state = AppState(
            tasks: [task],
            runtime: ApprovalRecordingRuntime(tasks: [task], recorder: recorder),
            preferences: isolatedTestPreferences()
        )
        await state.startRuntime()
        let request = ActionApprovalRequest(
            id: "approval-1",
            taskID: task.id,
            kind: .command,
            title: "Run this command?",
            summary: "swift test",
            details: "/tmp/live"
        )
        state.apply(.approvalRequested(request))

        await state.resolveApproval(request, approved: true)

        XCTAssertTrue(state.pendingApprovals.isEmpty)
        let resolution = await recorder.lastResolution()
        XCTAssertEqual(resolution?.requestID, "approval-1")
        XCTAssertEqual(resolution?.approved, true)
    }

    @MainActor
    func testApprovalGateIsRemovedForAMainRunLoopTurnBeforeRuntimeResolution() async {
        let task = AgentTask(
            id: "thread-approval-ordering",
            title: "Approval ordering",
            summary: "Waiting",
            status: .running,
            workspace: "/tmp/live",
            model: "Local provider"
        )
        let recorder = ApprovalInvocationRecorder()
        let probe = ApprovalInvocationProbe()
        let runtime = ApprovalObservingRuntime(
            tasks: [task],
            recorder: recorder,
            observation: { requestID in
                probe.observe(requestID: requestID)
            }
        )
        let state = AppState(tasks: [task], runtime: runtime, preferences: isolatedTestPreferences())
        probe.state = state
        await state.startRuntime()
        let request = ActionApprovalRequest(
            id: "approval-ordering-1",
            taskID: task.id,
            kind: .computerUse,
            title: "Control Chrome?",
            summary: "Press the exact button",
            details: "AXPress"
        )
        state.apply(.approvalRequested(request))
        DispatchQueue.main.async {
            probe.queuedMainTurnDidRun = true
        }

        await state.resolveApproval(request, approved: true)

        let invocation = await recorder.lastInvocation()
        XCTAssertEqual(invocation?.requestID, request.id)
        XCTAssertEqual(invocation?.approved, true)
        XCTAssertEqual(invocation?.observation.requestWasPending, false)
        XCTAssertEqual(invocation?.observation.queuedMainTurnDidRun, true)
        XCTAssertTrue(state.pendingApprovals.isEmpty)
        XCTAssertTrue(state.resolvingApprovalIDs.isEmpty)
    }

    @MainActor
    func testApprovalResolutionFailureRestoresRequestAndRecordsFailure() async {
        let task = AgentTask(
            id: "thread-approval-error",
            title: "Approval failure",
            summary: "Waiting",
            status: .running,
            workspace: "/tmp/live",
            model: "Local provider"
        )
        let recorder = ApprovalInvocationRecorder()
        let probe = ApprovalInvocationProbe()
        let runtime = ApprovalObservingRuntime(
            tasks: [task],
            recorder: recorder,
            shouldFail: true,
            observation: { requestID in
                probe.observe(requestID: requestID)
            }
        )
        let state = AppState(tasks: [task], runtime: runtime, preferences: isolatedTestPreferences())
        probe.state = state
        await state.startRuntime()
        let request = ActionApprovalRequest(
            id: "approval-error-1",
            taskID: task.id,
            kind: .command,
            title: "Run this command?",
            summary: "swift test",
            details: "/tmp/live"
        )
        state.apply(.approvalRequested(request))

        await state.resolveApproval(request, approved: true)

        let invocation = await recorder.lastInvocation()
        XCTAssertEqual(invocation?.observation.requestWasPending, false)
        XCTAssertEqual(state.pendingApprovals, [request])
        XCTAssertTrue(state.resolvingApprovalIDs.isEmpty)
        XCTAssertEqual(state.tasks[0].entries.last?.title, "Approval could not be resolved")
        XCTAssertEqual(state.tasks[0].entries.last?.body, "The approval response could not be delivered.")
    }

    @MainActor
    func testResolvedApprovalIsNotRestoredWhenRuntimeThenThrows() async {
        let task = AgentTask(
            id: "thread-approval-resolved-before-error",
            title: "Approval",
            summary: "Waiting",
            status: .running,
            workspace: "/tmp/live",
            model: "Local provider"
        )
        let recorder = ApprovalInvocationRecorder()
        let probe = ApprovalInvocationProbe()
        let runtime = ApprovalObservingRuntime(
            tasks: [task],
            recorder: recorder,
            shouldFail: true,
            observation: { requestID in
                probe.state?.apply(.approvalResolved(requestID: requestID))
                return probe.observe(requestID: requestID)
            }
        )
        let state = AppState(tasks: [task], runtime: runtime, preferences: isolatedTestPreferences())
        probe.state = state
        await state.startRuntime()
        let request = ActionApprovalRequest(
            id: "approval-resolved-before-error-1",
            taskID: task.id,
            kind: .computerUse,
            title: "Control Chrome?",
            summary: "Press the exact button",
            details: "AXPress"
        )
        state.apply(.approvalRequested(request))

        await state.resolveApproval(request, approved: true)

        XCTAssertTrue(state.pendingApprovals.isEmpty)
        XCTAssertTrue(state.resolvingApprovalIDs.isEmpty)
        XCTAssertEqual(state.tasks[0].entries.last?.title, "Approval could not be resolved")
    }

    @MainActor
    func testResolvedOrReplacedApprovalCannotBeSentLate() async {
        let task = AgentTask(
            id: "thread-approval-stale",
            title: "Approval",
            summary: "Waiting",
            status: .running,
            workspace: "/tmp/live",
            model: "Local provider"
        )
        let recorder = ApprovalRecorder()
        let state = AppState(
            tasks: [task],
            runtime: ApprovalRecordingRuntime(tasks: [task], recorder: recorder),
            preferences: isolatedTestPreferences()
        )
        await state.startRuntime()
        let staleRequest = ActionApprovalRequest(
            id: "approval-reused",
            taskID: task.id,
            kind: .command,
            title: "Old command",
            summary: "old",
            details: "/tmp/old"
        )
        let replacement = ActionApprovalRequest(
            id: staleRequest.id,
            taskID: task.id,
            kind: .command,
            title: "New command",
            summary: "new",
            details: "/tmp/new"
        )
        state.apply(.approvalRequested(staleRequest))
        state.apply(.approvalResolved(requestID: staleRequest.id))
        state.apply(.approvalRequested(replacement))

        await state.resolveApproval(staleRequest, approved: true)

        XCTAssertEqual(state.pendingApprovals, [replacement])
        let resolution = await recorder.lastResolution()
        XCTAssertNil(resolution)
    }
}

private final class PermissionClientRecorder: AutomationPermissionClient {
    private var snapshot = AutomationPermissionSnapshot(
        accessibility: .notGranted,
        screenRecording: .notGranted
    )

    private(set) var currentCalls = 0
    private(set) var accessibilityRequestCalls = 0
    private(set) var screenRecordingRequestCalls = 0

    func current() -> AutomationPermissionSnapshot {
        currentCalls += 1
        return snapshot
    }

    func requestAccessibility() -> AutomationPermissionSnapshot {
        accessibilityRequestCalls += 1
        snapshot = AutomationPermissionSnapshot(
            accessibility: .granted,
            screenRecording: snapshot.screenRecording
        )
        return snapshot
    }

    func requestScreenRecording() -> AutomationPermissionSnapshot {
        screenRecordingRequestCalls += 1
        snapshot = AutomationPermissionSnapshot(
            accessibility: snapshot.accessibility,
            screenRecording: .granted
        )
        return snapshot
    }
}

private struct StubRuntime: AgentRuntimeClient {
    let tasks: [AgentTask]
    var firstMessageStore: FirstMessageStore? = nil
    let providerName = "Stub runtime"

    func loadTasks() async throws -> [AgentTask] {
        tasks
    }

    func events() -> AsyncStream<AgentRuntimeEvent> {
        AsyncStream { continuation in
            continuation.finish()
        }
    }

    func submit(prompt: String, toTaskID taskID: AgentTask.ID, modelID: String) async throws {}

    func interrupt(taskID: AgentTask.ID) async throws {}

    func resolveApproval(requestID: String, approved: Bool) async throws {}
}

private actor StartupTaskLoadGate {
    private var loading = false
    private var released = false
    private var loadingWaiters: [CheckedContinuation<Void, Never>] = []
    private var releaseWaiter: CheckedContinuation<Void, Never>?
    private(set) var submissions = 0

    func holdLoad() async {
        loading = true
        loadingWaiters.forEach { $0.resume() }
        loadingWaiters.removeAll()
        guard !released else { return }
        await withCheckedContinuation { releaseWaiter = $0 }
    }

    func waitUntilLoading() async {
        guard !loading else { return }
        await withCheckedContinuation { loadingWaiters.append($0) }
    }

    func release() {
        released = true
        releaseWaiter?.resume()
        releaseWaiter = nil
    }

    func recordSubmission() { submissions += 1 }
}

private struct HeldStartupRuntime: AgentRuntimeClient {
    let tasks: [AgentTask]
    let gate: StartupTaskLoadGate
    let providerName = "Held startup"

    func loadTasks() async throws -> [AgentTask] {
        await gate.holdLoad()
        return tasks
    }

    func events() -> AsyncStream<AgentRuntimeEvent> {
        AsyncStream { $0.finish() }
    }

    func submit(prompt: String, toTaskID taskID: AgentTask.ID, modelID: String) async throws {
        await gate.recordSubmission()
    }

    func interrupt(taskID: AgentTask.ID) async throws {}
    func resolveApproval(requestID: String, approved: Bool) async throws {}
    func shutdown() async -> RuntimeShutdownReport {
        // A runtime shutdown releases its outstanding history RPC. This fake
        // must do the same before AppState drains the cancelled owned consumer.
        await gate.release()
        return .init(issues: [])
    }
}

private struct RejectingRuntime: AgentRuntimeClient {
    struct TurnRejected: LocalizedError {
        var errorDescription: String? { "The local model is unavailable." }
    }

    let tasks: [AgentTask]
    var cancelSubmission = false
    var firstMessageStore: FirstMessageStore? = nil
    let providerName = "Rejecting runtime"

    func loadTasks() async throws -> [AgentTask] { tasks }

    func events() -> AsyncStream<AgentRuntimeEvent> {
        AsyncStream { continuation in continuation.finish() }
    }

    func submit(prompt: String, toTaskID taskID: AgentTask.ID, modelID: String) async throws {
        if cancelSubmission { throw CancellationError() }
        throw TurnRejected()
    }

    func interrupt(taskID: AgentTask.ID) async throws {}

    func resolveApproval(requestID: String, approved: Bool) async throws {}
}

private actor InterruptionRecorder {
    private var IDs: [AgentTask.ID] = []

    func record(taskID: AgentTask.ID) {
        IDs.append(taskID)
    }

    func recordedTaskIDs() -> [AgentTask.ID] {
        IDs
    }
}

private struct InterruptionRecordingRuntime: AgentRuntimeClient {
    struct StopRejected: LocalizedError {
        var errorDescription: String? { "Stop request was rejected." }
    }

    let recorder: InterruptionRecorder
    var shouldFail = false
    let providerName = "Interruption recording runtime"

    func loadTasks() async throws -> [AgentTask] { [] }

    func events() -> AsyncStream<AgentRuntimeEvent> {
        AsyncStream { continuation in continuation.finish() }
    }

    func submit(prompt: String, toTaskID taskID: AgentTask.ID, modelID: String) async throws {}

    func interrupt(taskID: AgentTask.ID) async throws {
        await recorder.record(taskID: taskID)
        if shouldFail { throw StopRejected() }
    }

    func resolveApproval(requestID: String, approved: Bool) async throws {}
}

private actor ApprovalRecorder {
    private var resolution: (requestID: String, approved: Bool)?

    func record(requestID: String, approved: Bool) {
        resolution = (requestID, approved)
    }

    func lastResolution() -> (requestID: String, approved: Bool)? {
        resolution
    }
}

private struct ApprovalRecordingRuntime: AgentRuntimeClient {
    let tasks: [AgentTask]
    let recorder: ApprovalRecorder
    let providerName = "Approval recording runtime"

    func loadTasks() async throws -> [AgentTask] { tasks }

    func events() -> AsyncStream<AgentRuntimeEvent> {
        AsyncStream { continuation in continuation.finish() }
    }

    func submit(prompt: String, toTaskID taskID: AgentTask.ID, modelID: String) async throws {}

    func interrupt(taskID: AgentTask.ID) async throws {}

    func resolveApproval(requestID: String, approved: Bool) async throws {
        await recorder.record(requestID: requestID, approved: approved)
    }
}

private struct ApprovalInvocationObservation: Equatable, Sendable {
    let requestWasPending: Bool
    let queuedMainTurnDidRun: Bool
}

private struct ApprovalInvocation: Equatable, Sendable {
    let requestID: String
    let approved: Bool
    let observation: ApprovalInvocationObservation
}

private actor ApprovalInvocationRecorder {
    private var invocation: ApprovalInvocation?

    func record(_ newInvocation: ApprovalInvocation) {
        invocation = newInvocation
    }

    func lastInvocation() -> ApprovalInvocation? {
        invocation
    }
}

@MainActor
private final class ApprovalInvocationProbe {
    weak var state: AppState?
    var queuedMainTurnDidRun = false

    func observe(requestID: String) -> ApprovalInvocationObservation {
        ApprovalInvocationObservation(
            requestWasPending: state?.pendingApprovals.contains(where: { $0.id == requestID }) ?? true,
            queuedMainTurnDidRun: queuedMainTurnDidRun
        )
    }
}

private struct ApprovalObservingRuntime: AgentRuntimeClient {
    struct ResolutionRejected: LocalizedError {
        var errorDescription: String? { "The approval response could not be delivered." }
    }

    let tasks: [AgentTask]
    let recorder: ApprovalInvocationRecorder
    let shouldFail: Bool
    let observation: @MainActor @Sendable (String) -> ApprovalInvocationObservation
    let providerName = "Approval observing runtime"

    init(
        tasks: [AgentTask],
        recorder: ApprovalInvocationRecorder,
        shouldFail: Bool = false,
        observation: @escaping @MainActor @Sendable (String) -> ApprovalInvocationObservation
    ) {
        self.tasks = tasks
        self.recorder = recorder
        self.shouldFail = shouldFail
        self.observation = observation
    }

    func loadTasks() async throws -> [AgentTask] { tasks }

    func events() -> AsyncStream<AgentRuntimeEvent> {
        AsyncStream { continuation in continuation.finish() }
    }

    func submit(prompt: String, toTaskID taskID: AgentTask.ID, modelID: String) async throws {}

    func interrupt(taskID: AgentTask.ID) async throws {}

    func resolveApproval(requestID: String, approved: Bool) async throws {
        let observedState = await observation(requestID)
        await recorder.record(
            ApprovalInvocation(
                requestID: requestID,
                approved: approved,
                observation: observedState
            )
        )
        if shouldFail {
            throw ResolutionRejected()
        }
    }
}

private actor ModelSubmissionRecorder {
    private var submission: (taskID: AgentTask.ID, modelID: String)?

    func record(taskID: AgentTask.ID, modelID: String) {
        submission = (taskID, modelID)
    }

    func lastSubmission() -> (taskID: AgentTask.ID, modelID: String)? {
        submission
    }
}

private struct ModelRecordingRuntime: AgentRuntimeClient {
    let recorder: ModelSubmissionRecorder
    let providerName = "Model recording runtime"
    var catalog: [LocalModelOption] = []
    var history: [AgentTask] = []
    func installedCLIModels() async throws -> [LocalModelOption] { catalog }

    func loadTasks() async throws -> [AgentTask] { history }

    func events() -> AsyncStream<AgentRuntimeEvent> {
        AsyncStream { continuation in continuation.finish() }
    }

    func submit(prompt: String, toTaskID taskID: AgentTask.ID, modelID: String) async throws {
        await recorder.record(taskID: taskID, modelID: modelID)
    }

    func interrupt(taskID: AgentTask.ID) async throws {}

    func resolveApproval(requestID: String, approved: Bool) async throws {}
}

private actor SwitchableCodexRuntime: AgentRuntimeClient {
    nonisolated let providerName = "Switchable Codex runtime"
    private var models: Result<[LocalModelOption], Error>
    private var usage: CodexCLIUsage.Report

    init(models: Result<[LocalModelOption], Error>, usage: CodexCLIUsage.Report) {
        self.models = models
        self.usage = usage
    }

    func setState(models: Result<[LocalModelOption], Error>, usage: CodexCLIUsage.Report) {
        self.models = models
        self.usage = usage
    }

    func installedCLIModels() async throws -> [LocalModelOption] { try models.get() }
    func readCodexCLIUsage() async -> CodexCLIUsage.Report { usage }
    func loadTasks() async throws -> [AgentTask] { [] }
    nonisolated func events() -> AsyncStream<AgentRuntimeEvent> { AsyncStream { $0.finish() } }
    func submit(prompt: String, toTaskID taskID: AgentTask.ID, modelID: String) async throws {}
    func interrupt(taskID: AgentTask.ID) async throws {}
    func resolveApproval(requestID: String, approved: Bool) async throws {}
}

@MainActor
extension AppStateTests {
    private func eventLifetimeTask() -> AgentTask {
        AgentTask(id: "synthetic-event-lifetime", title: "Synthetic event lifetime", summary: "",
                  status: .waiting, workspace: "/tmp", model: "synthetic-model")
    }

    private func eventLifetimeEventually(_ predicate: @MainActor () async -> Bool) async -> Bool {
        let deadline = ContinuousClock.now + .seconds(2)
        while !(await predicate()), ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(5))
        }
        return await predicate()
    }

    func testTwoWindowCallersShareOneConsumerAndCancelledCallerKeepsNextTurnEvents() async {
        let task = eventLifetimeTask(), runtime = EventLifetimeRuntime(tasks: [task])
        let state = AppState(tasks: [], runtime: runtime, preferences: isolatedTestPreferences())
        let firstWindow = Task { await state.startRuntime() }
        let secondWindow = Task { await state.startRuntime() }
        let subscribed = await eventLifetimeEventually { runtime.subscriptionCount >= 1 }
        XCTAssertTrue(subscribed)
        // Give both view callers an opportunity to enter before cancelling one.
        for _ in 0..<20 { await Task.yield() }
        firstWindow.cancel()
        try? await Task.sleep(for: .milliseconds(20))
        runtime.emit(.taskStatusChanged(taskID: task.id, status: .running))
        let tool = TimelineEntry(id: "synthetic-tool", kind: .tool, title: "Synthetic tool", body: "Synthetic output",
            toolEvent: .init(name: "commandExecution", summary: "Synthetic command", status: .succeeded,
                             input: "synthetic", output: "Synthetic output", duration: 0))
        runtime.emit(.timelineEntryAppended(taskID: task.id, entry: tool))
        let answer = TimelineEntry(id: "synthetic-answer", kind: .assistant, title: "Kolmogor", body: "Synthetic final")
        runtime.emit(.timelineEntryAppended(taskID: task.id, entry: answer))
        runtime.emit(.taskStatusChanged(taskID: task.id, status: .completed))
        let completed = await eventLifetimeEventually { state.tasks.first?.status == .completed }
        XCTAssertTrue(completed)
        XCTAssertEqual(state.tasks.first?.entries.map(\.id), [tool.id, answer.id])
        XCTAssertEqual(runtime.subscriptionCount, 1)
        let before = await runtime.counts()
        XCTAssertEqual(before.loads, 1)
        XCTAssertFalse(runtime.streamTerminated)
        let report = await state.shutdownRuntime()
        await firstWindow.value; await secondWindow.value
        XCTAssertTrue(report.succeeded)
    }

    func testCancellingStartupCallerDoesNotCancelOwnedLoadOrLaterEvents() async {
        let task = eventLifetimeTask(), runtime = EventLifetimeRuntime(tasks: [task], holdLoad: true)
        let state = AppState(tasks: [], runtime: runtime, preferences: isolatedTestPreferences())
        let window = Task { await state.startRuntime() }
        let loading = await eventLifetimeEventually { await runtime.hasEnteredLoad() }
        XCTAssertTrue(loading)
        window.cancel()
        await runtime.releaseLoad()
        let subscribed = await eventLifetimeEventually { runtime.subscriptionCount == 1 }
        XCTAssertTrue(subscribed)
        runtime.emit(.taskStatusChanged(taskID: task.id, status: .completed))
        let completed = await eventLifetimeEventually { state.tasks.first?.status == .completed }
        XCTAssertTrue(completed)
        XCTAssertEqual(state.connectionState, .connected(provider: runtime.providerName))
        _ = await state.shutdownRuntime()
        await window.value
    }

    func testFailedRuntimeStartupMayRetryOnLaterExplicitStartWithoutDuplicateConsumer() async {
        let task = eventLifetimeTask(), runtime = EventLifetimeRuntime(tasks: [task], failFirstLoad: true)
        let state = AppState(tasks: [], runtime: runtime, preferences: isolatedTestPreferences())
        await state.startRuntime()
        if case .failed = state.connectionState {} else { XCTFail("Failed load must remain visible") }
        XCTAssertEqual(runtime.subscriptionCount, 0)
        state.startRuntimeIfNeeded()
        state.startRuntimeIfNeeded()
        let subscribed = await eventLifetimeEventually { runtime.subscriptionCount == 1 }
        XCTAssertTrue(subscribed)
        runtime.emit(.taskStatusChanged(taskID: task.id, status: .completed))
        let completed = await eventLifetimeEventually { state.tasks.first?.status == .completed }
        XCTAssertTrue(completed)
        let counts = await runtime.counts()
        XCTAssertEqual(counts.loads, 2)
        XCTAssertEqual(runtime.subscriptionCount, 1)
        _ = await state.shutdownRuntime()
    }

    func testWindowAppearanceIsIdempotentAndShutdownStopsConsumerWithoutRestart() async {
        let task = eventLifetimeTask(), runtime = EventLifetimeRuntime(tasks: [task])
        let state = AppState(tasks: [], runtime: runtime, preferences: isolatedTestPreferences())
        state.startRuntimeIfNeeded()
        state.startRuntimeIfNeeded()
        let subscribed = await eventLifetimeEventually { runtime.subscriptionCount == 1 }
        XCTAssertTrue(subscribed)
        let first = await state.shutdownRuntime()
        let second = await state.shutdownRuntime()
        state.startRuntimeIfNeeded()
        await state.startRuntime()
        let counts = await runtime.counts()
        XCTAssertEqual(counts.loads, 1)
        XCTAssertEqual(counts.shutdowns, 1)
        XCTAssertEqual(runtime.subscriptionCount, 1)
        XCTAssertTrue(runtime.streamTerminated)
        XCTAssertEqual(first, second)
        XCTAssertEqual(state.connectionState, .disconnected)
    }
}

private final class EventLifetimeStreamState: @unchecked Sendable {
    private let lock = NSLock()
    private var subscriptions = 0
    private var terminated = false
    func subscribed() { lock.withLock { subscriptions += 1 } }
    func terminatedStream() { lock.withLock { terminated = true } }
    var subscriptionCount: Int { lock.withLock { subscriptions } }
    var streamTerminated: Bool { lock.withLock { terminated } }
}

private actor EventLifetimeRuntime: AgentRuntimeClient {
    nonisolated let providerName = "Synthetic event lifetime runtime"
    nonisolated private let stream: AsyncStream<AgentRuntimeEvent>
    nonisolated private let continuation: AsyncStream<AgentRuntimeEvent>.Continuation
    nonisolated private let streamState: EventLifetimeStreamState
    private let tasks: [AgentTask]
    private let holdLoad: Bool
    private var released = false
    private var loads = 0
    private var startupFailuresRemaining: Int
    private var shutdowns = 0
    private var loadWaiter: CheckedContinuation<Void, Never>?

    init(tasks: [AgentTask], holdLoad: Bool = false, failFirstLoad: Bool = false) {
        self.tasks = tasks; self.holdLoad = holdLoad
        startupFailuresRemaining = failFirstLoad ? 1 : 0
        let pair = AsyncStream<AgentRuntimeEvent>.makeStream()
        let state = EventLifetimeStreamState()
        stream = pair.stream; continuation = pair.continuation; streamState = state
        pair.continuation.onTermination = { _ in state.terminatedStream() }
    }
    nonisolated var subscriptionCount: Int { streamState.subscriptionCount }
    nonisolated var streamTerminated: Bool { streamState.streamTerminated }
    nonisolated func events() -> AsyncStream<AgentRuntimeEvent> {
        streamState.subscribed(); return stream
    }
    nonisolated func emit(_ event: AgentRuntimeEvent) { continuation.yield(event) }
    func loadTasks() async throws -> [AgentTask] {
        loads += 1
        if startupFailuresRemaining > 0 {
            startupFailuresRemaining -= 1
            throw EventLifetimeSyntheticStartupFailure.failed
        }
        if holdLoad && !released { await withCheckedContinuation { loadWaiter = $0 } }
        return tasks
    }
    func hasEnteredLoad() -> Bool { loads > 0 }
    func releaseLoad() { released = true; loadWaiter?.resume(); loadWaiter = nil }
    func submit(prompt: String, toTaskID taskID: AgentTask.ID, modelID: String) async throws {}
    func interrupt(taskID: AgentTask.ID) async throws {}
    func resolveApproval(requestID: String, approved: Bool) async throws {}
    func shutdown() async -> RuntimeShutdownReport {
        shutdowns += 1; releaseLoad(); continuation.finish()
        return .init(issues: [])
    }
    func counts() -> (loads: Int, shutdowns: Int) { (loads, shutdowns) }
}

private enum EventLifetimeSyntheticStartupFailure: Error { case failed }

private actor FreshConversationFixture: AgentRuntimeClient {
    nonisolated let providerName = "Fresh conversation fixture"
    var delivery: (id: String, model: String, prompt: String)?
    var workspace: (id: String, path: String)?
    nonisolated func events() -> AsyncStream<AgentRuntimeEvent> { AsyncStream { $0.finish() } }
    func loadTasks() async throws -> [AgentTask] { [] }
    func configureWorkspace(path: String, forTaskID id: String) async throws { workspace = (id, path) }
    func submit(prompt: String, toTaskID id: String, modelID: String) async throws { delivery = (id, modelID, prompt) }
    func interrupt(taskID: String) async throws {}
    func resolveApproval(requestID: String, approved: Bool) async throws {}
}
