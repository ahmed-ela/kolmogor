import Foundation

/// Short-lived client for indexing an owned agent rollout or reading CLI quota.
actor PrivateCodexCLIClient {
    private let candidates: [URL]
    private let home: URL
    private let codexHome: URL
    private let authSourceProfile: URL?
    private var connection: AgentCLIConnection?
    private var opening: Task<AgentCLIConnection, Error>?
    private var generation = UUID()

    init(candidates: [URL], home: URL, codexHome: URL, authSourceProfile: URL? = nil) {
        self.candidates = candidates
        self.home = home
        self.codexHome = codexHome
        self.authSourceProfile = authSourceProfile
    }

    private func session() async throws -> AgentCLIConnection {
        if let connection { return connection }
        let token = generation
        if let opening {
            let result = try await opening.value
            guard generation == token else { throw CancellationError() }
            return result
        }
        let task = Task { [candidates, home, codexHome, authSourceProfile] () throws -> AgentCLIConnection in
            if let authSourceProfile {
                InstalledCodexCLI.linkUserAuthIfNeeded(from: authSourceProfile, to: codexHome)
            }
            var environment = ProcessInfo.processInfo.environment.filter { ["PATH", "LANG", "TMPDIR", "USER", "LOGNAME"].contains($0.key) }
            environment["HOME"] = home.path
            environment["CODEX_HOME"] = codexHome.path
            let binary = try await InstalledCodexCLI.executable(candidates: candidates)
            let conn = try AgentCLIConnection(executable: binary, arguments: InstalledCodexCLI.arguments,
                directory: home, environment: environment, codexProtocol: true, reportInvalidRequests: true) { _ in }
            do {
                _ = try await conn.request("initialize", params: Data(#"{"clientInfo":{"name":"kolmogor_private_cli","version":"1"},"capabilities":{"experimentalApi":true}}"#.utf8), timeout: .seconds(10))
                try await conn.send(Data(#"{"method":"initialized"}"#.utf8))
                try Task.checkCancellation()
                return conn
            } catch { _ = await conn.close(); throw error }
        }
        opening = task
        defer { if generation == token { opening = nil } }
        let conn = try await task.value
        guard generation == token else {
            await conn.close()
            throw CancellationError()
        }
        connection = conn
        return conn
    }

    /// A copied paginated rollout has no derived turn index on its first read.
    /// Resume only the staged private path in this disposable client to rebuild
    /// the index. Closing it releases the writer before the chat runtime starts.
    func indexPrivateRollout(_ file: URL, id: String) async throws {
        struct Reply: Decodable {
            struct Thread: Decodable { let id: String; let path: String? }
            let thread: Thread
        }
        // A compressed rollout has no plain file until resume expands it. Resolve
        // the parent so /var and /private/var compare equally before expansion.
        func canonicalPath(_ url: URL) -> URL {
            url.deletingLastPathComponent().resolvingSymlinksInPath()
                .appendingPathComponent(url.lastPathComponent).standardizedFileURL
        }
        let expected = canonicalPath(file)
        func verify(_ reply: Reply) throws {
            guard reply.thread.id == id, let path = reply.thread.path,
                  canonicalPath(URL(fileURLWithPath: path)) == expected else { throw CocoaError(.fileReadCorruptFile) }
        }
        try verify(await read(Reply.self, "thread/read", ["threadId": id, "includeTurns": false]))
        try verify(await read(Reply.self, "thread/resume", [
            "threadId": id, "excludeTurns": true,
            "approvalPolicy": "never", "sandbox": "read-only",
        ]))
        // An older CLI may not support unsubscribe. Batch shutdown releases
        // all leases before the restored tasks are returned to the workspace.
        struct Unsubscribe: Decodable { let status: String }
        do { _ = try await read(Unsubscribe.self, "thread/unsubscribe", ["threadId": id]) }
        catch let error as AgentCLIInvalidRequest where error.code == -32601 { await close() }
    }

    func usage() async throws -> [CodexCLIUsage.Bucket] {
        let connection = try await session()
        let data = try await connection.request("account/rateLimits/read", params: Data("{}".utf8), timeout: .seconds(10))
        return try CodexCLIUsage.readResultPayload(data)
    }

    func close() async {
        generation = UUID()
        opening?.cancel()
        opening = nil
        let current = connection
        connection = nil
        _ = await current?.close()
    }

    private func read<T: Decodable>(_ type: T.Type, _ method: String, _ params: [String: any Sendable]) async throws -> T {
        let conn = try await session()
        let data = try await conn.request(method, params: JSONSerialization.data(withJSONObject: params), timeout: .seconds(15))
        return try JSONDecoder().decode(type, from: data)
    }
}
