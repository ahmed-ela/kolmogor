import Foundation

protocol VoiceStreamingSession: Sendable {
    func sendPCM16(_ data: Data)
    func finish() async throws -> VoiceTranscriptionResult
    func cancel()
}

protocol VoiceStreamingTransport: Sendable {
    func openSession(
        onPartial: @escaping @Sendable (String) -> Void
    ) async throws -> any VoiceStreamingSession
}

/// Real-time authenticated WebSocket client for `/api/dictation/stream` backed by
/// NVIDIA Nemotron Speech Streaming 0.6B on `t5810-u01`.
final class HostedVoiceStreamingTransport: VoiceStreamingTransport, @unchecked Sendable {
    private final class NoRedirects: NSObject, URLSessionTaskDelegate {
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
    private let finishTimeout: Duration
    private let sessionLock = NSLock()
    private var _session: URLSession?

    init(
        origin: URL = WorkspaceAccountWindow.defaultOrigin,
        finishTimeout: Duration = .seconds(6),
        cookieProvider: @escaping @Sendable () async -> String? = {
            await WorkspaceAccountWindow.sessionCookieHeader()
        }
    ) {
        self.origin = origin
        self.finishTimeout = finishTimeout
        self.cookieProvider = cookieProvider
    }

    deinit {
        sessionLock.withLock { _session }?.invalidateAndCancel()
    }

    private func activeSession() -> URLSession {
        sessionLock.withLock {
            if let _session { return _session }
            let config = URLSessionConfiguration.ephemeral
            config.httpCookieAcceptPolicy = .never
            config.httpShouldSetCookies = false
            config.timeoutIntervalForRequest = 15
            config.timeoutIntervalForResource = 360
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

    private func streamURL() -> URL? {
        guard var components = URLComponents(url: origin.appending(path: "api/dictation/stream"), resolvingAgainstBaseURL: false) else {
            return nil
        }
        switch components.scheme?.lowercased() {
        case "https":
            components.scheme = "wss"
        case "http":
            components.scheme = "ws"
        default:
            return nil
        }
        return components.url
    }

    func openSession(
        onPartial: @escaping @Sendable (String) -> Void
    ) async throws -> any VoiceStreamingSession {
        guard let cookie = await cookieProvider(), !cookie.isEmpty else {
            throw VoiceTranscriptionError.signedOut
        }
        guard let url = streamURL() else {
            throw VoiceTranscriptionError.unavailable("Invalid dictation stream URL.")
        }

        var request = URLRequest(url: url)
        request.setValue(cookie, forHTTPHeaderField: "Cookie")
        request.setValue(originHeader(), forHTTPHeaderField: "Origin")
        let wsTask = activeSession().webSocketTask(with: request)
        wsTask.maximumMessageSize = 256 * 1024
        wsTask.resume()

        return LiveVoiceStreamingSession(
            webSocketTask: wsTask,
            finishTimeout: finishTimeout,
            onPartial: onPartial
        )
    }
}

private final class LiveVoiceStreamingSession: VoiceStreamingSession, @unchecked Sendable {
    private enum OutboundItem: Sendable {
        case pcm(Data)
        case finish
    }

    private struct WireEvent: Decodable {
        let type: String
        let text: String?
        let durationMs: Int?
        let inferenceMs: Int?
        let error: String?
    }

    /// Single-shot thread-safe promise for the final streaming result or failure.
    private final class FinalResultBox: @unchecked Sendable {
        private let lock = NSLock()
        private var outcome: Result<VoiceTranscriptionResult, Error>?
        private var waiters: [CheckedContinuation<VoiceTranscriptionResult, Error>] = []

        func resolve(_ result: Result<VoiceTranscriptionResult, Error>) {
            let pending: [CheckedContinuation<VoiceTranscriptionResult, Error>] = lock.withLock {
                guard outcome == nil else { return [] }
                outcome = result
                let copy = waiters
                waiters.removeAll()
                return copy
            }
            for waiter in pending {
                waiter.resume(with: result)
            }
        }

        func wait() async throws -> VoiceTranscriptionResult {
            try await withCheckedThrowingContinuation { continuation in
                let existing: Result<VoiceTranscriptionResult, Error>? = lock.withLock {
                    if let outcome { return outcome }
                    waiters.append(continuation)
                    return nil
                }
                if let existing {
                    continuation.resume(with: existing)
                }
            }
        }
    }

    private static let maxQueuedChunks = 256

    private let webSocketTask: URLSessionWebSocketTask
    private let finishTimeout: Duration
    private let resultBox = FinalResultBox()
    private let outboundContinuation: AsyncStream<OutboundItem>.Continuation
    private let stateLock = NSLock()
    private var closed = false
    private var queuedChunks = 0
    private var senderTask: Task<Void, Never>?
    private var receiverTask: Task<Void, Never>?

    init(
        webSocketTask: URLSessionWebSocketTask,
        finishTimeout: Duration,
        onPartial: @escaping @Sendable (String) -> Void
    ) {
        self.webSocketTask = webSocketTask
        self.finishTimeout = finishTimeout

        let (stream, continuation) = AsyncStream<OutboundItem>.makeStream()
        self.outboundContinuation = continuation

        let box = self.resultBox
        let lock = self.stateLock
        let ws = self.webSocketTask

        let sender = Task { [weak self] in
            for await item in stream {
                guard !Task.isCancelled else { break }
                do {
                    switch item {
                    case .pcm(let data):
                        lock.withLock {
                            if let self {
                                self.queuedChunks = max(0, self.queuedChunks - 1)
                            }
                        }
                        try await ws.send(.data(data))
                    case .finish:
                        try await ws.send(.string(#"{"type":"finish"}"#))
                        return
                    }
                } catch {
                    box.resolve(.failure(VoiceTranscriptionError.unavailable("Streaming dictation upload interrupted.")))
                    return
                }
            }
        }

        let receiver = Task {
            while !Task.isCancelled {
                do {
                    let message = try await ws.receive()
                    let payloadData: Data
                    switch message {
                    case .string(let text):
                        payloadData = Data(text.utf8)
                    case .data(let data):
                        payloadData = data
                    @unknown default:
                        continue
                    }
                    guard let event = try? JSONDecoder().decode(WireEvent.self, from: payloadData) else {
                        continue
                    }
                    switch event.type {
                    case "partial":
                        let trimmed = (event.text ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                        if !trimmed.isEmpty {
                            onPartial(trimmed)
                        }
                    case "final":
                        let trimmed = (event.text ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                        box.resolve(.success(VoiceTranscriptionResult(
                            text: trimmed,
                            source: .server,
                            durationMs: event.durationMs ?? 0,
                            inferenceMs: event.inferenceMs ?? 0
                        )))
                        return
                    case "error":
                        box.resolve(.failure(VoiceTranscriptionError.unavailable(
                            event.error ?? "Streaming dictation failed."
                        )))
                        return
                    default:
                        break
                    }
                } catch {
                    box.resolve(.failure(VoiceTranscriptionError.unavailable("Streaming dictation disconnected.")))
                    return
                }
            }
        }

        stateLock.withLock {
            self.senderTask = sender
            self.receiverTask = receiver
        }
    }

    func sendPCM16(_ data: Data) {
        guard !data.isEmpty else { return }
        let shouldYield: Bool = stateLock.withLock {
            guard !closed, queuedChunks < Self.maxQueuedChunks else { return false }
            queuedChunks += 1
            return true
        }
        if shouldYield {
            outboundContinuation.yield(.pcm(data))
        }
    }

    func finish() async throws -> VoiceTranscriptionResult {
        let alreadyClosed: Bool = stateLock.withLock {
            if closed { return true }
            closed = true
            return false
        }
        if !alreadyClosed {
            outboundContinuation.yield(.finish)
            outboundContinuation.finish()
        }

        let box = resultBox
        let timeout = finishTimeout
        let timeoutTask = Task {
            try? await Task.sleep(for: timeout)
            box.resolve(.failure(VoiceTranscriptionError.unavailable("Streaming dictation timed out.")))
        }
        defer {
            timeoutTask.cancel()
            teardownTasks(closeSocket: true)
        }
        return try await withTaskCancellationHandler {
            try await box.wait()
        } onCancel: {
            box.resolve(.failure(CancellationError()))
        }
    }

    func cancel() {
        let shouldClose: Bool = stateLock.withLock {
            if closed { return false }
            closed = true
            return true
        }
        if shouldClose {
            outboundContinuation.finish()
        }
        resultBox.resolve(.failure(CancellationError()))
        teardownTasks(closeSocket: true)
    }

    private func teardownTasks(closeSocket: Bool) {
        let (sender, receiver) = stateLock.withLock { () -> (Task<Void, Never>?, Task<Void, Never>?) in
            let pair = (senderTask, receiverTask)
            senderTask = nil
            receiverTask = nil
            return pair
        }
        sender?.cancel()
        receiver?.cancel()
        if closeSocket {
            webSocketTask.cancel(with: .normalClosure, reason: nil)
        }
    }
}
