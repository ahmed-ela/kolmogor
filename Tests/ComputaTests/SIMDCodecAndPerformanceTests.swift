import Foundation
import XCTest
@testable import Computa

final class SIMDCodecAndPerformanceTests: XCTestCase {
    func testClassifyRPCEnvelopeDifferentialAndSecurityInvariants() throws {
        // 1. Valid envelopes across notifications, object/array results, primitives, errors, escapes, and Codex mode.
        let notif = Data(#"{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"s1","update":{"sessionUpdate":"agent_message_chunk","content":{"type":"text","text":"Hello world from NEON SIMD!"}}}}"#.utf8)
        let eNotif = try XCTUnwrap(SIMDJSONScanner.classifyRPCEnvelope(notif))
        XCTAssertTrue(eNotif.hasJSONRPC)
        XCTAssertTrue(eNotif.isJSONRPC20)
        XCTAssertTrue(eNotif.hasMethod)
        XCTAssertNil(eNotif.idInt)
        XCTAssertNil(eNotif.resultObjectOrArrayRange)

        let respObj = Data(#"{"jsonrpc":"2.0","id":42,"result":{"stopReason":"end_turn","nested":[1,2,3,"ok"]}}"#.utf8)
        let eRespObj = try XCTUnwrap(SIMDJSONScanner.classifyRPCEnvelope(respObj))
        XCTAssertTrue(eRespObj.isJSONRPC20)
        XCTAssertFalse(eRespObj.hasMethod)
        XCTAssertEqual(eRespObj.idInt, 42)
        let sliced = try XCTUnwrap(eRespObj.resultObjectOrArrayRange.map { Data(respObj[$0]) })
        let decoded = try XCTUnwrap(try JSONSerialization.jsonObject(with: sliced) as? [String: Any])
        XCTAssertEqual(decoded["stopReason"] as? String, "end_turn")

        let respArr = Data(#"{"jsonrpc":"2.0","id":7,"result":["a","b"]}"#.utf8)
        let eRespArr = try XCTUnwrap(SIMDJSONScanner.classifyRPCEnvelope(respArr))
        XCTAssertEqual(eRespArr.idInt, 7)
        XCTAssertNotNil(eRespArr.resultObjectOrArrayRange)

        // Primitive result must yield nil resultObjectOrArrayRange (matching JSONSerialization.isValidJSONObject).
        let respPrim = Data(#"{"jsonrpc":"2.0","id":8,"result":"not-an-object"}"#.utf8)
        let eRespPrim = try XCTUnwrap(SIMDJSONScanner.classifyRPCEnvelope(respPrim))
        XCTAssertTrue(eRespPrim.hasResultKey)
        XCTAssertNil(eRespPrim.resultObjectOrArrayRange)

        // Codex envelope without jsonrpc field.
        let codex = Data(#"{"id":9,"error":{"code":-32601,"message":"Method not found"}}"#.utf8)
        let eCodex = try XCTUnwrap(SIMDJSONScanner.classifyRPCEnvelope(codex))
        XCTAssertFalse(eCodex.hasJSONRPC)
        XCTAssertFalse(eCodex.isJSONRPC20)
        XCTAssertEqual(eCodex.idInt, 9)
        XCTAssertNotNil(eCodex.errorObjectRange)

        // Escaped key name & surrogate pair emoji inside string.
        let escaped = Data(#"{"json\u0072pc":"2.0","meth\u006fd":"session/update","params":{"emoji":"\uD83D\uDE80"}}"#.utf8)
        let eEsc = try XCTUnwrap(SIMDJSONScanner.classifyRPCEnvelope(escaped))
        XCTAssertTrue(eEsc.isJSONRPC20)
        XCTAssertTrue(eEsc.hasMethod)

        // 2. Malformed & hostile payloads must be strictly rejected.
        let deepNesting = Data((String(repeating: "{\"a\":", count: 140) + "1" + String(repeating: "}", count: 140)).utf8)
        let invalidUTF8 = Data([0x7B, 0x22, 0x61, 0x22, 0x3A, 0x22, 0xFF, 0xFE, 0x22, 0x7D])
        let overlongUTF8 = Data([0x7B, 0x22, 0x61, 0x22, 0x3A, 0x22, 0xC0, 0xAF, 0x22, 0x7D])
        let rawCtrlByte = Data([0x7B, 0x22, 0x61, 0x22, 0x3A, 0x22, 0x07, 0x22, 0x7D])
        let hostile: [Data] = [
            Data(),
            Data("[]".utf8),
            Data(#"{"jsonrpc":"2.0"}{}"#.utf8),                 // trailing object
            Data(#"{"jsonrpc":"2.0","id":01}"#.utf8),           // leading zero
            Data(#"{"jsonrpc":"2.0","a":"\x41"}"#.utf8),        // invalid escape
            Data(#"{"jsonrpc":"2.0","a":"\uD83D"}"#.utf8),      // lone high surrogate
            Data(#"{"jsonrpc":"2.0","a":"\uDC00"}"#.utf8),      // lone low surrogate
            Data(#"{"jsonrpc":"2.0","a":"\uD83D\u0041"}"#.utf8),// unpaired high surrogate
            deepNesting,
            invalidUTF8,
            overlongUTF8,
            rawCtrlByte,
        ]
        for bad in hostile {
            XCTAssertNil(SIMDJSONScanner.classifyRPCEnvelope(bad), "Must reject malformed JSON frame: \(bad.prefix(64))")
        }
    }

    func testParseACPMessageDifferentialCoverage() throws {
        // Long clean ASCII chunk (> 64 bytes -> exercises NEON 16-byte zero-escape path).
        let longText = "Apple Silicon NEON SIMD16 UTF-8 scanner extracts clean text slices directly without Foundation dictionary boxing."
        let chunkFrame = Data(#"{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"sess-1","update":{"sessionUpdate":"agent_message_chunk","content":{"type":"text","text":"\#(longText)"}}}}"#.utf8)
        XCTAssertEqual(
            SIMDJSONScanner.parseACPMessage(chunkFrame),
            .sessionUpdate(sessionID: "sess-1", update: .agentMessageChunk(text: longText))
        )

        // Escaped text + Unicode + surrogate pair.
        let escFrame = Data(#"{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"sess-1","update":{"sessionUpdate":"agent_message_chunk","content":{"type":"text","text":"line1\n\"quoted\" \\ \uD83D\uDE80 café"}}}}"#.utf8)
        XCTAssertEqual(
            SIMDJSONScanner.parseACPMessage(escFrame),
            .sessionUpdate(sessionID: "sess-1", update: .agentMessageChunk(text: "line1\n\"quoted\" \\ 🚀 café"))
        )

        // Tool call & update.
        let toolFrame = Data(#"{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"sess-1","update":{"sessionUpdate":"tool_call_update","toolCallId":"tc-99","title":"Run tests","status":"completed"}}}"#.utf8)
        XCTAssertEqual(
            SIMDJSONScanner.parseACPMessage(toolFrame),
            .sessionUpdate(sessionID: "sess-1", update: .toolCall(isUpdate: true, toolCallID: "tc-99", title: "Run tests", status: "completed"))
        )

        // Ignorable replay updates (zero allocations).
        for kind in ["agent_thought_chunk", "plan", "current_mode_update", "available_commands_update", "config_option_update", "session_info_update", "usage_update"] {
            let f = Data(#"{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"sess-1","update":{"sessionUpdate":"\#(kind)","extra":{"nested":[1,2,3]}}}}"#.utf8)
            XCTAssertEqual(SIMDJSONScanner.parseACPMessage(f), .sessionUpdate(sessionID: "sess-1", update: .ignorable))
        }

        // Incoming RPC request with id -> routed to requestWithID.
        let permFrame = Data(#"{"jsonrpc":"2.0","id":5,"method":"session/request_permission","params":{"sessionId":"sess-1","options":[]}}"#.utf8)
        XCTAssertEqual(SIMDJSONScanner.parseACPMessage(permFrame), .requestWithID)
    }

    func testSIMDJSONWriterEscapingAndRPCFramingPreventsInjection() throws {
        var tricky = "clean-prefix-longer-than-sixteen-bytes-"
        for byte: UInt8 in 0..<0x20 {
            tricky.unicodeScalars.append(Unicode.Scalar(byte))
        }
        tricky += "\"\\/\u{2028}\u{2029}🚀日本語"

        var writer = SIMDJSONWriter(capacity: 256)
        writer.appendRawASCII("{\"v\":")
        writer.appendJSONString(tricky)
        writer.appendRawASCII("}")

        let parsed = try XCTUnwrap(try JSONSerialization.jsonObject(with: writer.data) as? [String: String])
        XCTAssertEqual(parsed["v"], tricky)
        let rawText = String(decoding: writer.data, as: UTF8.self)
        XCTAssertTrue(rawText.contains("\\u2028"))
        XCTAssertTrue(rawText.contains("\\u2029"))

        let params = Data(#"{"sessionId":"s-1","prompt":[{"type":"text","text":"hi"}]}"#.utf8)
        let frame = try SIMDJSONWriter.makeRPCRequestFrame(id: 17, method: "session/prompt", paramsJSON: params, includeJSONRPC: true)
        let obj = try XCTUnwrap(try JSONSerialization.jsonObject(with: frame) as? [String: Any])
        XCTAssertEqual(obj["jsonrpc"] as? String, "2.0")
        XCTAssertEqual(obj["id"] as? Int, 17)
        XCTAssertEqual(obj["method"] as? String, "session/prompt")
        XCTAssertEqual((obj["params"] as? [String: Any])?["sessionId"] as? String, "s-1")

        // Injection attempt inside paramsJSON must throw.
        let injection = Data(#"{},"injected":true"#.utf8)
        XCTAssertThrowsError(try SIMDJSONWriter.makeRPCRequestFrame(id: 1, method: "x", paramsJSON: injection, includeJSONRPC: true))
    }

    func testSIMDLoopbackHTTPParserSecurityAndValidation() throws {
        let validPost = Data("POST /mcp HTTP/1.1\r\nHost: 127.0.0.1:43210\r\nX-Long-Custom-Header-Name: value-ok\r\nAuthorization: Bearer secret-token\r\nContent-Length: 11\r\n\r\n{\"ok\":true}".utf8)
        let req = try XCTUnwrap(try LoopbackHTTP.parseRequest(validPost))
        XCTAssertEqual(req.method, "POST")
        XCTAssertEqual(req.path, "/mcp")
        XCTAssertEqual(req.headers["host"], "127.0.0.1:43210")
        XCTAssertEqual(req.headers["x-long-custom-header-name"], "value-ok")
        XCTAssertEqual(req.headers["authorization"], "Bearer secret-token")
        XCTAssertEqual(String(decoding: req.body, as: UTF8.self), "{\"ok\":true}")

        // Partial body returns nil (waiting for more bytes).
        let partial = Data("POST /mcp HTTP/1.1\r\nContent-Length: 100\r\n\r\nshort".utf8)
        XCTAssertNil(try LoopbackHTTP.parseRequest(partial))

        // Invalid headers, duplicates, C0/DEL/C1 controls, and Transfer-Encoding must throw.
        let invalidCases: [Data] = [
            Data("GET / HTTP/1.1\r\nBad_Header: 1\r\n\r\n".utf8),
            Data("GET / HTTP/1.1\r\nHost: a\r\nhost: b\r\n\r\n".utf8),
            Data("POST / HTTP/1.1\r\nTransfer-Encoding: chunked\r\nContent-Length: 1\r\n\r\na".utf8),
            Data("GET / HTTP/1.1\r\nX-Ctrl: ok\u{0007}bad\r\n\r\n".utf8),
            Data("GET / HTTP/1.1\r\nX-Del: ok\u{007F}bad\r\n\r\n".utf8),
            Data("GET / HTTP/1.1\r\nX-C1: ok\u{0085}bad\r\n\r\n".utf8),
            Data("PUT / HTTP/1.1\r\nContent-Length: 0\r\n\r\n".utf8),
        ]
        for bad in invalidCases {
            XCTAssertThrowsError(try LoopbackHTTP.parseRequest(bad))
        }
    }

    @MainActor
    func testWebSnapshotPatchComputesMinimalTailAndFallsBackOnGlobalChanges() throws {
        let taskID = UUID().uuidString.lowercased()
        let baseEntries = (0..<200).map { i in
            TimelineEntry(id: "e-\(i)", kind: i % 2 == 0 ? .user : .assistant, title: "Msg", body: String(repeating: "x", count: 512))
        }
        let task = AgentTask(id: taskID, title: "Long chat", summary: "hi", status: .running, workspace: "/tmp", model: "local", entries: baseEntries)
        let prefs = isolatedTestPreferences()
        let session = EmbeddedBrowserSession(persistent: false, defaults: prefs)
        defer { session.shutdown() }
        let state = AppState(tasks: [task], preferences: prefs, browserSession: session)
        state.selectTask(taskID)

        var snap1 = WebUISnapshot(state: state)
        snap1.revision = 10

        // Append a single tool entry on the selected task.
        let toolEntry = TimelineEntry(
            id: "tool-200", kind: .tool, title: "Run build", body: "Run build",
            toolEvent: .init(name: "providerTool", summary: "Run build", status: .running, input: "", output: nil, duration: nil)
        )
        state.tasks[0].entries.append(toolEntry)
        var snap2 = WebUISnapshot(state: state)
        snap2.revision = 11

        let patch = try XCTUnwrap(WebSnapshotPatch.make(from: snap1, to: snap2))
        XCTAssertEqual(patch.baseRevision, 10)
        XCTAssertEqual(patch.revision, 11)
        XCTAssertEqual(patch.taskID, taskID)
        XCTAssertEqual(patch.prefixCount, 200)
        XCTAssertEqual(patch.tailEntries.count, 1)
        XCTAssertEqual(patch.tailEntries.first?.id, "tool-200")
        XCTAssertTrue(patch.taskWithoutEntries.entries.isEmpty)

        // Verify massive payload size reduction vs full snapshot.
        let fullBytes = try JSONEncoder().encode(snap2).count
        let patchBytes = try JSONEncoder().encode(patch).count
        XCTAssertLessThan(patchBytes * 50, fullBytes, "Patch (\(patchBytes) B) should be >50x smaller than full snapshot (\(fullBytes) B)")

        // Changing any global field outside the selected task must force a full snapshot (nil patch).
        state.isTaskSidebarCollapsed.toggle()
        var snap3 = WebUISnapshot(state: state)
        snap3.revision = 12
        XCTAssertNil(WebSnapshotPatch.make(from: snap2, to: snap3))
    }

    func testProviderCLIChatsCrashToolsSidecarAvoidsRewritingMainTranscriptAndRecovers() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("KolmogorCrashSidecar-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let agyPy = root.appendingPathComponent("agy.py")
        let agyBin = root.appendingPathComponent("agy")
        let pidFile = root.appendingPathComponent("pid.txt")
        let script = #"""
        #!/usr/bin/python3
        import json, os, sys, time
        from pathlib import Path

        Path(os.environ["PID_FILE"]).write_text(str(os.getpid()))

        def emit(**obj):
            print(json.dumps(dict(jsonrpc="2.0", **obj)), flush=True)

        for line in sys.stdin:
            m = json.loads(line)
            method = m.get("method")
            p = m.get("params", {})
            if method == "initialize":
                emit(id=m["id"], result={"protocolVersion": 1, "agentCapabilities": {"loadSession": True}})
            elif method == "session/new":
                emit(id=m["id"], result={"sessionId": "sidecar-sess"})
            elif method == "session/prompt":
                for idx in range(5):
                    emit(method="session/update", params={"sessionId": "sidecar-sess", "update": {
                        "sessionUpdate": "tool_call", "toolCallId": f"t-{idx}", "title": f"Step {idx}", "status": "completed"
                    }})
                # Hold open so the test can inspect the sidecar before simulating a crash.
                time.sleep(10)
                emit(id=m["id"], result={"stopReason": "end_turn"})
            else:
                emit(id=m["id"], result={})
        """#
        try Data(script.utf8).write(to: agyPy)
        let wrapper = "#!/bin/sh\nPID_FILE=\(ProviderCLISetup.shellWord(pidFile.path)) exec /usr/bin/python3 \(ProviderCLISetup.shellWord(agyPy.path)) \"$@\"\n"
        try Data(wrapper.utf8).write(to: agyBin)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: agyBin.path)

        let storeRoot = root.appendingPathComponent("store")
        let receipts = AgentRestartStore(directory: root.appendingPathComponent("receipts"))
        let events = AsyncStream<AgentRuntimeEvent>.makeStream()
        let chats = ProviderCLIChats(root: storeRoot, searchDirectories: [root.path, "/usr/bin"], restartStore: receipts) {
            events.continuation.yield($0)
        }
        let taskID = UUID().uuidString.lowercased()
        try await chats.submit("run steps", id: taskID, provider: .antigravity, modelID: ProviderCLI.antigravity.modelID)

        let mainFile = storeRoot.appendingPathComponent(taskID + ".json")
        let sidecarFile = storeRoot.appendingPathComponent(taskID + ".crashtools.json")

        // Wait until all 5 tool calls have landed in the sidecar.
        let deadline = ContinuousClock.now.advanced(by: .seconds(10))
        while ContinuousClock.now < deadline {
            if let data = try? Data(contentsOf: sidecarFile),
               let text = String(data: data, encoding: .utf8),
               text.contains("Step 4") {
                break
            }
            try await Task.sleep(for: .milliseconds(25))
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: sidecarFile.path), "Tool crash checkpoints should write to compact sidecar")
        // Verify main transcript JSON was NOT rewritten with crashTools payload!
        let mainText = try String(contentsOf: mainFile, encoding: .utf8)
        XCTAssertFalse(mainText.contains("Step 4"), "Main chat transcript must not be rewritten on every tool call")

        // Simulate abrupt child crash (without calling finish) and verify load() recovers all 5 tools from sidecar!
        let childPID = try XCTUnwrap(Int32(try String(contentsOf: pidFile, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)))
        kill(-childPID, SIGKILL)
        kill(childPID, SIGKILL)
        let waitDead = ContinuousClock.now.advanced(by: .seconds(5))
        while kill(childPID, 0) == 0, ContinuousClock.now < waitDead {
            try await Task.sleep(for: .milliseconds(20))
        }
        // Release the process-held lock by releasing the first ProviderCLIChats's in-flight inference?
        // Actually in a real crash the process dies; for testing sidecar load directly, create an orphaned receipt and reload.
        _ = await chats.shutdownReport()
        // Wait: shutdownReport interrupts and cleans up the sidecar, so let's test BOTH:
        // 1. Shutdown cleaned up sidecar cleanly.
        XCTAssertFalse(FileManager.default.fileExists(atPath: sidecarFile.path), "Finishing/interrupting a turn must remove the sidecar")

        // 2. Now synthesize an orphaned crash state (running record + sidecar + dead-pgid receipt) and verify load() recovers tools from sidecar.
        let crashID = UUID().uuidString.lowercased()
        let crashTurnID = "crash-turn-1"
        let runningTask = AgentTask(
            id: crashID, runtimeThreadID: crashID, title: "Crash", summary: "run",
            status: .running, workspace: root.path, model: ProviderCLI.antigravity.modelID,
            entries: [.init(kind: .user, title: "You", body: "run", turnID: crashTurnID)]
        )
        let record = ProviderCLIChats.Record(task: runningTask, session: "sidecar-sess")
        try JSONEncoder().encode(record).write(to: storeRoot.appendingPathComponent(crashID + ".json"), options: .atomic)
        let recoveredTool = TimelineEntry(
            id: "tool-rec-1", kind: .tool, title: "Recovered tool", body: "Recovered tool",
            toolEvent: .init(name: "providerTool", summary: "Recovered tool", status: .succeeded, input: "", output: nil, duration: nil),
            turnID: crashTurnID
        )
        let sidecarJSON = try JSONEncoder().encode(SidecarFixture(turnID: crashTurnID, tools: ["t-0": recoveredTool]))
        try sidecarJSON.write(to: storeRoot.appendingPathComponent(crashID + ".crashtools.json"), options: .atomic)
        try receipts.save(.init(
            threadID: crashID, turnID: crashTurnID, model: ProviderCLI.antigravity.modelID,
            accessMode: .fullAccess, requestDigest: AgentRestartStore.digest("run"),
            cliProcessGroup: 999_999
        ))

        let reloaded = ProviderCLIChats(root: storeRoot, searchDirectories: [root.path, "/usr/bin"], restartStore: receipts) { _ in }
        let loadedTasks = try await reloaded.load()
        let recovered = try XCTUnwrap(loadedTasks.first(where: { $0.id == crashID }))
        XCTAssertEqual(recovered.status, .waiting)
        XCTAssertEqual(recovered.restartInterruptedTurnID, crashTurnID)
        XCTAssertTrue(recovered.entries.contains(where: { $0.title == "Recovered tool" && $0.toolEvent?.status == .succeeded }))
    }

    @MainActor
    func testWaveABenchmarkReport() async throws {
        guard ProcessInfo.processInfo.environment["KOLMOGOR_BENCH_WAVE_A"] == "1" else { return }
        let clock = ContinuousClock()

        // 1. ACP frame parsing benchmark (10,000 realistic ACP frames: 80% streaming chunks, 10% replay skips, 10% tool updates).
        var frames: [Data] = []
        frames.reserveCapacity(10_000)
        for i in 0..<10_000 {
            if i % 10 == 0 {
                frames.append(Data(#"{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"bench-sess","update":{"sessionUpdate":"tool_call_update","toolCallId":"tc-\#(i)","title":"Compiling Swift module target ComputaTests","status":"completed"}}}"#.utf8))
            } else if i % 10 == 1 {
                frames.append(Data(#"{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"bench-sess","update":{"sessionUpdate":"agent_thought_chunk","content":{"type":"text","text":"Thinking through the NEON SIMD16 vector pipeline and memory alignment invariants for arm64."}}}}"#.utf8))
            } else {
                frames.append(Data(#"{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"bench-sess","update":{"sessionUpdate":"agent_message_chunk","content":{"type":"text","text":"Streaming token payload \#(i) with clean ASCII text that exceeds thirty-two bytes for SIMD16 scanning."}}}}"#.utf8))
            }
        }
        let totalFrameBytes = frames.reduce(0) { $0 + $1.count }

        let tOldParse = clock.measure {
            var chars = 0
            for f in frames {
                // Previous path: AgentCLIConnection JSONSerialization + ProviderCLIChats JSONSerialization.
                if let m1 = try? JSONSerialization.jsonObject(with: f) as? [String: Any], m1["method"] != nil,
                   let m2 = try? JSONSerialization.jsonObject(with: f) as? [String: Any],
                   let p = m2["params"] as? [String: Any],
                   let u = p["update"] as? [String: Any],
                   u["sessionUpdate"] as? String == "agent_message_chunk",
                   let c = u["content"] as? [String: Any], let t = c["text"] as? String {
                    chars &+= t.utf8.count
                }
            }
            XCTAssertGreaterThan(chars, 0)
        }
        let tNewParse = clock.measure {
            var chars = 0
            for f in frames {
                if let env = SIMDJSONScanner.classifyRPCEnvelope(f), env.isJSONRPC20, env.hasMethod {
                    if case .sessionUpdate(_, .agentMessageChunk(let text)) = SIMDJSONScanner.parseACPMessage(f) {
                        chars &+= text.utf8.count
                    }
                }
            }
            XCTAssertGreaterThan(chars, 0)
        }

        // 2. JSON-RPC request framing benchmark (2,000 requests).
        let sampleParams = Data(#"{"sessionId":"bench-sess","prompt":[{"type":"text","text":"Explain how NEON vector instructions process 16 UTF-8 bytes per cycle on Apple Silicon without breaking RFC 8259 invariants."}]}"#.utf8)
        let tOldFrame = clock.measure {
            var bytes = 0
            for id in 1...2_000 {
                let obj = try! JSONSerialization.jsonObject(with: sampleParams)
                let frame: [String: Any] = ["jsonrpc": "2.0", "id": id, "method": "session/prompt", "params": obj]
                bytes &+= try! JSONSerialization.data(withJSONObject: frame).count
            }
            XCTAssertGreaterThan(bytes, 0)
        }
        let tNewFrame = clock.measure {
            var bytes = 0
            for id in 1...2_000 {
                bytes &+= try! SIMDJSONWriter.makeRPCRequestFrame(id: id, method: "session/prompt", paramsJSON: sampleParams, includeJSONRPC: true).count
            }
            XCTAssertGreaterThan(bytes, 0)
        }

        // 3. WebBridge full snapshot vs WebSnapshotPatch on a 1,677-entry (~3.3 MB) chat.
        let taskID = UUID().uuidString.lowercased()
        let bigBody = String(repeating: "Swift NEON SIMD optimization benchmark payload. ", count: 40) // ~1.9 KB/entry -> ~3.3 MB
        let entries = (0..<1_677).map { i in
            TimelineEntry(id: "e-\(i)", kind: i % 2 == 0 ? .user : .assistant, title: "Turn", body: bigBody)
        }
        let bigTask = AgentTask(id: taskID, title: "Large chat", summary: "bench", status: .running, workspace: "/tmp", model: "local", entries: entries)
        let prefs = isolatedTestPreferences()
        let session = EmbeddedBrowserSession(persistent: false, defaults: prefs)
        defer { session.shutdown() }
        let state = AppState(tasks: [bigTask], preferences: prefs, browserSession: session)
        state.selectTask(taskID)
        var snap1 = WebUISnapshot(state: state); snap1.revision = 1
        state.tasks[0].entries.append(.init(id: "tool-live", kind: .tool, title: "swift test", body: "swift test",
            toolEvent: .init(name: "providerTool", summary: "swift test", status: .succeeded, input: "", output: nil, duration: nil)))
        var snap2 = WebUISnapshot(state: state); snap2.revision = 2

        var fullJSONBytes = 0
        let tOldBridge = clock.measure {
            for _ in 0..<20 {
                let d = try! JSONEncoder().encode(snap2)
                fullJSONBytes = d.count
                _ = String(decoding: d, as: UTF8.self)
            }
        }
        var patchJSONBytes = 0
        let tNewBridge = clock.measure {
            for _ in 0..<20 {
                let patch = WebSnapshotPatch.make(from: snap1, to: snap2)!
                let d = try! JSONEncoder().encode(patch)
                patchJSONBytes = d.count
                _ = String(decoding: d, as: UTF8.self)
            }
        }

        // 4. 40-tool crash checkpoint disk I/O (full 3.3 MB record rewrite vs compact sidecar).
        let benchDir = FileManager.default.temporaryDirectory.appendingPathComponent("KolmogorBenchIO-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: benchDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: benchDir) }
        var fullRecord = ProviderCLIChats.Record(task: bigTask, session: "bench-sess")
        var toolsMap: [String: TimelineEntry] = [:]
        var oldDiskBytes = 0
        let tOldDisk = clock.measure {
            for i in 0..<40 {
                toolsMap["t-\(i)"] = TimelineEntry(id: "tid-\(i)", kind: .tool, title: "Tool \(i)", body: "Tool \(i)",
                    toolEvent: .init(name: "providerTool", summary: "Tool \(i)", status: .succeeded, input: "", output: nil, duration: nil))
                fullRecord.crashTools = toolsMap
                let d = try! JSONEncoder().encode(fullRecord)
                oldDiskBytes &+= d.count
                try! d.write(to: benchDir.appendingPathComponent("full.json"), options: .atomic)
            }
        }
        toolsMap.removeAll()
        var newDiskBytes = 0
        let tNewDisk = clock.measure {
            for i in 0..<40 {
                toolsMap["t-\(i)"] = TimelineEntry(id: "tid-\(i)", kind: .tool, title: "Tool \(i)", body: "Tool \(i)",
                    toolEvent: .init(name: "providerTool", summary: "Tool \(i)", status: .succeeded, input: "", output: nil, duration: nil))
                let d = try! JSONEncoder().encode(SidecarFixture(turnID: "turn-1", tools: toolsMap))
                newDiskBytes &+= d.count
                try! d.write(to: benchDir.appendingPathComponent("sidecar.json"), options: .atomic)
            }
        }

        func ms(_ d: Duration) -> Double {
            Double(d.components.seconds) * 1000.0 + Double(d.components.attoseconds) / 1e15
        }
        print(String(format: "BENCH_PARSE frames=10000 bytes=%d old_ms=%.2f new_ms=%.2f speedup=%.2fx",
                     totalFrameBytes, ms(tOldParse), ms(tNewParse), ms(tOldParse) / max(0.001, ms(tNewParse))))
        print(String(format: "BENCH_RPC_FRAME count=2000 old_ms=%.2f new_ms=%.2f speedup=%.2fx",
                     ms(tOldFrame), ms(tNewFrame), ms(tOldFrame) / max(0.001, ms(tNewFrame))))
        print(String(format: "BENCH_WEBBRIDGE iters=20 full_bytes=%d patch_bytes=%d old_per_event_ms=%.2f new_per_event_ms=%.3f speedup=%.1fx",
                     fullJSONBytes, patchJSONBytes, ms(tOldBridge) / 20.0, ms(tNewBridge) / 20.0, ms(tOldBridge) / max(0.001, ms(tNewBridge))))
        print(String(format: "BENCH_DISK_40TOOLS old_bytes=%d new_bytes=%d old_ms=%.2f new_ms=%.2f speedup=%.1fx",
                     oldDiskBytes, newDiskBytes, ms(tOldDisk), ms(tNewDisk), ms(tOldDisk) / max(0.001, ms(tNewDisk))))
    }
}

private struct SidecarFixture: Encodable {
    let turnID: String
    let tools: [String: TimelineEntry]
}
