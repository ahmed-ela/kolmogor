import Foundation
import XCTest
@testable import Computa

@MainActor
final class QueuedPromptPersistenceTests: XCTestCase {
    private func temporaryStoreURL() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("KolmogorQueueTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        return dir.appendingPathComponent("queues-v1.json")
    }

    private func makeTask(id: String, runtimeThreadID: String? = nil, status: TaskStatus = .running) -> AgentTask {
        AgentTask(
            id: id,
            runtimeThreadID: runtimeThreadID,
            title: "Queue persistence test",
            summary: "",
            status: status,
            workspace: "/tmp/QueueTest",
            model: "gpt-5.4"
        )
    }

    private func isolatedPrefs() -> UserDefaults {
        let suite = "Computa.QueuePersistenceTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        addTeardownBlock { defaults.removePersistentDomain(forName: suite) }
        return defaults
    }

    func testQueuedImageRestoresLocallyAndNeverSendsJustItsCaption() async throws {
        let png = "data:image/png;base64,iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+jH1sAAAAASUVORK5CYII="
        for removeImage in [false, true] {
            let store = QueuedPromptStore(fileURL: try temporaryStoreURL())
            let id = UUID().uuidString.lowercased()
            let task = makeTask(id: id, runtimeThreadID: id)
            let state = AppState(tasks: [task], runtime: QueueControlledRuntime(), preferences: isolatedPrefs(), queuedPromptStore: store)
            await state.acceptImagePrompt(prompt: "private caption", dataURL: png, taskID: id, modelID: task.model, requestID: UUID().uuidString)
            let row = try XCTUnwrap(state.queuedPrompts[id]?.first)
            let attachment = try XCTUnwrap(row.imageAttachment)
            XCTAssertFalse(state.requestSteerQueuedPrompt(taskID: id, id: row.id))
            XCTAssertTrue(state.editQueuedPrompt(taskID: id, id: row.id, prompt: "edited caption"))
            _ = await state.submitOrQueue(prompt: "ordinary follow-up", toTaskID: id)
            let record = try XCTUnwrap(store.load()[id])
            XCTAssertEqual(record.forWorkspaceSync.prompts.map(\.text), ["ordinary follow-up"])
            XCTAssertTrue(record.forWorkspaceSync.paused)
            XCTAssertFalse(String(decoding: try JSONEncoder().encode(record), as: UTF8.self).contains("iVBOR"))
            XCTAssertEqual(store.readImage(attachment)?.dataURL, png)
            if removeImage {
                let dir = store.fileURL.deletingLastPathComponent()
                let file = try XCTUnwrap(FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)
                    .first { $0.lastPathComponent.contains(attachment.id.uuidString) })
                try FileManager.default.removeItem(at: file)
            }
            let backend = QueueControlledRuntime()
            let reopened = AppState(tasks: [makeTask(id: id, runtimeThreadID: id, status: .completed)],
                                    runtime: backend, preferences: isolatedPrefs(), queuedPromptStore: store)
            _ = await reopened.resumeQueue(taskID: id)
            let images = await backend.images
            let calls = await backend.submissions
            XCTAssertEqual(images.map(\.dataURL), removeImage ? [] : [png])
            XCTAssertEqual(calls.map(\.prompt), removeImage ? [] : ["edited caption"])
            XCTAssertNil(store.readImage(attachment))
            if removeImage {
                XCTAssertEqual(reopened.queuedPrompts[id]?.first?.status, .failed)
                XCTAssertTrue(reopened.pausedQueueTaskIDs.contains(id))
            }
        }
    }

    func testMissingQueuedImageCannotSteerJustItsCaption() async throws {
        let store = QueuedPromptStore(fileURL: try temporaryStoreURL())
        let id = UUID().uuidString.lowercased()
        let task = makeTask(id: id, runtimeThreadID: id)
        let runtime = QueueControlledRuntime()
        let state = AppState(tasks: [task], runtime: runtime, preferences: isolatedPrefs(), queuedPromptStore: store)
        state.activeTurnTaskIDs.insert(id)
        await state.acceptImagePrompt(prompt: "inspect", dataURL: "data:image/png;base64,iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+jH1sAAAAASUVORK5CYII=",
                                     taskID: id, modelID: task.model, requestID: UUID().uuidString)
        let row = try XCTUnwrap(state.queuedPrompts[id]?.first)
        let attachment = try XCTUnwrap(row.imageAttachment)
        let dir = store.fileURL.deletingLastPathComponent()
        let file = try XCTUnwrap(FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)
            .first { $0.lastPathComponent.contains(attachment.id.uuidString) })
        try FileManager.default.removeItem(at: file)
        let sent = await state.steerQueuedPrompt(taskID: id, id: row.id)
        XCTAssertFalse(sent)
        let remaining = try XCTUnwrap(store.load()[id]?.prompts.first)
        XCTAssertEqual(remaining.status, .failed)
        XCTAssertEqual(remaining.deliveryUncertain, false)
        XCTAssertEqual(remaining.imageAttachment, attachment)
        let calls = await runtime.steers
        XCTAssertTrue(calls.isEmpty)
        XCTAssertTrue(state.pausedQueueTaskIDs.contains(id))
    }

    func testQueuedPromptsPersistAcrossCrashAndRestorePausedInOrder() async throws {
        let store = QueuedPromptStore(fileURL: try temporaryStoreURL())
        let threadID = UUID().uuidString.lowercased()
        let task = makeTask(id: threadID, runtimeThreadID: threadID, status: .running)
        let firstState = AppState(tasks: [task], preferences: isolatedPrefs(), queuedPromptStore: store)

        let firstAccepted = await firstState.submitOrQueue(prompt: "First follow-up", toTaskID: threadID)
        let secondAccepted = await firstState.submitOrQueue(prompt: "Second follow-up", toTaskID: threadID)
        XCTAssertTrue(firstAccepted)
        XCTAssertTrue(secondAccepted)
        let secondID = try XCTUnwrap(firstState.queuedPrompts[threadID]?.last?.id)
        XCTAssertTrue(firstState.editQueuedPrompt(taskID: threadID, id: secondID, prompt: "Second edited"))
        let firstID = try XCTUnwrap(firstState.queuedPrompts[threadID]?.first?.id)
        XCTAssertTrue(firstState.moveQueuedPrompt(taskID: threadID, id: secondID, beforeID: firstID))
        XCTAssertEqual(firstState.queuedPrompts[threadID]?.map(\.text), ["Second edited", "First follow-up"])

        // Simulate abrupt crash / restart without calling shutdownRuntime.
        let reopenedTask = makeTask(id: threadID, runtimeThreadID: threadID, status: .waiting)
        let secondState = AppState(tasks: [reopenedTask], preferences: isolatedPrefs(), queuedPromptStore: store)
        XCTAssertFalse(secondState.queuedPromptPersistenceFailed)
        XCTAssertEqual(secondState.queuedPrompts[threadID]?.map(\.text), ["Second edited", "First follow-up"])
        XCTAssertEqual(secondState.queuedPrompts[threadID]?.map(\.status), [.queued, .queued])
        XCTAssertTrue(secondState.pausedQueueTaskIDs.contains(threadID), "Restored queue must start paused until explicitly resumed or turn handoff resumes")

        // Deleting one item persists immediately so a second restart sees only the remaining prompt.
        XCTAssertTrue(secondState.deleteQueuedPrompt(taskID: threadID, id: secondID))
        let thirdState = AppState(tasks: [reopenedTask], preferences: isolatedPrefs(), queuedPromptStore: store)
        XCTAssertEqual(thirdState.queuedPrompts[threadID]?.map(\.text), ["First follow-up"])
    }

    func testInFlightSendingPromptRestoresAsUncertainFailedAndPaused() async throws {
        let store = QueuedPromptStore(fileURL: try temporaryStoreURL())
        let threadID = UUID().uuidString.lowercased()
        var sendingItem = QueuedPrompt(id: "in-flight-1", text: "Was mid-send")
        sendingItem.status = .sending
        let waitingItem = QueuedPrompt(id: "waiting-2", text: "Still waiting")
        try store.save([
            threadID: QueuedPromptStore.TaskQueue(prompts: [sendingItem, waitingItem], paused: false, updatedAtMs: 1_000)
        ])

        let reopenedTask = makeTask(id: threadID, runtimeThreadID: threadID, status: .waiting)
        let state = AppState(tasks: [reopenedTask], preferences: isolatedPrefs(), queuedPromptStore: store)
        let restored = try XCTUnwrap(state.queuedPrompts[threadID])
        XCTAssertEqual(restored.count, 2)
        XCTAssertEqual(restored[0].id, "in-flight-1")
        XCTAssertEqual(restored[0].status, .failed)
        XCTAssertEqual(restored[0].deliveryUncertain, true)
        XCTAssertEqual(restored[0].error, QueuedPromptStore.interruptedSendError)
        XCTAssertEqual(restored[1].id, "waiting-2")
        XCTAssertEqual(restored[1].status, .queued)
        XCTAssertTrue(state.pausedQueueTaskIDs.contains(threadID))
    }

    func testDraftQueueRebindsToRuntimeThreadIDForRelaunchRecovery() async throws {
        let store = QueuedPromptStore(fileURL: try temporaryStoreURL())
        let draftID = UUID().uuidString.lowercased()
        let threadID = UUID().uuidString.lowercased()
        let draftTask = makeTask(id: draftID, runtimeThreadID: nil, status: .running)
        let firstState = AppState(tasks: [draftTask], preferences: isolatedPrefs(), queuedPromptStore: store)

        let queued = await firstState.submitOrQueue(prompt: "Queued before thread bind", toTaskID: draftID)
        XCTAssertTrue(queued)
        firstState.apply(.taskThreadBound(taskID: draftID, threadID: threadID))

        let saved = try store.load()
        XCTAssertNil(saved[draftID])
        XCTAssertEqual(saved[threadID]?.prompts.map(\.text), ["Queued before thread bind"])

        let reopenedTask = makeTask(id: threadID, runtimeThreadID: threadID, status: .waiting)
        let reopenedState = AppState(tasks: [reopenedTask], preferences: isolatedPrefs(), queuedPromptStore: store)
        XCTAssertEqual(reopenedState.queuedPrompts[threadID]?.map(\.text), ["Queued before thread bind"])
    }

    func testCorruptQueueStoreRefusesOverwriteAndFlagsPersistenceFailure() async throws {
        let url = try temporaryStoreURL()
        try Data("not-json".utf8).write(to: url)
        let store = QueuedPromptStore(fileURL: url)
        let threadID = UUID().uuidString.lowercased()
        let task = makeTask(id: threadID, runtimeThreadID: threadID, status: .running)

        let state = AppState(tasks: [task], preferences: isolatedPrefs(), queuedPromptStore: store)
        XCTAssertTrue(state.queuedPromptPersistenceFailed)
        let accepted = await state.submitOrQueue(prompt: "Do not clobber corrupt file", toTaskID: threadID)
        XCTAssertTrue(accepted)
        XCTAssertEqual(String(decoding: try Data(contentsOf: url), as: UTF8.self), "not-json")
    }

    func testRemoteQueueSyncRestoresNewerServerQueueAndRespectsNewerLocalTombstone() async throws {
        final class MockQueueTransport: WorkspaceQueueSyncTransport, @unchecked Sendable {
            private let lock = NSLock()
            private var remote: [String: QueuedPromptStore.TaskQueue]
            private(set) var syncedCalls: [(chatID: String, queue: QueuedPromptStore.TaskQueue)] = []

            init(remote: [String: QueuedPromptStore.TaskQueue]) {
                self.remote = remote
            }

            func fetchQueues() async throws -> [String: QueuedPromptStore.TaskQueue] {
                lock.withLock { remote }
            }

            func syncQueue(chatID: String, queue: QueuedPromptStore.TaskQueue) async throws {
                lock.withLock {
                    syncedCalls.append((chatID, queue))
                    remote[chatID] = queue
                }
            }

            func snapshotSynced() -> [(chatID: String, queue: QueuedPromptStore.TaskQueue)] {
                lock.withLock { syncedCalls }
            }
        }

        let store = QueuedPromptStore(fileURL: try temporaryStoreURL())
        let remoteOnlyThread = UUID().uuidString.lowercased()
        let clearedLocallyThread = UUID().uuidString.lowercased()
        try store.save([
            clearedLocallyThread: QueuedPromptStore.TaskQueue(prompts: [], paused: false, updatedAtMs: 5_000)
        ])

        let transport = MockQueueTransport(remote: [
            remoteOnlyThread: QueuedPromptStore.TaskQueue(
                prompts: [QueuedPrompt(id: "srv-1", text: "Recovered from server")],
                paused: false,
                updatedAtMs: 4_000
            ),
            clearedLocallyThread: QueuedPromptStore.TaskQueue(
                prompts: [QueuedPrompt(id: "stale-1", text: "Already deleted locally")],
                paused: false,
                updatedAtMs: 2_000
            ),
        ])

        let tasks = [
            makeTask(id: remoteOnlyThread, runtimeThreadID: remoteOnlyThread, status: .waiting),
            makeTask(id: clearedLocallyThread, runtimeThreadID: clearedLocallyThread, status: .waiting),
        ]
        let state = AppState(
            tasks: tasks,
            preferences: isolatedPrefs(),
            queuedPromptStore: store,
            queueSyncTransport: transport
        )
        await state.syncQueuesWithServer()
        try await Task.sleep(for: .milliseconds(50))

        // Newer server queue restored locally (and paused safely).
        XCTAssertEqual(state.queuedPrompts[remoteOnlyThread]?.map(\.text), ["Recovered from server"])
        XCTAssertTrue(state.pausedQueueTaskIDs.contains(remoteOnlyThread))

        // Newer local empty tombstone prevented resurrection and pushed tombstone to server.
        XCTAssertTrue(state.queuedPrompts[clearedLocallyThread, default: []].isEmpty)
        let pushes = transport.snapshotSynced()
        XCTAssertTrue(pushes.contains { $0.chatID == clearedLocallyThread && $0.queue.prompts.isEmpty && $0.queue.updatedAtMs == 5_000 })

        // Local enqueue also pushes to server.
        let runningThread = UUID().uuidString.lowercased()
        let runningState = AppState(
            tasks: [makeTask(id: runningThread, runtimeThreadID: runningThread, status: .running)],
            preferences: isolatedPrefs(),
            queuedPromptStore: QueuedPromptStore(fileURL: try temporaryStoreURL()),
            queueSyncTransport: transport
        )
        let synced = await runningState.submitOrQueue(prompt: "Sync me up", toTaskID: runningThread)
        XCTAssertTrue(synced)
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertTrue(transport.snapshotSynced().contains {
            $0.chatID == runningThread && $0.queue.prompts.map(\.text) == ["Sync me up"]
        })
    }

    func testEndToEndRemoteQueueTransportAgainstRealWorkspaceAccountServer() async throws {
        let repoRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let accountsDir = repoRoot.appendingPathComponent("deploy/remote-workspace/accounts", isDirectory: true)
        guard FileManager.default.fileExists(atPath: accountsDir.appendingPathComponent("server.mjs").path) else {
            throw XCTSkip("accounts server directory not found")
        }
        let nodeCandidates = ["/opt/homebrew/bin/node", "/usr/local/bin/node", "/usr/bin/node"]
        guard let nodePath = nodeCandidates.first(where: { FileManager.default.isExecutableFile(atPath: $0) }) else {
            throw XCTSkip("node binary not available")
        }

        let root = FileManager.default.temporaryDirectory.appendingPathComponent("KolmogorQueueServerE2E-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let harness = root.appendingPathComponent("queue-server-harness.mjs")
        let sqlitePath = root.appendingPathComponent("accounts.sqlite").path
        let harnessCode = """
        import http from 'node:http';
        import { once } from 'node:events';
        import { Accounts } from '\(accountsDir.appendingPathComponent("identity.mjs").path)';
        import { accountServer } from '\(accountsDir.appendingPathComponent("server.mjs").path)';

        const accounts = new Accounts('\(sqlitePath)');
        const tx = accounts.begin();
        const { session } = accounts.identify({ sub: 'alice', email: 'alice@example.invalid', email_verified: true, nonce: tx.nonce }, tx);
        const broker = {
          async call() { return { ready: true }; },
          async chat() { return { status: 'completed', thread: '30000000-0000-4000-8000-000000000001', reply: 'ok' }; },
          display() { throw new Error('unused'); },
        };
        const probe = http.createServer();
        probe.listen(0, '127.0.0.1');
        await once(probe, 'listening');
        const port = probe.address().port;
        probe.close();
        await once(probe, 'close');
        const origin = 'http://127.0.0.1:' + port;
        const server = accountServer({ origin, accounts, google: { url: () => '', verify: async () => ({}) }, broker });
        server.listen(port, '127.0.0.1');
        await once(server, 'listening');
        process.stdout.write(JSON.stringify({ origin, cookie: 'kg_local_session=' + session }) + '\\n');
        process.stdin.resume();
        process.stdin.on('end', () => { server.closeAllConnections(); server.close(); accounts.db.close(); process.exit(0); });
        """
        try Data(harnessCode.utf8).write(to: harness)

        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: nodePath)
        proc.arguments = [harness.path]
        proc.currentDirectoryURL = accountsDir
        let stdinPipe = Pipe()
        let stdoutPipe = Pipe()
        proc.standardInput = stdinPipe
        proc.standardOutput = stdoutPipe
        proc.standardError = FileHandle.nullDevice
        try proc.run()
        defer {
            try? stdinPipe.fileHandleForWriting.close()
            if proc.isRunning { proc.terminate() }
            proc.waitUntilExit()
        }

        var lineData = Data()
        while let byte = try stdoutPipe.fileHandleForReading.read(upToCount: 1), !byte.isEmpty {
            lineData.append(byte)
            if byte[0] == 0x0A { break }
        }
        struct ServerInfo: Decodable { let origin: String; let cookie: String }
        let info = try JSONDecoder().decode(ServerInfo.self, from: lineData)
        let origin = try XCTUnwrap(URL(string: info.origin))
        let transport = RemoteWorkspaceQueueTransport(origin: origin) { info.cookie }

        let threadID = UUID().uuidString.lowercased()
        let firstState = AppState(
            tasks: [makeTask(id: threadID, runtimeThreadID: threadID, status: .running)],
            runtime: QueueControlledRuntime(),
            preferences: isolatedPrefs(),
            queuedPromptStore: QueuedPromptStore(fileURL: try temporaryStoreURL()),
            queueSyncTransport: transport
        )
        let q1 = await firstState.submitOrQueue(prompt: "Survives Mac wipe", toTaskID: threadID)
        let q2 = await firstState.submitOrQueue(prompt: "Second queued item", toTaskID: threadID)
        XCTAssertTrue(q1)
        XCTAssertTrue(q2)
        await firstState.acceptImagePrompt(prompt: "local image caption",
            dataURL: "data:image/png;base64,iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+jH1sAAAAASUVORK5CYII=",
            taskID: threadID, modelID: firstState.tasks[0].model, requestID: UUID().uuidString)
        XCTAssertNotNil(firstState.queuedPrompts[threadID]?.last?.imageAttachment)
        // Wait for serialized background POST to land on the real Node server.
        try await Task.sleep(for: .milliseconds(250))
        let wire = try await transport.fetchQueues()
        XCTAssertEqual(wire[threadID]?.prompts.map(\.text), ["Survives Mac wipe", "Second queued item"])
        XCTAssertEqual(wire[threadID]?.paused, true)

        // Fresh Mac with an empty local queue store restores directly from the live Node server.
        let freshStore = QueuedPromptStore(fileURL: try temporaryStoreURL())
        let freshState = AppState(
            tasks: [makeTask(id: threadID, runtimeThreadID: threadID, status: .waiting)],
            preferences: isolatedPrefs(),
            queuedPromptStore: freshStore,
            queueSyncTransport: transport
        )
        XCTAssertTrue(freshState.queuedPrompts[threadID, default: []].isEmpty)
        await freshState.syncQueuesWithServer()
        XCTAssertEqual(freshState.queuedPrompts[threadID]?.map(\.text), ["Survives Mac wipe", "Second queued item"])
        XCTAssertTrue(freshState.pausedQueueTaskIDs.contains(threadID))
        // And the restored queue was also persisted locally for offline resilience.
        let persistedOnFreshMac = try freshStore.load()
        XCTAssertEqual(persistedOnFreshMac[threadID]?.prompts.map(\.text), ["Survives Mac wipe", "Second queued item"])
    }
}
