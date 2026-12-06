import Foundation
import XCTest
@testable import Computa

@MainActor
final class AgentRestartTests: XCTestCase {
    func testLongInterruptedTurnWithRecordedExitResumesBeforeEitherFollowUp() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let receipts = AgentRestartStore(directory: root), id = UUID().uuidString.lowercased()
        let queues = QueuedPromptStore(fileURL: root.appendingPathComponent("queue.fixture"))
        var items: [[String: Any]] = [["type": "userMessage", "id": "u", "content": [["type": "text", "text": "Original request"]]]]
        for i in 0..<71 {
            items.append(["type": "commandExecution", "id": "c\(i)", "command": "test-" + String(repeating: "x", count: 120),
                          "status": i == 32 ? "failed" : "completed", "exitCode": i == 32 ? 1 : 0])
        }
        let turns: [[String: Any]] = [["id": "t", "status": "interrupted", "items": items]]
        var row = AgentTask(id: id, runtimeThreadID: id, title: "Agent", summary: "", status: .waiting,
            workspace: "/synthetic", model: "model", entries: try AppServerThreadHistoryContract.entries(fromTurns: turns))
        row.restartInterruptedTurnID = AppServerThreadHistoryContract.restartInterruptedTurnID(in: turns, rejectedTurns: [])
        try receipts.save(.init(threadID: id, turnID: "t", model: row.model, accessMode: .fullAccess,
                                requestDigest: AgentRestartStore.digest("Original request")))
        let followups = [QueuedPrompt(text: "First follow-up"), QueuedPrompt(text: "Second follow-up")]
        try queues.save([id: .init(prompts: followups, paused: false, updatedAtMs: 1)])
        let runtime = RestartTestRuntime(store: receipts, rows: [row])
        let state = AppState(tasks: [], runtime: runtime, preferences: isolatedTestPreferences(), queuedPromptStore: queues)
        await state.startRuntime()
        let calls = await runtime.submissions
        XCTAssertEqual(calls.map(\.authority), ["Original request"])
        XCTAssertTrue(calls.first?.prompt.contains(#""exitCode":1"#) == true)
        XCTAssertTrue(calls.first?.prompt.contains(#""id":"c70""#) == true)
        XCTAssertEqual(state.queuedPrompts[id], followups)
        let resumed = await state.resumeQueue(taskID: id)
        XCTAssertFalse(resumed)
        XCTAssertFalse(state.requestSendQueuedPrompt(taskID: id, id: followups[1].id))
        XCTAssertEqual(state.tasks.first?.entries.filter { $0.kind == .user }.count, 1)
        for i in 0..<2 {
            state.apply(.taskStatusChanged(taskID: id, status: .completed))
            let deadline = ContinuousClock.now.advanced(by: .seconds(2))
            while state.queuedPrompts[id]?.count != 1 - i && ContinuousClock.now < deadline { await Task.yield() }
        }
        let finished = await runtime.submissions
        XCTAssertEqual(finished.dropFirst().map(\.prompt), followups.map(\.text))
        _ = await state.shutdownRuntime()
    }

    func testQuitRecoveryContinuesRuntimeRequestDespiteDisplayOnlyFirstMessageHistory() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = AgentRestartStore(directory: root.appendingPathComponent("restart"))
        let first = FirstMessageStore(directory: root.appendingPathComponent("first"))
        let queues = QueuedPromptStore(fileURL: root.appendingPathComponent("queue.json"))
        let local = UUID(), id = UUID().uuidString.lowercased()
        let request = "Finish the original calculation"
        var row = AgentTask(id: id, runtimeThreadID: id, title: "Calculator", summary: "", status: .waiting,
            workspace: "/synthetic", model: "model", entries: [.init(kind: .user, title: "You", body: request, turnID: "t1")])
        row.restartInterruptedTurnID = "t1"
        try first.save(.init(localID: local, threadID: id, metadata: .init(row), entries: [
            .init(kind: .user, title: "You", body: "Earlier undelivered request"),
            .init(kind: .system, title: "Prompt not delivered", body: ""),
            .init(kind: .user, title: "You", body: request)]))
        try queues.save([id: .init(prompts: [.init(text: "Separate follow-up")], paused: false, updatedAtMs: 1)])
        try store.save(.init(threadID: id, turnID: "t1", model: "model", accessMode: .fullAccess,
            requestDigest: AgentRestartStore.digest(request)))
        let runtime = RestartTestRuntime(store: store, rows: [row], first: first)
        let state = AppState(tasks: [], runtime: runtime, preferences: isolatedTestPreferences(), queuedPromptStore: queues)
        await state.startRuntime()
        let calls = await runtime.submissions
        XCTAssertEqual(calls.map(\.authority), [request])
        XCTAssertEqual(calls.map(\.prompt), [AgentRestartStore.continuation])
        XCTAssertFalse(state.pausedQueueTaskIDs.contains(id))
        XCTAssertEqual(state.tasks.first?.entries.filter { $0.kind == .user }.map(\.body),
                       ["Earlier undelivered request", request], "Continuation is not a new human message")
        XCTAssertEqual(state.queuedPrompts[id]?.map(\.text), ["Separate follow-up"])
        _ = await state.shutdownRuntime()
    }

    func testResumeDoesNotDispatchQueueHeadOverAnInterruptedTurn() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = AgentRestartStore(directory: root.appendingPathComponent("restart"))
        let queues = QueuedPromptStore(fileURL: root.appendingPathComponent("queue.json"))
        let id = UUID().uuidString.lowercased()
        var row = AgentTask(id: id, runtimeThreadID: id, title: "Example", summary: "", status: .waiting,
            workspace: "/synthetic", model: "model", entries: [.init(kind: .user, title: "You", body: "Current work", turnID: "t1")])
        row.restartInterruptedTurnID = "t1"
        try queues.save([id: .init(prompts: [.init(text: "Separate follow-up")], paused: false, updatedAtMs: 1)])
        let runtime = RestartTestRuntime(store: store, rows: [row])
        let state = AppState(tasks: [], runtime: runtime, preferences: isolatedTestPreferences(), queuedPromptStore: queues)
        await state.startRuntime()
        _ = await state.resumeQueue(taskID: id)
        let calls = await runtime.submissions
        XCTAssertFalse(calls.contains { $0.prompt == "Separate follow-up" })
        XCTAssertEqual(state.queuedPrompts[id]?.map(\.text), ["Separate follow-up"])
        XCTAssertEqual(state.manualRestartTurnID(for: id), "t1")
        let head = try XCTUnwrap(state.queuedPrompts[id]?.first)
        XCTAssertFalse(state.requestSendQueuedPrompt(taskID: id, id: head.id))
        let stale = await state.continueInterruptedRequest(taskID: id, turnID: "another-turn")
        XCTAssertFalse(stale)
        let continued = await state.continueInterruptedRequest(taskID: id, turnID: "t1")
        XCTAssertTrue(continued)
        let secondClick = await state.continueInterruptedRequest(taskID: id, turnID: "t1")
        XCTAssertFalse(secondClick)
        let resumed = await runtime.submissions
        XCTAssertEqual(resumed.map(\.authority), ["Current work"])
        XCTAssertEqual(resumed.map(\.prompt), [AgentRestartStore.continuation])
        XCTAssertEqual(state.tasks.first?.entries.filter { $0.kind == .user }.map(\.body), ["Current work"])
        XCTAssertEqual(state.queuedPrompts[id]?.map(\.text), ["Separate follow-up"])
        state.apply(.taskStatusChanged(taskID: id, status: .completed))
        let deadline = ContinuousClock.now.advanced(by: .seconds(3))
        while state.queuedPrompts[id]?.isEmpty == false && ContinuousClock.now < deadline { await Task.yield() }
        let finished = await runtime.submissions
        XCTAssertEqual(finished.map(\.prompt), [AgentRestartStore.continuation, "Separate follow-up"])
        _ = await state.shutdownRuntime()
    }

    func testUnconfirmedExitBlocksQueueUntilReviewedEvenAfterEditingAndReopening() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = AgentRestartStore(directory: root.appendingPathComponent("receipts"))
        let queues = QueuedPromptStore(fileURL: root.appendingPathComponent("queue.json"))
        let id = UUID().uuidString.lowercased(), item = QueuedPrompt(text: "Separate request")
        let row = AgentTask(id: id, runtimeThreadID: id, title: "Agent", summary: "", status: .waiting,
            workspace: "/synthetic", model: "model", entries: [.init(kind: .user, title: "You", body: "Original request", turnID: "t")])
        try queues.save([id: .init(prompts: [item], paused: false, updatedAtMs: 1)])
        let runtime = RestartTestRuntime(store: store, rows: [row])
        var lastToken = ""
        for attempt in 0..<2 {
            let state = AppState(tasks: [], runtime: runtime, preferences: isolatedTestPreferences(), queuedPromptStore: queues)
            await state.startRuntime()
            XCTAssertEqual(state.queueRecoveryPhase(for: id), "review")
            let token = try XCTUnwrap(state.queueReviewTokens[id])
            state.leaveInterruptedQueuePaused(taskID: id, token: lastToken)
            XCTAssertEqual(state.queueReviewTokens[id], token)
            lastToken = token
            let bypass = await state.resumeQueue(taskID: id)
            XCTAssertFalse(bypass)
            XCTAssertFalse(state.requestSendQueuedPrompt(taskID: id, id: item.id))
            if attempt == 0 {
                XCTAssertTrue(state.editQueuedPrompt(taskID: id, id: item.id, prompt: "Edited separate request"))
            } else {
                state.leaveInterruptedQueuePaused(taskID: id, token: token)
                XCTAssertNil(state.queueRecoveryPhase(for: id))
                XCTAssertTrue(state.pausedQueueTaskIDs.contains(id))
                XCTAssertEqual(state.queuedPrompts[id]?.map(\.text), ["Edited separate request"])
            }
            _ = await state.shutdownRuntime()
        }
        let calls = await runtime.submissions
        XCTAssertTrue(calls.isEmpty)
    }

    func testStitchedSwitchedAgentContinuesOnlyActiveBackendOnce() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let receipts = AgentRestartStore(directory: root.appendingPathComponent("receipts"))
        let switches = ModelSwitchTranscriptStore(directory: root.appendingPathComponent("switches"))
        let source = UUID().uuidString, target = UUID().uuidString, wire = "synthetic handoff wire", request = "finish the new request"
        try switches.save(.init(activeThreadID: target, localID: source, supersededThreadIDs: [source],
            priorEntries: [.init(kind: .user, title: "You", body: "original model request")],
            firstUserDisplayBody: request, firstUserWireDigest: ModelSwitchHandoff.digest(wire),
            pendingSourceThreadID: nil, previousRecordID: nil, workspace: "/synthetic", title: "Switched agent"))
        var row = AgentTask(id: target, runtimeThreadID: target, title: "Switched agent", summary: "", status: .waiting,
            workspace: "/synthetic", model: "model", entries: [.init(kind: .user, title: "You", body: wire, turnID: "turn")])
        row.restartInterruptedTurnID = "turn"
        for id in [source, target] {
            try receipts.save(.init(threadID: id, turnID: "turn", model: "model", accessMode: .fullAccess, requestDigest: AgentRestartStore.digest(request)))
        }
        let runtime = RestartTestRuntime(store: receipts, rows: [row])
        let state = AppState(tasks: [], runtime: runtime, preferences: isolatedTestPreferences(), modelSwitchTranscriptStore: switches)
        await state.startRuntime()
        let submissions = await runtime.submissions
        XCTAssertEqual(submissions.map(\.id), [target])
        XCTAssertEqual(submissions.first?.authority, request)
        XCTAssertTrue(try receipts.pending().isEmpty)
        _ = await state.shutdownRuntime()
    }

    func testSavingTwiceAndRacingTwoReadersDispatchesOnce() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = AgentRestartStore(directory: directory)
        let receipt = AgentRestartStore.Receipt(threadID: "thread", turnID: "turn", model: "model",
            accessMode: .askEveryTime, requestDigest: AgentRestartStore.digest("private text"))
        for _ in 0..<25 {
            try store.save(receipt)
            try store.save(receipt)
            XCTAssertEqual(try store.pending(), [receipt])
            let claims = try await withThrowingTaskGroup(of: Bool.self) { group in
                for _ in 0..<2 { group.addTask { try store.claim(receipt) } }
                var count = 0
                for try await claimed in group where claimed { count += 1 }
                return count
            }
            XCTAssertEqual(claims, 1)
        }
        XCTAssertTrue(try store.pending().isEmpty)
    }

    func testOnlyTheExactInterruptedTurnWithSettledToolsCanResume() throws {
        let user: [String: Any] = ["type": "userMessage"]
        func turn(_ id: String, _ status: String, _ extra: [[String: Any]] = []) -> [String: Any] {
            ["id": id, "status": status, "items": [user] + extra]
        }
        func eligible(_ turns: [[String: Any]], rejected: Set<String> = []) throws -> String? {
            let wire = try JSONSerialization.data(withJSONObject: ["result": ["thread": ["turns": turns]]])
            return try AppServerThreadHistoryContract.restartInterruptedTurnID(from: wire, rejectedTurns: rejected)
        }
        let settled = turn("one", "interrupted", [["type": "fileChange", "status": "completed"]])
        XCTAssertEqual(try eligible([settled]), "one")
        XCTAssertNil(try eligible([settled.merging(["itemsView": "summary"]) { _, new in new }]))
        XCTAssertNil(try eligible([settled], rejected: ["one"]))
        for code: Any in [0, -1, true, "1", NSNull()] {
            XCTAssertNil(try eligible([turn("one", "interrupted", [["type":"commandExecution", "status":"failed", "exitCode":code]])]))
        }
        XCTAssertNil(try eligible([settled, turn("two", "completed")]))
        for status in ["completed", "failed", "inProgress"] { XCTAssertNil(try eligible([turn("one", status)])) }
        for (status, result) in [("inProgress", "one"), ("completed", nil), ("failed", nil)] {
            XCTAssertEqual(AppServerThreadHistoryContract.restartInterruptedTurnID(in: [turn("one", status)],
                rejectedTurns: [], allowOrphanedInProgress: true), result)
        }
        XCTAssertNil(AppServerThreadHistoryContract.restartInterruptedTurnID(in: [turn("one", "inProgress",
            [["type": "commandExecution", "status": "inProgress"]])], rejectedTurns: [], allowOrphanedInProgress: true))
        for item in [["type": "commandExecution", "status": "inProgress"], ["type": "dynamicToolCall", "status": "failed"],
                     ["type": "agentMessage", "phase": "final_answer"], ["type": "unknownAction"]] {
            XCTAssertNil(try eligible([turn("one", "interrupted", [item])]))
        }
    }

    func testContinuationPreservesConfirmedRenameAndRequiresCompleteBoundedEvidence() throws {
        var entry = TimelineEntry(id: "rename", kind: .tool, title: "File edit", body: "",
            toolEvent: .init(name: "apply_patch", summary: "Renamed file", status: .succeeded, input: ""),
            fileChanges: [.init(path: "old.txt", kind: "update", movePath: "new.txt", diff: "private diff")])
        let text = try XCTUnwrap(AgentRestartStore.continuation(for: [entry][...]))
        XCTAssertTrue(text.contains(#""paths":["old.txt","new.txt"]"#))
        XCTAssertFalse(text.contains("private diff"))
        XCTAssertNotNil(AgentRestartStore.continuation(for: Array(repeating: entry, count: 65)[...]))
        entry.toolEvent?.summary = String(repeating: "é", count: 100_000)
        XCTAssertNil(AgentRestartStore.continuation(for: [entry][...]))
        entry.toolEvent?.summary = "Renamed file"
        entry.toolEvent?.status = .running
        XCTAssertNil(AgentRestartStore.continuation(for: [entry][...]))
        entry.toolEvent?.status = .failed
        XCTAssertNil(AgentRestartStore.continuation(for: [entry][...]), "Unclassified failed tool must stay rejected")
        entry.toolEvent?.recordedSettledFailure = true
        let withSettledFailure = try XCTUnwrap(AgentRestartStore.continuation(for: [entry][...]))
        XCTAssertTrue(withSettledFailure.contains(#""failed":true"#))
        XCTAssertTrue(withSettledFailure.contains("A failed tool call is not success"))
    }

    func testRestoredFollowUpQueueOnlyRearmsForItsAcknowledgedContinuation() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let receipts = AgentRestartStore(directory: root.appendingPathComponent("receipts"))
        let queues = QueuedPromptStore(fileURL: root.appendingPathComponent("queues.json"))
        var rows = [AgentTask]()
        var records = [String: QueuedPromptStore.TaskQueue]()
        for name in ["eligible", "manually paused", "delivery uncertain", "running without receipt"] {
            let id = UUID().uuidString.lowercased()
            var row = AgentTask(id: id, runtimeThreadID: id, title: name, summary: "",
                status: name == "running without receipt" ? .running : .waiting, workspace: "/synthetic", model: "model",
                entries: [.init(kind: .user, title: "You", body: "original request", turnID: "turn")])
            if name != "running without receipt" {
                row.restartInterruptedTurnID = "turn"
                try receipts.save(.init(threadID: id, turnID: "turn", model: row.model, accessMode: .askEveryTime,
                    requestDigest: AgentRestartStore.digest("original request")))
            }
            rows.append(row)
            var item = QueuedPrompt(id: UUID().uuidString, text: "follow-up")
            if name == "delivery uncertain" { item.status = .sending }
            records[id] = .init(prompts: [item], paused: name == "manually paused", updatedAtMs: 1)
        }
        try queues.save(records)
        let runtime = RestartTestRuntime(store: receipts, rows: rows)
        let preferences = isolatedTestPreferences()
        preferences.set("askEveryTime", forKey: "HeyDash.accessMode")
        let state = AppState(tasks: [], runtime: runtime, preferences: preferences, queuedPromptStore: queues)
        await state.startRuntime()
        for row in rows {
            XCTAssertEqual(state.pausedQueueTaskIDs.contains(row.id), row.title != "eligible", row.title)
            XCTAssertEqual(state.queuedPrompts[row.id]?.count, 1, row.title)
        }
        let submissions = await runtime.submissions
        XCTAssertEqual(Set(submissions.map(\.id)), Set(rows.prefix(3).map(\.id)))
        XCTAssertEqual(submissions.count, 3)
        XCTAssertTrue(submissions.allSatisfy { $0.authority == "original request" })
        state.apply(.connectionChanged(.disconnected))
        for row in rows.prefix(3) {
            XCTAssertEqual(state.queueRecoveryPhase(for: row.id), "review")
            let resumed = await state.resumeQueue(taskID: row.id)
            XCTAssertFalse(resumed, "A disconnect does not prove the current request finished")
        }
        _ = await state.shutdownRuntime()
    }

    func testColdStartupResumesIndependentChatsOnceAndLeavesUncertainOrStaleWorkAlone() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = AgentRestartStore(directory: root)
        let digest = AgentRestartStore.digest("original scoped request")
        var tasks = [AgentTask]()
        for name in ["first", "second", "stopped", "finished", "newer turn", "other model", "different request", "changed access"] {
            let id = UUID().uuidString
            var task = AgentTask(id: id, runtimeThreadID: id, title: name, summary: "", status: name == "finished" ? .completed : .waiting,
                workspace: "/synthetic", model: "model", entries: [.init(kind: .user, title: "You",
                    body: name == "different request" ? "different request" : "original scoped request", turnID: "turn")])
            task.restartInterruptedTurnID = name == "stopped" ? nil : name == "newer turn" ? "another turn" : "turn"
            tasks.append(task)
            try store.save(.init(threadID: id, turnID: "turn", model: name == "other model" ? "old model" : task.model,
                accessMode: name == "changed access" ? .askEveryTime : .fullAccess, requestDigest: digest))
        }
        let runtime = RestartTestRuntime(store: store, rows: tasks)
        let preferences = isolatedTestPreferences()
        preferences.set("fullAccess", forKey: "HeyDash.accessMode")
        for _ in 0..<2 {
            let state = AppState(tasks: [], runtime: runtime, preferences: preferences)
            await state.startRuntime()
            _ = await state.shutdownRuntime()
        }
        let submissions = await runtime.submissions
        XCTAssertEqual(Set(submissions.map(\.id)), Set(tasks.prefix(2).map(\.id)))
        XCTAssertEqual(submissions.count, 2)
        XCTAssertTrue(submissions.allSatisfy { $0.prompt == AgentRestartStore.continuation && $0.authority == "original scoped request" })
        XCTAssertTrue(try store.pending().isEmpty)
    }

    func testColdStartupResumesImageTurnReceiptsIncludingLegacyPre07710Digest() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let receipts = AgentRestartStore(directory: root.appendingPathComponent("receipts"))
        let queues = QueuedPromptStore(fileURL: root.appendingPathComponent("queues.json"))

        let promptText = "why do we get cookies like these?"
        let persistedBody = promptText + "\n[Image]"

        let currentID = UUID().uuidString.lowercased()
        let legacyID = UUID().uuidString.lowercased()
        let mismatchID = UUID().uuidString.lowercased()

        func makeTask(id: String, body: String) -> AgentTask {
            var task = AgentTask(
                id: id, runtimeThreadID: id, title: "Image turn", summary: promptText,
                status: .waiting, workspace: "/synthetic", model: "cli/antigravity/model/gemini-4-neon",
                entries: [
                    .init(kind: .user, title: "You", body: body, turnID: "turn-img"),
                    .init(kind: .system, title: "Paused for restart", body: "Kolmogor closed during this turn.", turnID: "turn-img")
                ]
            )
            task.restartInterruptedTurnID = "turn-img"
            return task
        }

        let currentTask = makeTask(id: currentID, body: persistedBody)
        let legacyTask = makeTask(id: legacyID, body: persistedBody)
        let mismatchTask = makeTask(id: mismatchID, body: "completely different prompt\n[Image]")

        // 0.77.10+ receipt hashes the exact persisted user entry body (including "\n[Image]").
        try receipts.save(.init(
            threadID: currentID, turnID: "turn-img", model: currentTask.model,
            accessMode: .fullAccess, requestDigest: AgentRestartStore.digest(persistedBody)
        ))
        // Legacy <= 0.77.9 receipt hashed displayPrompt without "\n[Image]".
        try receipts.save(.init(
            threadID: legacyID.uppercased(), turnID: "turn-img", model: legacyTask.model,
            accessMode: .fullAccess, requestDigest: AgentRestartStore.digest(promptText)
        ))
        // Different prompt must stay rejected even with image suffix compatibility.
        try receipts.save(.init(
            threadID: mismatchID, turnID: "turn-img", model: mismatchTask.model,
            accessMode: .fullAccess, requestDigest: AgentRestartStore.digest(promptText)
        ))

        try queues.save([
            currentID: .init(prompts: [.init(id: UUID().uuidString, text: "follow-up 1")], paused: false, updatedAtMs: 1),
            legacyID: .init(prompts: [.init(id: UUID().uuidString, text: "follow-up 2")], paused: false, updatedAtMs: 1),
            mismatchID: .init(prompts: [.init(id: UUID().uuidString, text: "follow-up 3")], paused: false, updatedAtMs: 1)
        ])

        let runtime = RestartTestRuntime(store: receipts, rows: [currentTask, legacyTask, mismatchTask])
        let prefs = isolatedTestPreferences()
        prefs.set("fullAccess", forKey: "HeyDash.accessMode")
        let state = AppState(tasks: [], runtime: runtime, preferences: prefs, queuedPromptStore: queues)
        await state.startRuntime()

        let submissions = await runtime.submissions
        XCTAssertEqual(Set(submissions.map(\.id)), [currentID, legacyID])
        XCTAssertEqual(submissions.count, 2)
        XCTAssertTrue(submissions.allSatisfy { $0.authority == persistedBody })
        XCTAssertFalse(state.pausedQueueTaskIDs.contains(currentID), "Current image receipt must rearm follow-up queue")
        XCTAssertFalse(state.pausedQueueTaskIDs.contains(legacyID), "Legacy <= 0.77.9 image receipt must rearm follow-up queue")
        XCTAssertTrue(state.pausedQueueTaskIDs.contains(mismatchID), "Mismatched request digest must remain paused for review")
        XCTAssertEqual(state.queueRecoveryPhase(for: currentID), "continuing")
        XCTAssertEqual(state.queueRecoveryPhase(for: legacyID), "continuing")
        XCTAssertEqual(state.queueRecoveryPhase(for: mismatchID), "review")
        _ = await state.shutdownRuntime()
    }

    func testColdStartupExposesSafeManualContinueWhenAccessEscalationBlocksAutoResume() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let receipts = AgentRestartStore(directory: root)

        let id = UUID().uuidString.lowercased()
        var task = AgentTask(
            id: id, runtimeThreadID: id, title: "Escalated access", summary: "run check",
            status: .waiting, workspace: "/synthetic", model: "model",
            entries: [
                .init(kind: .user, title: "You", body: "run check", turnID: "turn-1"),
                .init(kind: .system, title: "Paused for restart", body: "Kolmogor closed during this turn.", turnID: "turn-1")
            ]
        )
        task.restartInterruptedTurnID = "turn-1"
        try receipts.save(.init(
            threadID: id, turnID: "turn-1", model: task.model,
            accessMode: .askEveryTime, requestDigest: AgentRestartStore.digest("run check")
        ))

        let runtime = RestartTestRuntime(store: receipts, rows: [task])
        let prefs = isolatedTestPreferences()
        prefs.set("fullAccess", forKey: "HeyDash.accessMode")
        let state = AppState(tasks: [], runtime: runtime, preferences: prefs)
        await state.startRuntime()

        let autoSubmissions = await runtime.submissions
        XCTAssertTrue(autoSubmissions.isEmpty, "Must never silently escalate an askEveryTime turn into fullAccess")
        XCTAssertEqual(state.manualRestartTurnID(for: id), "turn-1", "Blocked access escalation must still offer manual Continue")

        let resumed = await state.continueInterruptedRequest(taskID: id, turnID: "turn-1")
        XCTAssertTrue(resumed)
        let manualSubmissions = await runtime.submissions
        XCTAssertEqual(manualSubmissions.count, 1)
        XCTAssertEqual(manualSubmissions.first?.accessMode, .askEveryTime, "Manual continuation must preserve askEveryTime")
        XCTAssertEqual(manualSubmissions.first?.authority, "run check")
        _ = await state.shutdownRuntime()
    }
}

actor RestartTestRuntime: AgentRuntimeClient {
    nonisolated let providerName = "Restart fixture"
    nonisolated let restartStore: AgentRestartStore?
    nonisolated let firstMessageStore: FirstMessageStore?
    let rows: [AgentTask]
    var submissions: [(id: String, prompt: String, authority: String?, accessMode: AccessMode?)] = []

    init(store: AgentRestartStore, rows: [AgentTask], first: FirstMessageStore? = nil) {
        self.restartStore = store; self.rows = rows; self.firstMessageStore = first
    }
    func loadTasks() async throws -> [AgentTask] { rows }
    nonisolated func events() -> AsyncStream<AgentRuntimeEvent> { AsyncStream { $0.finish() } }
    func submit(prompt: String, toTaskID id: String, modelID: String) async throws {
        submissions.append((id, prompt, AgentRestartStore.originalRequest, nil))
    }
    func submit(prompt: String, toTaskID id: String, modelID: String, accessMode: AccessMode) async throws {
        submissions.append((id, prompt, AgentRestartStore.originalRequest, accessMode))
    }
    func interrupt(taskID: String) async throws {}
    func resolveApproval(requestID: String, approved: Bool) async throws {}
}
