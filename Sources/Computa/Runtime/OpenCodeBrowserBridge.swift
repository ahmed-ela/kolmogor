import Foundation
import Network

/// One authenticated loopback MCP endpoint for one ACP provider process and turn.
/// Supports both streamable-HTTP (`descriptor`) and ACP stdio-proxy (`stdioDescriptor`)
/// so CLIs without `mcpCapabilities.http` still receive Kolmogor's tools.
/// Only the ACP session setup receives the credential. Discovery needs no endpoint.
actor OpenCodeBrowserBridge {
    typealias Call = @Sendable (_ tool: String, _ arguments: Data) async throws -> [String]
    private struct PendingCall {
        let id: Data
        let continuation: CheckedContinuation<Void, Error>
    }

    private let definitions: [[String: Any]]
    private let allowedNames: Set<String>
    private let instructions: String
    private var call: Call?
    private let queue = DispatchQueue(label: "Computa.OpenCodeBrowser")
    private let credential = UUID().uuidString + UUID().uuidString
    private var listener: NWListener?
    private var port: UInt16?
    private var closed = false
    private var suspended = false
    private var sockets: [UUID: NWConnection] = [:]
    private var busy = false
    private var inFlight: (id: Data, operation: Task<[String], Error>)?
    private var pendingCalls: [PendingCall] = []
    private var dispatched = Set<Data>()
    private var initialized = false

    init(
        includeBrowserTools: Bool = true,
        includeWorkspaceBrowserTools: Bool = false,
        includeAgentManagementTools: Bool = false,
        call: @escaping Call
    ) {
        var defs: [[String: Any]] = []
        var names = Set<String>()
        var notes: [String] = []
        if includeBrowserTools {
            defs += EmbeddedBrowserTools.definitions()
            names.formUnion(EmbeddedBrowserTools.names)
            notes.append("browser_* tools read and interact with websites inside Kolmogor's built-in browser.")
        }
        if includeWorkspaceBrowserTools {
            defs += WorkspaceBrowserTools.definitions()
            names.formUnion(WorkspaceBrowserTools.names)
            notes.append("browser_tab_* and browser_pane tools list, create, select, close, navigate, pin, reopen, and reorder visible tabs and toggle Kolmogor's built-in browser pane.")
        }
        if includeAgentManagementTools {
            defs += AgentManagementTools.definitions()
            names.formUnion(AgentManagementTools.names)
            notes.append("agent_* tools list, create, select, start fresh, rename, and delete Kolmogor agents and manage agent profile pictures (avatars).")
        }
        self.definitions = defs
        self.allowedNames = names
        self.instructions = notes.joined(separator: " ")
        self.call = call
    }

    struct Endpoint: Sendable {
        let port: UInt16
        let credential: String
        var url: URL { URL(string: "http://127.0.0.1:\(port)/mcp")! }
        var descriptor: [String: Any] {
            ["type": "http", "name": "computa", "url": url.absoluteString,
             "headers": [["name": "Authorization", "value": "Bearer " + credential]]]
        }
        /// Untagged ACP `McpServerStdio` descriptor forwarding newline-delimited
        /// JSON-RPC over stdin/stdout to this turn's authenticated loopback endpoint.
        var stdioDescriptor: [String: Any] {
            [
                "name": "computa",
                "command": "/usr/bin/python3",
                "args": ["-u", "-c", Self.stdioBridgeScript],
                "env": [
                    ["name": "KOLMOGOR_MCP_URL", "value": url.absoluteString],
                    ["name": "KOLMOGOR_MCP_TOKEN", "value": credential],
                ],
            ]
        }

        private static let stdioBridgeScript = """
        import http.client, json, os, sys
        raw_url = os.environ["KOLMOGOR_MCP_URL"]
        host_port, sep, rest = raw_url.split("://", 1)[1].partition("/")
        host, port_s = host_port.rsplit(":", 1)
        port = int(port_s)
        path = "/" + rest if sep else "/"
        headers = {"Content-Type": "application/json", "Authorization": "Bearer " + os.environ["KOLMOGOR_MCP_TOKEN"]}
        for raw in sys.stdin:
            line = raw.strip()
            if not line:
                continue
            conn = http.client.HTTPConnection(host, port, timeout=600)
            try:
                conn.request("POST", path, body=line.encode("utf-8"), headers=headers)
                body = conn.getresponse().read()
                if body:
                    sys.stdout.write(body.decode("utf-8").rstrip("\\r\\n") + "\\n")
                    sys.stdout.flush()
            except Exception:
                try:
                    msg = json.loads(line)
                    if isinstance(msg, dict) and msg.get("id") is not None:
                        err = {"jsonrpc": "2.0", "id": msg["id"], "error": {"code": -32000, "message": "Kolmogor MCP bridge is not active for this turn."}}
                        sys.stdout.write(json.dumps(err) + "\\n")
                        sys.stdout.flush()
                except Exception:
                    pass
            finally:
                conn.close()
        """
    }

    func start() async throws -> Endpoint {
        guard !closed, listener == nil else { throw AgentCLIError.cancelled }
        let parameters = NWParameters.tcp
        parameters.allowLocalEndpointReuse = true
        parameters.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: .any)
        let server = try NWListener(using: parameters)
        listener = server
        server.newConnectionHandler = { [weak self] socket in
            Task { guard let self else { socket.cancel(); return }; await self.accept(socket) }
        }
        let port: UInt16
        do {
            port = try await LoopbackHTTP.start(server, queue: queue)
        } catch {
            if listener === server { listener = nil }
            await LoopbackHTTP.stop(server, queue: queue)
            throw error
        }
        guard !closed else {
            if listener === server { listener = nil }
            await LoopbackHTTP.stop(server, queue: queue)
            throw AgentCLIError.cancelled
        }
        self.port = port
        self.suspended = false
        return Endpoint(port: port, credential: credential)
    }

    /// Close the loopback listener and active sockets between turns while retaining
    /// the bound port, bearer credential, and MCP initialization state so a warm ACP
    /// session can resume on the next turn without leaving any open port while idle.
    func suspend() async {
        guard !closed else { return }
        suspended = true
        call = nil
        let activeListener = listener
        listener = nil
        inFlight?.operation.cancel()
        let waiters = pendingCalls
        pendingCalls.removeAll()
        for waiter in waiters {
            waiter.continuation.resume(throwing: AgentCLIError.cancelled)
        }
        for socket in sockets.values { socket.cancel() }
        sockets.removeAll()
        dispatched.removeAll()
        if let activeListener {
            await LoopbackHTTP.stop(activeListener, queue: queue)
        }
    }

    /// Rebind the loopback listener on the previously assigned port with a fresh
    /// per-turn tool callback and clean per-turn request-ID tracking.
    func resume(call: @escaping Call) async throws {
        guard !closed, suspended, listener == nil, let port,
              let endpointPort = NWEndpoint.Port(rawValue: port) else {
            throw closed ? AgentCLIError.cancelled : LoopbackHTTP.Failure.disconnected
        }
        let parameters = NWParameters.tcp
        parameters.allowLocalEndpointReuse = true
        parameters.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: endpointPort)
        let server: NWListener
        do {
            server = try NWListener(using: parameters)
        } catch {
            throw LoopbackHTTP.Failure.disconnected
        }
        listener = server
        server.newConnectionHandler = { [weak self] socket in
            Task { guard let self else { socket.cancel(); return }; await self.accept(socket) }
        }
        do {
            let boundPort = try await LoopbackHTTP.start(server, queue: queue)
            guard !closed else {
                if listener === server { listener = nil }
                await LoopbackHTTP.stop(server, queue: queue)
                throw AgentCLIError.cancelled
            }
            guard boundPort == port else {
                if listener === server { listener = nil }
                await LoopbackHTTP.stop(server, queue: queue)
                throw LoopbackHTTP.Failure.disconnected
            }
            self.call = call
            self.dispatched.removeAll()
            self.suspended = false
        } catch {
            if listener === server { listener = nil }
            await LoopbackHTTP.stop(server, queue: queue)
            if error is AgentCLIError { throw error }
            throw LoopbackHTTP.Failure.disconnected
        }
    }

    func close() async {
        closed = true
        suspended = false
        call = nil
        let activeListener = listener
        listener = nil
        inFlight?.operation.cancel()
        let waiters = pendingCalls
        pendingCalls.removeAll()
        for waiter in waiters {
            waiter.continuation.resume(throwing: AgentCLIError.cancelled)
        }
        for socket in sockets.values { socket.cancel() }
        sockets.removeAll()
        dispatched.removeAll()
        if let activeListener {
            await LoopbackHTTP.stop(activeListener, queue: queue)
        }
    }

    private func accept(_ socket: NWConnection) async {
        guard !closed, !suspended, sockets.count < 8 else { socket.cancel(); return }
        let id = UUID()
        sockets[id] = socket
        socket.start(queue: queue)
        defer { socket.cancel(); sockets.removeValue(forKey: id) }
        let deadline = Task {
            try await Task.sleep(for: .seconds(10))
            socket.cancel()
        }
        defer { deadline.cancel() }
        do {
            let request = try await LoopbackHTTP.readRequest(socket)
            deadline.cancel()
            let (status, body) = try await handle(request)
            try await LoopbackHTTP.send(socket, status: status, type: "application/json", body: body)
        } catch {
            try? await LoopbackHTTP.send(socket, status: "400 Bad Request", type: "application/json", body: Data())
        }
    }

    private func handle(_ request: LoopbackHTTP.HTTPRequest) async throws -> (String, Data) {
        guard !closed, !suspended, let port, request.headers["origin"] == nil,
              request.headers["host"] == "127.0.0.1:\(port)" else { return ("403 Forbidden", Data()) }
        guard request.headers["authorization"] == "Bearer " + credential else { return ("401 Unauthorized", Data()) }
        guard request.path == "/mcp" else { return ("404 Not Found", Data()) }
        guard request.method == "POST" else { return ("405 Method Not Allowed", Data()) }
        guard request.headers["content-type"]?.lowercased().components(separatedBy: ";").first == "application/json",
              let message = try JSONSerialization.jsonObject(with: request.body) as? [String: Any],
              message["jsonrpc"] as? String == "2.0", let method = message["method"] as? String else {
            return ("400 Bad Request", Data())
        }
        let params = message["params"] as? [String: Any] ?? [:]
        func identity(_ value: Any?) -> Data? {
            guard let value, value is String || value is Int,
                  CFGetTypeID(value as CFTypeRef) != CFBooleanGetTypeID() else { return nil }
            guard let data = try? JSONSerialization.data(withJSONObject: value, options: .fragmentsAllowed),
                  data.count <= 128 else { return nil }
            return data
        }
        guard let id = message["id"] else {
            if method == "notifications/cancelled", let key = identity(params["requestId"]) {
                if key == inFlight?.id {
                    inFlight?.operation.cancel()
                } else if let index = pendingCalls.firstIndex(where: { $0.id == key }) {
                    let waiter = pendingCalls.remove(at: index)
                    waiter.continuation.resume(throwing: AgentCLIError.cancelled)
                }
            }
            return ("202 Accepted", Data())
        }
        guard let key = identity(id) else { return ("400 Bad Request", Data()) }
        func reply(_ value: Any, error: Bool = false) throws -> (String, Data) {
            ("200 OK", try JSONSerialization.data(withJSONObject: ["jsonrpc": "2.0", "id": id, error ? "error" : "result": value]))
        }
        switch method {
        case "initialize":
            let versions = ["2025-11-25", "2025-06-18", "2025-03-26"]
            let requested = params["protocolVersion"] as? String ?? ""
            initialized = true
            return try reply(["protocolVersion": versions.contains(requested) ? requested : versions[0],
                "capabilities": ["tools": [String: Any]()], "serverInfo": ["name": "Kolmogor", "version": "1.0.0"],
                "instructions": instructions])
        case "ping":
            return try reply([String: Any]())
        case "tools/list" where initialized:
            let catalog = definitions.map { $0.filter { $0.key != "type" } }
            return try reply(["tools": catalog])
        case "tools/call" where initialized:
            guard let tool = params["name"] as? String, allowedNames.contains(tool),
                  let args = (params["arguments"] ?? [String: Any]()) as? [String: Any] else {
                return try reply(["code": -32602, "message": "Invalid Kolmogor tool or arguments."], error: true)
            }
            guard dispatched.count < 4096, dispatched.insert(key).inserted else {
                return try reply(["code": -32600, "message": "Duplicate or over-limit Kolmogor tool request."], error: true)
            }
            while busy {
                do {
                    try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                        pendingCalls.append(PendingCall(id: key, continuation: continuation))
                    }
                } catch {
                    return try reply(["isError": true, "content": [["type": "text", "text": error.localizedDescription]]])
                }
                guard !closed, !suspended else {
                    return try reply(["isError": true, "content": [["type": "text", "text": AgentCLIError.cancelled.localizedDescription]]])
                }
            }
            guard !closed, !suspended, let activeCall = call else {
                return try reply(["isError": true, "content": [["type": "text", "text": AgentCLIError.cancelled.localizedDescription]]])
            }
            busy = true
            let input = try JSONSerialization.data(withJSONObject: args, options: .sortedKeys)
            let operation = Task { try await activeCall(tool, input) }
            inFlight = (key, operation)
            defer {
                inFlight = nil
                busy = false
                if !pendingCalls.isEmpty {
                    let next = pendingCalls.removeFirst()
                    if closed || suspended {
                        next.continuation.resume(throwing: AgentCLIError.cancelled)
                    } else {
                        next.continuation.resume()
                    }
                }
            }
            do {
                let content = try await operation.value
                return try reply(["content": content.map { ["type": "text", "text": $0] }])
            } catch {
                return try reply(["isError": true, "content": [["type": "text", "text": error.localizedDescription]]])
            }
        default:
            return try reply(["code": -32601, "message": "Unsupported MCP method."], error: true)
        }
    }
}
