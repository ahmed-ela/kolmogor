import Foundation

struct WorkspaceCodexImportPayload: Encodable, Equatable, Sendable {
    struct Turn: Encodable, Equatable, Sendable {
        let prompt: String
        let reply: String?
        let model: String?
        let error: String?
    }

    let sourceOwner: String
    let sourceThread: String
    let title: String
    let model: String?
    let sourceUpdatedAt: Double?
    let turns: [Turn]
}

enum WorkspaceCodexImportError: LocalizedError, Equatable {
    case signedOut
    case sessionExpired
    case codexSignedOut
    case codexAccountChanged
    case unreachable
    case serverRejected(String)

    var errorDescription: String? {
        switch self {
        case .signedOut:
            "Sign in to your Kolmogor workspace in Manage account first."
        case .sessionExpired:
            "Your Kolmogor workspace session expired. Sign in again in Manage account."
        case .codexSignedOut:
            "Sign in to Codex CLI to import your chats."
        case .codexAccountChanged:
            "Your Codex CLI account changed during import. Start the import again."
        case .unreachable:
            "Couldn’t reach your Kolmogor workspace. Check your internet connection and try again."
        case .serverRejected(let message):
            message
        }
    }
}

struct WorkspaceCodexImportProgress: Equatable, Sendable {
    let total: Int
    let completed: Int
    let imported: Int
    let alreadySynced: Int
    let skippedBusy: Int
    let skippedOther: Int

    func statusText(inProgress: Bool) -> String {
        if inProgress {
            if total == 0 { return "Checking Codex chats…" }
            return "Importing Codex chats to workspace… (\(completed) of \(total))"
        }
        if total == 0 { return "No Codex chats were found to import." }
        var parts: [String] = []
        if imported == 0 && skippedBusy == 0 && skippedOther == 0 {
            let noun = alreadySynced == 1 ? "chat is" : "chats are"
            return "All \(alreadySynced) Codex \(noun) already in your workspace."
        }
        if imported > 0 {
            let noun = imported == 1 ? "chat" : "chats"
            parts.append("Imported \(imported) Codex \(noun) to your workspace")
        }
        if alreadySynced > 0 {
            parts.append("\(alreadySynced) already synced")
        }
        if skippedBusy > 0 {
            let noun = skippedBusy == 1 ? "active chat" : "active chats"
            parts.append("skipped \(skippedBusy) \(noun) — run again when idle")
        }
        if skippedOther > 0 {
            let noun = skippedOther == 1 ? "chat" : "chats"
            parts.append("skipped \(skippedOther) unreadable \(noun)")
        }
        return parts.joined(separator: "; ") + "."
    }
}

enum WorkspaceCodexImportConverter {
    static let maxFieldBytes = 240_000
    static let maxErrorBytes = 1_000
    static let maxTurns = 2_000
    static let maxPayloadBytes = 3_500_000

    private struct DraftTurn {
        var prompt: String
        var replies: [String] = []
        var commentary: [String] = []
        var error: String?
        var model: String?
    }

    static func normalizeTurnModel(_ raw: String?) -> String? {
        guard let raw = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else { return nil }
        let candidate: String
        if let slug = InstalledCodexCLI.slug(raw) {
            candidate = slug
        } else if raw.hasPrefix("cli/antigravity/model/") {
            let slug = String(raw.dropFirst("cli/antigravity/model/".count))
            candidate = slug.isEmpty ? "" : "gemini/" + slug
        } else if raw.hasPrefix("cli/claude/model/") {
            let slug = String(raw.dropFirst("cli/claude/model/".count))
            candidate = slug.isEmpty ? "" : "claude/" + slug
        } else if raw.hasPrefix("browser/") || raw.hasPrefix("api/") {
            return nil
        } else {
            candidate = raw
        }
        guard candidate.wholeMatch(of: /[A-Za-z0-9][A-Za-z0-9._:\/-]{0,119}/) != nil else { return nil }
        return candidate
    }

    static func normalizeChatModel(_ raw: String?) -> String? {
        guard let normalized = normalizeTurnModel(raw) else { return nil }
        if !normalized.contains("/") || normalized.hasPrefix("gemini/") { return normalized }
        return nil
    }

    static func convert(
        sourceOwner: String,
        sourceThread: String,
        snapshot: CodexImportStore.Snapshot,
        fallbackUpdatedAt: Double? = nil
    ) -> WorkspaceCodexImportPayload {
        var drafts: [DraftTurn] = []
        var current: DraftTurn?

        func flushCurrent() {
            if let existing = current {
                drafts.append(existing)
                current = nil
            }
        }

        for pageData in snapshot.pages {
            guard let page = try? JSONSerialization.jsonObject(with: pageData) as? [String: Any],
                  let rows = page["data"] as? [[String: Any]]
            else { continue }
            for row in rows {
                guard let item = row["item"] as? [String: Any],
                      let type = item["type"] as? String
                else { continue }
                let rowModel = normalizeTurnModel(row["model"] as? String)
                switch type {
                case "userMessage":
                    flushCurrent()
                    let text = extractUserText(from: item["content"])
                    current = DraftTurn(prompt: text, model: rowModel)
                case "agentMessage":
                    let text = (item["text"] as? String) ?? ""
                    guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { continue }
                    if current == nil { current = DraftTurn(prompt: "") }
                    if item["phase"] as? String == "commentary" {
                        current?.commentary.append(text)
                    } else {
                        current?.replies.append(text)
                    }
                    if let rowModel { current?.model = rowModel }
                case "deliveryStatus":
                    let message = (item["message"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                    guard !message.isEmpty else { continue }
                    if current == nil { current = DraftTurn(prompt: "") }
                    current?.error = message
                    if let rowModel { current?.model = rowModel }
                default:
                    continue
                }
            }
        }
        flushCurrent()

        var turns: [WorkspaceCodexImportPayload.Turn] = []
        for draft in drafts {
            let prompt = truncateFromStart(draft.prompt, maxBytes: maxFieldBytes, prefix: "[Earlier part of message omitted for size]\n")
            let rawReply = draft.replies.isEmpty ? draft.commentary.joined(separator: "\n\n") : draft.replies.joined(separator: "\n\n")
            let hasReply = !rawReply.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            let reply = hasReply ? truncateFromStart(rawReply, maxBytes: maxFieldBytes, prefix: "[Earlier part of message omitted for size]\n") : nil
            let errorText = hasReply ? nil : draft.error.map { truncateEnd($0, maxBytes: maxErrorBytes) }
            guard !prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || hasReply || !(errorText?.isEmpty ?? true) else {
                continue
            }
            turns.append(.init(prompt: prompt, reply: reply, model: draft.model, error: errorText))
        }

        let updatedValue = snapshot.updatedAt > 0 ? snapshot.updatedAt : fallbackUpdatedAt
        let sourceUpdatedAt = updatedValue.flatMap { $0.isFinite && $0 >= 0 ? $0 : nil }
        let title = snapshot.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "Imported chat" : snapshot.title
        let chatModel = normalizeChatModel(snapshot.model)
        let threadID = sourceThread.lowercased()

        func makePayload(_ selectedTurns: [WorkspaceCodexImportPayload.Turn]) -> WorkspaceCodexImportPayload {
            WorkspaceCodexImportPayload(
                sourceOwner: sourceOwner,
                sourceThread: threadID,
                title: title,
                model: chatModel,
                sourceUpdatedAt: sourceUpdatedAt,
                turns: selectedTurns
            )
        }

        var trimmed = false
        if turns.count > maxTurns {
            turns = Array(turns.suffix(maxTurns - 1))
            trimmed = true
        }

        let notice = WorkspaceCodexImportPayload.Turn(
            prompt: "",
            reply: "[Earlier messages in this Codex chat were omitted for size.]",
            model: nil,
            error: nil
        )
        let encoder = JSONEncoder()
        func fits(_ candidate: [WorkspaceCodexImportPayload.Turn]) -> Bool {
            guard let encoded = try? encoder.encode(makePayload(candidate)) else { return false }
            return encoded.count <= maxPayloadBytes
        }

        let initial = trimmed ? [notice] + turns : turns
        if fits(initial) { return makePayload(initial) }

        var low = 0
        var high = turns.count
        while low < high {
            let mid = low + (high - low + 1) / 2
            let candidate = [notice] + Array(turns.suffix(mid))
            if fits(candidate) { low = mid } else { high = mid - 1 }
        }
        return makePayload([notice] + Array(turns.suffix(low)))
    }

    private static func extractUserText(from raw: Any?) -> String {
        guard let parts = raw as? [[String: Any]] else { return "" }
        return parts.compactMap { part -> String? in
            if part["type"] as? String == "text" { return part["text"] as? String }
            return "[attachment omitted]"
        }.joined(separator: "\n")
    }

    private static func truncateFromStart(_ text: String, maxBytes: Int, prefix: String) -> String {
        guard text.utf8.count > maxBytes else { return text }
        let budget = max(0, maxBytes - prefix.utf8.count)
        guard budget > 0 else { return prefix }
        var used = 0
        var index = text.endIndex
        while index > text.startIndex {
            let previous = text.index(before: index)
            let size = text[previous].utf8.count
            if used + size > budget { break }
            used += size
            index = previous
        }
        return prefix + text[index...]
    }

    private static func truncateEnd(_ text: String, maxBytes: Int) -> String {
        guard text.utf8.count > maxBytes else { return text }
        var used = 0
        var index = text.startIndex
        while index < text.endIndex {
            let size = text[index].utf8.count
            if used + size > maxBytes { break }
            used += size
            index = text.index(after: index)
        }
        return String(text[..<index])
    }
}

protocol WorkspaceCodexImportTransport: Sendable {
    func importedThreads(sourceOwner: String) async throws -> Set<String>
    func importChat(_ payload: WorkspaceCodexImportPayload) async throws -> Bool
}

final class RemoteWorkspaceImportTransport: WorkspaceCodexImportTransport, @unchecked Sendable {
    private final class NoRedirects: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
        func urlSession(
            _ session: URLSession,
            task: URLSessionTask,
            willPerformHTTPRedirection response: HTTPURLResponse,
            newRequest request: URLRequest,
            completionHandler: @escaping (URLRequest?) -> Void
        ) {
            // Never forward a workspace session cookie across HTTP redirects.
            completionHandler(nil)
        }
    }

    private let origin: URL
    private let cookieProvider: @Sendable () async -> String?
    private let sessionLock = NSLock()
    private var _session: URLSession?

    init(origin: URL = WorkspaceAccountWindow.defaultOrigin, cookieProvider: @escaping @Sendable () async -> String?) {
        self.origin = origin
        self.cookieProvider = cookieProvider
    }

    deinit {
        // Never lazily create a URLSession in deinit; only invalidate one that was used.
        sessionLock.withLock { _session }?.invalidateAndCancel()
    }

    private func activeSession() -> URLSession {
        sessionLock.withLock {
            if let _session { return _session }
            let config = URLSessionConfiguration.ephemeral
            config.httpCookieAcceptPolicy = .never
            config.httpShouldSetCookies = false
            config.timeoutIntervalForRequest = 30
            config.timeoutIntervalForResource = 60
            let created = URLSession(configuration: config, delegate: NoRedirects(), delegateQueue: nil)
            _session = created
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
            throw WorkspaceCodexImportError.signedOut
        }
        return cookie
    }

    private func serverErrorMessage(from data: Data, status: Int) -> String {
        struct ErrorBody: Decodable { let error: String? }
        if let decoded = try? JSONDecoder().decode(ErrorBody.self, from: data),
           let message = decoded.error?.trimmingCharacters(in: .whitespacesAndNewlines),
           !message.isEmpty {
            return message
        }
        return "Workspace import failed (HTTP \(status))."
    }

    func importedThreads(sourceOwner: String) async throws -> Set<String> {
        let cookie = try await requireCookie()
        var components = URLComponents(url: origin.appending(path: "api/chats/imports"), resolvingAgainstBaseURL: false)
        components?.queryItems = [URLQueryItem(name: "sourceOwner", value: sourceOwner)]
        guard let url = components?.url else { throw WorkspaceCodexImportError.unreachable }
        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.setValue(cookie, forHTTPHeaderField: "Cookie")

        let (data, response): (Data, URLResponse)
        do {
            (data, response) = try await activeSession().data(for: request)
        } catch is CancellationError {
            throw CancellationError()
        } catch let error as URLError where error.code == .cancelled {
            throw CancellationError()
        } catch {
            throw WorkspaceCodexImportError.unreachable
        }

        guard let http = response as? HTTPURLResponse else { throw WorkspaceCodexImportError.unreachable }
        if http.statusCode == 401 { throw WorkspaceCodexImportError.sessionExpired }
        guard http.statusCode == 200 else {
            throw WorkspaceCodexImportError.serverRejected(serverErrorMessage(from: data, status: http.statusCode))
        }
        struct Reply: Decodable { let threads: [String] }
        let decoded = try JSONDecoder().decode(Reply.self, from: data)
        return Set(decoded.threads.map { $0.lowercased() })
    }

    func importChat(_ payload: WorkspaceCodexImportPayload) async throws -> Bool {
        let cookie = try await requireCookie()
        let url = origin.appending(path: "api/chats/import")
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue(cookie, forHTTPHeaderField: "Cookie")
        request.setValue(originHeader(), forHTTPHeaderField: "Origin")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONEncoder().encode(payload)

        let (data, response): (Data, URLResponse)
        do {
            (data, response) = try await activeSession().data(for: request)
        } catch is CancellationError {
            throw CancellationError()
        } catch let error as URLError where error.code == .cancelled {
            throw CancellationError()
        } catch {
            throw WorkspaceCodexImportError.unreachable
        }

        guard let http = response as? HTTPURLResponse else { throw WorkspaceCodexImportError.unreachable }
        if http.statusCode == 401 { throw WorkspaceCodexImportError.sessionExpired }
        guard http.statusCode == 200 || http.statusCode == 201 else {
            throw WorkspaceCodexImportError.serverRejected(serverErrorMessage(from: data, status: http.statusCode))
        }
        struct Reply: Decodable { let id: String; let created: Bool }
        return try JSONDecoder().decode(Reply.self, from: data).created
    }
}

enum WorkspaceCodexImporter {
    static func importAll(
        client: CodexDesktopSidebarClient,
        transport: any WorkspaceCodexImportTransport,
        onProgress: @Sendable (WorkspaceCodexImportProgress) async -> Void = { _ in }
    ) async throws -> WorkspaceCodexImportProgress {
        do {
            try Task.checkCancellation()
            let catalog = try await client.catalog()
            guard let owner = CodexDesktopLayout.ownerKey(for: catalog.account) else {
                throw WorkspaceCodexImportError.codexSignedOut
            }
            var seen = Set<String>()
            var chats: [CodexDesktopSidebarClient.Chat] = []
            for section in catalog.sections {
                for chat in section.chats {
                    let key = chat.id.lowercased()
                    if seen.insert(key).inserted { chats.append(chat) }
                }
            }
            let existing = try await transport.importedThreads(sourceOwner: owner)
            var alreadySynced = 0
            var missing: [CodexDesktopSidebarClient.Chat] = []
            for chat in chats {
                if existing.contains(chat.id.lowercased()) {
                    alreadySynced += 1
                } else {
                    missing.append(chat)
                }
            }
            // Upload oldest to newest so the most recent Codex chats land at the top of All chats.
            missing.sort { lhs, rhs in
                if lhs.updatedAt != rhs.updatedAt { return lhs.updatedAt < rhs.updatedAt }
                return lhs.id < rhs.id
            }

            let total = chats.count
            var imported = 0
            var skippedBusy = 0
            var skippedOther = 0

            func currentProgress() -> WorkspaceCodexImportProgress {
                WorkspaceCodexImportProgress(
                    total: total,
                    completed: alreadySynced + imported + skippedBusy + skippedOther,
                    imported: imported,
                    alreadySynced: alreadySynced,
                    skippedBusy: skippedBusy,
                    skippedOther: skippedOther
                )
            }

            await onProgress(currentProgress())
            if missing.isEmpty {
                await client.close()
                return currentProgress()
            }

            try await client.checkImportPolicy()

            for chat in missing {
                try Task.checkCancellation()
                let snapshot: CodexImportStore.Snapshot
                do {
                    snapshot = try await client.importSnapshot(chat.id, owner: catalog.account, title: chat.title)
                } catch is CancellationError {
                    throw CancellationError()
                } catch let error as AgentCLIError {
                    throw error
                } catch CodexDesktopSidebarClient.Failure.busyThread {
                    skippedBusy += 1
                    await onProgress(currentProgress())
                    continue
                } catch {
                    guard await client.accountMatches(catalog.account) else {
                        throw WorkspaceCodexImportError.codexAccountChanged
                    }
                    skippedOther += 1
                    await onProgress(currentProgress())
                    continue
                }

                let payload = WorkspaceCodexImportConverter.convert(
                    sourceOwner: owner,
                    sourceThread: chat.id,
                    snapshot: snapshot,
                    fallbackUpdatedAt: chat.updatedAt
                )
                let created = try await transport.importChat(payload)
                if created { imported += 1 } else { alreadySynced += 1 }
                await onProgress(currentProgress())
            }

            await client.close()
            return currentProgress()
        } catch {
            await client.close()
            throw error
        }
    }
}
