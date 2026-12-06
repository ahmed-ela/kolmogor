import Foundation
import Network

/// Bounded, single-request HTTP/1.1 framing shared by Kolmogor's loopback services.
enum LoopbackHTTP {
    enum Failure: Error { case invalidRequest, disconnected }

    static func start(_ listener: NWListener, queue: DispatchQueue) async throws -> UInt16 {
        try await withCheckedThrowingContinuation { continuation in
            let once = LoopbackListenerReady(continuation)
            listener.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    if let port = listener.port { once.finish(.success(port.rawValue)) }
                    else { once.finish(.failure(Failure.disconnected)) }
                case .failed: once.finish(.failure(Failure.disconnected))
                case .cancelled: once.finish(.failure(CancellationError()))
                default: break
                }
            }
            listener.start(queue: queue)
        }
    }

    static func stop(_ listener: NWListener, queue: DispatchQueue) async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            let once = LoopbackListenerStopped(continuation)
            queue.async {
                switch listener.state {
                case .setup, .cancelled, .failed:
                    listener.cancel()
                    once.finish()
                default:
                    listener.stateUpdateHandler = { state in
                        switch state {
                        case .cancelled, .failed: once.finish()
                        default: break
                        }
                    }
                    listener.cancel()
                }
            }
        }
    }

    struct HTTPRequest: Sendable { let method: String; let path: String; let headers: [String: String]; let body: Data }
    static func parseRequest(_ data: Data) throws -> HTTPRequest? {
        guard data.count <= 2_097_152 else { throw Failure.invalidRequest }
        guard let headEnd = SIMDHTTPScanner.findHeaderTerminator(data, maxHeaderBytes: 16_384) else {
            guard data.count <= 16_384 else { throw Failure.invalidRequest }; return nil
        }
        guard headEnd <= 16_384 else { throw Failure.invalidRequest }
        let bodyStart = headEnd + 4

        let (method, path, headers): (String, String, [String: String]) = try data.withUnsafeBytes { raw in
            guard let ptr = raw.baseAddress?.assumingMemoryBound(to: UInt8.self) else { throw Failure.invalidRequest }
            guard SIMDJSONScanner.isValidUTF8(ptr, count: headEnd) else { throw Failure.invalidRequest }

            // Parse request line: METHOD SP PATH SP HTTP/1.1
            var lineStart = 0
            var lineEnd = headEnd
            var j = 0
            while j + 1 < headEnd {
                if ptr[j] == 0x0D && ptr[j + 1] == 0x0A { lineEnd = j; break }
                j += 1
            }
            var firstSpace = -1
            var secondSpace = -1
            var extraSpace = false
            var k = lineStart
            while k < lineEnd {
                if ptr[k] == 0x20 {
                    if firstSpace < 0 { firstSpace = k }
                    else if secondSpace < 0 { secondSpace = k }
                    else { extraSpace = true; break }
                }
                k += 1
            }
            guard !extraSpace, firstSpace > 0, secondSpace > firstSpace + 1 else { throw Failure.invalidRequest }
            let methodLen = firstSpace - lineStart
            let methodStr: String
            if methodLen == 3 && ptr[0] == 0x47 && ptr[1] == 0x45 && ptr[2] == 0x54 {
                methodStr = "GET"
            } else if methodLen == 4 && ptr[0] == 0x50 && ptr[1] == 0x4F && ptr[2] == 0x53 && ptr[3] == 0x54 {
                methodStr = "POST"
            } else {
                throw Failure.invalidRequest
            }
            let versionStart = secondSpace + 1
            let versionLen = lineEnd - versionStart
            guard versionLen == 8,
                  ptr[versionStart] == 0x48, ptr[versionStart + 1] == 0x54, ptr[versionStart + 2] == 0x54,
                  ptr[versionStart + 3] == 0x50, ptr[versionStart + 4] == 0x2F, ptr[versionStart + 5] == 0x31,
                  ptr[versionStart + 6] == 0x2E, ptr[versionStart + 7] == 0x31 else { throw Failure.invalidRequest }
            let pathStr = String(decoding: UnsafeBufferPointer(start: ptr.advanced(by: firstSpace + 1), count: secondSpace - (firstSpace + 1)), as: UTF8.self)

            var parsedHeaders: [String: String] = [:]
            parsedHeaders.reserveCapacity(8)
            lineStart = lineEnd + 2
            while lineStart <= headEnd {
                var nextEnd = headEnd
                var scan = lineStart
                while scan + 1 < headEnd {
                    if ptr[scan] == 0x0D && ptr[scan + 1] == 0x0A { nextEnd = scan; break }
                    scan += 1
                }
                var colon = -1
                var c = lineStart
                while c < nextEnd {
                    if ptr[c] == 0x3A { colon = c; break }
                    c += 1
                }
                guard colon > lineStart,
                      let name = SIMDHTTPScanner.lowercaseAndValidateHeaderName(ptr.advanced(by: lineStart), count: colon - lineStart),
                      parsedHeaders[name] == nil else { throw Failure.invalidRequest }
                var valStart = colon + 1
                var valEnd = nextEnd
                while valStart < valEnd && (ptr[valStart] == 0x20 || ptr[valStart] == 0x09) { valStart += 1 }
                while valEnd > valStart && (ptr[valEnd - 1] == 0x20 || ptr[valEnd - 1] == 0x09) { valEnd -= 1 }
                let valLen = valEnd - valStart
                guard !SIMDHTTPScanner.hasControlCharacters(ptr.advanced(by: valStart), count: valLen) else {
                    throw Failure.invalidRequest
                }
                let valStr = String(decoding: UnsafeBufferPointer(start: ptr.advanced(by: valStart), count: valLen), as: UTF8.self)
                    .trimmingCharacters(in: .whitespaces)
                parsedHeaders[name] = valStr
                if nextEnd == headEnd { break }
                lineStart = nextEnd + 2
            }
            return (methodStr, pathStr, parsedHeaders)
        }

        guard headers["transfer-encoding"] == nil,
              let length = Int(headers["content-length"] ?? (method == "GET" ? "0" : "")), (0...2_000_000).contains(length),
              method != "POST" || length > 0, method != "GET" || length == 0 else { throw Failure.invalidRequest }
        let available = data.count - bodyStart
        if available < length { return nil }
        guard available == length else { throw Failure.invalidRequest }
        return HTTPRequest(method: method, path: path, headers: headers, body: Data(data[bodyStart...]))
    }
    static func readRequest(_ connection: NWConnection) async throws -> HTTPRequest {
        var data = Data()
        while true {
            let next: Data = try await withCheckedThrowingContinuation { continuation in
                connection.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { data, _, _, error in
                    if error != nil { continuation.resume(throwing: Failure.invalidRequest) }
                    else if let data, !data.isEmpty { continuation.resume(returning: data) }
                    else { continuation.resume(throwing: Failure.invalidRequest) }
                }
            }
            data.append(next); if let request = try parseRequest(data) { return request }
        }
    }
    static func send(_ connection: NWConnection, status: String, type: String, body: Data) async throws {
        var data = Data("HTTP/1.1 \(status)\r\nContent-Type: \(type)\r\nContent-Length: \(body.count)\r\nCache-Control: no-store\r\nConnection: close\r\n\r\n".utf8); data.append(body)
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            connection.send(content: data, completion: .contentProcessed { error in
                if error != nil { continuation.resume(throwing: Failure.disconnected) } else { continuation.resume() }
            })
        }
    }
}

private final class LoopbackListenerReady: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<UInt16, Error>?
    init(_ continuation: CheckedContinuation<UInt16, Error>) { self.continuation = continuation }
    func finish(_ result: Result<UInt16, Error>) {
        lock.lock(); let value = continuation; continuation = nil; lock.unlock(); value?.resume(with: result)
    }
}

private final class LoopbackListenerStopped: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<Void, Never>?
    init(_ continuation: CheckedContinuation<Void, Never>) { self.continuation = continuation }
    func finish() {
        lock.lock(); let value = continuation; continuation = nil; lock.unlock(); value?.resume()
    }
}
