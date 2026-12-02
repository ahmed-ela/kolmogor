import Foundation
import CoreFoundation

/// One budget per admitted inference, shared with its optional correction. Only
/// complete data events on its successful upstream SSE stream can renew it.
final class APIInferenceDeadline: @unchecked Sendable {
    static let defaultInterval: Duration = .seconds(300)
    private let interval: Duration
    private let lock = NSLock()
    private var end: ContinuousClock.Instant

    init(interval: Duration) {
        self.interval = interval
        end = .now + interval
    }

    private var liveEnd: ContinuousClock.Instant? {
        lock.withLock { ContinuousClock.now < end ? end : nil }
    }

    var expired: Bool { liveEnd == nil }

    func receivedEvent() throws {
        try lock.withLock {
            let now = ContinuousClock.now
            guard now < end else { throw APIProviderHTTPClient.Failure.timeout }
            end = now + interval
        }
    }

    func waitForExpiry() async throws {
        while let next = liveEnd { try await ContinuousClock().sleep(until: next) }
    }
}

/// Credentials enter only this native HTTP boundary. Redirects, cookies,
/// credential storage and application-level retries are deliberately disabled.
final class APIProviderHTTPClient: @unchecked Sendable {
    enum Failure: String, Error, LocalizedError, Sendable {
        case invalidEndpoint, missingCredential, unauthorized, rateLimited, providerBusy, timeout, modelNotFound, contextLimit, invalidRequest
        case redirectRejected, unavailable, invalidResponse, responseTooLarge, cancelled
        case billingRequired, serverError, offline, dnsFailure, cannotConnect, connectionLost, tlsFailure
        case invalidMessages, invalidTools, invalidToolChoice, invalidParallelToolCalls, invalidReasoningEffort, invalidClearThinking
        case invalidMaxCompletionTokens, invalidStreamOptions, invalidStream, invalidChoiceCount, invalidResponseFormat, invalidModel, invalidTemperature, invalidTopP
        var errorDescription: String? {
            if let parameter = rejectedParameter {
                return "The API provider rejected the \(parameter) parameter. No request was replayed."
            }
            return switch self {
            case .modelNotFound: "The API provider does not offer the selected model. Refresh its model list."
            case .contextLimit: "The API request exceeds this model's context limit."
            case .invalidRequest: "The API provider rejected the request format. No request was replayed."
            case .invalidEndpoint: "The API endpoint must use HTTPS, or HTTP on a literal loopback address."
            case .missingCredential: "Save an API key for this provider in Settings."
            case .unauthorized: "The API provider rejected its credentials. Check the key in Settings."
            case .rateLimited: "The API provider rate limit was reached. No request was replayed."
            case .providerBusy: "The API provider is busy because of high traffic. Try again shortly. No request was replayed."
            case .timeout: "The API provider request timed out. No request was replayed."
            case .billingRequired: "The API provider returned HTTP 402 (account or billing required). No request was replayed."
            case .serverError: "The API provider returned a server error (HTTP 5xx). No request was replayed."
            case .offline: "The API request reported no internet connection. No request was replayed."
            case .dnsFailure: "The API request could not resolve its host. No request was replayed."
            case .cannotConnect: "The API request could not connect to its host. No request was replayed."
            case .connectionLost: "The API request's network connection was lost. No request was replayed."
            case .tlsFailure: "The API request failed TLS or certificate validation. No request was replayed."
            case .redirectRejected: "The API provider redirected its request. Credentials were not forwarded."
            case .unavailable: "The API provider request failed. No request was replayed."
            case .invalidResponse: "The API provider returned an invalid response."
            case .responseTooLarge: "The API provider response exceeded the local size limit."
            case .cancelled: "The API provider request was cancelled."
            default: "The API provider rejected the request format. No request was replayed."
            }
        }

        /// Only constants from the request contract reach error/UI projection.
        var rejectedParameter: String? {
            switch self {
            case .invalidMessages: "messages"
            case .invalidTools: "tools"
            case .invalidToolChoice: "tool_choice"
            case .invalidParallelToolCalls: "parallel_tool_calls"
            case .invalidReasoningEffort: "reasoning_effort"
            case .invalidClearThinking: "clear_thinking"
            case .invalidMaxCompletionTokens: "max_completion_tokens"
            case .invalidStreamOptions: "stream_options"
            case .invalidStream: "stream"
            case .invalidChoiceCount: "n"
            case .invalidResponseFormat: "response_format"
            case .invalidModel: "model"
            case .invalidTemperature: "temperature"
            case .invalidTopP: "top_p"
            default: nil
            }
        }
    }

    struct Result: Sendable {
        let body: Data
        let contentType: String
        let requestProjection: SuccessfulRequestProjection?
        init(body: Data, contentType: String, requestProjection: SuccessfulRequestProjection? = nil) {
            self.body = body; self.contentType = contentType; self.requestProjection = requestProjection
        }
    }

    /// Ephemeral expected values from native admission, never encoded or logged.
    /// Created only for an explicitly armed ordinary request. The HTTP boundary
    /// compares these with URLRequest.httpBody, not with a reconstructed request.
    struct RequestProjectionExpectation: Sendable {
        let wireAPI: APIProviderDefinition.WireAPI
        let supported: Bool
        private let expectedHostRole: String
        private let host: Data?
        private let userInputs: [Data]
        let userInputRevision: Int?
        let checkpointRevision: Int?

        init(provider: APIProviderDefinition, modelID: String, hostMessage: String?, userInputs: [String],
             userInputRevision: Int?, checkpointRevision: Int?) {
            wireAPI = provider.wireAPI
            supported = !(provider.wireAPI == .chatCompletions && provider.isCerebrasInference && modelID == "qwen-3.8-27b")
            expectedHostRole = provider.wireAPI == .chatCompletions ? provider.chatCompletionsInstructionRole.rawValue : "developer"
            host = hostMessage.map { Data($0.utf8) }; self.userInputs = userInputs.map { Data($0.utf8) }
            self.userInputRevision = userInputRevision; self.checkpointRevision = checkpointRevision
        }

        func inspect(_ bytes: Data?) -> RequestProjectionDiagnostic {
            let boundedBytes = min(bytes?.count ?? 0, 2_000_001)
            let object = bytes.flatMap { data -> [String: Any]? in
                guard data.count <= 2_000_000 else { return nil }
                return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
            }
            let messages = object?[wireAPI == .chatCompletions ? "messages" : "input"] as? [[String: Any]]
            func text(_ message: [String: Any]) -> Data? {
                if let value = message["content"] as? String { return Data(value.utf8) }
                guard let parts = message["content"] as? [[String: Any]], parts.count == 1,
                      let part = parts.first, ["text", "input_text"].contains(part["type"] as? String ?? ""),
                      let value = part["text"] as? String else { return nil }
                return Data(value.utf8)
            }
            var hostExact: Bool?, hostRole: Bool?, hostRoleMatches: Bool?, usersExact: Bool?, userRoles: Bool?
            if supported, let messages {
                let hostIndex = messages.count - userInputs.count - 1
                hostExact = host != nil && hostIndex >= 0 && text(messages[hostIndex]) == host
                hostRole = hostIndex >= 0 && messages[hostIndex]["role"] as? String == "developer"
                hostRoleMatches = hostIndex >= 0 && messages[hostIndex]["role"] as? String == expectedHostRole
                let tail = Array(messages.suffix(userInputs.count))
                usersExact = tail.count == userInputs.count && zip(tail, userInputs).allSatisfy { text($0.0) == $0.1 }
                userRoles = tail.count == userInputs.count && tail.allSatisfy { $0["role"] as? String == "user" }
            }
            return .init(format: wireAPI == .chatCompletions ? .chatCompletions : .responses,
                supported: supported, bodyBytes: boundedBytes, messageCount: messages?.count,
                toolCount: (object?["tools"] as? [Any])?.count ?? (object == nil ? nil : 0),
                userInputRevision: userInputRevision, checkpointRevision: checkpointRevision,
                hostExpected: host != nil, activeInputCount: userInputs.count,
                hostBytesAtExpectedPosition: hostExact, hostRoleIsDeveloper: hostRole,
                expectedHostRole: expectedHostRole, hostRoleMatchesExpected: hostRoleMatches,
                activeInputBytesAtTail: usersExact, activeInputRolesAreUser: userRoles)
        }
    }

    struct RequestProjectionDiagnostic: Codable, Sendable {
        enum Format: String, Codable, Sendable { case chatCompletions = "chat_completions", responses }
        let format: Format
        let supported: Bool
        let bodyBytes: Int
        let messageCount: Int?
        let toolCount: Int?
        let userInputRevision: Int?
        let checkpointRevision: Int?
        let hostExpected: Bool
        let activeInputCount: Int
        let hostBytesAtExpectedPosition: Bool?
        let hostRoleIsDeveloper: Bool?
        let expectedHostRole: String
        let hostRoleMatchesExpected: Bool?
        let activeInputBytesAtTail: Bool?
        let activeInputRolesAreUser: Bool?
    }
    struct SuccessfulRequestProjection: Codable, Sendable {
        let httpStatus: Int
        let request: RequestProjectionDiagnostic
    }
    struct RejectionDiagnostic: Codable, Sendable {
        let httpStatus: Int
        let modelID: String?
        let envelope: String
        let error: Fields?
        let details: [Fields]
        let requestSummary: RequestSummary?
        struct Fields: Codable, Sendable { let message: String?; let type: String?; let code: String?; let param: String? }
        struct RequestSummary: Codable, Sendable {
            struct Options: Codable, Sendable {
                let n: Int?, stream: Bool?, reasoningEffort: String?, maxCompletionTokens: Int?, parallelToolCalls: Bool?, clearThinking: Bool?
            }
            let options: Options
            let messageRoleCounts: [String: Int]
            let emptyContentCount: Int
            let totalTextUTF8Bytes: Int
            let toolCount: Int
            let schemaKeywordCounts: [String: Int]
            let schemaAnalysisComplete: Bool
        }
    }
    private final class NoRedirects: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
        func urlSession(_ session: URLSession, task: URLSessionTask,
                        willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
                        completionHandler: @escaping (URLRequest?) -> Void) { completionHandler(nil) }
    }
    private let session: URLSession
    private let streamSession: URLSession
    private let delegate = NoRedirects()
    static let maximumResponseBytes = 8 * 1_024 * 1_024

    init(configuration: URLSessionConfiguration = .ephemeral) {
        configuration.httpCookieStorage = nil
        configuration.httpShouldSetCookies = false
        configuration.urlCredentialStorage = nil
        configuration.urlCache = nil
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        // URLSession snapshots the configuration. For an SSE request, retain
        // Foundation's resource ceiling rather than imposing a five-minute
        // download limit; the inference watchdog measures time between events.
        configuration.timeoutIntervalForRequest = 300
        streamSession = URLSession(configuration: configuration, delegate: delegate, delegateQueue: nil)
        configuration.timeoutIntervalForRequest = 120
        configuration.timeoutIntervalForResource = 300
        session = URLSession(configuration: configuration, delegate: delegate, delegateQueue: nil)
    }

    deinit { session.invalidateAndCancel(); streamSession.invalidateAndCancel() }

    static func endpoint(_ base: URL, path: String) throws -> URL {
        guard var c = URLComponents(url: base, resolvingAgainstBaseURL: false),
              let host = c.host?.lowercased(), !host.isEmpty,
              c.user == nil, c.password == nil, c.query == nil, c.fragment == nil,
              c.scheme == "https" || c.scheme == "http" && ["127.0.0.1", "localhost", "[::1]", "::1"].contains(host),
              c.percentEncodedPath.range(of: #"(?i)%2f|%5c|%2e"#, options: .regularExpression) == nil,
              !c.path.split(separator: "/").contains(".."), !c.path.contains("\\"),
              ["models", "chat/completions", "responses"].contains(path) else { throw Failure.invalidEndpoint }
        c.path = c.path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        c.path = "/" + (c.path.isEmpty ? "" : c.path + "/") + path
        guard let url = c.url else { throw Failure.invalidEndpoint }
        return url
    }

    func request(provider: APIProviderDefinition, key: String, path: String, body: Data?, modelID: String? = nil,
                 onRejection: (@Sendable (RejectionDiagnostic) -> Void)? = nil,
                 projectionExpectation: RequestProjectionExpectation? = nil,
                 streamDeadline: APIInferenceDeadline? = nil) async throws -> Result {
        let url = try Self.endpoint(provider.baseURL, path: path)
        guard !key.isEmpty, key.utf8.count <= 16_384,
              !key.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) else { throw Failure.missingCredential }
        var request = URLRequest(url: url)
        request.httpMethod = body == nil ? "GET" : "POST"
        request.httpBody = body
        request.setValue("Bearer " + key, forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json, text/event-stream", forHTTPHeaderField: "Accept")
        do {
            try Task.checkCancellation()
            let projection = projectionExpectation?.inspect(request.httpBody)
            let (bytes, response) = try await (streamDeadline == nil ? session : streamSession).bytes(for: request)
            defer { bytes.task.cancel() }
            guard let http = response as? HTTPURLResponse, http.url == url else { throw Failure.invalidResponse }
            switch http.statusCode {
            case 200...299: break
            case 300...399: throw Failure.redirectRejected
            case 401, 403: throw Failure.unauthorized
            case 402: throw Failure.billingRequired
            case 429: break
            case 404: throw Failure.modelNotFound
            case 400, 413, 422: break
            case 500...599: throw Failure.serverError
            default: throw Failure.unavailable
            }
            if http.statusCode == 429, http.expectedContentLength > 16_384 { throw Failure.rateLimited }
            guard http.expectedContentLength <= Int64(Self.maximumResponseBytes) else { throw Failure.responseTooLarge }
            var data = Data()
            let maximum = http.statusCode >= 400 ? 16_384 : Self.maximumResponseBytes
            let events = (200...299).contains(http.statusCode) && http.mimeType?.lowercased() == "text/event-stream" ? streamDeadline : nil
            try await withTaskCancellationHandler {
                var lineStart = 0, eventHasData = false
                for try await byte in bytes {
                    guard data.count < maximum else {
                        if http.statusCode == 429 { throw Failure.rateLimited }
                        throw Failure.responseTooLarge
                    }
                    data.append(byte)
                    // Count an SSE dispatch boundary, not a TCP fragment or a
                    // keepalive comment. Preserve the bytes for normal decoding.
                    if let events, byte == 10 {
                        var end = data.endIndex - 1
                        if end > lineStart, data[end - 1] == 13 { end -= 1 }
                        if lineStart == end {
                            if eventHasData { try events.receivedEvent() }
                            eventHasData = false
                        } else if data[lineStart..<end].starts(with: "data:".utf8),
                                  data[(lineStart + 5)..<end].contains(where: { $0 != 32 && $0 != 9 }) {
                            eventHasData = true
                        }
                        lineStart = data.endIndex
                    }
                }
            } onCancel: { bytes.task.cancel() }
            try Task.checkCancellation()
            if http.statusCode >= 400 {
                if let onRejection { onRejection(Self.rejectionDiagnostic(status: http.statusCode, body: data, modelID: modelID, key: key, requestBody: body)) }
                if http.statusCode == 429 { throw Self.rateLimitFailure(body: data) }
                throw Self.rejectedRequest(status: http.statusCode, body: data)
            }
            return Result(body: data, contentType: http.value(forHTTPHeaderField: "Content-Type")?.lowercased() ?? "",
                requestProjection: projection.map { .init(httpStatus: http.statusCode, request: $0) })
        } catch let error as Failure { throw error }
        catch is CancellationError { throw Failure.cancelled }
        catch let error as URLError {
            switch error.code {
            case .timedOut: throw Failure.timeout
            case .cancelled: throw Failure.cancelled
            case .notConnectedToInternet: throw Failure.offline
            case .cannotFindHost, .dnsLookupFailed: throw Failure.dnsFailure
            case .cannotConnectToHost: throw Failure.cannotConnect
            case .networkConnectionLost: throw Failure.connectionLost
            case .secureConnectionFailed, .serverCertificateHasBadDate, .serverCertificateUntrusted,
                 .serverCertificateHasUnknownRoot, .serverCertificateNotYetValid,
                 .clientCertificateRejected, .clientCertificateRequired: throw Failure.tlsFailure
            default: throw Failure.unavailable
            }
        } catch { throw Failure.unavailable }
    }

    /// Capacity and account throttling both use HTTP 429. Keep the cause finite;
    /// arbitrary vendor text never enters the normal error or model transcript.
    static func rateLimitFailure(body: Data) -> Failure {
        guard body.count <= 16_384,
              let object = ((try? JSONSerialization.jsonObject(with: body)) as? [String: Any])
                ?? singleErrorSSEObject(body) else { return .rateLimited }
        let value = object["error"] ?? object
        let fields = value as? [String: Any]
        for key in ["code", "type"] {
            if let code = fields?[key] as? String,
               ["overloaded", "overloaded_error", "server_overloaded", "model_overloaded", "capacity_exceeded"].contains(code) {
                return .providerBusy
            }
        }
        let message = (fields?["message"] as? String) ?? (value as? String)
        if message == "We're experiencing high traffic right now! Please try again soon." { return .providerBusy }
        return .rateLimited
    }

    /// Classify bounded, untrusted validation errors without retaining their text,
    /// values, paths, credentials, or request data. Unknown formats stay generic.
    static func rejectedRequest(status: Int, body: Data) -> Failure {
        if status == 413 { return .contextLimit }
        guard [400, 422].contains(status), body.count <= 16_384 else { return .invalidRequest }
        let sse = singleErrorSSEObject(body)
        guard let object = ((try? JSONSerialization.jsonObject(with: body)) as? [String: Any]) ?? sse else { return .invalidRequest }
        let envelope = object["error"] ?? object
        let error: [String: Any]
        if let fields = envelope as? [String: Any] { error = fields }
        else if let message = envelope as? String { error = ["message": message] }
        else { return .invalidRequest }
        // This exact role validation is observed on Alibaba Chat Completions.
        // A prose mention, different code/type, conflicting param or duplicate
        // JSON key must not turn arbitrary vendor text into a parameter finding.
        if Set(error.keys) == ["code", "param", "message", "type"],
           error["code"] as? String == "invalid_parameter_error",
           error["type"] as? String == "invalid_request_error", error["param"] is NSNull,
           error["message"] as? String == "developer is not one of ['system', 'assistant', 'user', 'tool', 'function']",
           sse != nil || APIModelCorrectionJSON.isUnambiguous(body) { return .invalidMessages }
        let codes = [error["code"] as? String, error["type"] as? String].compactMap { $0 }.filter { $0.utf8.count <= 128 }
        if codes.contains(where: { ["context_length_exceeded", "context_window_exceeded", "context_limit_exceeded", "max_tokens_exceeded"].contains($0) }) { return .contextLimit }
        let parameters: [(String, Failure)] = [
            ("messages", .invalidMessages), ("tools", .invalidTools), ("tool_choice", .invalidToolChoice),
            ("parallel_tool_calls", .invalidParallelToolCalls), ("reasoning_effort", .invalidReasoningEffort),
            ("clear_thinking", .invalidClearThinking), ("max_completion_tokens", .invalidMaxCompletionTokens),
            ("max_tokens", .invalidMaxCompletionTokens), ("stream_options", .invalidStreamOptions),
            ("stream", .invalidStream), ("n", .invalidChoiceCount), ("response_format", .invalidResponseFormat),
            ("model", .invalidModel), ("temperature", .invalidTemperature), ("top_p", .invalidTopP)
        ]
        if let parameter = error["param"] as? String, parameter.utf8.count <= 256,
           parameter.range(of: #"^[a-z_]+(?:(?:\.[A-Za-z_][A-Za-z_0-9]*|\.[0-9]+|\[[0-9]+\]))*$"#, options: .regularExpression) != nil {
            let root = parameter.prefix { $0 != "." && $0 != "[" }
            if let match = parameters.first(where: { $0.0 == root }) { return match.1 }
        }
        for (parameter, failure) in parameters {
            if codes.contains(where: { ["invalid_" + parameter, "unsupported_" + parameter, parameter + "_invalid", parameter + "_not_supported"].contains($0) }) { return failure }
        }
        guard let message = error["message"] as? String, message.utf8.count <= 4_096 else { return .invalidRequest }
        let prefix = message.lowercased()
        for (parameter, failure) in parameters {
            let quoted = ["'" + parameter + "'", "\"" + parameter + "\"", "`" + parameter + "`"]
            var beginnings: [String] = []
            for name in quoted {
                beginnings.append("invalid value for \(name):")
                beginnings.append("invalid parameter: \(name)")
                beginnings.append("unsupported parameter: \(name)")
                beginnings.append("unknown parameter: \(name)")
                beginnings.append("unrecognized request argument supplied: \(name)")
            }
            beginnings += ["invalid \(parameter):", "unsupported \(parameter):", "\(parameter) is not supported", "\(parameter) must be "]
            if beginnings.contains(where: prefix.hasPrefix) { return failure }
        }
        return .invalidRequest
    }

    /// HTTP errors sometimes use one SSE data frame instead of a JSON body.
    /// Accept only that bounded, complete error envelope, never stream fragments,
    /// comments, success frames, DONE, unknown fields or mixed/multiple events.
    /// This is used only by error classification/private diagnostics, not success
    /// decoding, and does not authorize another request.
    private static func singleErrorSSEObject(_ body: Data) -> [String: Any]? {
        guard body.count <= 16_384, let text = String(data: body, encoding: .utf8) else { return nil }
        let normalized = text.replacingOccurrences(of: "\r\n", with: "\n")
        guard !normalized.contains("\r") else { return nil }
        let lines = normalized.components(separatedBy: "\n")
        guard lines.count == 3, lines[1].isEmpty, lines[2].isEmpty,
              lines[0].hasPrefix("data:") else { return nil }
        var payload = lines[0].dropFirst(5)
        if payload.first == " " { payload = payload.dropFirst() }
        let bytes = Data(payload.utf8)
        guard APIModelCorrectionJSON.isUnambiguous(bytes),
              let object = (try? JSONSerialization.jsonObject(with: bytes)) as? [String: Any],
              Set(object.keys) == ["error"] || Set(object.keys) == ["error", "id"],
              let error = object["error"] as? [String: Any],
              Set(error.keys) == ["code", "param", "message", "type"],
              let message = error["message"] as? String, !message.isEmpty, message.utf8.count <= 4_096,
              let code = error["code"] as? String, !code.isEmpty, code.utf8.count <= 128,
              let type = error["type"] as? String, !type.isEmpty, type.utf8.count <= 128 else { return nil }
        if !(error["param"] is NSNull) {
            guard let param = error["param"] as? String, param.utf8.count <= 256 else { return nil }
        }
        if let id = object["id"] {
            guard let id = id as? String, !id.isEmpty, id.utf8.count <= 256,
                  !id.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) else { return nil }
        }
        return object
    }

    /// Created only for an explicitly armed request. Never copies arbitrary response
    /// objects: validation input/ctx, headers, and request content have no output path.
    static func rejectionDiagnostic(status: Int, body: Data, modelID: String?, key: String, requestBody: Data? = nil) -> RejectionDiagnostic {
        func clean(_ value: Any?) -> String? {
            guard var text = value as? String else { return nil }
            if !key.isEmpty { text = text.replacingOccurrences(of: key, with: "[REDACTED]") }
            for pattern in [#"(?im)authorization\s*[:=]\s*[^\r\n]*"#, #"(?i)bearer\s+[^\s\"'<>]+"#, #"(?i)csk-[A-Za-z0-9._~+/=-]+"#] {
                text = text.replacingOccurrences(of: pattern, with: "[REDACTED]", options: .regularExpression)
            }
            var bounded = "", count = 0
            for scalar in text.unicodeScalars {
                let next = String(scalar)
                guard count + next.utf8.count <= 2_048 else { break }
                bounded += next; count += next.utf8.count
            }
            return bounded
        }
        func fields(_ object: [String: Any]) -> RejectionDiagnostic.Fields {
            .init(message: clean(object["message"] ?? object["msg"]), type: clean(object["type"]), code: clean(object["code"]), param: clean(object["param"]))
        }
        var shape = "non_json", projected: RejectionDiagnostic.Fields?, details: [RejectionDiagnostic.Fields] = []
        let sse = status >= 400 ? singleErrorSSEObject(body) : nil
        if body.count > 16_384 { shape = "oversized" }
        else if let raw = (try? JSONSerialization.jsonObject(with: body, options: [.fragmentsAllowed])) ?? sse {
            var value: Any = raw
            if let object = raw as? [String: Any] {
                if let wrapped = object["error"] { value = wrapped; shape = sse == nil ? "wrapped" : "sse_wrapped" }
                else { shape = "bare" }
            } else { shape = "other_json" }
            if let object = value as? [String: Any] {
                shape += "_object"; projected = fields(object)
                let rawDetails: [[String: Any]]
                if let rows = object["detail"] as? [[String: Any]] { rawDetails = Array(rows.prefix(8)) }
                else if let row = object["detail"] as? [String: Any] { rawDetails = [row] }
                else { rawDetails = [] }
                details = rawDetails.map { row in
                    var selected = row
                    // Preserve only finite request-root location, never arbitrary JSON
                    // property names or user values embedded in validation locations.
                    if selected["param"] == nil, let location = row["loc"] as? [Any], location.count <= 8 {
                        let parts = location.compactMap { $0 as? String }
                        let roots = ["messages", "tools", "tool_choice", "parallel_tool_calls", "reasoning_effort", "clear_thinking", "max_completion_tokens", "max_tokens", "stream_options", "stream", "n", "response_format", "model", "temperature", "top_p"]
                        let candidate = parts.first == "body" ? parts.dropFirst().first : parts.first
                        if let candidate, roots.contains(candidate) { selected["param"] = candidate }
                    }
                    return fields(selected)
                }
                if projected?.message == nil, let text = object["detail"] as? String {
                    projected = .init(message: clean(text), type: projected?.type, code: projected?.code, param: projected?.param)
                }
            } else if let text = value as? String { shape += "_string"; projected = .init(message: clean(text), type: nil, code: nil, param: nil) }
        }
        let boundedModel = clean(modelID).map { String($0.prefix(256)) }
        let summary = requestSummary(requestBody)
        var result = RejectionDiagnostic(httpStatus: status, modelID: boundedModel, envelope: shape, error: projected, details: details, requestSummary: summary)
        // Keep the entire encoded diagnostic below 7 KiB, leaving room for the
        // private capture's native identity fields within its 8 KiB record limit.
        while ((try? JSONEncoder().encode(result).count) ?? Int.max) > 7_168 {
            if !details.isEmpty { details.removeLast() }
            else if let value = projected {
                func half(_ text: String?) -> String? { text.map { String($0.prefix($0.count / 2)) } }
                projected = .init(message: half(value.message), type: half(value.type), code: half(value.code), param: half(value.param))
            } else { break }
            result = .init(httpStatus: status, modelID: boundedModel, envelope: shape, error: projected, details: details, requestSummary: summary)
        }
        return result
    }

    private static func requestSummary(_ data: Data?) -> RejectionDiagnostic.RequestSummary? {
        guard let data, data.count <= 2_000_000,
              let body = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return nil }
        func integer(_ key: String) -> Int? {
            guard let value = body[key] as? NSNumber, CFGetTypeID(value) != CFBooleanGetTypeID(),
                  value.doubleValue.isFinite, value.doubleValue.rounded() == value.doubleValue,
                  (0...10_000_000).contains(value.doubleValue) else { return nil }; return value.intValue
        }
        func boolean(_ key: String) -> Bool? {
            guard let value = body[key] as? NSNumber, CFGetTypeID(value) == CFBooleanGetTypeID() else { return nil }; return value.boolValue
        }
        let effort = body["reasoning_effort"] as? String
        let options = RejectionDiagnostic.RequestSummary.Options(n: integer("n"), stream: boolean("stream"),
            reasoningEffort: effort.flatMap { ["none", "low", "medium", "high", "xhigh", "minimal"].contains($0) ? $0 : nil },
            maxCompletionTokens: integer("max_completion_tokens"), parallelToolCalls: boolean("parallel_tool_calls"), clearThinking: boolean("clear_thinking"))
        var roles = ["system": 0, "developer": 0, "user": 0, "assistant": 0, "tool": 0, "unknown": 0], empty = 0, bytes = 0
        for message in body["messages"] as? [[String: Any]] ?? [] {
            let role = message["role"] as? String ?? "unknown"
            roles[roles[role] == nil ? "unknown" : role, default: 0] += 1
            if let text = message["content"] as? String { bytes += text.utf8.count; if text.isEmpty { empty += 1 } }
            else if let parts = message["content"] as? [[String: Any]] {
                var nonempty = false
                for part in parts {
                    if ["text", "input_text", "output_text"].contains(part["type"] as? String ?? ""), let text = part["text"] as? String {
                        bytes += text.utf8.count; nonempty = nonempty || !text.isEmpty
                    } else { nonempty = true }
                }
                if !nonempty { empty += 1 }
            } else if message["content"] == nil || message["content"] is NSNull { empty += 1 }
        }
        let tools = body["tools"] as? [[String: Any]] ?? []
        let keywords: Set<String> = ["type", "properties", "required", "additionalProperties", "items", "enum", "const", "anyOf", "oneOf", "allOf", "$ref", "$defs", "definitions", "pattern", "format", "minLength", "maxLength", "minimum", "maximum", "minItems", "maxItems", "description"]
        var counts: [String: Int] = [:], nodes = 0, complete = true
        func visit(_ schema: [String: Any], depth: Int) {
            guard depth <= 32, nodes < 4_096 else { complete = false; return }; nodes += 1
            for key in schema.keys where keywords.contains(key) { counts[key, default: 0] += 1 }
            for key in ["properties", "$defs", "definitions"] {
                for child in (schema[key] as? [String: Any] ?? [:]).values { if let object = child as? [String: Any] { visit(object, depth: depth + 1) } }
            }
            for key in ["items", "additionalProperties"] { if let child = schema[key] as? [String: Any] { visit(child, depth: depth + 1) } }
            for key in ["anyOf", "oneOf", "allOf"] { for child in schema[key] as? [[String: Any]] ?? [] { visit(child, depth: depth + 1) } }
        }
        for tool in tools { if let function = tool["function"] as? [String: Any], let schema = function["parameters"] as? [String: Any] { visit(schema, depth: 0) } }
        return .init(options: options, messageRoleCounts: roles, emptyContentCount: empty, totalTextUTF8Bytes: bytes,
                     toolCount: tools.count, schemaKeywordCounts: counts, schemaAnalysisComplete: complete)
    }

    func listModels(provider: APIProviderDefinition, key: String) async throws -> [APIModelDefinition] {
        let result = try await request(provider: provider, key: key, path: "models", body: nil)
        guard let object = try? JSONSerialization.jsonObject(with: result.body) as? [String: Any],
              let rows = object["data"] as? [[String: Any]], rows.count <= 2_048 else { throw Failure.invalidResponse }
        var ids = Set<String>(), models: [APIModelDefinition] = []
        for row in rows {
            guard let id = row["id"] as? String, !id.isEmpty, id.utf8.count <= 512,
                  id == id.trimmingCharacters(in: .whitespacesAndNewlines),
                  !id.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }),
                  ids.insert(id).inserted else { throw Failure.invalidResponse }
            let known = APIProviderCatalog.discoveredModel(id: id, provider: provider)
            let context = (row["context_length"] as? Int) ?? (row["context_window"] as? Int) ?? known.contextWindow
            guard (1...10_000_000).contains(context) else { throw Failure.invalidResponse }
            models.append(APIModelDefinition(id: id, name: known.name, contextWindow: context, supportsImages: known.supportsImages, supportsToolImages: known.supportsToolImages))
        }
        return models
    }
}
