import Combine
import Foundation
import XCTest
@testable import Computa

final class RemoteAgentSyncTests: XCTestCase {
    private final class MockEventConnection: RemoteAgentEventConnection, @unchecked Sendable {
        private let lock = NSLock()
        private var _closed = false
        var isClosed: Bool { lock.withLock { _closed } }
        func close() { lock.withLock { _closed = true } }
    }

    @MainActor
    private final class InertCookieStore: WorkspaceAccountCookieStore {
        func sessionCookieHeader(for origin: URL) async -> String? { nil }
        func storeSessionCookie(_ cookie: HTTPCookie) async {}
        func clearSessionCookie(for origin: URL) async {}
    }

    @MainActor
    private func makeTestAccountController() -> WorkspaceAccountController {
        WorkspaceAccountController(cookieStore: InertCookieStore(), onSessionMutated: {})
    }

    private final class MockAgentSyncTransport: RemoteAgentSyncTransport, @unchecked Sendable {
        struct MirrorStartCall: Sendable {
            let agentID: String
            let chatID: String
            let request: String
            let prompt: String
            let state: String
            let startedAt: Int64?
        }
        struct MirrorUpdateCall: Sendable {
            let agentID: String
            let chatID: String
            let requestID: String
            let delta: String?
            let reply: String?
            let error: String?
            let state: String?
            let startedAt: Int64?
            let workedForSeconds: Double?
            let activity: [RemoteSyncedActivityItem]?
        }

        let clientID: String
        private let lock = NSLock()
        private var _fetchAgentsResponse: RemoteAgentListResponse
        private var _conversations: [String: RemoteAgentConversationResponse] = [:]
        private var _pagedConversations: [String: [Int: RemoteAgentConversationResponse]] = [:]
        private var _upsertedAgentIDs: [String] = []
        private var _upsertedPayloads: [(agentID: String, name: String?, avatarDataUrl: String?)] = []
        private var _upsertedModels: [(agentID: String, model: String?)] = []
        private var _startFreshCalls: [(agentID: String, newChatID: String?)] = []
        private var _deletedAgentIDs: [String] = []
        private var _rebindCalls: [(agentID: String, chatID: String, aliasID: String)] = []
        private var _mirrorStarts: [MirrorStartCall] = []
        private var _mirrorUpdates: [MirrorUpdateCall] = []
        private var _pauseTurnCalls: [(agentID: String?, chatID: String, requestID: String)] = []
        private var _backfills: [(agentID: String, chatID: String, turnCount: Int, archived: Bool, payloads: [RemoteBackfillTurnItem])] = []
        private var _frameHandler: (@Sendable (RemoteAgentSyncFrame) -> Void)?
        private var _closeHandler: (@Sendable (RemoteAgentSyncError?) -> Void)?
        private var _connection: MockEventConnection?

        init(
            clientID: String = "mac-test-client",
            agents: [RemoteSyncedAgent] = [],
            syncSeq: Int64 = 10
        ) {
            self.clientID = clientID
            self._fetchAgentsResponse = RemoteAgentListResponse(agents: agents, syncSeq: syncSeq)
        }

        var upsertedAgentIDs: [String] { lock.withLock { _upsertedAgentIDs } }
        var upsertedPayloads: [(agentID: String, name: String?, avatarDataUrl: String?)] { lock.withLock { _upsertedPayloads } }
        var upsertedModels: [(agentID: String, model: String?)] { lock.withLock { _upsertedModels } }
        var startFreshCalls: [(agentID: String, newChatID: String?)] { lock.withLock { _startFreshCalls } }
        var deletedAgentIDs: [String] { lock.withLock { _deletedAgentIDs } }
        var rebindCalls: [(agentID: String, chatID: String, aliasID: String)] { lock.withLock { _rebindCalls } }
        var mirrorStarts: [MirrorStartCall] { lock.withLock { _mirrorStarts } }
        var mirrorUpdates: [MirrorUpdateCall] { lock.withLock { _mirrorUpdates } }
        var pauseTurnCalls: [(agentID: String?, chatID: String, requestID: String)] { lock.withLock { _pauseTurnCalls } }
        var backfills: [(agentID: String, chatID: String, turnCount: Int, archived: Bool, payloads: [RemoteBackfillTurnItem])] {
            lock.withLock { _backfills }
        }

        func setConversation(_ response: RemoteAgentConversationResponse, for chatID: String, before: Int? = nil) {
            lock.withLock {
                if let before {
                    var pages = _pagedConversations[chatID.lowercased()] ?? [:]
                    pages[before] = response
                    _pagedConversations[chatID.lowercased()] = pages
                } else {
                    _conversations[chatID.lowercased()] = response
                }
            }
        }

        func emit(_ frame: RemoteAgentSyncFrame) {
            let handler = lock.withLock { _frameHandler }
            handler?(frame)
        }

        func fetchAgents(includeDeleted _: Bool, includeTurns _: Bool) async throws -> RemoteAgentListResponse {
            lock.withLock { _fetchAgentsResponse }
        }

        func fetchConversation(agentID _: String, chatID: String, before: Int?) async throws -> RemoteAgentConversationResponse {
            if let before, let hit = lock.withLock({ _pagedConversations[chatID.lowercased()]?[before] }) {
                return hit
            }
            if before == nil, let hit = lock.withLock({ _conversations[chatID.lowercased()] }) {
                return hit
            }
            throw RemoteAgentSyncError.invalidResponse(404)
        }

        func upsertAgent(agentID: String, payload: RemoteAgentUpsertPayload) async throws -> RemoteAgentMutationResponse {
            lock.withLock {
                _upsertedAgentIDs.append(agentID.lowercased())
                _upsertedPayloads.append((agentID.lowercased(), payload.name, payload.avatarDataUrl))
                _upsertedModels.append((agentID.lowercased(), payload.model))
            }
            return RemoteAgentMutationResponse(agent: nil, previousChatId: nil, activeChatId: nil, skippedDeleted: false, syncSeq: 11)
        }

        func startFresh(agentID: String, newChatID: String?, title _: String?, model _: String?) async throws -> RemoteAgentMutationResponse {
            lock.withLock { _startFreshCalls.append((agentID.lowercased(), newChatID?.lowercased())) }
            return RemoteAgentMutationResponse(agent: nil, previousChatId: nil, activeChatId: newChatID, skippedDeleted: false, syncSeq: 12)
        }

        func deleteAgent(agentID: String) async throws {
            lock.withLock { _deletedAgentIDs.append(agentID.lowercased()) }
        }

        func rebindChat(agentID: String, chatID: String, aliasID: String) async throws {
            lock.withLock { _rebindCalls.append((agentID.lowercased(), chatID.lowercased(), aliasID.lowercased())) }
        }

        func mirrorTurnStart(agentID: String, chatID: String, payload: RemoteMirrorTurnStartPayload) async throws {
            lock.withLock {
                _mirrorStarts.append(MirrorStartCall(
                    agentID: agentID.lowercased(),
                    chatID: chatID.lowercased(),
                    request: payload.request.lowercased(),
                    prompt: payload.prompt,
                    state: payload.state,
                    startedAt: payload.startedAt
                ))
            }
        }

        func mirrorTurnUpdate(agentID: String, chatID: String, requestID: String, payload: RemoteMirrorTurnUpdatePayload) async throws {
            lock.withLock {
                _mirrorUpdates.append(MirrorUpdateCall(
                    agentID: agentID.lowercased(),
                    chatID: chatID.lowercased(),
                    requestID: requestID.lowercased(),
                    delta: payload.delta,
                    reply: payload.reply,
                    error: payload.error,
                    state: payload.state,
                    startedAt: payload.startedAt,
                    workedForSeconds: payload.workedForSeconds,
                    activity: payload.activity
                ))
            }
        }

        func pauseTurn(agentID: String?, chatID: String, requestID: String) async throws {
            lock.withLock {
                _pauseTurnCalls.append((agentID?.lowercased(), chatID.lowercased(), requestID.lowercased()))
            }
        }

        func backfillTurns(agentID: String, chatID: String, payload: RemoteBackfillPayload) async throws {
            lock.withLock {
                _backfills.append((
                    agentID.lowercased(),
                    chatID.lowercased(),
                    payload.turns.count,
                    payload.archived ?? false,
                    payload.turns
                ))
            }
        }

        func openEventStream(
            sinceSeq _: Int64,
            onFrame: @escaping @Sendable (RemoteAgentSyncFrame) -> Void,
            onClose: @escaping @Sendable (RemoteAgentSyncError?) -> Void
        ) async throws -> any RemoteAgentEventConnection {
            let conn = MockEventConnection()
            lock.withLock {
                _frameHandler = onFrame
                _closeHandler = onClose
                _connection = conn
            }
            return conn
        }
    }

    private func makePreferences() -> UserDefaults {
        let suite = "Computa.RemoteAgentSyncTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)
        return defaults
    }

    private func makeTempStore() -> SyncedAgentLocalStore {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("RemoteAgentSyncTests-\(UUID().uuidString)", isDirectory: true)
        return SyncedAgentLocalStore(fileURL: dir.appendingPathComponent("cache-v1.json"))
    }

    @MainActor
    func testRenamedRuntimeThreadResolvesItsOriginalConversationAfterRestart() throws {
        let defaults = makePreferences()
        let store = makeTempStore()
        let id = UUID().uuidString.lowercased(), agent = UUID().uuidString.lowercased()
        let thread = UUID().uuidString.lowercased()
        let origin = RuntimeHandoffOrigin(agentID: agent, chatID: id)
        let state = AppState(tasks: [], runtime: nil, preferences: defaults, syncedAgentLocalStore: store)
        state.rememberRuntimeHandoff(origin, threadID: thread)
        let restarted = AppState(tasks: [], runtime: nil, preferences: defaults, syncedAgentLocalStore: store)
        defer { state.browserSession.shutdown(); restarted.browserSession.shutdown() }
        let task = AgentTask(id: thread, runtimeThreadID: thread, title: "Changed wording",
                             summary: "", status: .completed, workspace: "", model: "local")
        let binding = restarted.resolveSyncIdentity(for: task)
        XCTAssertEqual(binding.agentID, agent)
        XCTAssertEqual(binding.chatID, id)
        XCTAssertEqual(binding.aliasID, thread)
        XCTAssertNil(restarted.workspaceTabs.agent(forKey: thread), "The importer must not create a new agent")
        var persisted = task
        persisted.handoffOrigin = origin
        let decoded = try JSONDecoder().decode(AgentTask.self, from: JSONEncoder().encode(persisted))
        XCTAssertEqual(decoded.withID(UUID().uuidString).handoffOrigin, origin)
    }

    @MainActor
    func testReconcileHydratesPhoneAgentAndBackfillsLocalAgent() async throws {
        let phoneAgentID = UUID().uuidString.lowercased()
        let phoneChatID = UUID().uuidString.lowercased()
        let archivedChatID = UUID().uuidString.lowercased()
        let turnReqID = UUID().uuidString.lowercased()
        let nowMs = Int64(Date.now.timeIntervalSince1970 * 1000)

        let phoneAgent = RemoteSyncedAgent(
            id: phoneAgentID,
            name: "Phone Researcher",
            instructions: "Always answer in bullet points.",
            avatarDataUrl: nil,
            activeChatId: phoneChatID,
            activeChatAlias: nil,
            model: "gpt-5.4",
            deleted: false,
            createdAt: nowMs - 5000,
            updatedAt: nowMs,
            activeChat: RemoteSyncedConversationSummary(
                id: phoneChatID,
                aliasId: nil,
                title: "Phone chat",
                model: "gpt-5.4",
                updated: 1,
                createdAt: nowMs - 5000,
                turnCount: 1,
                working: false,
                workingRequest: nil,
                workingSource: nil,
                lastPrompt: "Summarize Q4",
                lastReply: "- Revenue up 20%",
                turns: [
                    RemoteSyncedTurn(
                        seq: 1,
                        request: turnReqID,
                        prompt: "Summarize Q4",
                        reply: "- Revenue up 20%",
                        error: nil,
                        state: "completed",
                        model: "gpt-5.4",
                        requestedModel: "gpt-5.4",
                        source: "phone",
                        updatedAt: nowMs,
                        liveReply: nil
                    )
                ]
            ),
            history: [
                RemoteSyncedConversationSummary(
                    id: archivedChatID,
                    aliasId: nil,
                    title: "Earlier Q3 Thread",
                    model: "gpt-5.4",
                    updated: 0,
                    createdAt: nowMs - 10_000,
                    turnCount: 2,
                    working: false,
                    workingRequest: nil,
                    workingSource: nil,
                    lastPrompt: nil,
                    lastReply: nil,
                    turns: nil
                )
            ]
        )

        let localTaskID = UUID().uuidString.lowercased()
        let localTask = AgentTask(
            id: localTaskID,
            runtimeThreadID: localTaskID,
            title: "Local Mac Agent",
            summary: "Check builds",
            status: .completed,
            workspace: "/tmp",
            model: "gpt-5.4",
            entries: [
                TimelineEntry(id: UUID().uuidString, kind: .user, title: "You", body: "Check builds"),
                TimelineEntry(id: UUID().uuidString, kind: .assistant, title: "Kolmogor", body: "All green."),
            ]
        )

        let transport = MockAgentSyncTransport(agents: [phoneAgent], syncSeq: 42)
        let store = makeTempStore()
        let state = AppState(
            tasks: [localTask],
            runtime: nil,
            preferences: makePreferences(),
            agentSyncTransport: transport,
            syncedAgentLocalStore: store,
            workspaceAccount: makeTestAccountController()
        )

        await state.reconcileAgentsWithServer()

        // Phone agent hydrated on Mac with profile, instructions, history, and transcript!
        let hydrated = try XCTUnwrap(state.tasks.first { $0.id.lowercased() == phoneChatID })
        let profile = try XCTUnwrap(state.workspaceTabs.agent(for: hydrated))
        XCTAssertEqual(profile.name, "Phone Researcher")
        XCTAssertEqual(profile.instructions, "Always answer in bullet points.")
        XCTAssertEqual(profile.history.map(\.id), [archivedChatID])
        XCTAssertEqual(hydrated.entries.count, 2)
        XCTAssertEqual(hydrated.entries[0].kind, .user)
        XCTAssertEqual(hydrated.entries[0].body, "Summarize Q4")
        XCTAssertEqual(hydrated.entries[1].kind, .assistant)
        XCTAssertEqual(hydrated.entries[1].body, "- Revenue up 20%")
        XCTAssertTrue(state.remoteSyncNeedsContextHandoff.contains(hydrated.id))

        // Local Mac agent was pushed up and its history turn was backfilled!
        XCTAssertTrue(transport.upsertedAgentIDs.contains(localTaskID))
        XCTAssertEqual(transport.backfills.count, 1)
        XCTAssertEqual(transport.backfills[0].chatID, localTaskID)
        XCTAssertEqual(transport.backfills[0].turnCount, 1)

        // Preserves remote-only Phone agent when local runtime emits an empty snapshot!
        state.replaceTasks(with: [localTask])
        XCTAssertTrue(state.tasks.contains { $0.id.lowercased() == phoneChatID })

        // Local cache persists across restarts!
        let reloaded = store.load()
        XCTAssertEqual(reloaded.lastSyncSeq, 42)
        XCTAssertEqual(reloaded.conversations[phoneChatID]?.entries.count, 2)
    }

    @MainActor
    func testLivePhoneTurnStreamsIntoMacAndSuppressesOwnEcho() async throws {
        let agentID = UUID().uuidString.lowercased()
        let chatID = UUID().uuidString.lowercased()
        let phoneReqID = UUID().uuidString.lowercased()
        let transport = MockAgentSyncTransport(clientID: "mac-1")
        let state = AppState(
            tasks: [],
            runtime: nil,
            preferences: makePreferences(),
            agentSyncTransport: transport,
            syncedAgentLocalStore: makeTempStore(),
            workspaceAccount: makeTestAccountController()
        )

        var replyChunks: [String] = []
        let cancellable = state.replyAppends.sink { append in
            replyChunks.append(append.text)
        }
        defer { cancellable.cancel() }

        // Phone sends a turn -> streams deltas -> settles
        state.handleRemoteSyncFrame(.event(RemoteAgentSyncEvent(
            seq: 11,
            kind: "turn_started",
            agentId: agentID,
            chatId: chatID,
            request: phoneReqID,
            originClientId: "phone-1",
            payload: .turnStarted(seq: 1, request: phoneReqID, prompt: "Ping from iPhone", reply: nil, model: "gpt-5.4", source: "phone")
        )))

        let task = try XCTUnwrap(state.tasks.first { $0.id.lowercased() == chatID })
        XCTAssertEqual(task.status, .running)
        XCTAssertEqual(task.entries.last?.kind, .user)
        XCTAssertEqual(task.entries.last?.body, "Ping from iPhone")

        state.handleRemoteSyncFrame(.event(RemoteAgentSyncEvent(
            seq: 11,
            kind: "turn_delta",
            agentId: agentID,
            chatId: chatID,
            request: phoneReqID,
            originClientId: "phone-1",
            payload: .turnDelta(request: phoneReqID, delta: "Pong ", text: "Pong ", source: "phone")
        )))
        state.handleRemoteSyncFrame(.event(RemoteAgentSyncEvent(
            seq: 11,
            kind: "turn_delta",
            agentId: agentID,
            chatId: chatID,
            request: phoneReqID,
            originClientId: "phone-1",
            payload: .turnDelta(request: phoneReqID, delta: "live!", text: "Pong live!", source: "phone")
        )))
        XCTAssertEqual(replyChunks, ["live!"])

        state.handleRemoteSyncFrame(.event(RemoteAgentSyncEvent(
            seq: 12,
            kind: "turn_settled",
            agentId: agentID,
            chatId: chatID,
            request: phoneReqID,
            originClientId: "phone-1",
            payload: .turnSettled(seq: 1, request: phoneReqID, prompt: "Ping from iPhone", reply: "Pong live!", error: nil, state: "completed", model: "gpt-5.4", source: "phone")
        )))

        let settled = try XCTUnwrap(state.tasks.first { $0.id.lowercased() == chatID })
        XCTAssertEqual(settled.status, .completed)
        XCTAssertEqual(settled.entries.last?.kind, .assistant)
        XCTAssertEqual(settled.entries.last?.body, "Pong live!")
        XCTAssertEqual(settled.entries.last?.isStreaming, false)

        // Echo of Mac's own clientID must be ignored without duplicating anything!
        let echoReq = UUID().uuidString.lowercased()
        state.handleRemoteSyncFrame(.event(RemoteAgentSyncEvent(
            seq: 13,
            kind: "turn_started",
            agentId: agentID,
            chatId: chatID,
            request: echoReq,
            originClientId: "mac-1",
            payload: .turnStarted(seq: 2, request: echoReq, prompt: "Echo should be skipped", reply: nil, model: "gpt-5.4", source: "mac")
        )))
        let afterEcho = try XCTUnwrap(state.tasks.first { $0.id.lowercased() == chatID })
        XCTAssertEqual(afterEcho.entries.count, 2)
        XCTAssertEqual(state.remoteSyncCache.lastSyncSeq, 13)
    }

    @MainActor
    func testMacMutationsAndTurnMirrorToServerAndCarryPhoneContext() async throws {
        let runtime = SwitchRecordingRuntime()
        let transport = MockAgentSyncTransport(clientID: "mac-2")
        let state = AppState(
            tasks: [],
            runtime: runtime,
            preferences: makePreferences(),
            agentSyncTransport: transport,
            syncedAgentLocalStore: makeTempStore(),
            workspaceAccount: makeTestAccountController()
        )

        // 1. Create agent on Mac -> mirrors upsert
        let created = try state.createAgent(name: "Ops Bot", instructions: "Be terse.", select: true)
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(transport.upsertedAgentIDs.count, 1)

        // 2. Phone sends turn 1 into this agent
        let task = try XCTUnwrap(state.resolveAgentTask(id: created.id))
        let identity = state.resolveSyncIdentity(for: task)
        let phoneReq = UUID().uuidString.lowercased()
        state.handleRemoteSyncFrame(.event(RemoteAgentSyncEvent(
            seq: 20,
            kind: "turn_settled",
            agentId: identity.agentID,
            chatId: identity.chatID,
            request: phoneReq,
            originClientId: "phone-2",
            payload: .turnSettled(seq: 1, request: phoneReq, prompt: "Phone question", reply: "Server answer", error: nil, state: "completed", model: "gpt-5.4", source: "phone")
        )))

        // 3. Now Mac sends turn 2 -> local runtime receives Phone history + instructions, AND server receives live mirror!
        let delivered = await state.submit(prompt: "Mac follow-up", toTaskID: created.id)
        XCTAssertTrue(delivered)
        let sub = await runtime.lastSubmission()
        let wirePrompt = try XCTUnwrap(sub?.prompt)
        XCTAssertTrue(wirePrompt.contains("Phone question"))
        XCTAssertTrue(wirePrompt.contains("Server answer"))
        XCTAssertTrue(wirePrompt.contains("Be terse."))
        XCTAssertTrue(wirePrompt.contains("Mac follow-up"))

        // Stream delta and finish locally -> mirrors to server!
        state.apply(.taskStatusChanged(taskID: created.id, status: .running))
        state.apply(.assistantMessageDelta(taskID: created.id, itemID: "a1", delta: "Mac live answer"))
        state.apply(.timelineEntryAppended(taskID: created.id, entry: TimelineEntry(id: "a1", kind: .assistant, title: "Kolmogor", body: "Mac live answer")))
        state.apply(.taskStatusChanged(taskID: created.id, status: .completed))

        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(transport.mirrorStarts.count, 1)
        XCTAssertEqual(transport.mirrorStarts[0].prompt, "Mac follow-up")
        XCTAssertEqual(transport.mirrorStarts[0].state, "working")
        XCTAssertTrue(transport.mirrorUpdates.contains { $0.state == "working" && $0.reply == "Mac live answer" })
        XCTAssertTrue(transport.mirrorUpdates.contains { $0.state == "completed" && $0.reply == "Mac live answer" })

        // 4. Start fresh + Delete mirror to server!
        let freshResult = try state.startFreshAgent(id: created.id)
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(transport.startFreshCalls.count, 1)
        XCTAssertEqual(transport.startFreshCalls[0].newChatID, freshResult.agent.id.lowercased())

        _ = try state.deleteAgent(id: freshResult.agent.id)
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(transport.deletedAgentIDs.count, 1)
    }

    func testWebSocketFrameDecoderParsesServerProtocolFrames() throws {
        let ready = LiveRemoteAgentSyncTransport.decodeFrame(from: #"{"type":"ready","syncSeq":77}"#)
        XCTAssertEqual(ready, .ready(syncSeq: 77))

        let resync = LiveRemoteAgentSyncTransport.decodeFrame(from: #"{"type":"resync","syncSeq":99}"#)
        XCTAssertEqual(resync, .resync(syncSeq: 99))

        let deltaJSON = """
        {"type":"event","seq":78,"kind":"turn_delta","agentId":"a1","chatId":"c1","request":"r1","originClientId":"phone-1","payload":{"request":"r1","delta":"hi","text":"hi","source":"phone"}}
        """
        let delta = LiveRemoteAgentSyncTransport.decodeFrame(from: deltaJSON)
        XCTAssertEqual(
            delta,
            .event(RemoteAgentSyncEvent(
                seq: 78,
                kind: "turn_delta",
                agentId: "a1",
                chatId: "c1",
                request: "r1",
                originClientId: "phone-1",
                payload: .turnDelta(request: "r1", delta: "hi", text: "hi", source: "phone")
            ))
        )
    }

    @MainActor
    func testLateHistoryLoadPushesAllLocalMacAgentsAndAvatarsPastFortyServerAgents() async throws {
        let nowMs = Int64(Date.now.timeIntervalSince1970 * 1000)

        // Seed 45 remote server agents + 1 pre-existing server agent matching a local Mac agent WITHOUT avatar yet.
        let existingAgentUUID = UUID()
        let existingChatID = UUID().uuidString.lowercased()
        let freshLocalUUID = UUID()
        let freshLocalChatID = UUID().uuidString.lowercased()

        var remoteAgents: [RemoteSyncedAgent] = (0..<45).map { idx in
            let id = UUID().uuidString.lowercased()
            return RemoteSyncedAgent(
                id: id,
                name: "Remote Agent \(idx)",
                instructions: "",
                avatarDataUrl: nil,
                activeChatId: id,
                activeChatAlias: nil,
                model: "gpt-5.4",
                deleted: false,
                createdAt: nowMs - Int64(idx * 1000),
                updatedAt: nowMs - Int64(idx * 1000),
                activeChat: nil,
                history: []
            )
        }
        remoteAgents.append(RemoteSyncedAgent(
            id: existingAgentUUID.uuidString.lowercased(),
            name: "kolmogor",
            instructions: "",
            avatarDataUrl: nil, // Created via mirrorTurnStart before avatar uploaded
            activeChatId: existingChatID,
            activeChatAlias: nil,
            model: "gpt-5.4",
            deleted: false,
            createdAt: nowMs,
            updatedAt: nowMs + 5000, // Newer server timestamp must NOT wipe local Mac avatar!
            activeChat: nil,
            history: []
        ))

        let avatarDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("RemoteAgentSyncAvatarTests-\(UUID().uuidString)", isDirectory: true)
        let avatarStore = AgentAvatarStore(directory: avatarDir)
        let tinyPNG = "data:image/png;base64,iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII="
        let avatarFile1 = try await avatarStore.saveImage(fromBase64: tinyPNG)
        let avatarFile2 = try await avatarStore.saveImage(fromBase64: tinyPNG)

        let transport = MockAgentSyncTransport(agents: remoteAgents, syncSeq: 100)
        let state = AppState(
            tasks: [],
            runtime: nil,
            preferences: makePreferences(),
            agentSyncTransport: transport,
            syncedAgentLocalStore: makeTempStore(),
            workspaceAccount: makeTestAccountController(),
            agentAvatarStore: avatarStore
        )

        // 1. Initial launch reconcile happens while local runtime history hasn't loaded yet.
        await state.reconcileAgentsWithServer()
        XCTAssertTrue(transport.upsertedAgentIDs.isEmpty)

        // 2. Local runtime history finishes loading 2 real Mac agents with custom PFPs + 1 unopened savedChat.
        let localExisting = AgentTask(
            id: existingChatID,
            runtimeThreadID: existingChatID,
            title: "kolmogor",
            summary: "work",
            status: .completed,
            updatedAt: Date(timeIntervalSince1970: Double(nowMs) / 1000.0),
            workspace: "/tmp",
            model: "gpt-5.4",
            entries: [
                TimelineEntry(id: UUID().uuidString, kind: .user, title: "You", body: "Deploy sync"),
                TimelineEntry(id: UUID().uuidString, kind: .assistant, title: "Kolmogor", body: "Deployed."),
            ]
        )
        let localFresh = AgentTask(
            id: freshLocalChatID,
            runtimeThreadID: freshLocalChatID,
            title: "daywake",
            summary: "ios app",
            status: .completed,
            updatedAt: Date(timeIntervalSince1970: Double(nowMs - 60_000) / 1000.0),
            workspace: "/tmp",
            model: "gpt-5.4",
            entries: [
                TimelineEntry(id: UUID().uuidString, kind: .user, title: "You", body: "Check daywake"),
                TimelineEntry(id: UUID().uuidString, kind: .assistant, title: "Kolmogor", body: "Checked."),
            ]
        )
        state.workspaceTabs.setAgent(
            SavedWorkspace.Agent(id: existingAgentUUID, name: "kolmogor", instructions: "Ship fast.", avatarFile: avatarFile1),
            for: localExisting
        )
        state.workspaceTabs.setAgent(
            SavedWorkspace.Agent(id: freshLocalUUID, name: "daywake", instructions: "", avatarFile: avatarFile2),
            for: localFresh
        )
        state.replaceTasks(with: [localExisting, localFresh])

        // 3. Reconcile again (as triggered right after loadWorkspaceHistory) -> BOTH local Mac agents + PFPs upload!
        await state.reconcileAgentsWithServer()

        // Local avatar on `kolmogor` must NOT have been wiped by server's avatarDataUrl == nil!
        let preservedLocal = try XCTUnwrap(state.tasks.first { $0.id == existingChatID })
        XCTAssertEqual(state.workspaceTabs.agent(for: preservedLocal)?.avatarFile, avatarFile1)

        // Both local Mac agents pushed up WITH base64 PNG avatars (even with 45 remote agents ahead of them!)
        let up1 = try XCTUnwrap(transport.upsertedPayloads.first { $0.agentID == existingAgentUUID.uuidString.lowercased() })
        XCTAssertEqual(up1.name, "kolmogor")
        XCTAssertTrue(up1.avatarDataUrl?.hasPrefix("data:image/png;base64,") == true)

        let up2 = try XCTUnwrap(transport.upsertedPayloads.first { $0.agentID == freshLocalUUID.uuidString.lowercased() })
        XCTAssertEqual(up2.name, "daywake")
        XCTAssertTrue(up2.avatarDataUrl?.hasPrefix("data:image/png;base64,") == true)

        // Turns for both local Mac agents were backfilled to the server!
        XCTAssertTrue(transport.backfills.contains { $0.chatID == existingChatID && $0.turnCount == 1 })
        XCTAssertTrue(transport.backfills.contains { $0.chatID == freshLocalChatID && $0.turnCount == 1 })

        // 4. Unnamed local task with multiline title must sanitize to a valid single-line server agent name!
        let multilineChatID = UUID().uuidString.lowercased()
        let multilineTask = AgentTask(
            id: multilineChatID,
            runtimeThreadID: multilineChatID,
            title: "Continue deploying\nserver sync   \n   now",
            summary: "deploy",
            status: .completed,
            workspace: "/tmp",
            model: "gpt-5.4",
            entries: [
                TimelineEntry(id: UUID().uuidString, kind: .user, title: "You", body: "Deploy"),
                TimelineEntry(id: UUID().uuidString, kind: .assistant, title: "Kolmogor", body: "Done."),
            ]
        )
        state.replaceTasks(with: [localExisting, localFresh, multilineTask])
        await state.reconcileAgentsWithServer()
        let upMulti = try XCTUnwrap(transport.upsertedPayloads.first { $0.agentID == multilineChatID })
        XCTAssertEqual(upMulti.name, "Continue deploying server sync now")
        XCTAssertFalse(upMulti.name?.contains("\n") == true)
    }

    private actor HistoryBackfillRuntime: AgentRuntimeClient {
        nonisolated let providerName = "HistoryBackfillRuntime"
        private let stream = AsyncStream<AgentRuntimeEvent>.makeStream()
        private let history: WorkspaceHistory
        private let savedByID: [String: AgentTask]
        private var _interruptedTaskIDs: [AgentTask.ID] = []
        private var _submissions: [(prompt: String, taskID: AgentTask.ID, modelID: String)] = []

        init(history: WorkspaceHistory, savedByID: [String: AgentTask]) {
            self.history = history
            self.savedByID = savedByID
        }

        var interruptedTaskIDs: [AgentTask.ID] { _interruptedTaskIDs }
        var submissions: [(prompt: String, taskID: AgentTask.ID, modelID: String)] { _submissions }

        nonisolated func events() -> AsyncStream<AgentRuntimeEvent> { stream.stream }
        func loadTasks() async throws -> [AgentTask] { history.tasks }
        func loadWorkspaceHistory(including _: Set<String>, excluding _: Set<String>) async throws -> WorkspaceHistory { history }
        func readSavedChat(_ id: String) async throws -> AgentTask {
            guard let task = savedByID[id.lowercased()] else {
                throw NSError(domain: "HistoryBackfillRuntime", code: 404)
            }
            return task
        }
        func submit(prompt: String, toTaskID taskID: AgentTask.ID, modelID: String) async throws {
            _submissions.append((prompt: prompt, taskID: taskID, modelID: modelID))
        }
        func interrupt(taskID: AgentTask.ID) async throws {
            _interruptedTaskIDs.append(taskID)
        }
        func resolveApproval(requestID _: String, approved _: Bool) async throws {}
        func shutdown() async -> RuntimeShutdownReport {
            stream.continuation.finish()
            return RuntimeShutdownReport(issues: [])
        }
    }

    @MainActor
    func testFullChatHistoryPaginationAndArchivedSavedChatBackfill() async throws {
        let nowMs = Int64(Date.now.timeIntervalSince1970 * 1000)

        // 1. Remote agent with 2 paginated pages (server returns latest turn with next=2, older page has turn 1).
        let remoteAgentID = UUID().uuidString.lowercased()
        let remoteChatID = UUID().uuidString.lowercased()
        let remoteTurn1Req = UUID().uuidString.lowercased()
        let remoteTurn2Req = UUID().uuidString.lowercased()
        let remoteAgent = RemoteSyncedAgent(
            id: remoteAgentID,
            name: "Paginated Server Agent",
            instructions: "",
            avatarDataUrl: nil,
            activeChatId: remoteChatID,
            activeChatAlias: nil,
            model: "gpt-5.4",
            deleted: false,
            createdAt: nowMs - 60_000,
            updatedAt: nowMs,
            activeChat: RemoteSyncedConversationSummary(
                id: remoteChatID,
                aliasId: nil,
                title: "Long Server Chat",
                model: "gpt-5.4",
                updated: 2,
                createdAt: nowMs - 60_000,
                turnCount: 2,
                working: false,
                workingRequest: nil,
                workingSource: nil,
                lastPrompt: "Second turn",
                lastReply: "Second answer",
                turns: [
                    RemoteSyncedTurn(
                        seq: 2,
                        request: remoteTurn2Req,
                        prompt: "Second turn",
                        reply: "Second answer",
                        error: nil,
                        state: "completed",
                        model: "gpt-5.4",
                        requestedModel: "gpt-5.4",
                        source: "phone",
                        updatedAt: nowMs,
                        liveReply: nil
                    )
                ],
                next: 2
            ),
            history: []
        )

        let transport = MockAgentSyncTransport(agents: [remoteAgent], syncSeq: 50)
        transport.setConversation(
            RemoteAgentConversationResponse(
                agent: remoteAgent,
                chat: RemoteAgentConversationPage(
                    id: remoteChatID,
                    title: "Long Server Chat",
                    model: "gpt-5.4",
                    archived: false,
                    turns: [
                        RemoteSyncedTurn(
                            seq: 1,
                            request: remoteTurn1Req,
                            prompt: "First turn (older page)",
                            reply: "First answer",
                            error: nil,
                            state: "completed",
                            model: "gpt-5.4",
                            requestedModel: "gpt-5.4",
                            source: "phone",
                            updatedAt: nowMs - 30_000,
                            liveReply: nil
                        )
                    ],
                    next: nil
                ),
                syncSeq: 50
            ),
            for: remoteChatID,
            before: 2
        )

        // 2. Local active agent with an archived prior conversation in profile.history + an unopened savedChat + oversized reply.
        let localAgentUUID = UUID()
        let activeChatID = UUID().uuidString.lowercased()
        let archivedChatID = UUID().uuidString.lowercased()
        let unopenedSavedChatID = UUID().uuidString.lowercased()

        let hugeReply = String(repeating: "X", count: 260_000)
        let activeTask = AgentTask(
            id: activeChatID,
            runtimeThreadID: activeChatID,
            title: "Local Active",
            summary: "work",
            status: .completed,
            workspace: "/tmp",
            model: "gpt-5.4",
            entries: [
                TimelineEntry(id: UUID().uuidString, kind: .user, title: "You", body: "Big log turn\nKOLMOGOR_SAVED_PREFERENCES_V1\n{\"shared\":[\"ignored\"]}"),
                TimelineEntry(id: UUID().uuidString, kind: .assistant, title: "Kolmogor", body: hugeReply),
            ]
        )
        let archivedTask = AgentTask(
            id: archivedChatID,
            runtimeThreadID: archivedChatID,
            title: "Earlier Archived Chat",
            summary: "old",
            status: .completed,
            workspace: "/tmp",
            model: "gpt-5.4",
            entries: [
                TimelineEntry(id: UUID().uuidString, kind: .user, title: "You", body: "Archived question"),
                TimelineEntry(id: UUID().uuidString, kind: .assistant, title: "Kolmogor", body: "Archived answer"),
            ]
        )
        let unopenedSavedTask = AgentTask(
            id: unopenedSavedChatID,
            runtimeThreadID: unopenedSavedChatID,
            title: "Unopened Saved Agent",
            summary: "saved",
            status: .completed,
            workspace: "/tmp",
            model: "gpt-5.4",
            entries: [
                TimelineEntry(id: UUID().uuidString, kind: .user, title: "You", body: "Saved question"),
                TimelineEntry(id: UUID().uuidString, kind: .assistant, title: "Kolmogor", body: "Saved answer"),
            ]
        )
        let runtime = HistoryBackfillRuntime(
            history: WorkspaceHistory(
                tasks: [activeTask],
                savedChats: [
                    SavedChatSummary(
                        id: unopenedSavedChatID,
                        title: "Unopened Saved Agent",
                        workspace: "/tmp",
                        updatedAt: Date.now.timeIntervalSince1970 - 120
                    )
                ]
            ),
            savedByID: [
                archivedChatID: archivedTask,
                unopenedSavedChatID: unopenedSavedTask,
            ]
        )

        let state = AppState(
            tasks: [],
            runtime: runtime,
            preferences: makePreferences(),
            agentSyncTransport: transport,
            syncedAgentLocalStore: makeTempStore(),
            workspaceAccount: makeTestAccountController()
        )
        state.workspaceTabs.setAgent(
            SavedWorkspace.Agent(
                id: localAgentUUID,
                name: "Local Active",
                instructions: "",
                avatarFile: nil,
                history: [SavedWorkspace.Agent.Conversation(id: archivedChatID, title: "Earlier Archived Chat")]
            ),
            for: activeTask
        )

        // Start runtime so loadWorkspaceHistory populates both `tasks` and `savedChats`, then reconcile!
        state.startRuntimeIfNeeded()
        for _ in 0..<60 where state.checkingRestartQueues || state.tasks.isEmpty {
            try await Task.sleep(for: .milliseconds(50))
        }
        await state.reconcileAgentsWithServer()

        // Verify Server -> Desktop paginated older page was prepended in chronological order!
        let hydratedRemote = try XCTUnwrap(state.tasks.first { $0.id.lowercased() == remoteChatID })
        let userBodies = hydratedRemote.entries.filter { $0.kind == .user }.map(\.body)
        XCTAssertEqual(userBodies, ["First turn (older page)", "Second turn"])

        // Verify active task prompt stripped wire wrappers and oversized reply was safely truncated to <= 240 KB!
        let activeBF = try XCTUnwrap(transport.backfills.first { $0.chatID == activeChatID })
        XCTAssertFalse(activeBF.archived)
        XCTAssertEqual(activeBF.payloads.first?.prompt, "Big log turn")
        let truncatedReply = try XCTUnwrap(activeBF.payloads.first?.reply)
        XCTAssertLessThanOrEqual(truncatedReply.utf8.count, 240_000)
        XCTAssertTrue(truncatedReply.hasSuffix("…[truncated]"))

        // Verify archived prior conversation in profile.history backfilled with archived=true!
        let archivedBF = try XCTUnwrap(transport.backfills.first { $0.chatID == archivedChatID })
        XCTAssertTrue(archivedBF.archived)
        XCTAssertEqual(archivedBF.turnCount, 1)
        XCTAssertEqual(archivedBF.payloads.first?.prompt, "Archived question")

        // Verify unopened savedChat backfilled its turns automatically!
        let savedBF = try XCTUnwrap(transport.backfills.first { $0.chatID == unopenedSavedChatID })
        XCTAssertFalse(savedBF.archived)
        XCTAssertEqual(savedBF.turnCount, 1)
        XCTAssertEqual(savedBF.payloads.first?.prompt, "Saved question")
    }

    @MainActor
    func testRemoteSyncDoesNotAppendStaleMacRestartErrorsOrOverwriteRunningStatus() async throws {
        let agentID = UUID().uuidString.lowercased()
        let chatID = UUID().uuidString.lowercased()
        let completedReq = UUID().uuidString.lowercased()
        let interruptedReq = UUID().uuidString.lowercased()

        let localTask = AgentTask(
            id: chatID,
            runtimeThreadID: chatID,
            title: "Kolmogor",
            summary: "Completed turn",
            status: .completed,
            updatedAt: .now,
            workspace: "/tmp",
            model: "cli/antigravity/model/gemini-4-neon",
            entries: [
                TimelineEntry(id: completedReq, kind: .user, title: "You", body: "Completed turn"),
                TimelineEntry(id: UUID().uuidString, kind: .assistant, title: "Kolmogor", body: "Done"),
            ]
        )

        let remoteAgent = RemoteSyncedAgent(
            id: agentID,
            name: "Kolmogor",
            instructions: "",
            avatarDataUrl: nil,
            activeChatId: chatID,
            activeChatAlias: nil,
            model: "cli/antigravity/model/gemini-4-neon",
            deleted: false,
            createdAt: 1000,
            updatedAt: 2000,
            activeChat: RemoteSyncedConversationSummary(
                id: chatID,
                aliasId: nil,
                title: "Kolmogor",
                model: "cli/antigravity/model/gemini-4-neon",
                updated: 2,
                createdAt: 1000,
                turnCount: 2,
                working: false,
                workingRequest: nil,
                workingSource: nil,
                lastPrompt: "Current turn",
                lastReply: nil,
                turns: [
                    RemoteSyncedTurn(
                        seq: 1,
                        request: completedReq,
                        prompt: "Completed turn",
                        reply: "Done",
                        error: "The chat service restarted before it could confirm the reply. Your message was saved.",
                        state: "completed",
                        model: "cli/antigravity/model/gemini-4-neon",
                        requestedModel: nil,
                        source: "mac",
                        updatedAt: 1500,
                        liveReply: nil
                    ),
                    RemoteSyncedTurn(
                        seq: 2,
                        request: interruptedReq,
                        prompt: "Current turn",
                        reply: nil,
                        error: "The chat service restarted before it could confirm the reply. Your message was saved.",
                        state: "interrupted",
                        model: "cli/antigravity/model/gemini-4-neon",
                        requestedModel: nil,
                        source: "mac",
                        updatedAt: 2000,
                        liveReply: nil
                    ),
                ],
                next: nil
            ),
            history: []
        )

        let runtime = SwitchRecordingRuntime()
        let transport = MockAgentSyncTransport(agents: [remoteAgent], syncSeq: 50)
        let state = AppState(
            tasks: [localTask],
            runtime: runtime,
            preferences: makePreferences(),
            agentSyncTransport: transport,
            syncedAgentLocalStore: makeTempStore(),
            workspaceAccount: makeTestAccountController()
        )
        // Simulate an active turn running locally on Mac when server reconcile arrives
        let delivered = await state.submit(prompt: "Current turn", toTaskID: chatID)
        XCTAssertTrue(delivered)
        state.apply(.taskStatusChanged(taskID: chatID, status: .running))
        await state.reconcileAgentsWithServer()

        let updated = try XCTUnwrap(state.tasks.first { $0.id == chatID })
        let workspaceErrors = updated.entries.filter { $0.kind == .system && $0.title == "Workspace" }
        XCTAssertTrue(workspaceErrors.isEmpty, "Must not stack stale Mac server-restart Workspace error cards onto local Mac chat")
        XCTAssertEqual(updated.status, .running, "Reconcile must not overwrite an actively running local Mac task with stale interrupted state")
    }

    @MainActor
    func testMobileAvatarUpdateSurvivesReconcileAndMobileRemovalDeletesLocalAvatar() async throws {
        // 1x1 red PNG and 1x1 blue PNG
        let pngRed = "data:image/png;base64,iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mP8z8BQDwAEhQGAhKmMIQAAAABJRU5ErkJggg=="
        let pngBlue = "data:image/png;base64,iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNkYPj/HwADBwIAMCbHYQAAAABJRU5ErkJggg=="

        let avatarDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("MobileAvatarSyncTests-\(UUID().uuidString)", isDirectory: true)
        let avatarStore = AgentAvatarStore(directory: avatarDir)
        let oldLocalFile = try await avatarStore.saveImage(fromBase64: pngRed)

        let agentUUID = UUID()
        let agentID = agentUUID.uuidString.lowercased()
        let chatID = UUID().uuidString.lowercased()

        let localTask = AgentTask(
            id: chatID,
            runtimeThreadID: chatID,
            title: "Photo Agent",
            summary: "Hello",
            status: .completed,
            updatedAt: .now,
            workspace: "/tmp",
            model: "gpt-5.4",
            entries: [
                TimelineEntry(id: UUID().uuidString, kind: .user, title: "You", body: "Hello"),
                TimelineEntry(id: UUID().uuidString, kind: .assistant, title: "Kolmogor", body: "Hi"),
            ]
        )

        let remoteWithNewAvatar = RemoteSyncedAgent(
            id: agentID,
            name: "Photo Agent",
            instructions: "",
            avatarDataUrl: pngBlue,
            activeChatId: chatID,
            activeChatAlias: nil,
            model: "gpt-5.4",
            deleted: false,
            createdAt: 1000,
            updatedAt: 5000,
            activeChat: RemoteSyncedConversationSummary(
                id: chatID,
                aliasId: nil,
                title: "Photo Agent",
                model: "gpt-5.4",
                updated: 2,
                createdAt: 1000,
                turnCount: 1,
                working: false,
                workingRequest: nil,
                workingSource: nil,
                lastPrompt: "Hello",
                lastReply: "Hi",
                turns: [],
                next: nil
            ),
            history: []
        )

        let transport = MockAgentSyncTransport(agents: [remoteWithNewAvatar], syncSeq: 10)
        let state = AppState(
            tasks: [localTask],
            runtime: nil,
            preferences: makePreferences(),
            agentSyncTransport: transport,
            syncedAgentLocalStore: makeTempStore(),
            workspaceAccount: makeTestAccountController(),
            agentAvatarStore: avatarStore
        )
        state.workspaceTabs.setAgent(
            SavedWorkspace.Agent(id: agentUUID, name: "Photo Agent", instructions: "", avatarFile: oldLocalFile),
            for: localTask
        )

        // 1. Reconcile downloads Mobile's new blue PFP and must NOT push Mac's stale red PFP back over it.
        await state.reconcileAgentsWithServer()
        try await Task.sleep(for: .milliseconds(150))
        XCTAssertTrue(
            transport.upsertedPayloads.allSatisfy { $0.avatarDataUrl == nil },
            "Reconcile must not overwrite Mobile's newer server avatar with Mac's stale local avatar"
        )
        let downloadedFile = try XCTUnwrap(state.workspaceTabs.agent(for: localTask)?.avatarFile)
        XCTAssertNotEqual(downloadedFile, oldLocalFile, "Mac should have downloaded Mobile's new avatar PNG")

        // 2. Live WebSocket event when Mobile removes the PFP -> clears local Mac avatar!
        let remoteRemovedAvatar = RemoteSyncedAgent(
            id: agentID,
            name: "Photo Agent",
            instructions: "",
            avatarDataUrl: nil,
            activeChatId: chatID,
            activeChatAlias: nil,
            model: "gpt-5.4",
            deleted: false,
            createdAt: 1000,
            updatedAt: 6000,
            activeChat: remoteWithNewAvatar.activeChat,
            history: []
        )
        state.handleRemoteSyncFrame(.event(RemoteAgentSyncEvent(
            seq: 11,
            kind: "agent_upserted",
            agentId: agentID,
            chatId: chatID,
            request: nil,
            originClientId: "web-phone-1",
            payload: .agentUpserted(remoteRemovedAvatar)
        )))
        XCTAssertNil(state.workspaceTabs.agent(for: localTask)?.avatarFile, "Live avatar removal from Mobile must clear Mac's local avatar")
    }

    @MainActor
    func testLiveQueueUpdatedWebSocketFrameSyncsWithMacQueueAndRespectsSafetyInvariants() throws {
        let agentUUID = UUID()
        let agentID = agentUUID.uuidString.lowercased()
        let chatID = UUID().uuidString.lowercased()
        let aliasID = UUID().uuidString.lowercased()

        let queueDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("MobileQueueSyncTests-\(UUID().uuidString)/private-queue", isDirectory: true)
        let queueStore = QueuedPromptStore(fileURL: queueDir.appendingPathComponent("queues.json"))

        // Start task as .running (Mac actively replying) with a model-switched runtimeThreadID == aliasID
        let localTask = AgentTask(
            id: chatID,
            runtimeThreadID: aliasID,
            title: "Queue Agent",
            summary: "Working",
            status: .running,
            updatedAt: .now,
            workspace: "/tmp",
            model: "gpt-5.4",
            entries: [
                TimelineEntry(id: UUID().uuidString, kind: .user, title: "You", body: "Start build")
            ]
        )
        let transport = MockAgentSyncTransport(agents: [], syncSeq: 20)
        let state = AppState(
            tasks: [localTask],
            runtime: nil,
            preferences: makePreferences(),
            queuedPromptStore: queueStore,
            agentSyncTransport: transport,
            syncedAgentLocalStore: makeTempStore(),
            workspaceAccount: makeTestAccountController()
        )
        state.workspaceTabs.setAgent(
            SavedWorkspace.Agent(id: agentUUID, name: "Queue Agent", instructions: ""),
            for: localTask
        )

        // 1. Decode a live WebSocket queue_updated frame from Mobile while Mac is busy
        let mobileFrameJSON = """
        {
          "type": "event",
          "seq": 21,
          "kind": "queue_updated",
          "agentId": "\(agentID)",
          "chatId": "\(chatID)",
          "originClientId": "web-phone-1",
          "payload": {
            "agentId": "\(agentID)",
            "chatId": "\(chatID)",
            "queueKey": "\(aliasID)",
            "paused": false,
            "updatedAtMs": 5000,
            "items": [
              { "id": "mob-1", "text": "Run tests after build", "status": "queued", "error": null, "deliveryUncertain": false, "model": "gpt-5.4" },
              { "id": "mob-2", "text": "Publish release", "status": "queued", "error": null, "deliveryUncertain": false }
            ],
            "queuedCount": 2
          }
        }
        """
        let decoded = try XCTUnwrap(LiveRemoteAgentSyncTransport.decodeFrame(from: mobileFrameJSON))
        state.handleRemoteSyncFrame(decoded)

        XCTAssertEqual(state.queuedPrompts[chatID]?.map(\.text), ["Run tests after build", "Publish release"])
        XCTAssertFalse(
            state.pausedQueueTaskIDs.contains(chatID),
            "Unpaused mobile queue update while Mac is busy must remain unpaused so Mac drains automatically when its turn finishes"
        )
        let persisted = try queueStore.load()
        XCTAssertEqual(persisted[aliasID]?.prompts.map(\.id), ["mob-1", "mob-2"])
        XCTAssertEqual(persisted[aliasID]?.updatedAtMs, 5000)

        // 2. Stale timestamp must be ignored
        state.handleRemoteSyncFrame(.event(RemoteAgentSyncEvent(
            seq: 22,
            kind: "queue_updated",
            agentId: agentID,
            chatId: chatID,
            request: nil,
            originClientId: "web-phone-1",
            payload: .queueUpdated(
                chatId: chatID,
                queueKey: aliasID,
                paused: true,
                updatedAtMs: 4000,
                items: [RemoteSyncedQueueItem(id: "old", text: "Stale item", status: "queued", error: nil, deliveryUncertain: false, model: nil)]
            )
        )))
        XCTAssertEqual(state.queuedPrompts[chatID]?.map(\.id), ["mob-1", "mob-2"])

        // 3. Self-echo from Mac's own clientID must be ignored
        state.handleRemoteSyncFrame(.event(RemoteAgentSyncEvent(
            seq: 23,
            kind: "queue_updated",
            agentId: agentID,
            chatId: chatID,
            request: nil,
            originClientId: transport.clientID,
            payload: .queueUpdated(
                chatId: chatID,
                queueKey: aliasID,
                paused: true,
                updatedAtMs: 9000,
                items: []
            )
        )))
        XCTAssertEqual(state.queuedPrompts[chatID]?.map(\.id), ["mob-1", "mob-2"])

        // 4. When Mac task is idle, a newer remote non-empty queue stays safely paused
        state.tasks[0].status = .completed
        state.handleRemoteSyncFrame(.event(RemoteAgentSyncEvent(
            seq: 24,
            kind: "queue_updated",
            agentId: agentID,
            chatId: chatID,
            request: nil,
            originClientId: "web-phone-1",
            payload: .queueUpdated(
                chatId: chatID,
                queueKey: aliasID,
                paused: false,
                updatedAtMs: 6000,
                items: [RemoteSyncedQueueItem(id: "mob-2", text: "Publish release edited", status: "queued", error: nil, deliveryUncertain: false, model: nil)]
            )
        )))
        XCTAssertEqual(state.queuedPrompts[chatID]?.map(\.text), ["Publish release edited"])
        XCTAssertTrue(
            state.pausedQueueTaskIDs.contains(chatID),
            "Non-empty remote queue update on an idle Mac task must stay safely paused until explicitly dispatched"
        )

        // 5. Clearing the queue on Mobile clears Mac's local queue and paused set
        state.handleRemoteSyncFrame(.event(RemoteAgentSyncEvent(
            seq: 25,
            kind: "queue_updated",
            agentId: agentID,
            chatId: chatID,
            request: nil,
            originClientId: "web-phone-1",
            payload: .queueUpdated(
                chatId: chatID,
                queueKey: aliasID,
                paused: false,
                updatedAtMs: 7000,
                items: []
            )
        )))
        XCTAssertTrue(state.queuedPrompts[chatID, default: []].isEmpty)
        XCTAssertFalse(state.pausedQueueTaskIDs.contains(chatID))
    }

    @MainActor
    func testPhoneTurnTimingAndActivitySyncToDesktopAndMacActivityMirrorsToServer() async throws {
        let agentUUID = UUID()
        let agentID = agentUUID.uuidString.lowercased()
        let chatID = UUID().uuidString.lowercased()
        let phoneReqID = UUID().uuidString.lowercased()
        let startedAtMs: Int64 = 1_796_550_000_000

        let transport = MockAgentSyncTransport(agents: [], syncSeq: 30)
        let state = AppState(
            tasks: [],
            runtime: nil,
            preferences: makePreferences(),
            agentSyncTransport: transport,
            syncedAgentLocalStore: makeTempStore(),
            workspaceAccount: makeTestAccountController()
        )

        // 1. Live turn_started from Phone with startedAt sets Desktop's activeTurnStartedAt + activity group
        let startedJSON = """
        {
          "type": "event",
          "seq": 31,
          "kind": "turn_started",
          "agentId": "\(agentID)",
          "chatId": "\(chatID)",
          "request": "\(phoneReqID)",
          "originClientId": "web-phone-1",
          "payload": {
            "seq": 1,
            "request": "\(phoneReqID)",
            "prompt": "Summarize logs",
            "model": "gpt-5.4",
            "source": "phone",
            "startedAt": \(startedAtMs)
          }
        }
        """
        state.handleRemoteSyncFrame(try XCTUnwrap(LiveRemoteAgentSyncTransport.decodeFrame(from: startedJSON)))
        XCTAssertEqual(state.tasks.first?.status, .running)
        XCTAssertEqual(try XCTUnwrap(state.activeTurnStartedAt(for: chatID)), Double(startedAtMs) / 1000.0, accuracy: 0.01)
        XCTAssertEqual(state.activeActivityGroupID(for: chatID), "remote-user-\(phoneReqID)")

        // 2. Live turn_delta carrying reasoning + tool activity merges into Desktop's timeline entries
        let deltaJSON = """
        {
          "type": "event",
          "seq": 32,
          "kind": "turn_delta",
          "agentId": "\(agentID)",
          "chatId": "\(chatID)",
          "request": "\(phoneReqID)",
          "originClientId": "web-phone-1",
          "payload": {
            "request": "\(phoneReqID)",
            "delta": "All good.",
            "text": "All good.",
            "source": "phone",
            "startedAt": \(startedAtMs),
            "activity": [
              { "id": "r1", "kind": "reasoning", "title": "Thinking", "body": "Scanning recent errors" },
              { "id": "t1", "kind": "tool", "title": "Read logs", "body": "tail -n 50", "status": "succeeded" }
            ]
          }
        }
        """
        state.handleRemoteSyncFrame(try XCTUnwrap(LiveRemoteAgentSyncTransport.decodeFrame(from: deltaJSON)))
        let entriesWhileRunning = try XCTUnwrap(state.tasks.first?.entries)
        XCTAssertTrue(entriesWhileRunning.contains { $0.kind == .reasoning && $0.body == "Scanning recent errors" })
        XCTAssertTrue(entriesWhileRunning.contains { $0.kind == .tool && $0.title == "Read logs" && $0.toolEvent?.status == .succeeded })

        // 3. Live turn_settled records workedForSeconds on Desktop's assistant entry and clears live timing
        let settledJSON = """
        {
          "type": "event",
          "seq": 33,
          "kind": "turn_settled",
          "agentId": "\(agentID)",
          "chatId": "\(chatID)",
          "request": "\(phoneReqID)",
          "originClientId": "web-phone-1",
          "payload": {
            "seq": 1,
            "request": "\(phoneReqID)",
            "prompt": "Summarize logs",
            "reply": "All good.",
            "state": "completed",
            "model": "gpt-5.4",
            "source": "phone",
            "startedAt": \(startedAtMs),
            "workedForSeconds": 14.5,
            "activity": [
              { "id": "r1", "kind": "reasoning", "title": "Thinking", "body": "Scanning recent errors" },
              { "id": "t1", "kind": "tool", "title": "Read logs", "body": "tail -n 50", "status": "succeeded" }
            ]
          }
        }
        """
        state.handleRemoteSyncFrame(try XCTUnwrap(LiveRemoteAgentSyncTransport.decodeFrame(from: settledJSON)))
        XCTAssertNil(state.activeTurnStartedAt(for: chatID))
        let settledAssistant = try XCTUnwrap(state.tasks.first?.entries.last(where: { $0.kind == .assistant }))
        XCTAssertEqual(try XCTUnwrap(settledAssistant.workedForSeconds), 14.5, accuracy: 0.001)

        // 4. Outbound Mac mirroring sends startedAt, live reasoning/tool activity, and workedForSeconds
        let macReq = UUID().uuidString.lowercased()
        let macStarted = Date(timeIntervalSince1970: 1_796_550_100)
        state.tasks[0].entries.append(TimelineEntry(id: macReq, kind: .user, title: "You", body: "Run checks", timestamp: macStarted, activityGroupID: macReq))
        state.mirrorLocalTurnStarted(taskID: chatID, requestID: macReq, prompt: "Run checks", model: "gpt-5.4", startedAt: macStarted)
        state.tasks[0].entries.append(TimelineEntry(id: "reason-mac-1", kind: .reasoning, title: "Thinking", body: "Checking Swift tests", timestamp: macStarted, activityGroupID: macReq))
        state.mirrorLocalTurnActivity(taskID: chatID)
        state.tasks[0].entries.append(TimelineEntry(id: "reply-mac-1", kind: .assistant, title: "Kolmogor", body: "Tests passed.", timestamp: macStarted.addingTimeInterval(22), workedForSeconds: 22.0, activityGroupID: macReq))
        state.mirrorLocalTurnFinished(taskID: chatID, status: .completed)

        try await Task.sleep(for: .milliseconds(150))
        XCTAssertEqual(transport.mirrorStarts.last?.startedAt, 1_796_550_100_000)
        XCTAssertTrue(transport.mirrorUpdates.contains { $0.activity?.first?.body == "Checking Swift tests" })
        let finalUpdate = try XCTUnwrap(transport.mirrorUpdates.last)
        XCTAssertEqual(finalUpdate.state, "completed")
        XCTAssertEqual(try XCTUnwrap(finalUpdate.workedForSeconds), 22.0, accuracy: 0.001)
    }

    @MainActor
    func testBidirectionalModelSelectionSyncNormalizesDesktopCLIAndRemoteModels() async throws {
        let agentID = UUID().uuidString.lowercased()
        let chatID = UUID().uuidString.lowercased()
        let nowMs = Int64(Date.now.timeIntervalSince1970 * 1000)

        let transport = MockAgentSyncTransport(agents: [], syncSeq: 40)
        let task = AgentTask(
            id: chatID,
            runtimeThreadID: chatID,
            title: "kolmogor",
            summary: "sync",
            status: .completed,
            updatedAt: Date(timeIntervalSince1970: Double(nowMs - 60_000) / 1000.0),
            workspace: "/tmp",
            model: LocalModelCatalog.defaultModelID,
            entries: []
        )
        let state = AppState(
            tasks: [task],
            runtime: nil,
            preferences: makePreferences(),
            agentSyncTransport: transport,
            syncedAgentLocalStore: makeTempStore(),
            workspaceAccount: makeTestAccountController()
        )
        state.workspaceTabs.setAgent(
            SavedWorkspace.Agent(id: try XCTUnwrap(UUID(uuidString: agentID)), name: "kolmogor"),
            for: task
        )

        // 1. Pure Desktop CLI -> Remote model ID normalization
        XCTAssertEqual(
            state.remoteModelID(for: "cli/antigravity/model/gemini-4-neon", thinkingEffort: "xhigh"),
            "gemini/gemini-4-neon-xhigh"
        )
        XCTAssertEqual(
            state.remoteModelID(for: "cli/antigravity/model/gemini-4-neon", thinkingEffort: "extra_high"),
            "gemini/gemini-4-neon-xhigh"
        )
        XCTAssertEqual(
            state.remoteModelID(for: "cli/antigravity/model/gemini-4-neon", thinkingEffort: "medium"),
            "gemini/gemini-4-neon-medium"
        )
        XCTAssertEqual(
            state.remoteModelID(for: "cli/codex/model/gpt-6.2-astra", thinkingEffort: "high"),
            "gpt-6.2-astra"
        )
        XCTAssertEqual(
            state.remoteModelID(for: "cli/claude/model/sonnet", thinkingEffort: nil),
            "claude/sonnet"
        )

        // 2. Pure Remote -> Desktop CLI model + thinkingEffort resolution
        let cliCatalog: [LocalModelOption] = [
            LocalModelOption(
                id: "cli/antigravity/model/gemini-4-neon",
                label: "Gemini 4 Neon",
                detail: "Antigravity CLI",
                highMemory: false,
                available: true,
                selectable: true,
                thinkingEfforts: ["low", "medium", "high", "xhigh"],
                defaultThinkingEffort: "high"
            ),
            LocalModelOption(
                id: "cli/codex/model/gpt-6.2-astra",
                label: "GPT-6.2 Astra",
                detail: "Codex CLI",
                highMemory: false,
                available: true,
                selectable: true
            ),
            LocalModelOption(
                id: "cli/claude/model/sonnet",
                label: "Claude Sonnet",
                detail: "Claude Code",
                highMemory: false,
                available: true,
                selectable: true
            ),
        ]
        let neonXHigh = state.resolvedLocalModelSelection(from: "gemini/gemini-4-neon-xhigh", in: cliCatalog)
        XCTAssertEqual(neonXHigh?.modelID, "cli/antigravity/model/gemini-4-neon")
        XCTAssertEqual(neonXHigh?.thinkingEffort, "xhigh")

        let astra = state.resolvedLocalModelSelection(from: "gpt-6.2-astra", in: cliCatalog)
        XCTAssertEqual(astra?.modelID, "cli/codex/model/gpt-6.2-astra")

        let sonnet = state.resolvedLocalModelSelection(from: "claude/claude-sonnet-4-6", in: cliCatalog)
        XCTAssertEqual(sonnet?.modelID, "cli/claude/model/sonnet")

        // 3. Outbound: setTaskModel on Desktop immediately pushes model to server
        let selectableLocal = try XCTUnwrap(
            state.modelOptions.first { $0.id != task.model && $0.available != false && $0.selectable != false }
        )
        XCTAssertTrue(state.setTaskModel(selectableLocal.id, taskID: chatID))
        try await Task.sleep(for: .milliseconds(80))
        XCTAssertEqual(transport.upsertedModels.last?.agentID, agentID)
        XCTAssertEqual(transport.upsertedModels.last?.model, selectableLocal.id)

        // 4. Inbound: agent_upserted from Mobile updates Desktop's task model live
        let alternateLocal = try XCTUnwrap(
            state.modelOptions.first { $0.id != selectableLocal.id && $0.available != false && $0.selectable != false }
        )
        let mobileAgent = RemoteSyncedAgent(
            id: agentID,
            name: "kolmogor",
            instructions: "",
            avatarDataUrl: nil,
            activeChatId: chatID,
            activeChatAlias: nil,
            model: alternateLocal.id,
            deleted: false,
            createdAt: nowMs,
            updatedAt: nowMs + 5000,
            activeChat: RemoteSyncedConversationSummary(
                id: chatID,
                aliasId: nil,
                title: "kolmogor",
                model: alternateLocal.id,
                updated: 2,
                createdAt: nowMs,
                turnCount: 1,
                working: false,
                workingRequest: nil,
                workingSource: nil,
                lastPrompt: nil,
                lastReply: nil,
                turns: nil,
                next: nil,
                queuedCount: 0,
                workingStartedAt: nil
            ),
            history: []
        )
        state.handleRemoteSyncFrame(.event(RemoteAgentSyncEvent(
            seq: 41,
            kind: "agent_upserted",
            agentId: agentID,
            chatId: chatID,
            request: nil,
            originClientId: "web-phone-1",
            payload: .agentUpserted(mobileAgent)
        )))
        XCTAssertEqual(state.tasks.first?.model, alternateLocal.id)
    }

    @MainActor
    func testBidirectionalCrossDevicePause() async throws {
        let agentID = UUID().uuidString.lowercased()
        let chatID = UUID().uuidString.lowercased()
        let phoneReqID = UUID().uuidString.lowercased()
        let macReqID = UUID().uuidString.lowercased()
        let nowMs = Int64(Date.now.timeIntervalSince1970 * 1000)

        let transport = MockAgentSyncTransport()
        let localTask = AgentTask(
            id: chatID,
            runtimeThreadID: chatID,
            title: "random",
            summary: "Check medical bill",
            status: .completed,
            updatedAt: .now,
            workspace: "/tmp/test",
            model: "gpt-5.4",
            thinkingEffort: nil,
            entries: []
        )
        let runtime = HistoryBackfillRuntime(
            history: WorkspaceHistory(tasks: [localTask], savedChats: []),
            savedByID: [:]
        )
        let state = AppState(
            tasks: [localTask],
            runtime: runtime,
            preferences: makePreferences(),
            agentSyncTransport: transport,
            syncedAgentLocalStore: makeTempStore(),
            workspaceAccount: makeTestAccountController()
        )
        state.workspaceTabs.open(.agent(chatID))
        state.workspaceTabs.setAgent(SavedWorkspace.Agent(id: UUID(uuidString: agentID)!, name: "random"), for: localTask)

        // 1. Frame decoding for turn_pause_requested
        let rawFrame = """
        {"type":"event","seq":55,"kind":"turn_pause_requested","agentId":"\(agentID)","chatId":"\(chatID)","request":"\(macReqID)","originClientId":"web-phone-1","payload":{"request":"\(macReqID)","source":"mac","pauseRequested":true}}
        """
        let decoded = LiveRemoteAgentSyncTransport.decodeFrame(from: rawFrame)
        guard case .event(let ev) = decoded,
              case .turnPauseRequested(let decReq, let decSource) = ev.payload else {
            return XCTFail("Expected turn_pause_requested event frame")
        }
        XCTAssertEqual(decReq, macReqID)
        XCTAssertEqual(decSource, "mac")

        // 2. Mac pauses a Phone/Server-initiated turn -> calls transport.pauseTurn (not runtime.interrupt)
        state.handleRemoteSyncFrame(.event(RemoteAgentSyncEvent(
            seq: 50,
            kind: "turn_started",
            agentId: agentID,
            chatId: chatID,
            request: phoneReqID,
            originClientId: "web-phone-1",
            payload: .turnStarted(
                seq: 1,
                request: phoneReqID,
                prompt: "When is my medical bill due",
                reply: nil,
                model: "gpt-5.4",
                source: "phone",
                startedAt: nowMs,
                activity: nil,
                images: nil
            )
        )))
        XCTAssertEqual(state.tasks.first?.status, .running)
        let pausedRemote = await state.interrupt(taskID: chatID)
        XCTAssertTrue(pausedRemote)
        XCTAssertEqual(transport.pauseTurnCalls.count, 1)
        XCTAssertEqual(transport.pauseTurnCalls.first?.agentID, agentID)
        XCTAssertEqual(transport.pauseTurnCalls.first?.chatID, chatID)
        XCTAssertEqual(transport.pauseTurnCalls.first?.requestID, phoneReqID)
        let interruptedAfterRemote = await runtime.interruptedTaskIDs
        XCTAssertTrue(interruptedAfterRemote.isEmpty)

        // Settling clears interruptingTaskIDs and running state
        state.handleRemoteSyncFrame(.event(RemoteAgentSyncEvent(
            seq: 51,
            kind: "turn_settled",
            agentId: agentID,
            chatId: chatID,
            request: phoneReqID,
            originClientId: nil,
            payload: .turnSettled(
                seq: 1,
                request: phoneReqID,
                prompt: "When is my medical bill due",
                reply: nil,
                error: nil,
                state: "paused",
                model: "gpt-5.4",
                source: "phone",
                startedAt: nowMs,
                workedForSeconds: 1.5,
                activity: nil,
                images: nil
            )
        )))
        XCTAssertFalse(state.interruptingTaskIDs.contains(chatID))
        XCTAssertEqual(state.tasks.first?.status, .waiting)

        // 3. Mobile pauses a Mac-initiated local turn -> receiving turn_pause_requested triggers runtime.interrupt
        state.tasks[0].status = .running
        state.activeTurnTaskIDs.insert(chatID)
        state.mirrorLocalTurnStarted(taskID: chatID, requestID: macReqID, prompt: "Local task", model: "gpt-5.4")
        state.handleRemoteSyncFrame(.event(ev))
        try await Task.sleep(for: .milliseconds(80))
        let interruptedAfterMac = await runtime.interruptedTaskIDs
        XCTAssertEqual(interruptedAfterMac, [chatID])
    }

    @MainActor
    func testMacMirrorStreamsTailActivityPastThirtyToolsHeartbeatsAndIgnoresStaleServerRetire() async throws {
        let agentID = UUID().uuidString.lowercased()
        let chatID = UUID().uuidString.lowercased()
        let macReqID = UUID().uuidString.lowercased()
        let nowMs = Int64(Date.now.timeIntervalSince1970 * 1000)

        let transport = MockAgentSyncTransport()
        let task = AgentTask(
            id: chatID,
            runtimeThreadID: chatID,
            title: "Long turn",
            summary: "Run 35 tools",
            status: .running,
            updatedAt: .now,
            workspace: "/tmp/test",
            model: LocalModelCatalog.defaultModelID,
            entries: [TimelineEntry(id: "user-1", kind: .user, title: "You", body: "Run 35 tools")]
        )
        let state = AppState(
            tasks: [task],
            runtime: nil,
            preferences: makePreferences(),
            agentSyncTransport: transport,
            syncedAgentLocalStore: makeTempStore(),
            workspaceAccount: makeTestAccountController()
        )
        state.remoteMirrorHeartbeatInterval = .milliseconds(60)
        state.workspaceTabs.open(.agent(chatID))
        state.workspaceTabs.setAgent(SavedWorkspace.Agent(id: try XCTUnwrap(UUID(uuidString: agentID)), name: "Long turn"), for: task)

        state.activeTurnTaskIDs.insert(chatID)
        state.mirrorLocalTurnStarted(taskID: chatID, requestID: macReqID, prompt: "Run 35 tools", model: task.model)

        // 1. Add 35 tool calls; buildSyncedActivityItems must track the LAST 30 so tool #35 streams cleanly
        for i in 1...35 {
            state.tasks[0].entries.append(TimelineEntry(
                id: "tool-\(i)",
                kind: .tool,
                title: "Command \(i)",
                body: "cmd \(i)",
                toolEvent: ToolEvent(name: "commandExecution", summary: "cmd \(i)", status: .succeeded, input: "echo \(i)", output: nil)
            ))
        }
        state.mirrorLocalTurnActivity(taskID: chatID)
        try await Task.sleep(for: .milliseconds(320))
        let activityUpdates = transport.mirrorUpdates.compactMap(\.activity)
        let latestActivity = try XCTUnwrap(activityUpdates.last)
        XCTAssertEqual(latestActivity.count, 30)
        XCTAssertEqual(latestActivity.first?.id, "tool-6")
        XCTAssertEqual(latestActivity.last?.id, "tool-35")

        // 2. Periodic heartbeat fires during quiet periods
        let updatesBeforeHeartbeat = transport.mirrorUpdates.count
        try await Task.sleep(for: .milliseconds(140))
        XCTAssertGreaterThan(transport.mirrorUpdates.count, updatesBeforeHeartbeat)

        // 3. Server stale-mirror retirement (turn_settled interrupted) must NOT pollute active Mac turn or mark context handoff, and must push revival heartbeat
        let updatesBeforeStale = transport.mirrorUpdates.count
        state.handleRemoteSyncFrame(.event(RemoteAgentSyncEvent(
            seq: 88,
            kind: "turn_settled",
            agentId: agentID,
            chatId: chatID,
            request: macReqID,
            originClientId: nil,
            payload: .turnSettled(
                seq: 1,
                request: macReqID,
                prompt: "Run 35 tools",
                reply: nil,
                error: "Mac disconnected before finishing this reply.",
                state: "interrupted",
                model: nil,
                source: "mac",
                startedAt: nowMs,
                workedForSeconds: 180,
                activity: nil,
                images: nil
            )
        )))
        try await Task.sleep(for: .milliseconds(60))
        XCTAssertEqual(state.tasks[0].status, .running)
        XCTAssertFalse(state.tasks[0].entries.contains { $0.body.contains("Mac disconnected") })
        XCTAssertFalse(state.remoteSyncNeedsContextHandoff.contains(chatID))
        XCTAssertGreaterThan(transport.mirrorUpdates.count, updatesBeforeStale)
        XCTAssertEqual(transport.mirrorUpdates.last?.state, "working")

        // Clean up heartbeat task
        state.mirrorLocalTurnFinished(taskID: chatID, status: .completed)
    }

    @MainActor
    func testRemoteMidTurnModelSwitchAndQueueStaySerializedAndApplySwitchedModelOnDrain() async throws {
        let agentID = UUID().uuidString.lowercased()
        let chatID = UUID().uuidString.lowercased()
        let nowMs = Int64(Date.now.timeIntervalSince1970 * 1000)

        let transport = MockAgentSyncTransport()
        let initialModel = LocalModelCatalog.defaultModelID
        let task = AgentTask(
            id: chatID,
            runtimeThreadID: chatID,
            title: "Busy chat",
            summary: "Turn 1",
            status: .running,
            updatedAt: .now,
            workspace: "/tmp/test",
            model: initialModel,
            entries: [TimelineEntry(kind: .user, title: "You", body: "Turn 1")]
        )
        let runtime = HistoryBackfillRuntime(
            history: WorkspaceHistory(tasks: [task]),
            savedByID: [:]
        )
        let state = AppState(
            tasks: [task],
            runtime: runtime,
            preferences: makePreferences(),
            agentSyncTransport: transport,
            syncedAgentLocalStore: makeTempStore(),
            workspaceAccount: makeTestAccountController()
        )
        state.connectionState = .connected(provider: runtime.providerName)
        state.workspaceTabs.open(.agent(chatID))
        state.workspaceTabs.setAgent(SavedWorkspace.Agent(id: try XCTUnwrap(UUID(uuidString: agentID)), name: "Busy chat"), for: task)

        let alternateModel = try XCTUnwrap(
            state.modelOptions.first { $0.id == "lmstudio-community/Qwen3.5-9B-MLX-4bit" }
        )

        // 1. While Mac turn 1 is actively running, Mobile switches model AND queues a follow-up with the new model
        state.activeTurnTaskIDs.insert(chatID)
        let switchedAgent = RemoteSyncedAgent(
            id: agentID,
            name: "Busy chat",
            instructions: "",
            avatarDataUrl: nil,
            activeChatId: chatID,
            activeChatAlias: nil,
            model: alternateModel.id,
            deleted: false,
            createdAt: nowMs,
            updatedAt: nowMs + 1000,
            activeChat: RemoteSyncedConversationSummary(
                id: chatID,
                aliasId: nil,
                title: "Busy chat",
                model: alternateModel.id,
                updated: 2,
                createdAt: nowMs,
                turnCount: 1,
                working: true,
                workingRequest: UUID().uuidString.lowercased(),
                workingSource: "mac",
                lastPrompt: "Turn 1",
                lastReply: nil,
                turns: nil,
                next: nil,
                queuedCount: 0,
                workingStartedAt: nowMs
            ),
            history: []
        )
        state.handleRemoteSyncFrame(.event(RemoteAgentSyncEvent(
            seq: 90,
            kind: "agent_upserted",
            agentId: agentID,
            chatId: chatID,
            request: nil,
            originClientId: "web-phone-1",
            payload: .agentUpserted(switchedAgent)
        )))
        // Current running turn must keep initialModel until it completes
        XCTAssertEqual(state.tasks[0].model, initialModel)

        state.handleRemoteSyncFrame(.event(RemoteAgentSyncEvent(
            seq: 91,
            kind: "queue_updated",
            agentId: agentID,
            chatId: chatID,
            request: nil,
            originClientId: "web-phone-1",
            payload: .queueUpdated(
                chatId: chatID,
                queueKey: chatID,
                paused: false,
                updatedAtMs: nowMs + 2000,
                items: [RemoteSyncedQueueItem(
                    id: "q-mobile-switch",
                    text: "Run on switched model",
                    status: "queued",
                    error: nil,
                    deliveryUncertain: false,
                    model: alternateModel.id
                )]
            )
        )))
        XCTAssertEqual(state.queuedPrompts[chatID]?.first?.model, alternateModel.id)
        let submissionsWhileBusy = await runtime.submissions
        XCTAssertTrue(submissionsWhileBusy.isEmpty, "Queued message must wait until Mac turn 1 finishes")

        // 2. Mac turn 1 completes -> Mac drains the queued message on alternateModel!
        state.apply(.taskStatusChanged(taskID: chatID, status: .completed))
        try await Task.sleep(for: .milliseconds(120))
        let submissionsAfterDone = await runtime.submissions
        XCTAssertEqual(submissionsAfterDone.count, 1)
        XCTAssertEqual(submissionsAfterDone.first?.modelID, alternateModel.id)
        XCTAssertTrue(submissionsAfterDone.first?.prompt.contains("Run on switched model") == true)
        XCTAssertEqual(state.tasks[0].model, alternateModel.id)

        // 3. agent_upserted with activeChat.working == true marks an idle local task as running even if turn_started was missed
        state.apply(.taskStatusChanged(taskID: chatID, status: .completed))
        XCTAssertFalse(state.isBusy(taskID: chatID))
        let remoteWorkingAgent = RemoteSyncedAgent(
            id: agentID,
            name: "Busy chat",
            instructions: "",
            avatarDataUrl: nil,
            activeChatId: chatID,
            activeChatAlias: nil,
            model: initialModel,
            deleted: false,
            createdAt: nowMs,
            updatedAt: nowMs + 3000,
            activeChat: RemoteSyncedConversationSummary(
                id: chatID,
                aliasId: nil,
                title: "Busy chat",
                model: initialModel,
                updated: 3,
                createdAt: nowMs,
                turnCount: 2,
                working: true,
                workingRequest: UUID().uuidString.lowercased(),
                workingSource: "phone",
                lastPrompt: "Phone turn",
                lastReply: nil,
                turns: nil,
                next: nil,
                queuedCount: 0,
                workingStartedAt: nowMs + 3000
            ),
            history: []
        )
        state.handleRemoteSyncFrame(.event(RemoteAgentSyncEvent(
            seq: 92,
            kind: "agent_upserted",
            agentId: agentID,
            chatId: chatID,
            request: nil,
            originClientId: "web-phone-1",
            payload: .agentUpserted(remoteWorkingAgent)
        )))
        XCTAssertTrue(state.isBusy(taskID: chatID))
        XCTAssertFalse(state.canChangeModel(for: chatID))
    }
}
