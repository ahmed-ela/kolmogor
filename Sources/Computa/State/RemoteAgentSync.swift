import Darwin
import Foundation
import OSLog

// MARK: - Wire DTOs (accounts.kolmogor.com /api/agents)

struct RemoteSyncedActivityItem: Codable, Equatable, Sendable {
    let id: String
    let kind: String
    let title: String
    let body: String
    var status: String? = nil
}

struct RemoteSyncedTurnImage: Codable, Equatable, Sendable {
    let id: String
    let mimeType: String
    let filename: String?
    let width: Int?
    let height: Int?
    let byteSize: Int?
    let url: String?
}

struct RemoteSyncedTurn: Codable, Equatable, Sendable {
    let seq: Int?
    let request: String
    let prompt: String
    let reply: String?
    let error: String?
    let state: String
    let model: String?
    let requestedModel: String?
    let source: String?
    let updatedAt: Int64?
    let liveReply: String?
    var startedAt: Int64? = nil
    var workedForSeconds: Double? = nil
    var activity: [RemoteSyncedActivityItem]? = nil
    var images: [RemoteSyncedTurnImage]? = nil
}

struct RemoteSyncedConversationSummary: Codable, Equatable, Sendable {
    let id: String
    let aliasId: String?
    let title: String
    let model: String?
    let updated: Int?
    let createdAt: Int64?
    let turnCount: Int?
    let working: Bool?
    let workingRequest: String?
    let workingSource: String?
    let lastPrompt: String?
    let lastReply: String?
    let turns: [RemoteSyncedTurn]?
    var next: Int? = nil
    var queuedCount: Int? = nil
    var workingStartedAt: Int64? = nil
}

struct RemoteSyncedQueueItem: Codable, Equatable, Sendable {
    let id: String
    let text: String
    let status: String
    let error: String?
    let deliveryUncertain: Bool?
    let model: String?
}

struct RemoteSyncedAgent: Codable, Equatable, Sendable {
    let id: String
    let name: String
    let instructions: String
    let avatarDataUrl: String?
    let activeChatId: String?
    let activeChatAlias: String?
    let model: String?
    let deleted: Bool
    let createdAt: Int64
    let updatedAt: Int64
    let activeChat: RemoteSyncedConversationSummary?
    let history: [RemoteSyncedConversationSummary]
}

struct RemoteAgentListResponse: Codable, Equatable, Sendable {
    let agents: [RemoteSyncedAgent]
    let syncSeq: Int64
}

struct RemoteAgentMutationResponse: Codable, Equatable, Sendable {
    let agent: RemoteSyncedAgent?
    let previousChatId: String?
    let activeChatId: String?
    let skippedDeleted: Bool?
    let syncSeq: Int64?
}

struct RemoteAgentConversationPage: Codable, Equatable, Sendable {
    let id: String
    let title: String
    let model: String?
    let archived: Bool?
    let turns: [RemoteSyncedTurn]
    var next: Int? = nil
}

struct RemoteAgentConversationResponse: Codable, Equatable, Sendable {
    let agent: RemoteSyncedAgent
    let chat: RemoteAgentConversationPage
    let syncSeq: Int64?
}

struct RemoteAgentUpsertPayload: Encodable, Sendable {
    var name: String?
    var instructions: String?
    var avatarDataUrl: String?
    var includeAvatarField: Bool = false
    var activeChatId: String?
    var activeChatAlias: String?
    var model: String?
    var title: String?
    var updatedAt: Int64?
    var history: [HistoryItem]?
    var clientId: String?
    var handoffOrigin: RuntimeHandoffOrigin? = nil

    struct HistoryItem: Encodable, Sendable {
        let id: String
        let title: String
    }

    private enum CodingKeys: String, CodingKey {
        case name, instructions, avatarDataUrl, activeChatId, activeChatAlias
        case model, title, updatedAt, history, clientId, handoffOrigin
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encodeIfPresent(name, forKey: .name)
        try container.encodeIfPresent(instructions, forKey: .instructions)
        if includeAvatarField {
            if let avatarDataUrl {
                try container.encode(avatarDataUrl, forKey: .avatarDataUrl)
            } else {
                try container.encodeNil(forKey: .avatarDataUrl)
            }
        }
        try container.encodeIfPresent(activeChatId, forKey: .activeChatId)
        try container.encodeIfPresent(activeChatAlias, forKey: .activeChatAlias)
        try container.encodeIfPresent(model, forKey: .model)
        try container.encodeIfPresent(title, forKey: .title)
        try container.encodeIfPresent(updatedAt, forKey: .updatedAt)
        try container.encodeIfPresent(history, forKey: .history)
        try container.encodeIfPresent(clientId, forKey: .clientId)
        try container.encodeIfPresent(handoffOrigin, forKey: .handoffOrigin)
    }
}

struct RemoteMirrorTurnStartPayload: Encodable, Sendable {
    let request: String
    let prompt: String
    let reply: String?
    let error: String?
    let state: String
    let model: String?
    let source: String
    let title: String?
    let agentName: String?
    let instructions: String?
    let updatedAt: Int64
    let clientId: String
    var startedAt: Int64? = nil
    var workedForSeconds: Double? = nil
    var activity: [RemoteSyncedActivityItem]? = nil
    var imageIds: [String]? = nil
    var handoffOrigin: RuntimeHandoffOrigin? = nil
}

struct RemoteMirrorTurnUpdatePayload: Encodable, Sendable {
    let delta: String?
    let reply: String?
    let error: String?
    let state: String
    let model: String?
    let clientId: String
    var startedAt: Int64? = nil
    var workedForSeconds: Double? = nil
    var activity: [RemoteSyncedActivityItem]? = nil
    var pauseRequested: Bool? = nil
}

struct RemoteBackfillTurnItem: Encodable, Sendable {
    let request: String
    let prompt: String
    let reply: String?
    let error: String?
    let state: String
    let model: String?
    let updatedAt: Int64?
    var startedAt: Int64? = nil
    var workedForSeconds: Double? = nil
    var activity: [RemoteSyncedActivityItem]? = nil
    var imageIds: [String]? = nil
}

struct RemoteBackfillPayload: Encodable, Sendable {
    let title: String?
    let agentName: String?
    let archived: Bool?
    let turns: [RemoteBackfillTurnItem]
    let clientId: String
    var handoffOrigin: RuntimeHandoffOrigin? = nil
}

// MARK: - Live Sync Stream Events

enum RemoteAgentSyncFrame: Equatable, Sendable {
    case ready(syncSeq: Int64)
    case resync(syncSeq: Int64)
    case event(RemoteAgentSyncEvent)
}

struct RemoteAgentSyncEvent: Equatable, Sendable {
    let seq: Int64
    let kind: String
    let agentId: String?
    let chatId: String?
    let request: String?
    let originClientId: String?
    let payload: Payload

    enum Payload: Equatable, Sendable {
        case agentUpserted(RemoteSyncedAgent)
        case agentDeleted(agentId: String, chatIds: [String])
        case agentStartedFresh(agent: RemoteSyncedAgent, previousChatId: String?, activeChatId: String)
        case turnStarted(
            seq: Int?,
            request: String,
            prompt: String,
            reply: String?,
            model: String?,
            source: String?,
            startedAt: Int64? = nil,
            activity: [RemoteSyncedActivityItem]? = nil,
            images: [RemoteSyncedTurnImage]? = nil
        )
        case turnDelta(
            request: String,
            delta: String,
            text: String,
            source: String?,
            startedAt: Int64? = nil,
            activity: [RemoteSyncedActivityItem]? = nil
        )
        case turnPauseRequested(
            request: String,
            source: String?
        )
        case turnSettled(
            seq: Int?,
            request: String,
            prompt: String,
            reply: String?,
            error: String?,
            state: String,
            model: String?,
            source: String?,
            startedAt: Int64? = nil,
            workedForSeconds: Double? = nil,
            activity: [RemoteSyncedActivityItem]? = nil,
            images: [RemoteSyncedTurnImage]? = nil
        )
        case chatUpdated(agentId: String?, chatId: String?)
        case queueUpdated(
            chatId: String?,
            queueKey: String,
            paused: Bool,
            updatedAtMs: Int64,
            items: [RemoteSyncedQueueItem]
        )
        case unknown
    }
}

enum RemoteAgentSyncError: Error, Equatable {
    case signedOut
    case sessionExpired
    case invalidResponse(Int)
    case unreachable
}

// MARK: - Transport Protocol

protocol RemoteAgentEventConnection: Sendable {
    func close()
}

protocol RemoteAgentSyncTransport: Sendable {
    var clientID: String { get }

    func fetchAgents(includeDeleted: Bool, includeTurns: Bool) async throws -> RemoteAgentListResponse
    func fetchConversation(agentID: String, chatID: String, before: Int?) async throws -> RemoteAgentConversationResponse
    func upsertAgent(agentID: String, payload: RemoteAgentUpsertPayload) async throws -> RemoteAgentMutationResponse
    func startFresh(agentID: String, newChatID: String?, title: String?, model: String?) async throws -> RemoteAgentMutationResponse
    func deleteAgent(agentID: String) async throws
    func rebindChat(agentID: String, chatID: String, aliasID: String) async throws
    func mirrorTurnStart(agentID: String, chatID: String, payload: RemoteMirrorTurnStartPayload) async throws
    func mirrorTurnUpdate(agentID: String, chatID: String, requestID: String, payload: RemoteMirrorTurnUpdatePayload) async throws
    func pauseTurn(agentID: String?, chatID: String, requestID: String) async throws
    func backfillTurns(agentID: String, chatID: String, payload: RemoteBackfillPayload) async throws
    func uploadChatImage(data: Data, mimeType: String, filename: String, width: Int?, height: Int?) async throws -> RemoteSyncedTurnImage?
    func downloadChatImage(imageID: String) async throws -> (data: Data, mimeType: String)?

    func openEventStream(
        sinceSeq: Int64,
        onFrame: @escaping @Sendable (RemoteAgentSyncFrame) -> Void,
        onClose: @escaping @Sendable (RemoteAgentSyncError?) -> Void
    ) async throws -> any RemoteAgentEventConnection
}

extension RemoteAgentSyncTransport {
    func fetchConversation(agentID: String, chatID: String) async throws -> RemoteAgentConversationResponse {
        try await fetchConversation(agentID: agentID, chatID: chatID, before: nil)
    }

    func uploadChatImage(data: Data, mimeType: String, filename: String, width: Int?, height: Int?) async throws -> RemoteSyncedTurnImage? {
        nil
    }

    func downloadChatImage(imageID: String) async throws -> (data: Data, mimeType: String)? {
        nil
    }

    func pauseTurn(agentID _: String?, chatID _: String, requestID _: String) async throws {}
}

// MARK: - Live HTTP + WebSocket Transport

final class LiveRemoteAgentSyncTransport: RemoteAgentSyncTransport, @unchecked Sendable {
    private static let log = Logger(subsystem: "com.ahmedelamin.LocalCodex", category: "RemoteAgentSync")

    private final class NoRedirects: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
        func urlSession(
            _ session: URLSession,
            task: URLSessionTask,
            willPerformHTTPRedirection response: HTTPURLResponse,
            newRequest request: URLRequest,
            completionHandler: @escaping (URLRequest?) -> Void
        ) {
            completionHandler(nil)
        }
    }

    let clientID: String
    private let origin: URL
    private let cookieProvider: @Sendable () async -> String?
    private let sessionLock = NSLock()
    private var _httpSession: URLSession?
    private var _wsSession: URLSession?

    init(
        origin: URL = WorkspaceAccountWindow.defaultOrigin,
        clientID: String = "mac-\(UUID().uuidString.lowercased())",
        cookieProvider: @escaping @Sendable () async -> String? = {
            await WorkspaceAccountWindow.sessionCookieHeader()
        }
    ) {
        self.origin = origin
        self.clientID = clientID
        self.cookieProvider = cookieProvider
    }

    deinit {
        let (http, ws) = sessionLock.withLock { (_httpSession, _wsSession) }
        http?.invalidateAndCancel()
        ws?.invalidateAndCancel()
    }

    private func httpSession() -> URLSession {
        sessionLock.withLock {
            if let _httpSession { return _httpSession }
            let config = URLSessionConfiguration.ephemeral
            config.httpCookieAcceptPolicy = .never
            config.httpShouldSetCookies = false
            config.timeoutIntervalForRequest = 15
            config.timeoutIntervalForResource = 30
            let created = URLSession(configuration: config, delegate: NoRedirects(), delegateQueue: nil)
            _httpSession = created
            return created
        }
    }

    private func wsSession() -> URLSession {
        sessionLock.withLock {
            if let _wsSession { return _wsSession }
            let config = URLSessionConfiguration.ephemeral
            config.httpCookieAcceptPolicy = .never
            config.httpShouldSetCookies = false
            config.timeoutIntervalForRequest = 15
            config.timeoutIntervalForResource = 86_400
            let created = URLSession(configuration: config, delegate: NoRedirects(), delegateQueue: nil)
            _wsSession = created
            return created
        }
    }

    private func originHeader() -> String {
        var components = URLComponents()
        components.scheme = origin.scheme
        components.host = origin.host
        components.port = origin.port
        return components.string ?? origin.absoluteString
    }

    private func requireCookie() async throws -> String {
        guard let cookie = await cookieProvider(), !cookie.isEmpty else {
            throw RemoteAgentSyncError.signedOut
        }
        return cookie
    }

    private func performJSON<T: Decodable>(
        method: String,
        path: String,
        queryItems: [URLQueryItem] = [],
        body: (any Encodable)? = nil
    ) async throws -> T {
        let data = try await performRaw(method: method, path: path, queryItems: queryItems, body: body)
        do {
            return try JSONDecoder().decode(T.self, from: data)
        } catch {
            throw RemoteAgentSyncError.invalidResponse(200)
        }
    }

    @discardableResult
    private func performRaw(
        method: String,
        path: String,
        queryItems: [URLQueryItem] = [],
        body: (any Encodable)? = nil
    ) async throws -> Data {
        let cookie = try await requireCookie()
        var components = URLComponents(url: origin.appending(path: path), resolvingAgainstBaseURL: false)
        if !queryItems.isEmpty {
            components?.queryItems = queryItems
        }
        guard let url = components?.url else {
            throw RemoteAgentSyncError.unreachable
        }
        var request = URLRequest(url: url)
        request.httpMethod = method
        request.setValue(cookie, forHTTPHeaderField: "Cookie")
        request.setValue(clientID, forHTTPHeaderField: "X-Kolmogor-Client-ID")
        if method != "GET" && method != "HEAD" {
            request.setValue(originHeader(), forHTTPHeaderField: "Origin")
        }
        if let body {
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = try JSONEncoder().encode(AnyEncodableBox(body))
        }

        let (data, response): (Data, URLResponse)
        do {
            (data, response) = try await httpSession().data(for: request)
        } catch is CancellationError {
            throw CancellationError()
        } catch let error as URLError where error.code == .cancelled {
            throw CancellationError()
        } catch {
            throw RemoteAgentSyncError.unreachable
        }
        guard let http = response as? HTTPURLResponse else {
            throw RemoteAgentSyncError.unreachable
        }
        if http.statusCode == 401 {
            throw RemoteAgentSyncError.sessionExpired
        }
        guard (200...299).contains(http.statusCode) else {
            throw RemoteAgentSyncError.invalidResponse(http.statusCode)
        }
        return data
    }

    func fetchAgents(includeDeleted: Bool, includeTurns: Bool) async throws -> RemoteAgentListResponse {
        var query: [URLQueryItem] = [URLQueryItem(name: "limit", value: "150")]
        if includeDeleted { query.append(URLQueryItem(name: "includeDeleted", value: "1")) }
        if includeTurns { query.append(URLQueryItem(name: "includeTurns", value: "1")) }
        return try await performJSON(method: "GET", path: "api/agents", queryItems: query)
    }

    func fetchConversation(agentID: String, chatID: String, before: Int? = nil) async throws -> RemoteAgentConversationResponse {
        var query: [URLQueryItem] = []
        if let before {
            query.append(URLQueryItem(name: "before", value: String(before)))
        }
        return try await performJSON(
            method: "GET",
            path: "api/agents/\(agentID.lowercased())/chats/\(chatID.lowercased())",
            queryItems: query
        )
    }

    func upsertAgent(agentID: String, payload: RemoteAgentUpsertPayload) async throws -> RemoteAgentMutationResponse {
        var body = payload
        body.clientId = clientID
        return try await performJSON(
            method: "PUT",
            path: "api/agents/\(agentID.lowercased())",
            body: body
        )
    }

    func startFresh(agentID: String, newChatID: String?, title: String?, model: String?) async throws -> RemoteAgentMutationResponse {
        struct Body: Encodable {
            let newChatId: String?
            let title: String?
            let model: String?
            let force: Bool
            let clientId: String
        }
        return try await performJSON(
            method: "POST",
            path: "api/agents/\(agentID.lowercased())/start-fresh",
            body: Body(
                newChatId: newChatID?.lowercased(),
                title: title,
                model: model,
                force: true,
                clientId: clientID
            )
        )
    }

    func deleteAgent(agentID: String) async throws {
        _ = try await performRaw(
            method: "DELETE",
            path: "api/agents/\(agentID.lowercased())",
            queryItems: [URLQueryItem(name: "clientId", value: clientID)]
        )
    }

    func rebindChat(agentID: String, chatID: String, aliasID: String) async throws {
        struct Body: Encodable {
            let aliasId: String
            let clientId: String
        }
        _ = try await performRaw(
            method: "POST",
            path: "api/agents/\(agentID.lowercased())/chats/\(chatID.lowercased())/rebind",
            body: Body(aliasId: aliasID.lowercased(), clientId: clientID)
        )
    }

    func mirrorTurnStart(agentID: String, chatID: String, payload: RemoteMirrorTurnStartPayload) async throws {
        _ = try await performRaw(
            method: "POST",
            path: "api/agents/\(agentID.lowercased())/chats/\(chatID.lowercased())/turns/mirror",
            body: payload
        )
    }

    func mirrorTurnUpdate(agentID: String, chatID: String, requestID: String, payload: RemoteMirrorTurnUpdatePayload) async throws {
        _ = try await performRaw(
            method: "PATCH",
            path: "api/agents/\(agentID.lowercased())/chats/\(chatID.lowercased())/turns/\(requestID.lowercased())/mirror",
            body: payload
        )
    }

    func pauseTurn(agentID: String?, chatID: String, requestID: String) async throws {
        struct Body: Encodable {
            let clientId: String
        }
        let path: String
        if let agentID, !agentID.isEmpty {
            path = "api/agents/\(agentID.lowercased())/chats/\(chatID.lowercased())/turns/\(requestID.lowercased())/pause"
        } else {
            path = "api/chats/\(chatID.lowercased())/turns/\(requestID.lowercased())/pause"
        }
        _ = try await performRaw(
            method: "POST",
            path: path,
            body: Body(clientId: clientID)
        )
    }

    func backfillTurns(agentID: String, chatID: String, payload: RemoteBackfillPayload) async throws {
        _ = try await performRaw(
            method: "POST",
            path: "api/agents/\(agentID.lowercased())/chats/\(chatID.lowercased())/turns/backfill",
            body: payload
        )
    }

    func uploadChatImage(data: Data, mimeType: String, filename: String, width: Int?, height: Int?) async throws -> RemoteSyncedTurnImage? {
        struct Body: Encodable {
            let mimeType: String
            let dataBase64: String
            let filename: String
            let width: Int?
            let height: Int?
        }
        return try await performJSON(
            method: "POST",
            path: "api/chats/images",
            body: Body(
                mimeType: mimeType,
                dataBase64: data.base64EncodedString(),
                filename: filename,
                width: width,
                height: height
            )
        )
    }

    func downloadChatImage(imageID: String) async throws -> (data: Data, mimeType: String)? {
        let normalized = imageID.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard UUID(uuidString: normalized) != nil else { return nil }
        let data = try await performRaw(method: "GET", path: "api/chats/images/\(normalized)")
        guard !data.isEmpty, let mime = ChatImageStore.detectMimeType(for: data) else { return nil }
        return (data, mime)
    }

    func openEventStream(
        sinceSeq: Int64,
        onFrame: @escaping @Sendable (RemoteAgentSyncFrame) -> Void,
        onClose: @escaping @Sendable (RemoteAgentSyncError?) -> Void
    ) async throws -> any RemoteAgentEventConnection {
        let cookie = try await requireCookie()
        guard var components = URLComponents(url: origin.appending(path: "api/agents/sync"), resolvingAgainstBaseURL: false) else {
            throw RemoteAgentSyncError.unreachable
        }
        switch components.scheme?.lowercased() {
        case "https": components.scheme = "wss"
        case "http": components.scheme = "ws"
        default: throw RemoteAgentSyncError.unreachable
        }
        var items = [URLQueryItem(name: "clientId", value: clientID)]
        if sinceSeq > 0 {
            items.append(URLQueryItem(name: "since", value: String(sinceSeq)))
        }
        components.queryItems = items
        guard let url = components.url else {
            throw RemoteAgentSyncError.unreachable
        }
        var request = URLRequest(url: url)
        request.setValue(cookie, forHTTPHeaderField: "Cookie")
        request.setValue(originHeader(), forHTTPHeaderField: "Origin")
        request.setValue(clientID, forHTTPHeaderField: "X-Kolmogor-Client-ID")
        let wsTask = wsSession().webSocketTask(with: request)
        wsTask.maximumMessageSize = 1024 * 1024
        wsTask.resume()
        return LiveWebSocketEventConnection(webSocketTask: wsTask, onFrame: onFrame, onClose: onClose)
    }

    static func decodeFrame(from text: String) -> RemoteAgentSyncFrame? {
        guard let data = text.data(using: .utf8) else { return nil }
        return decodeFrame(from: data)
    }

    static func decodeFrame(from data: Data) -> RemoteAgentSyncFrame? {
        struct RawEnvelope: Decodable {
            let type: String
            let syncSeq: Int64?
            let seq: Int64?
            let kind: String?
            let agentId: String?
            let chatId: String?
            let request: String?
            let originClientId: String?
            let payload: RawPayload?
        }
        struct RawPayload: Decodable {
            let agent: RemoteSyncedAgent?
            let agentId: String?
            let chatId: String?
            let chatIds: [String]?
            let previousChatId: String?
            let activeChatId: String?
            let seq: Int?
            let request: String?
            let prompt: String?
            let reply: String?
            let error: String?
            let state: String?
            let model: String?
            let requestedModel: String?
            let source: String?
            let delta: String?
            let text: String?
            let startedAt: Int64?
            let workedForSeconds: Double?
            let activity: [RemoteSyncedActivityItem]?
            let images: [RemoteSyncedTurnImage]?
            let queueKey: String?
            let paused: Bool?
            let updatedAtMs: Int64?
            let items: [RemoteSyncedQueueItem]?
        }

        guard let raw = try? JSONDecoder().decode(RawEnvelope.self, from: data) else { return nil }
        switch raw.type {
        case "ready":
            return .ready(syncSeq: raw.syncSeq ?? 0)
        case "resync":
            return .resync(syncSeq: raw.syncSeq ?? 0)
        case "event":
            guard let kind = raw.kind else { return nil }
            let p = raw.payload
            let payload: RemoteAgentSyncEvent.Payload
            switch kind {
            case "agent_upserted":
                if let agent = p?.agent {
                    payload = .agentUpserted(agent)
                } else {
                    payload = .unknown
                }
            case "agent_deleted":
                if let id = p?.agentId ?? raw.agentId {
                    payload = .agentDeleted(agentId: id, chatIds: p?.chatIds ?? [])
                } else {
                    payload = .unknown
                }
            case "agent_started_fresh":
                if let agent = p?.agent, let active = p?.activeChatId ?? agent.activeChatId {
                    payload = .agentStartedFresh(agent: agent, previousChatId: p?.previousChatId, activeChatId: active)
                } else {
                    payload = .unknown
                }
            case "turn_started":
                if let req = p?.request ?? raw.request {
                    payload = .turnStarted(
                        seq: p?.seq,
                        request: req,
                        prompt: p?.prompt ?? "",
                        reply: p?.reply,
                        model: p?.model ?? p?.requestedModel,
                        source: p?.source,
                        startedAt: p?.startedAt,
                        activity: p?.activity,
                        images: p?.images
                    )
                } else {
                    payload = .unknown
                }
            case "turn_delta":
                if let req = p?.request ?? raw.request {
                    payload = .turnDelta(
                        request: req,
                        delta: p?.delta ?? "",
                        text: p?.text ?? "",
                        source: p?.source,
                        startedAt: p?.startedAt,
                        activity: p?.activity
                    )
                } else {
                    payload = .unknown
                }
            case "turn_pause_requested":
                if let req = p?.request ?? raw.request {
                    payload = .turnPauseRequested(
                        request: req,
                        source: p?.source
                    )
                } else {
                    payload = .unknown
                }
            case "turn_settled":
                if let req = p?.request ?? raw.request {
                    payload = .turnSettled(
                        seq: p?.seq,
                        request: req,
                        prompt: p?.prompt ?? "",
                        reply: p?.reply,
                        error: p?.error,
                        state: p?.state ?? "completed",
                        model: p?.model ?? p?.requestedModel,
                        source: p?.source,
                        startedAt: p?.startedAt,
                        workedForSeconds: p?.workedForSeconds,
                        activity: p?.activity,
                        images: p?.images
                    )
                } else {
                    payload = .unknown
                }
            case "chat_updated":
                payload = .chatUpdated(agentId: p?.agentId ?? raw.agentId, chatId: p?.chatId ?? raw.chatId)
            case "queue_updated":
                if let queueKey = p?.queueKey ?? p?.chatId ?? raw.chatId {
                    payload = .queueUpdated(
                        chatId: p?.chatId ?? raw.chatId,
                        queueKey: queueKey,
                        paused: p?.paused ?? false,
                        updatedAtMs: p?.updatedAtMs ?? 0,
                        items: p?.items ?? []
                    )
                } else {
                    payload = .unknown
                }
            default:
                payload = .unknown
            }
            return .event(
                RemoteAgentSyncEvent(
                    seq: raw.seq ?? 0,
                    kind: kind,
                    agentId: raw.agentId,
                    chatId: raw.chatId,
                    request: raw.request,
                    originClientId: raw.originClientId,
                    payload: payload
                )
            )
        default:
            return nil
        }
    }
}

private struct AnyEncodableBox: Encodable {
    private let encodeClosure: (Encoder) throws -> Void

    init(_ value: any Encodable) {
        self.encodeClosure = { encoder in
            try value.encode(to: encoder)
        }
    }

    func encode(to encoder: Encoder) throws {
        try encodeClosure(encoder)
    }
}

private final class LiveWebSocketEventConnection: RemoteAgentEventConnection, @unchecked Sendable {
    private let webSocketTask: URLSessionWebSocketTask
    private let lock = NSLock()
    private var closed = false
    private var receiveTask: Task<Void, Never>?

    init(
        webSocketTask: URLSessionWebSocketTask,
        onFrame: @escaping @Sendable (RemoteAgentSyncFrame) -> Void,
        onClose: @escaping @Sendable (RemoteAgentSyncError?) -> Void
    ) {
        self.webSocketTask = webSocketTask
        self.receiveTask = Task.detached(priority: .utility) { [weak self] in
            var closeError: RemoteAgentSyncError?
            while !Task.isCancelled {
                do {
                    let message = try await webSocketTask.receive()
                    let frame: RemoteAgentSyncFrame?
                    switch message {
                    case .string(let text):
                        frame = LiveRemoteAgentSyncTransport.decodeFrame(from: text)
                    case .data(let data):
                        frame = LiveRemoteAgentSyncTransport.decodeFrame(from: data)
                    @unknown default:
                        frame = nil
                    }
                    if let frame {
                        onFrame(frame)
                    }
                } catch {
                    if let http = (webSocketTask.response as? HTTPURLResponse), http.statusCode == 401 || http.statusCode == 403 {
                        closeError = .sessionExpired
                    } else {
                        closeError = .unreachable
                    }
                    break
                }
            }
            guard let self else { return }
            let shouldNotify = self.lock.withLock {
                if self.closed { return false }
                self.closed = true
                return true
            }
            if shouldNotify {
                onClose(closeError)
            }
        }
    }

    func close() {
        let task = lock.withLock { () -> Task<Void, Never>? in
            guard !closed else { return nil }
            closed = true
            let current = receiveTask
            receiveTask = nil
            return current
        }
        task?.cancel()
        webSocketTask.cancel(with: .normalClosure, reason: nil)
    }
}

// MARK: - Local Durable Cache for Remote-Synced Agents & Transcripts

struct SyncedAgentLocalStore: Sendable {
    struct CachedConversation: Codable, Equatable, Sendable {
        var agentID: String
        var chatID: String
        var title: String
        var model: String
        var updatedAt: TimeInterval
        var needsLocalContextHandoff: Bool
        var entries: [TimelineEntry]
    }

    struct Snapshot: Codable, Equatable, Sendable {
        var schemaVersion: Int = 1
        var lastSyncSeq: Int64 = 0
        var serverChatIDByLocalKey: [String: String] = [:]
        var agentIDByChatID: [String: String] = [:]
        var conversations: [String: CachedConversation] = [:]
    }

    static let maximumBytes = 16 * 1024 * 1024
    static let maximumConversations = 250

    let fileURL: URL

    static var applicationDefault: Self {
        let root = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return Self(fileURL: root.appendingPathComponent("Computa/SyncedAgents/cache-v1.json"))
    }

    func load() -> Snapshot {
        guard fileURL.isFileURL else { return Snapshot() }
        let fd = open(fileURL.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { return Snapshot() }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
              info.st_uid == geteuid(), info.st_size >= 0, info.st_size <= Self.maximumBytes else {
            return Snapshot()
        }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 8_192)
        while true {
            let count = read(fd, &buffer, buffer.count)
            if count < 0 {
                if errno == EINTR { continue }
                return Snapshot()
            }
            if count == 0 { break }
            guard data.count + count <= Self.maximumBytes else { return Snapshot() }
            data.append(contentsOf: buffer.prefix(count))
        }
        guard let decoded = try? JSONDecoder().decode(Snapshot.self, from: data),
              decoded.schemaVersion == 1 else {
            return Snapshot()
        }
        return decoded
    }

    func save(_ snapshot: Snapshot) {
        guard fileURL.isFileURL else { return }
        var bounded = snapshot
        if bounded.conversations.count > Self.maximumConversations {
            let kept = bounded.conversations.values
                .sorted { $0.updatedAt > $1.updatedAt }
                .prefix(Self.maximumConversations)
            bounded.conversations = Dictionary(uniqueKeysWithValues: kept.map { ($0.chatID.lowercased(), $0) })
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        guard let data = try? encoder.encode(bounded), data.count <= Self.maximumBytes else { return }
        let directory = fileURL.deletingLastPathComponent()
        try? FileManager.default.createDirectory(
            at: directory,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        let parent = open(directory.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard parent >= 0 else { return }
        defer { close(parent) }
        let tempName = ".synced-\(UUID().uuidString).tmp"
        let out = openat(parent, tempName, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard out >= 0 else { return }
        defer {
            close(out)
            unlinkat(parent, tempName, 0)
        }
        var ok = true
        data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { ok = false; return }
            var written = 0
            while written < raw.count {
                let n = write(out, base.advanced(by: written), raw.count - written)
                if n < 0, errno == EINTR { continue }
                if n <= 0 { ok = false; return }
                written += n
            }
        }
        guard ok, fsync(out) == 0,
              renameat(parent, tempName, parent, fileURL.lastPathComponent) == 0 else { return }
        _ = fsync(parent)
    }
}
