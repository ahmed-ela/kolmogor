import Darwin
import Foundation

/// Durable app-owned queue state so unsent follow-up prompts survive crashes,
/// restarts, and app updates. Mirrors the POSIX hygiene of ChatUnreadCompletionStore.
struct QueuedPromptStore: Sendable {
    struct TaskQueue: Codable, Equatable, Sendable {
        var prompts: [QueuedPrompt]
        var paused: Bool
        var updatedAtMs: Int64
        var needsTurnReview: Bool? = nil

        var forWorkspaceSync: Self {
            guard prompts.contains(where: { $0.imageAttachment != nil }) else {
                return Self(prompts: prompts, paused: paused || needsTurnReview == true, updatedAtMs: updatedAtMs)
            }
            let textOnly = prompts.filter { $0.imageAttachment == nil }
            return Self(prompts: textOnly, paused: !textOnly.isEmpty, updatedAtMs: updatedAtMs)
        }
    }

    private struct Envelope: Codable {
        let schemaVersion: Int
        let tasks: [String: TaskQueue]
    }

    enum Failure: Error {
        case invalid
        case filesystem
    }

    static let maximumTasks = 500
    static let maximumItemsPerTask = 100
    static let maximumPromptBytes = 200_000
    static let maximumErrorBytes = 1_024
    static let maximumBytes = 8 * 1_024 * 1_024
    static let interruptedSendError = "Kolmogor restarted while this message was being sent. Review the conversation before resending."

    let fileURL: URL

    static var applicationDefault: Self {
        let root = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return Self(fileURL: root.appendingPathComponent("Computa/ChatQueueState/queues-v1.json"))
    }

    static func canonicalKey(_ value: String) -> String? {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.utf8.count <= 128,
              !trimmed.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) else {
            return nil
        }
        if let uuid = UUID(uuidString: trimmed) {
            return uuid.uuidString.lowercased()
        }
        return trimmed.lowercased()
    }

    static func normalizeForRecovery(_ stored: [String: TaskQueue]) -> (records: [String: TaskQueue], unpausedKeys: Set<String>) {
        var records: [String: TaskQueue] = [:]
        var unpausedKeys = Set<String>()
        for (key, queue) in stored {
            var hadUncertainOrFailed = false
            let normalizedPrompts: [QueuedPrompt] = queue.prompts.map { item in
                var copy = item
                switch copy.status {
                case .sending:
                    copy.status = .failed
                    copy.error = Self.interruptedSendError
                    copy.deliveryUncertain = true
                    hadUncertainOrFailed = true
                case .editing:
                    copy.status = copy.error == nil ? .queued : .failed
                    if copy.status == .failed { hadUncertainOrFailed = true }
                case .failed:
                    hadUncertainOrFailed = true
                case .queued:
                    break
                }
                return copy
            }
            if !normalizedPrompts.isEmpty && !queue.paused && !hadUncertainOrFailed && queue.needsTurnReview != true {
                unpausedKeys.insert(key)
            }
            let paused = !normalizedPrompts.isEmpty && (queue.paused || hadUncertainOrFailed)
            records[key] = TaskQueue(prompts: normalizedPrompts, paused: paused, updatedAtMs: queue.updatedAtMs,
                                     needsTurnReview: queue.needsTurnReview)
        }
        return (records, unpausedKeys)
    }

    static func pruned(_ records: [String: TaskQueue]) -> [String: TaskQueue] {
        guard records.count > maximumTasks else { return records }
        let nonEmpty = records.filter { !$0.value.prompts.isEmpty }
        let empty = records.filter { $0.value.prompts.isEmpty }
            .sorted { $0.value.updatedAtMs > $1.value.updatedAtMs }
        var result = nonEmpty
        if result.count > maximumTasks {
            let trimmed = result.sorted { $0.value.updatedAtMs > $1.value.updatedAtMs }.prefix(maximumTasks)
            return Dictionary(uniqueKeysWithValues: trimmed.map { ($0.key, $0.value) })
        }
        let budget = maximumTasks - result.count
        for (key, value) in empty.prefix(budget) {
            result[key] = value
        }
        return result
    }

    func load() throws -> [String: TaskQueue] {
        guard fileURL.isFileURL else { throw Failure.invalid }
        let descriptor = open(fileURL.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        if descriptor < 0 {
            if errno == ENOENT { return [:] }
            throw Failure.filesystem
        }
        defer { close(descriptor) }
        var info = stat()
        guard fstat(descriptor, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
              info.st_uid == geteuid(), info.st_nlink == 1,
              info.st_size >= 0, info.st_size <= Self.maximumBytes else { throw Failure.invalid }
        var bytes = Data()
        var buffer = [UInt8](repeating: 0, count: 8_192)
        while true {
            let count = read(descriptor, &buffer, buffer.count)
            if count < 0 {
                if errno == EINTR { continue }
                throw Failure.filesystem
            }
            if count == 0 { break }
            guard bytes.count + count <= Self.maximumBytes else { throw Failure.invalid }
            bytes.append(contentsOf: buffer.prefix(count))
        }
        let envelope = try JSONDecoder().decode(Envelope.self, from: bytes)
        guard [1, 2].contains(envelope.schemaVersion) else { throw Failure.invalid }
        try Self.validate(envelope.tasks)
        return envelope.tasks
    }

    func save(_ records: [String: TaskQueue]) throws {
        guard fileURL.isFileURL else { throw Failure.invalid }
        let bounded = Self.pruned(records)
        try Self.validate(bounded)
        // Refuse to overwrite an existing unreadable/corrupt store.
        let previous = try load()
        let kept = Self.imageIDs(in: bounded)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        // Older builds must refuse an image-bearing queue rather than submit just its text.
        let data = try encoder.encode(Envelope(schemaVersion: kept.isEmpty ? 1 : 2, tasks: bounded))
        guard data.count <= Self.maximumBytes else { throw Failure.invalid }
        let directory = fileURL.deletingLastPathComponent()
        try FileManager.default.createDirectory(
            at: directory,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        let parent = open(directory.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard parent >= 0 else { throw Failure.filesystem }
        defer { close(parent) }
        var info = stat()
        guard fstat(parent, &info) == 0, info.st_uid == geteuid(), info.st_mode & 0o077 == 0 else {
            throw Failure.filesystem
        }
        let temporary = ".queues-\(UUID().uuidString).tmp"
        let output = openat(parent, temporary, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard output >= 0 else { throw Failure.filesystem }
        defer {
            close(output)
            unlinkat(parent, temporary, 0)
        }
        try data.withUnsafeBytes { bytes in
            guard let base = bytes.baseAddress else { throw Failure.invalid }
            var written = 0
            while written < bytes.count {
                let count = write(output, base.advanced(by: written), bytes.count - written)
                if count < 0, errno == EINTR { continue }
                guard count > 0 else { throw Failure.filesystem }
                written += count
            }
        }
        guard fsync(output) == 0,
              renameat(parent, temporary, parent, fileURL.lastPathComponent) == 0,
              fsync(parent) == 0 else {
            throw Failure.filesystem
        }
        for id in Self.imageIDs(in: previous).subtracting(kept) {
            unlinkat(parent, imageName(id), 0)
        }
    }

    private static func imageIDs(in records: [String: TaskQueue]) -> Set<UUID> {
        Set(records.values.flatMap { $0.prompts.compactMap { $0.imageAttachment?.id } })
    }

    private var imagePrefix: String { "." + fileURL.lastPathComponent + ".image-" }
    private func imageName(_ id: UUID) -> String { imagePrefix + id.uuidString }
    static let maximumImageBytes = 64 * 1024 * 1024

    // Pixels are never part of a snapshot, a remote queue, or a rewritten JSON manifest.
    func stageImage(_ image: ChatInputImage, id: UUID) throws {
        let kept = Self.imageIDs(in: try load())
        let directory = fileURL.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        let parent = open(directory.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard parent >= 0 else { throw Failure.filesystem }
        defer { close(parent) }
        var info = stat()
        guard fstat(parent, &info) == 0, info.st_uid == geteuid(), info.st_mode & 0o077 == 0 else {
            throw Failure.filesystem
        }
        var total = Int64(image.data.count)
        for name in try FileManager.default.contentsOfDirectory(atPath: directory.path) where name.hasPrefix(imagePrefix) {
            guard let existing = UUID(uuidString: String(name.dropFirst(imagePrefix.count))), imageName(existing) == name else { continue }
            if !kept.contains(existing) {
                // A crash before manifest commit can leave a staged file; it is not a queued turn.
                guard unlinkat(parent, name, 0) == 0 else { throw Failure.filesystem }
            } else {
                guard fstatat(parent, name, &info, AT_SYMLINK_NOFOLLOW) == 0, info.st_mode & S_IFMT == S_IFREG,
                      info.st_size >= 0, info.st_size <= ChatInputImage.maximumBytes else { throw Failure.invalid }
                total += info.st_size
                guard total <= Self.maximumImageBytes else { throw Failure.invalid }
            }
        }
        let name = imageName(id)
        let output = openat(parent, name, O_CREAT | O_EXCL | O_WRONLY | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard output >= 0 else { throw Failure.filesystem }
        let handle = FileHandle(fileDescriptor: output, closeOnDealloc: true)
        do {
            try handle.write(contentsOf: image.data)
            try handle.synchronize()
            try handle.close()
            guard fsync(parent) == 0 else { throw Failure.filesystem }
        } catch {
            unlinkat(parent, name, 0)
            throw error
        }
    }

    func readImage(_ attachment: QueuedPrompt.ImageAttachment) -> ChatInputImage? {
        let url = fileURL.deletingLastPathComponent().appendingPathComponent(imageName(attachment.id))
        let fd = open(url.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { return nil }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_uid == geteuid(),
              info.st_nlink == 1, info.st_mode & 0o077 == 0, info.st_size > 0, info.st_size <= ChatInputImage.maximumBytes,
              let bytes = try? handle.read(upToCount: ChatInputImage.maximumBytes + 1), bytes.count == info.st_size else { return nil }
        return ChatInputImage(mime: attachment.mime, bytes: bytes)
    }

    private static func validate(_ records: [String: TaskQueue]) throws {
        guard records.count <= maximumTasks else { throw Failure.invalid }
        for (key, queue) in records {
            guard canonicalKey(key) == key,
                  queue.updatedAtMs >= 0,
                  queue.prompts.count <= maximumItemsPerTask else {
                throw Failure.invalid
            }
            var seen = Set<String>()
            for item in queue.prompts {
                let text = item.text.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !item.id.isEmpty, item.id.utf8.count <= 128,
                      seen.insert(item.id).inserted,
                      !text.isEmpty, text.utf8.count <= maximumPromptBytes else {
                    throw Failure.invalid
                }
                if let error = item.error, error.utf8.count > maximumErrorBytes {
                    throw Failure.invalid
                }
            }
        }
    }
}

protocol WorkspaceQueueSyncTransport: Sendable {
    func fetchQueues() async throws -> [String: QueuedPromptStore.TaskQueue]
    func syncQueue(chatID: String, queue: QueuedPromptStore.TaskQueue) async throws
    func syncQueue(chatID: String, queue: QueuedPromptStore.TaskQueue, clientID: String?) async throws
}

extension WorkspaceQueueSyncTransport {
    func syncQueue(chatID: String, queue: QueuedPromptStore.TaskQueue, clientID: String?) async throws {
        try await syncQueue(chatID: chatID, queue: queue)
    }
}

enum WorkspaceQueueSyncError: Error, Equatable {
    case signedOut
    case sessionExpired
    case invalidResponse
    case unreachable
}

final class RemoteWorkspaceQueueTransport: WorkspaceQueueSyncTransport, @unchecked Sendable {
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
            config.timeoutIntervalForRequest = 15
            config.timeoutIntervalForResource = 30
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
            throw WorkspaceQueueSyncError.signedOut
        }
        return cookie
    }

    private struct WireItem: Codable {
        let id: String
        let text: String
        let status: String
        let error: String?
        let deliveryUncertain: Bool?
        let model: String?
    }

    private struct WireQueue: Codable {
        let paused: Bool
        let updatedAtMs: Int64
        let items: [WireItem]
    }

    private struct WireListResponse: Decodable {
        let queues: [String: WireQueue]
    }

    func fetchQueues() async throws -> [String: QueuedPromptStore.TaskQueue] {
        let cookie = try await requireCookie()
        var request = URLRequest(url: origin.appending(path: "api/chats/queues"))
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
            throw WorkspaceQueueSyncError.unreachable
        }
        guard let http = response as? HTTPURLResponse else { throw WorkspaceQueueSyncError.unreachable }
        if http.statusCode == 401 { throw WorkspaceQueueSyncError.sessionExpired }
        guard http.statusCode == 200 else { throw WorkspaceQueueSyncError.invalidResponse }
        let decoded = try JSONDecoder().decode(WireListResponse.self, from: data)
        var result: [String: QueuedPromptStore.TaskQueue] = [:]
        for (rawKey, wire) in decoded.queues {
            guard let key = QueuedPromptStore.canonicalKey(rawKey) else { continue }
            let prompts: [QueuedPrompt] = wire.items.compactMap { item in
                let trimmed = item.text.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !item.id.isEmpty, !trimmed.isEmpty else { return nil }
                var prompt = QueuedPrompt(id: item.id, text: trimmed, model: item.model)
                prompt.status = item.status == "failed" ? .failed : .queued
                prompt.error = item.error
                prompt.deliveryUncertain = item.deliveryUncertain == true ? true : (prompt.status == .failed ? false : nil)
                return prompt
            }
            result[key] = QueuedPromptStore.TaskQueue(
                prompts: prompts,
                paused: wire.paused,
                updatedAtMs: max(0, wire.updatedAtMs)
            )
        }
        return result
    }

    func syncQueue(chatID: String, queue: QueuedPromptStore.TaskQueue) async throws {
        try await syncQueue(chatID: chatID, queue: queue, clientID: nil)
    }

    func syncQueue(chatID: String, queue: QueuedPromptStore.TaskQueue, clientID: String?) async throws {
        guard let uuid = UUID(uuidString: chatID) else { return }
        let cookie = try await requireCookie()
        var hasUncertain = false
        let queue = queue.forWorkspaceSync
        let wireItems: [WireItem] = queue.prompts.map { item in
            switch item.status {
            case .sending:
                hasUncertain = true
                return WireItem(
                    id: item.id,
                    text: item.text,
                    status: "failed",
                    error: QueuedPromptStore.interruptedSendError,
                    deliveryUncertain: true,
                    model: item.model
                )
            case .editing:
                let failed = item.error != nil
                if failed { hasUncertain = true }
                return WireItem(
                    id: item.id,
                    text: item.text,
                    status: failed ? "failed" : "queued",
                    error: item.error,
                    deliveryUncertain: failed ? (item.deliveryUncertain ?? true) : false,
                    model: item.model
                )
            case .failed:
                hasUncertain = true
                return WireItem(
                    id: item.id,
                    text: item.text,
                    status: "failed",
                    error: item.error,
                    deliveryUncertain: item.deliveryUncertain ?? true,
                    model: item.model
                )
            case .queued:
                return WireItem(
                    id: item.id,
                    text: item.text,
                    status: "queued",
                    error: nil,
                    deliveryUncertain: false,
                    model: item.model
                )
            }
        }
        let body = WireQueue(
            paused: !wireItems.isEmpty && (queue.paused || hasUncertain),
            updatedAtMs: max(0, queue.updatedAtMs),
            items: wireItems
        )
        var request = URLRequest(url: origin.appending(path: "api/chats/\(uuid.uuidString.lowercased())/queue"))
        request.httpMethod = "POST"
        request.setValue(cookie, forHTTPHeaderField: "Cookie")
        request.setValue(originHeader(), forHTTPHeaderField: "Origin")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        if let clientID, !clientID.isEmpty {
            request.setValue(clientID, forHTTPHeaderField: "X-Kolmogor-Client-ID")
        }
        request.httpBody = try JSONEncoder().encode(body)

        let (_, response): (Data, URLResponse)
        do {
            (_, response) = try await activeSession().data(for: request)
        } catch is CancellationError {
            throw CancellationError()
        } catch let error as URLError where error.code == .cancelled {
            throw CancellationError()
        } catch {
            throw WorkspaceQueueSyncError.unreachable
        }
        guard let http = response as? HTTPURLResponse else { throw WorkspaceQueueSyncError.unreachable }
        if http.statusCode == 401 { throw WorkspaceQueueSyncError.sessionExpired }
        guard http.statusCode == 200 else { throw WorkspaceQueueSyncError.invalidResponse }
    }
}
