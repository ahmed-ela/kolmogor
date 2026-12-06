import Foundation
import XCTest
@testable import Computa

final class ChatImagePreviewsTests: XCTestCase {
    // 1x1 valid PNG bytes
    private static let samplePNG = Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mP8z8BQDwAEhQGAhKmMIQAAAABJRU5ErkJggg==")!

    func testChatImageStoreSavesContentAddressedAndRejectsTraversal() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("kg-chat-img-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = ChatImageStore(directory: dir)

        let first = try store.save(data: Self.samplePNG, mimeType: "image/png", originalName: "/tmp/shot.png")
        let second = try store.save(data: Self.samplePNG, mimeType: "image/png", originalName: "shot.png")
        XCTAssertEqual(first.id, second.id)
        XCTAssertEqual(first.filename, second.filename)
        XCTAssertEqual(first.originalName, "shot.png")
        XCTAssertEqual(ChatImageStore.webURL(forFilename: first.filename), "localcodex-app://ui/chat-image/\(first.filename)")

        let loaded = store.data(forFilename: first.filename)
        XCTAssertEqual(loaded?.data, Self.samplePNG)
        XCTAssertEqual(loaded?.mimeType, "image/png")

        // Path traversal and non-UUID filenames must fail closed
        XCTAssertNil(store.data(forFilename: "../\(first.filename)"))
        XCTAssertNil(store.data(forFilename: "not-a-uuid.png"))
        XCTAssertNil(ChatImageStore.webURL(forFilename: "../secret.png"))
    }

    func testWebEntrySnapshotIncludesUserMessageImages() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("kg-snap-img-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = ChatImageStore(directory: dir)
        let saved = try store.save(data: Self.samplePNG, mimeType: "image/png", originalName: "ui.png")

        let entry = TimelineEntry(kind: .user, title: "You", body: "Check this screenshot", images: [saved])
        let snapshot = WebEntrySnapshot(entry)
        XCTAssertEqual(snapshot.body, "Check this screenshot")
        XCTAssertEqual(snapshot.images?.count, 1)
        XCTAssertEqual(snapshot.images?.first?.url, "localcodex-app://ui/chat-image/\(saved.filename)")
        XCTAssertEqual(snapshot.images?.first?.filename, "ui.png")
    }

    func testRemoteAgentSyncDecodesTurnImagesAndRewritesLocalReplyMarkdownImages() async throws {
        let imageID = UUID().uuidString.lowercased()
        let eventJSON = """
        {
          "type": "event",
          "seq": 12,
          "kind": "turn_started",
          "agentId": "11111111-1111-4111-8111-111111111111",
          "chatId": "22222222-2222-4222-8222-222222222222",
          "request": "33333333-3333-4333-8333-333333333333",
          "payload": {
            "seq": 1,
            "request": "33333333-3333-4333-8333-333333333333",
            "prompt": "",
            "source": "phone",
            "images": [
              {
                "id": "\(imageID)",
                "mimeType": "image/png",
                "filename": "photo.png",
                "width": 1,
                "height": 1,
                "byteSize": 68,
                "url": "/api/chats/images/\(imageID)"
              }
            ]
          }
        }
        """
        let frame = LiveRemoteAgentSyncTransport.decodeFrame(from: eventJSON)
        guard case .event(let event) = frame,
              case .turnStarted(_, _, _, _, _, _, _, _, let images) = event.payload else {
            return XCTFail("Expected decoded turnStarted event with images")
        }
        XCTAssertEqual(images?.count, 1)
        XCTAssertEqual(images?.first?.id, imageID)

        // Verify local assistant markdown image rewriting uploads only safe workspace/artifact images
        let ws = FileManager.default.temporaryDirectory.appendingPathComponent("kg-ws-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: ws) }
        try FileManager.default.createDirectory(at: ws, withIntermediateDirectories: true)
        let imgFile = ws.appendingPathComponent("chart.png")
        try Self.samplePNG.write(to: imgFile)

        final class MockImageTransport: RemoteAgentSyncTransport, @unchecked Sendable {
            let clientID = "mac-test"
            var uploadedCount = 0
            let fixedID = "aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa"
            func fetchAgents(includeDeleted: Bool, includeTurns: Bool) async throws -> RemoteAgentListResponse { .init(agents: [], syncSeq: 0) }
            func fetchConversation(agentID: String, chatID: String, before: Int?) async throws -> RemoteAgentConversationResponse { throw RemoteAgentSyncError.unreachable }
            func upsertAgent(agentID: String, payload: RemoteAgentUpsertPayload) async throws -> RemoteAgentMutationResponse { .init(agent: nil, previousChatId: nil, activeChatId: nil, skippedDeleted: nil, syncSeq: nil) }
            func startFresh(agentID: String, newChatID: String?, title: String?, model: String?) async throws -> RemoteAgentMutationResponse { .init(agent: nil, previousChatId: nil, activeChatId: nil, skippedDeleted: nil, syncSeq: nil) }
            func deleteAgent(agentID: String) async throws {}
            func rebindChat(agentID: String, chatID: String, aliasID: String) async throws {}
            func mirrorTurnStart(agentID: String, chatID: String, payload: RemoteMirrorTurnStartPayload) async throws {}
            func mirrorTurnUpdate(agentID: String, chatID: String, requestID: String, payload: RemoteMirrorTurnUpdatePayload) async throws {}
            func backfillTurns(agentID: String, chatID: String, payload: RemoteBackfillPayload) async throws {}
            func openEventStream(sinceSeq: Int64, onFrame: @escaping @Sendable (RemoteAgentSyncFrame) -> Void, onClose: @escaping @Sendable (RemoteAgentSyncError?) -> Void) async throws -> any RemoteAgentEventConnection { throw RemoteAgentSyncError.unreachable }
            func uploadChatImage(data: Data, mimeType: String, filename: String, width: Int?, height: Int?) async throws -> RemoteSyncedTurnImage? {
                uploadedCount += 1
                return RemoteSyncedTurnImage(id: fixedID, mimeType: mimeType, filename: filename, width: width, height: height, byteSize: data.count, url: "/api/chats/images/\(fixedID)")
            }
        }

        let transport = MockImageTransport()
        let reply = "Chart:\n![Result](chart.png)\n![Escape](../outside.png)\n![External](https://evil.example/x.png)"
        let rewritten = await AppState.rewriteLocalReplyImagesForRemote(reply: reply, roots: [ws.path], transport: transport)
        XCTAssertEqual(transport.uploadedCount, 1)
        XCTAssertTrue(rewritten.contains("![Result](/api/chats/images/aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa)"))
        XCTAssertTrue(rewritten.contains("![Escape](../outside.png)"))
        XCTAssertTrue(rewritten.contains("![External](https://evil.example/x.png)"))
    }

    @MainActor
    func testAppStateBidirectionalImageSyncDownloadsMobileImagesAndUploadsDesktopImages() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("kg-bidir-img-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let imageStore = ChatImageStore(directory: dir.appendingPathComponent("images", isDirectory: true))
        let syncStore = SyncedAgentLocalStore(fileURL: dir.appendingPathComponent("sync.json"))
        let suiteName = "ComputaTests.ChatImageBidir.\(UUID().uuidString)"
        let prefs = UserDefaults(suiteName: suiteName)!
        defer { prefs.removePersistentDomain(forName: suiteName) }

        @MainActor
        final class InertCookieStore: WorkspaceAccountCookieStore {
            func sessionCookieHeader(for origin: URL) async -> String? { nil }
            func storeSessionCookie(_ cookie: HTTPCookie) async {}
            func clearSessionCookie(for origin: URL) async {}
        }

        final class BidirTransport: RemoteAgentSyncTransport, @unchecked Sendable {
            let clientID = "mac-bidir"
            let lock = NSLock()
            var uploaded: [String] = []
            var mirrorImageIDs: [[String]] = []
            let remoteImageBytes: Data
            let uploadedID = "bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb"
            init(remoteImageBytes: Data) { self.remoteImageBytes = remoteImageBytes }
            func fetchAgents(includeDeleted: Bool, includeTurns: Bool) async throws -> RemoteAgentListResponse { .init(agents: [], syncSeq: 0) }
            func fetchConversation(agentID: String, chatID: String, before: Int?) async throws -> RemoteAgentConversationResponse { throw RemoteAgentSyncError.unreachable }
            func upsertAgent(agentID: String, payload: RemoteAgentUpsertPayload) async throws -> RemoteAgentMutationResponse { .init(agent: nil, previousChatId: nil, activeChatId: nil, skippedDeleted: nil, syncSeq: nil) }
            func startFresh(agentID: String, newChatID: String?, title: String?, model: String?) async throws -> RemoteAgentMutationResponse { .init(agent: nil, previousChatId: nil, activeChatId: nil, skippedDeleted: nil, syncSeq: nil) }
            func deleteAgent(agentID: String) async throws {}
            func rebindChat(agentID: String, chatID: String, aliasID: String) async throws {}
            func mirrorTurnStart(agentID: String, chatID: String, payload: RemoteMirrorTurnStartPayload) async throws {
                lock.withLock { mirrorImageIDs.append(payload.imageIds ?? []) }
            }
            func mirrorTurnUpdate(agentID: String, chatID: String, requestID: String, payload: RemoteMirrorTurnUpdatePayload) async throws {}
            func backfillTurns(agentID: String, chatID: String, payload: RemoteBackfillPayload) async throws {}
            func openEventStream(sinceSeq: Int64, onFrame: @escaping @Sendable (RemoteAgentSyncFrame) -> Void, onClose: @escaping @Sendable (RemoteAgentSyncError?) -> Void) async throws -> any RemoteAgentEventConnection { throw RemoteAgentSyncError.unreachable }
            func uploadChatImage(data: Data, mimeType: String, filename: String, width: Int?, height: Int?) async throws -> RemoteSyncedTurnImage? {
                lock.withLock { uploaded.append(filename) }
                return RemoteSyncedTurnImage(id: uploadedID, mimeType: mimeType, filename: filename, width: width, height: height, byteSize: data.count, url: "/api/chats/images/\(uploadedID)")
            }
            func downloadChatImage(imageID: String) async throws -> (data: Data, mimeType: String)? {
                (remoteImageBytes, "image/png")
            }
        }

        let transport = BidirTransport(remoteImageBytes: Self.samplePNG)
        let localTask = AgentTask(
            id: UUID().uuidString.lowercased(),
            runtimeThreadID: nil,
            title: "Image Chat",
            summary: "",
            status: .draft,
            workspace: "/tmp",
            model: "gpt-5.4",
            entries: []
        )
        let state = AppState(
            tasks: [localTask],
            preferences: prefs,
            agentSyncTransport: transport,
            syncedAgentLocalStore: syncStore,
            workspaceAccount: WorkspaceAccountController(cookieStore: InertCookieStore(), onSessionMutated: {}),
            chatImageStore: imageStore
        )

        // 1. Mobile -> Desktop: turn_started with remote image downloads & attaches TimelineImage on Desktop.
        let phoneAgentID = UUID().uuidString.lowercased()
        let phoneChatID = UUID().uuidString.lowercased()
        let phoneReqID = UUID().uuidString.lowercased()
        let phoneImgID = UUID().uuidString.lowercased()
        state.applyRemoteSyncEvent(RemoteAgentSyncEvent(
            seq: 1,
            kind: "turn_started",
            agentId: phoneAgentID,
            chatId: phoneChatID,
            request: phoneReqID,
            originClientId: "phone-client",
            payload: .turnStarted(
                seq: 1,
                request: phoneReqID,
                prompt: "Look at this",
                reply: nil,
                model: "gpt-5.4",
                source: "phone",
                startedAt: Int64(Date.now.timeIntervalSince1970 * 1000),
                activity: nil,
                images: [RemoteSyncedTurnImage(id: phoneImgID, mimeType: "image/png", filename: "mobile.png", width: 1, height: 1, byteSize: Self.samplePNG.count, url: "/api/chats/images/\(phoneImgID)")]
            )
        ))
        for _ in 0..<40 {
            if let t = state.tasks.first(where: { $0.id == phoneChatID }),
               let u = t.entries.first(where: { $0.kind == .user }),
               u.images?.isEmpty == false {
                break
            }
            try await Task.sleep(for: .milliseconds(25))
        }
        let hydratedTask = try XCTUnwrap(state.tasks.first { $0.id == phoneChatID })
        let hydratedUser = try XCTUnwrap(hydratedTask.entries.first { $0.kind == .user })
        XCTAssertEqual(hydratedUser.body, "Look at this")
        XCTAssertEqual(hydratedUser.images?.count, 1)
        XCTAssertEqual(hydratedUser.images?.first?.remoteID, phoneImgID)

        // 2. Desktop -> Mobile: mirrorLocalTurnStarted uploads attached TimelineImage and sends imageIds.
        let savedLocal = try imageStore.save(data: Self.samplePNG, mimeType: "image/png", originalName: "mac.png")
        let reqID = UUID().uuidString.lowercased()
        let localEntry = TimelineEntry(id: reqID, kind: .user, title: "You", body: "From Mac", images: [savedLocal])
        if let idx = state.tasks.firstIndex(where: { $0.id == localTask.id }) {
            state.tasks[idx].entries.append(localEntry)
        }
        state.mirrorLocalTurnStarted(
            taskID: localTask.id,
            requestID: reqID,
            prompt: "From Mac",
            model: "gpt-5.4",
            images: [savedLocal]
        )
        for _ in 0..<40 {
            if transport.lock.withLock({ !transport.mirrorImageIDs.isEmpty }) { break }
            try await Task.sleep(for: .milliseconds(25))
        }
        XCTAssertEqual(transport.lock.withLock { transport.uploaded }, ["mac.png"])
        XCTAssertEqual(transport.lock.withLock { transport.mirrorImageIDs }, [[transport.uploadedID]])
    }
}
