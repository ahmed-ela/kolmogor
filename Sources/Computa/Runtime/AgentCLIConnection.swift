import Darwin
import Foundation

enum AgentCLIError: LocalizedError, Sendable {
    case installationRequired(String), signInRequired(String), unavailable(String), protocolError(String), cancelled
    var errorDescription: String? {
        switch self {
        case .installationRequired(let reason), .signInRequired(let reason), .unavailable(let reason), .protocolError(let reason): reason
        case .cancelled: "CLI task interrupted."
        }
    }
}

/// JSON-RPC rejected the method or arguments before dispatch. A transport
/// failure or an arbitrary internal server error cannot establish that.
struct AgentCLIInvalidRequest: LocalizedError, Sendable {
    let message: String
    var code: Int? = nil
    var errorDescription: String? { message }
}

/// One private stdio connection per task. Only its own process group is stopped.
actor AgentCLIConnection {
    typealias MessageHandler = @Sendable (Data) async -> Void
    private let reportInvalidRequests: Bool
    private let codexProtocol: Bool
    nonisolated var processIdentifier: pid_t { process.processIdentifier }
    private let process: OwnedChildProcess
    private let input: FileHandle
    private let output: FileHandle
    private let onClose: (@Sendable () -> Void)?
    private var handler: MessageHandler
    private var reader: Task<Void, Never>?
    private var sequence = 0
    private var stopped = false
    private var requests: [Int: CheckedContinuation<Data, Error>] = [:]
    var isStopped: Bool { stopped }

    func setHandler(_ handler: @escaping MessageHandler) {
        self.handler = handler
    }

    init(executable: URL, arguments: [String], directory: URL, environment: [String: String],
         codexProtocol: Bool = false, reportInvalidRequests: Bool = false, onClose: (@Sendable () -> Void)? = nil, handler: @escaping MessageHandler) throws {
        self.onClose = onClose
        self.codexProtocol = codexProtocol
        self.reportInvalidRequests = reportInvalidRequests
        let stdin = Pipe(), stdout = Pipe()
        guard fcntl(stdin.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1) == 0 else { throw POSIXError(.EIO) }
        process = try OwnedChildProcess(executableURL: executable, arguments: arguments,
            environment: environment, workingDirectory: directory,
            inputDescriptor: stdin.fileHandleForReading.fileDescriptor,
            outputDescriptor: stdout.fileHandleForWriting.fileDescriptor)
        self.input = stdin.fileHandleForWriting
        self.output = stdout.fileHandleForReading
        self.handler = handler
        try? stdin.fileHandleForReading.close()
        try? stdout.fileHandleForWriting.close()
    }

    private func startReading() {
        guard reader == nil else { return }
        reader = Task.detached { [weak self, output] in
            var buffer = Data()
            var bytes = [UInt8](repeating: 0, count: 64 * 1024)
            defer { try? output.close() }
            do {
                while true {
                    // An interactive agent waits for our next frame before writing more.
                    // A single pipe read returns the available bytes immediately.
                    let count = bytes.withUnsafeMutableBytes {
                        Darwin.read(output.fileDescriptor, $0.baseAddress, $0.count)
                    }
                    if count == 0 { break }
                    if count < 0 && errno == EINTR { continue }
                    guard count > 0 else { throw POSIXError(.EIO) }
                    let previousCount = buffer.count
                    buffer.append(contentsOf: bytes.prefix(count))
                    let totalCount = buffer.count
                    var scanOffset = previousCount
                    var lineStart = 0
                    var frames: [Data] = []
                    while scanOffset < totalCount {
                        let foundOffset: Int? = buffer.withUnsafeBytes { raw in
                            guard let base = raw.baseAddress else { return nil }
                            let remaining = totalCount - scanOffset
                            guard remaining > 0,
                                  let match = memchr(base.advanced(by: scanOffset), 0x0A, remaining)
                            else { return nil }
                            return base.distance(to: match)
                        }
                        guard let newlineOffset = foundOffset else { break }
                        guard newlineOffset - lineStart <= 8 * 1024 * 1024 else {
                            throw AgentCLIError.protocolError("CLI response exceeded its frame limit.")
                        }
                        let startIndex = buffer.index(buffer.startIndex, offsetBy: lineStart)
                        let endIndex = buffer.index(buffer.startIndex, offsetBy: newlineOffset)
                        let data = Data(buffer[startIndex..<endIndex])
                        if !data.isEmpty { frames.append(data) }
                        lineStart = newlineOffset + 1
                        scanOffset = lineStart
                    }
                    if lineStart >= totalCount {
                        buffer.removeAll(keepingCapacity: totalCount <= 256 * 1024)
                    } else if lineStart > 0 {
                        buffer.removeSubrange(..<buffer.index(buffer.startIndex, offsetBy: lineStart))
                    }
                    guard buffer.count <= 8 * 1024 * 1024 else { throw AgentCLIError.protocolError("CLI response exceeded its frame limit.") }
                    for frame in frames { try await self?.receive(frame) }
                }
                await self?.close(reason: .protocolError("The CLI closed its connection."))
            } catch { await self?.close(reason: .protocolError("The CLI returned an invalid response.")) }
        }
    }

    private func receive(_ data: Data) async throws {
        guard !stopped else { return }
        guard let envelope = SIMDJSONScanner.classifyRPCEnvelope(data) else {
            throw AgentCLIError.protocolError("Invalid CLI protocol message.")
        }
        guard envelope.isJSONRPC20 || (codexProtocol && !envelope.hasJSONRPC) else {
            throw AgentCLIError.protocolError("Invalid CLI protocol message.")
        }
        if envelope.hasMethod { await handler(data); return }
        guard let id = envelope.idInt, let waiting = requests.removeValue(forKey: id) else { return }
        if let errorRange = envelope.errorObjectRange,
           let error = try? JSONSerialization.jsonObject(with: Data(data[errorRange])) as? [String: Any] {
            let reason = error["message"] as? String ?? "CLI request failed."
            let detail = String(reason.prefix(1200))
            let code = error["code"] as? Int
            if reportInvalidRequests && (code == -32601 || code == -32602) {
                waiting.resume(throwing: AgentCLIInvalidRequest(message: detail, code: code))
            } else {
                waiting.resume(throwing: code == -32000 ? AgentCLIError.signInRequired(detail) : .protocolError(detail))
            }
        } else if let resultRange = envelope.resultObjectOrArrayRange {
            // Zero-copy slice of the validated result JSON object/array (no decode + re-encode).
            waiting.resume(returning: Data(data[resultRange]))
        } else { waiting.resume(throwing: AgentCLIError.protocolError("The CLI omitted its result.")) }
    }

    func send(_ data: Data) throws {
        guard !stopped else { throw AgentCLIError.cancelled }
        var framed = Data(capacity: data.count + 1)
        framed.append(data)
        framed.append(10)
        try input.write(contentsOf: framed)
    }

    func request(_ method: String, params: Data, timeout: Duration?) async throws -> Data {
        guard !stopped else { throw AgentCLIError.cancelled }
        startReading()
        sequence += 1
        let id = sequence
        let message = try SIMDJSONWriter.makeRPCRequestFrame(
            id: id,
            method: method,
            paramsJSON: params,
            includeJSONRPC: !codexProtocol
        )
        let timer: Task<Void, Never>?
        if let timeout {
            timer = Task {
                do { try await Task.sleep(for: timeout) } catch { return }
                guard self.requests[id] != nil else { return }
                await self.close(reason: .protocolError("The CLI timed out during " + method + "."))
            }
        } else {
            timer = nil
        }
        defer { timer?.cancel() }
        return try await withTaskCancellationHandler {
            try Task.checkCancellation()
            return try await withCheckedThrowingContinuation { continuation in
                do { try send(message); requests[id] = continuation }
                catch { continuation.resume(throwing: error) }
            }
        } onCancel: { Task { await self.close(reason: .cancelled) } }
    }

    @discardableResult
    func close(reason: AgentCLIError = .cancelled) async -> [String] {
        if !stopped {
            stopped = true
            onClose?()
            let waiting = requests
            requests.removeAll()
            for continuation in waiting.values { continuation.resume(throwing: reason) }
            try? input.close()
        }
        let report = await process.stop()
        return report.issues
    }
}
