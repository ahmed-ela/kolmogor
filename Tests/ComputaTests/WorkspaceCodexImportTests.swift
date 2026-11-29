import Foundation
import XCTest

@testable import Computa

private actor RecordingWorkspaceImportTransport: WorkspaceCodexImportTransport {
    var existing: Set<String>
    var uploaded: [WorkspaceCodexImportPayload] = []
    var failWith: Error?

    init(existing: Set<String> = []) {
        self.existing = Set(existing.map { $0.lowercased() })
    }

    func importedThreads(sourceOwner: String) async throws -> Set<String> {
        if let failWith { throw failWith }
        return existing
    }

    func importChat(_ payload: WorkspaceCodexImportPayload) async throws -> Bool {
        if let failWith { throw failWith }
        uploaded.append(payload)
        let inserted = existing.insert(payload.sourceThread.lowercased()).inserted
        return inserted
    }
}

final class WorkspaceCodexImportTests: XCTestCase {
    func testConverterExtractsTurnsNormalizesModelsAndEnforcesSizeBounds() throws {
        let page1: [String: Any] = [
            "data": [
                [
                    "turnId": "t1",
                    "model": "cli/codex/model/gpt-5.4",
                    "item": [
                        "id": "u1",
                        "type": "userMessage",
                        "content": [
                            ["type": "text", "text": "Remember lantern"],
                            ["type": "image", "url": "data:image/png;base64,AAAA"],
                        ],
                    ],
                ],
                [
                    "turnId": "t1",
                    "item": ["id": "cmd1", "type": "commandExecution", "aggregatedOutput": "ignored tool output"],
                ],
                [
                    "turnId": "t1",
                    "model": "cli/codex/model/gpt-5.4",
                    "item": ["id": "a1-c", "type": "agentMessage", "phase": "commentary", "text": "thinking step"],
                ],
                [
                    "turnId": "t1",
                    "model": "cli/codex/model/gpt-5.4",
                    "item": ["id": "a1", "type": "agentMessage", "phase": "final_answer", "text": "Lantern remembered."],
                ],
                [
                    "turnId": "t2",
                    "model": "cli/claude/model/claude-sonnet-4-6",
                    "item": ["id": "u2", "type": "userMessage", "content": [["type": "text", "text": "Switch model"]]],
                ],
                [
                    "turnId": "t2",
                    "model": "cli/claude/model/claude-sonnet-4-6",
                    "item": ["id": "a2", "type": "agentMessage", "text": "Claude answer"],
                ],
                [
                    "turnId": "t3",
                    "model": "cli/antigravity/model/gemini-2.5-pro",
                    "item": ["id": "u3", "type": "userMessage", "content": [["type": "text", "text": "Unconfirmed"]]],
                ],
                [
                    "turnId": "t3",
                    "model": "cli/antigravity/model/gemini-2.5-pro",
                    "item": ["id": "d3", "type": "deliveryStatus", "message": "Reply unconfirmed"],
                ],
            ]
        ]
        let snapshot = CodexImportStore.Snapshot(
            title: "Fixture Chat",
            model: "cli/codex/model/gpt-5.4",
            pages: [try JSONSerialization.data(withJSONObject: page1)],
            updatedAt: 1_764_000_000
        )
        let owner = String(repeating: "a", count: 64)
        let thread = "10000000-0000-4000-8000-000000000001"
        let converted = WorkspaceCodexImportConverter.convert(sourceOwner: owner, sourceThread: thread, snapshot: snapshot)

        XCTAssertEqual(converted.sourceOwner, owner)
        XCTAssertEqual(converted.sourceThread, thread)
        XCTAssertEqual(converted.model, "gpt-5.4")
        XCTAssertEqual(converted.sourceUpdatedAt, 1_764_000_000)
        XCTAssertEqual(converted.turns.count, 3)
        XCTAssertEqual(converted.turns[0], .init(
            prompt: "Remember lantern\n[attachment omitted]",
            reply: "Lantern remembered.",
            model: "gpt-5.4",
            error: nil
        ))
        XCTAssertEqual(converted.turns[1], .init(
            prompt: "Switch model",
            reply: "Claude answer",
            model: "claude/claude-sonnet-4-6",
            error: nil
        ))
        XCTAssertEqual(converted.turns[2], .init(
            prompt: "Unconfirmed",
            reply: nil,
            model: "gemini/gemini-2.5-pro",
            error: "Reply unconfirmed"
        ))

        // Non-routable chat-level models become nil while valid Gemini/Codex models survive.
        XCTAssertNil(WorkspaceCodexImportConverter.normalizeChatModel("cli/claude/model/claude-sonnet-4-6"))
        XCTAssertNil(WorkspaceCodexImportConverter.normalizeChatModel("browser/chatgpt/model/latest"))
        XCTAssertEqual(WorkspaceCodexImportConverter.normalizeChatModel("cli/antigravity/model/gemini-2.5-pro"), "gemini/gemini-2.5-pro")

        // Oversized multi-turn history trims oldest turns and fits under maxPayloadBytes.
        let bigText = String(repeating: "é", count: 150_000) // 300,000 UTF-8 bytes (> 240 KB per field)
        let hugeRows: [[String: Any]] = (0..<25).flatMap { index -> [[String: Any]] in
            [
                ["turnId": "b\(index)", "item": ["id": "u", "type": "userMessage", "content": [["type": "text", "text": "prompt \(index) " + bigText]]]],
                ["turnId": "b\(index)", "item": ["id": "a", "type": "agentMessage", "text": "reply \(index) " + bigText]],
            ]
        }
        let hugeSnapshot = CodexImportStore.Snapshot(
            title: "Huge",
            model: "",
            pages: [try JSONSerialization.data(withJSONObject: ["data": hugeRows])]
        )
        let trimmed = WorkspaceCodexImportConverter.convert(sourceOwner: owner, sourceThread: thread, snapshot: hugeSnapshot)
        let encoded = try JSONEncoder().encode(trimmed)
        XCTAssertLessThanOrEqual(encoded.count, WorkspaceCodexImportConverter.maxPayloadBytes)
        XCTAssertEqual(trimmed.turns.first?.reply, "[Earlier messages in this Codex chat were omitted for size.]")
        XCTAssertTrue(trimmed.turns.last?.reply?.contains("[Earlier part of message omitted for size]") == true)
        XCTAssertTrue(trimmed.turns.last?.reply?.hasSuffix("é") == true)
    }

    func testImporterSkipsExistingUploadsOldestFirstAndSkipsBusyThreads() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let logFile = root.appendingPathComponent("items-reads.log")
        let cli = root.appendingPathComponent("codex")
        let script = #"""
        #!/usr/bin/python3
        import json, os, sys
        log_path = os.environ.get("TEST_LOG")
        rows = [
            {"id": "00000000-0000-4000-8000-000000000001", "name": "Already Synced", "preview": "", "updatedAt": 5},
            {"id": "00000000-0000-4000-8000-000000000002", "name": "Newer Chat", "preview": "", "updatedAt": 20},
            {"id": "00000000-0000-4000-8000-000000000003", "name": "Busy Chat", "preview": "", "updatedAt": 15},
            {"id": "00000000-0000-4000-8000-000000000004", "name": "Older Chat", "preview": "", "updatedAt": 10},
        ]
        for line in sys.stdin:
            msg = json.loads(line)
            if "id" not in msg:
                continue
            method, params = msg["method"], msg.get("params", {})
            if method == "initialize":
                result = {"userAgent": "codex/1.0.0"}
            elif method == "account/read":
                result = {"userId": "fixture", "workspaceRouting": {"chatgptAccountId": "fixture"}, "account": {"type": "chatgpt"}}
            elif method in ["model/list", "threadSection/list", "thread/attachment/list"]:
                result = {"data": []}
            elif method == "thread/list":
                ids = params.get("includedThreadIds")
                result = {"data": [r for r in rows if ids is None or r["id"] in ids]}
            elif method == "configRequirements/read":
                result = {}
            elif method == "thread/read":
                tid = params["threadId"]
                row = next(r for r in rows if r["id"] == tid)
                status = "active" if tid.endswith("0003") else "idle"
                result = {"thread": {"id": tid, "updatedAt": row["updatedAt"], "model": "gpt-5.4", "status": {"type": status}}}
            elif method == "thread/items/list":
                tid = params["threadId"]
                if log_path:
                    with open(log_path, "a") as fh:
                        fh.write(tid + "\n")
                row = next(r for r in rows if r["id"] == tid)
                result = {"data": [
                    {"turnId": "t1", "model": "gpt-5.4", "item": {"id": "u", "type": "userMessage", "content": [{"type": "text", "text": "Hi " + row["name"]}]}},
                    {"turnId": "t1", "model": "gpt-5.4", "item": {"id": "a", "type": "agentMessage", "text": "Reply " + row["name"]}},
                ]}
            else:
                raise ValueError(method)
            print(json.dumps({"id": msg["id"], "result": result}), flush=True)
        """#
        try Data(script.utf8).write(to: cli)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: cli.path)

        let wrapper = root.appendingPathComponent("codex-wrapper")
        let wrapperScript = "#!/bin/sh\nTEST_LOG=\"\(logFile.path)\" exec \"\(cli.path)\" \"$@\"\n"
        try Data(wrapperScript.utf8).write(to: wrapper)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: wrapper.path)

        let client = CodexDesktopSidebarClient(executable: wrapper, home: root, codexHome: root)
        let transport = RecordingWorkspaceImportTransport(existing: ["00000000-0000-4000-8000-000000000001"])
        let progress = try await WorkspaceCodexImporter.importAll(client: client, transport: transport)

        XCTAssertEqual(progress, WorkspaceCodexImportProgress(
            total: 4, completed: 4, imported: 2, alreadySynced: 1, skippedBusy: 1, skippedOther: 0
        ))
        let uploaded = await transport.uploaded
        XCTAssertEqual(uploaded.map(\.title), ["Older Chat", "Newer Chat"])
        XCTAssertEqual(uploaded.map(\.sourceThread), [
            "00000000-0000-4000-8000-000000000004",
            "00000000-0000-4000-8000-000000000002",
        ])
        let readLog = try String(contentsOf: logFile, encoding: .utf8)
        XCTAssertFalse(readLog.contains("00000000-0000-4000-8000-000000000001"))
        XCTAssertTrue(progress.statusText(inProgress: false).contains("Imported 2 Codex chats"))
        XCTAssertTrue(progress.statusText(inProgress: false).contains("skipped 1 active chat"))
    }

    func testImporterAbortsOnManagedPolicyRestriction() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let cli = root.appendingPathComponent("codex")
        let script = #"""
        #!/usr/bin/python3
        import json, sys
        rows = [{"id": "00000000-0000-4000-8000-000000000001", "name": "Restricted", "preview": "", "updatedAt": 10}]
        for line in sys.stdin:
            msg = json.loads(line)
            if "id" not in msg:
                continue
            method = msg["method"]
            if method == "initialize":
                result = {"userAgent": "codex/1.0.0"}
            elif method == "account/read":
                result = {"userId": "fixture", "workspaceRouting": {"chatgptAccountId": "fixture"}, "account": {"type": "chatgpt"}}
            elif method in ["model/list", "threadSection/list"]:
                result = {"data": []}
            elif method == "thread/list":
                result = {"data": rows}
            elif method == "configRequirements/read":
                result = {"requirements": {"modelProvider": "openai"}}
            else:
                raise ValueError(method)
            print(json.dumps({"id": msg["id"], "result": result}), flush=True)
        """#
        try Data(script.utf8).write(to: cli)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: cli.path)

        let client = CodexDesktopSidebarClient(executable: cli, home: root, codexHome: root)
        let transport = RecordingWorkspaceImportTransport()
        do {
            _ = try await WorkspaceCodexImporter.importAll(client: client, transport: transport)
            XCTFail("Expected managed policy restriction error")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("restricts provider transfers"))
        }
        let uploaded = await transport.uploaded
        XCTAssertTrue(uploaded.isEmpty)
    }

    func testEndToEndImportAgainstRealWorkspaceAccountServer() async throws {
        let accountsDir = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("deploy/remote-workspace/accounts", isDirectory: true)
        guard FileManager.default.fileExists(atPath: accountsDir.appendingPathComponent("node_modules").path) else {
            throw XCTSkip("Run npm ci in deploy/remote-workspace/accounts to run the end-to-end server import test.")
        }
        let nodeCandidates = ["/opt/homebrew/bin/node", "/usr/local/bin/node", "/usr/bin/node"]
        guard let nodePath = nodeCandidates.first(where: { FileManager.default.isExecutableFile(atPath: $0) }) else {
            throw XCTSkip("Node.js is required for the end-to-end server import test.")
        }

        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let harness = root.appendingPathComponent("server-harness.mjs")
        let harnessCode = """
        import http from 'node:http';
        import { once } from 'node:events';
        import { pathToFileURL } from 'node:url';
        const { Accounts } = await import(pathToFileURL(\(String(reflecting: accountsDir.appendingPathComponent("identity.mjs").path))).href);
        const { accountServer } = await import(pathToFileURL(\(String(reflecting: accountsDir.appendingPathComponent("server.mjs").path))).href);
        const accounts = new Accounts(':memory:');
        const tx = accounts.begin('');
        const { session } = accounts.identify({ sub: 'alice', email: 'alice@example.invalid', email_verified: true, nonce: tx.nonce }, tx);
        const broker = {
          async call() { return { ready: true }; },
          async chat(_owner, turn) {
            return { status: 'completed', thread: turn.thread || '30000000-0000-4000-8000-000000000001', model: turn.model || 'gpt-5.4', reply: 'continued:' + Boolean(turn.context) };
          },
          display() { throw new Error('unused'); },
        };
        const netServer = http.createServer();
        netServer.listen(0, '127.0.0.1');
        await once(netServer, 'listening');
        const port = netServer.address().port;
        netServer.close();
        await once(netServer, 'close');
        const origin = 'http://127.0.0.1:' + port;
        const server = accountServer({ origin, accounts, google: { url: () => '', verify: async () => ({}) }, broker });
        server.listen(port, '127.0.0.1');
        await once(server, 'listening');
        process.stdout.write(JSON.stringify({ origin, cookie: 'kg_local_session=' + session }) + '\\n');
        process.stdin.resume();
        process.stdin.on('end', () => { server.closeAllConnections(); server.close(); accounts.db.close(); process.exit(0); });
        """
        try Data(harnessCode.utf8).write(to: harness)

        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: nodePath)
        proc.arguments = [harness.path]
        proc.currentDirectoryURL = accountsDir
        let stdinPipe = Pipe()
        let stdoutPipe = Pipe()
        proc.standardInput = stdinPipe
        proc.standardOutput = stdoutPipe
        proc.standardError = FileHandle.nullDevice
        try proc.run()
        defer {
            try? stdinPipe.fileHandleForWriting.close()
            if proc.isRunning { proc.terminate() }
            proc.waitUntilExit()
        }

        var lineData = Data()
        while let byte = try stdoutPipe.fileHandleForReading.read(upToCount: 1), !byte.isEmpty {
            lineData.append(byte)
            if byte[0] == 0x0A { break }
        }
        struct ServerInfo: Decodable { let origin: String; let cookie: String }
        let info = try JSONDecoder().decode(ServerInfo.self, from: lineData)
        let origin = try XCTUnwrap(URL(string: info.origin))

        let cli = root.appendingPathComponent("codex")
        let cliScript = #"""
        #!/usr/bin/python3
        import json, sys
        rows = [
            {"id": "00000000-0000-4000-8000-000000000010", "name": "Old Mac Chat", "preview": "", "updatedAt": 100},
            {"id": "00000000-0000-4000-8000-000000000020", "name": "Recent Mac Chat", "preview": "", "updatedAt": 200},
        ]
        for line in sys.stdin:
            msg = json.loads(line)
            if "id" not in msg: continue
            method, params = msg["method"], msg.get("params", {})
            if method == "initialize": result = {"userAgent": "codex/1.0.0"}
            elif method == "account/read": result = {"userId": "u1", "workspaceRouting": {"chatgptAccountId": "w1"}, "account": {"type": "chatgpt"}}
            elif method in ["model/list", "threadSection/list", "thread/attachment/list"]: result = {"data": []}
            elif method == "thread/list":
                ids = params.get("includedThreadIds")
                result = {"data": [r for r in rows if ids is None or r["id"] in ids]}
            elif method == "configRequirements/read": result = {}
            elif method == "thread/read":
                row = next(r for r in rows if r["id"] == params["threadId"])
                result = {"thread": {"id": row["id"], "updatedAt": row["updatedAt"], "model": "gpt-5.4", "status": {"type": "idle"}}}
            elif method == "thread/items/list":
                row = next(r for r in rows if r["id"] == params["threadId"])
                result = {"data": [
                    {"turnId": "t1", "model": "gpt-5.4", "item": {"id": "u", "type": "userMessage", "content": [{"type": "text", "text": "Prompt for " + row["name"]}]}},
                    {"turnId": "t1", "model": "gpt-5.4", "item": {"id": "a", "type": "agentMessage", "text": "Answer for " + row["name"]}},
                ]}
            else: raise ValueError(method)
            print(json.dumps({"id": msg["id"], "result": result}), flush=True)
        """#
        try Data(cliScript.utf8).write(to: cli)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: cli.path)

        let transport = RemoteWorkspaceImportTransport(origin: origin) { info.cookie }
        let firstRun = try await WorkspaceCodexImporter.importAll(
            client: CodexDesktopSidebarClient(executable: cli, home: root, codexHome: root),
            transport: transport
        )
        XCTAssertEqual(firstRun, .init(total: 2, completed: 2, imported: 2, alreadySynced: 0, skippedBusy: 0, skippedOther: 0))

        // Re-running import is completely idempotent.
        let secondRun = try await WorkspaceCodexImporter.importAll(
            client: CodexDesktopSidebarClient(executable: cli, home: root, codexHome: root),
            transport: transport
        )
        XCTAssertEqual(secondRun, .init(total: 2, completed: 2, imported: 0, alreadySynced: 2, skippedBusy: 0, skippedOther: 0))

        // Verify the chats live permanently on the server in newest-first order.
        var listReq = URLRequest(url: origin.appending(path: "api/chats"))
        listReq.setValue(info.cookie, forHTTPHeaderField: "Cookie")
        let (listData, listResp) = try await URLSession.shared.data(for: listReq)
        XCTAssertEqual((listResp as? HTTPURLResponse)?.statusCode, 200)
        struct ChatList: Decodable {
            struct Row: Decodable { let id: String; let title: String }
            let chats: [Row]
        }
        let listed = try JSONDecoder().decode(ChatList.self, from: listData)
        XCTAssertEqual(listed.chats.map(\.title), ["Recent Mac Chat", "Old Mac Chat"])

        // Verify reading the imported chat returns its turns.
        var readReq = URLRequest(url: origin.appending(path: "api/chats/" + listed.chats[0].id))
        readReq.setValue(info.cookie, forHTTPHeaderField: "Cookie")
        let (readData, readResp) = try await URLSession.shared.data(for: readReq)
        XCTAssertEqual((readResp as? HTTPURLResponse)?.statusCode, 200)
        struct ChatDetail: Decodable {
            struct Turn: Decodable { let prompt: String; let reply: String?; let state: String; let model: String? }
            let title: String
            let model: String?
            let turns: [Turn]
        }
        let detail = try JSONDecoder().decode(ChatDetail.self, from: readData)
        XCTAssertEqual(detail.title, "Recent Mac Chat")
        XCTAssertEqual(detail.model, "gpt-5.4")
        XCTAssertEqual(detail.turns.count, 1)
        XCTAssertEqual(detail.turns[0].prompt, "Prompt for Recent Mac Chat")
        XCTAssertEqual(detail.turns[0].reply, "Answer for Recent Mac Chat")
        XCTAssertEqual(detail.turns[0].state, "completed")

        // Verify continuing the imported chat on the server sends transferred history context.
        var sendReq = URLRequest(url: origin.appending(path: "api/chats/" + listed.chats[0].id))
        sendReq.httpMethod = "POST"
        sendReq.setValue(info.cookie, forHTTPHeaderField: "Cookie")
        sendReq.setValue(info.origin, forHTTPHeaderField: "Origin")
        sendReq.setValue("application/json", forHTTPHeaderField: "Content-Type")
        sendReq.httpBody = try JSONSerialization.data(withJSONObject: [
            "request": UUID().uuidString.lowercased(),
            "prompt": "Continue from iPhone",
            "model": "gpt-5.4",
        ])
        let (_, sendResp) = try await URLSession.shared.data(for: sendReq)
        XCTAssertEqual((sendResp as? HTTPURLResponse)?.statusCode, 202)
        try await Task.sleep(for: .milliseconds(150))
        let (continuedData, _) = try await URLSession.shared.data(for: readReq)
        let continued = try JSONDecoder().decode(ChatDetail.self, from: continuedData)
        XCTAssertEqual(continued.turns.count, 2)
        XCTAssertEqual(continued.turns[1].reply, "continued:true")

        // Verify signing out makes the Mac transport fail with sessionExpired.
        var logoutReq = URLRequest(url: origin.appending(path: "auth/logout"))
        logoutReq.httpMethod = "POST"
        logoutReq.setValue(info.cookie, forHTTPHeaderField: "Cookie")
        logoutReq.setValue(info.origin, forHTTPHeaderField: "Origin")
        let (_, logoutResp) = try await URLSession.shared.data(for: logoutReq)
        XCTAssertEqual((logoutResp as? HTTPURLResponse)?.statusCode, 200)
        do {
            _ = try await transport.importedThreads(sourceOwner: String(repeating: "a", count: 64))
            XCTFail("Expected sessionExpired after logout")
        } catch let error as WorkspaceCodexImportError {
            XCTAssertEqual(error, .sessionExpired)
        }
    }
}
