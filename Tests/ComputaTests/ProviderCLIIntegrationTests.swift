import Darwin
import Foundation
import XCTest
@testable import Computa

final class ProviderCLIIntegrationTests: XCTestCase {
    @MainActor
    func testProviderSetupStartsDirectlyOnTTYWithoutReadingLoginStartup() async throws {
        let fm = FileManager.default
        let home = fm.temporaryDirectory.appendingPathComponent("setup fixture's \(UUID())")
        try fm.createDirectory(at: home, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: home) }
        let profile = home.appendingPathComponent("provider home")
        // Model the actual failure: a shell plugin prompts before reading the
        // command. A correctly launched install/sign-in never sources this.
        try "echo invoked > \"$HOME/interactive-startup\"; read -k 1 reply\n".write(
            to: home.appendingPathComponent(".zshrc"), atomically: true, encoding: .utf8)
        let literal = "with spaces, 'quotes' and $(false)"
        let check = #"""
        [ -t 0 ] && [ -t 1 ] && [ "$PWD" = "$HOME" ] && [ "$CODEX_HOME" = "$HOME/provider home" ] || exit 2
        printf 'fixture-ready\n'
        IFS= read -r answer || exit 3
        printf '%s:%s' "$1" "$answer" > "$HOME/received"
        exit "$2"
        """#
        for code in [0, 7] {
            var setupDirectory: URL?
            do {
                try await ProviderCLISetup.runInTerminal(arguments: ["/bin/sh", "-c", check, "fixture", literal, String(code)],
                                                         profile: profile, home: home) { document in
                    setupDirectory = document.deletingLastPathComponent()
                    XCTAssertEqual(document.pathExtension, "terminal")
                    let settings = try XCTUnwrap(PropertyListSerialization.propertyList(
                        from: Data(contentsOf: document), format: nil) as? [String: Any])
                    XCTAssertEqual(settings["type"] as? String, "Window Settings")
                    XCTAssertEqual(settings["RunCommandAsShell"] as? Bool, true)
                    let executable = try XCTUnwrap(settings["CommandString"] as? String)
                    XCTAssertEqual(executable, document.deletingLastPathComponent().appendingPathComponent("setup").path)
                    // Run the exact configured executable as a terminal's child
                    // on a real PTY, without opening a user's Terminal window.
                    func run() throws -> Int32 {
                        let child = Process()
                        child.executableURL = URL(fileURLWithPath: "/usr/bin/expect")
                        child.arguments = ["-c", #"""
                        set timeout 5
                        spawn -noecho $env(SETUP_FIXTURE)
                        expect {
                            -exact "fixture-ready" { send -- "interactive answer\r"; exp_continue }
                            timeout { close; exit 124 }
                            eof {}
                        }
                        exit [lindex [wait] 3]
                        """#]
                        child.environment = ["HOME": home.path, "ZDOTDIR": home.path, "SHELL": "/bin/zsh",
                                             "PATH": "/usr/bin:/bin", "TERM": "xterm-256color", "SETUP_FIXTURE": executable]
                        child.standardInput = FileHandle.nullDevice
                        child.standardOutput = FileHandle.nullDevice
                        child.standardError = FileHandle.nullDevice
                        try child.run()
                        child.waitUntilExit()
                        return child.terminationStatus
                    }
                    XCTAssertEqual(try run(), Int32(code))
                    XCTAssertEqual(try run(), 1, "A reopened profile must not repeat the provider operation")
                }
                XCTAssertEqual(code, 0)
            } catch ProviderCLISetup.Failure.command { XCTAssertEqual(code, 7) }
            XCTAssertEqual(try String(contentsOf: home.appendingPathComponent("received"), encoding: .utf8), literal + ":interactive answer")
            XCTAssertFalse(fm.fileExists(atPath: home.appendingPathComponent("interactive-startup").path))
            XCTAssertFalse(fm.fileExists(atPath: try XCTUnwrap(setupDirectory).path))
        }
    }

    @MainActor
    func testHeadlessSetupAndOAuthProcessRouteURLsToBuiltInBrowserWithoutTerminal() async throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("headless-setup-\(UUID())")
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }
        let profile = root.appendingPathComponent("profile")
        try fm.createDirectory(at: profile, withIntermediateDirectories: true)

        // Headless install succeeds with KOLMOGOR_HEADLESS=1 and no Terminal.
        let okMarker = root.appendingPathComponent("installed")
        try await ProviderCLISetup.runHeadless(
            arguments: ["/bin/sh", "-c", "[ \"$KOLMOGOR_HEADLESS\" = 1 ] && printf ok > \"$1\"", "sh", okMarker.path],
            profile: profile,
            home: root
        )
        XCTAssertEqual(try String(contentsOf: okMarker, encoding: .utf8), "ok")

        // Headless failure extracts an https:// guidance URL (e.g. Homebrew) and surfaces the error message.
        var surfacedURL: URL?
        do {
            try await ProviderCLISetup.runHeadless(
                arguments: ["/bin/sh", "-c", "echo 'Install Homebrew from https://brew.sh, then retry.'; exit 1"],
                profile: profile,
                home: root
            ) { url in surfacedURL = url }
            XCTFail("Expected non-zero headless install to fail")
        } catch ProviderCLISetup.Failure.message(let message) {
            XCTAssertEqual(message, "Install Homebrew from https://brew.sh, then retry.")
        }
        XCTAssertEqual(surfacedURL?.absoluteString, "https://brew.sh")

        // OAuth CLI login intercepts `open` and `$BROWSER` and routes URLs to Kolmogor's built-in browser.
        var opened: [String] = []
        let oauthScript = """
        open "https://auth.example.com/oauth?state=abc"
        "$BROWSER" "https://auth.example.com/oauth?state=abc"
        printf 'Visit https://auth.example.com/device to finish\\n'
        exit 0
        """
        try await ProviderCLISetup.runOAuthProcess(
            arguments: ["/bin/sh", "-c", oauthScript],
            profile: profile,
            home: root
        ) { url in opened.append(url.absoluteString) }
        XCTAssertEqual(opened, ["https://auth.example.com/oauth?state=abc", "https://auth.example.com/device"])
    }

    func testKilledACPHostResumesExactSessionWithoutRepeatingACompletedWrite() async throws {
        let fm = FileManager.default, env = ProcessInfo.processInfo.environment
        let root = env["KOLMOGOR_ACP_CRASH_FIXTURE"].map { URL(fileURLWithPath: $0) }
            ?? fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let store = AgentRestartStore(directory: root.appendingPathComponent("receipts"))
        let events = AsyncStream<AgentRuntimeEvent>.makeStream()
        let chats = ProviderCLIChats(root: root.appendingPathComponent("rows"), searchDirectories: [root.path, "/usr/bin"],
            restartStore: store) { events.continuation.yield($0) }
        let model = ProviderCLI.antigravity.modelID
        if env["KOLMOGOR_ACP_CRASH_FIXTURE"] != nil {
            let id = UUID().uuidString
            try await chats.submit("write once", id: id, provider: .antigravity, modelID: model)
            for await event in events.stream {
                if case .timelineEntryAppended(_, let entry) = event, entry.toolEvent?.status == .succeeded {
                    XCTAssertTrue(try store.pending().isEmpty) // Live owner holds the exclusive lock.
                    try Data(id.utf8).write(to: root.appendingPathComponent("ready"), options: .atomic)
                    try await Task.sleep(for: .seconds(40))
                    return XCTFail("Parent did not terminate the isolated fixture")
                }
            }
            return XCTFail("Fixture never reached its checkpoint")
        }
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }
        let helper = root.appendingPathComponent("agy")
        let script = #"""
        #!/usr/bin/python3
        import json, sys
        from pathlib import Path
        root=Path(__file__).parent
        def emit(v): print(json.dumps(dict(jsonrpc="2.0",**v)),flush=True)
        def update(kind,**v): emit({"method":"session/update","params":{"sessionId":"exact-session","update":dict(sessionUpdate=kind,**v)}})
        for line in sys.stdin:
            m=json.loads(line); method=m["method"]; p=m["params"]
            if method=="initialize": result={"protocolVersion":1,"agentCapabilities":{"loadSession":True}}
            elif method=="session/new": result={"sessionId":"exact-session"}
            elif method=="session/load":
                assert p["sessionId"]=="exact-session"
                update("user_message_chunk",content={"type":"text","text":"write once"})
                update("tool_call",toolCallId="only-write",title="Fixture write",status="completed")
                result={}
            elif method=="session/prompt":
                if p["prompt"][0]["text"]=="write once":
                    with (root/"writes").open("a") as f: f.write("one\n")
                    update("tool_call",toolCallId="only-write",title="Fixture write",status="completed")
                    continue
                assert "Continue the existing request" in p["prompt"][0]["text"]
                update("agent_message_chunk",content={"type":"text","text":"continued"})
                result={"stopReason":"end_turn"}
            else: result={}
            emit({"id":m["id"],"result":result})
        """#
        try script.write(to: helper, atomically: true, encoding: .utf8)
        try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: helper.path)
        let child = Process()
        child.executableURL = URL(fileURLWithPath: "/usr/bin/xcrun")
        child.arguments = ["xctest", "-XCTest", "ComputaTests.ProviderCLIIntegrationTests/testKilledACPHostResumesExactSessionWithoutRepeatingACompletedWrite",
                           Bundle(for: Self.self).bundleURL.path]
        child.environment = env.merging(["KOLMOGOR_ACP_CRASH_FIXTURE": root.path]) { _, b in b }
        try child.run()
        defer { if child.isRunning { child.terminate() } }
        let ready = root.appendingPathComponent("ready")
        for _ in 0..<400 where !fm.fileExists(atPath: ready.path) && child.isRunning { try await Task.sleep(for: .milliseconds(50)) }
        let id = try String(contentsOf: ready, encoding: .utf8)
        XCTAssertEqual(kill(child.processIdentifier, SIGKILL), 0)
        child.waitUntilExit()
        XCTAssertEqual(child.terminationReason, .uncaughtSignal)
        XCTAssertEqual(child.terminationStatus, SIGKILL)
        for _ in 0..<100 where try store.pending().isEmpty { try await Task.sleep(for: .milliseconds(50)) }
        let receipt = try XCTUnwrap(store.pending().first)
        let rows = try await chats.load()
        XCTAssertEqual(rows.first?.restartInterruptedTurnID, receipt.turnID)
        XCTAssertTrue(try store.claim(receipt))
        try await AgentRestartStore.$recoveringExternalTurn.withValue(receipt.turnID) {
            try await chats.submit(AgentRestartStore.continuation, id: id, provider: .antigravity, modelID: model)
        }
        let answer = try await Self.answer(events.stream, id: id) { _ in XCTFail("Unexpected approval") }
        XCTAssertEqual(answer, "continued")
        XCTAssertEqual(try String(contentsOf: root.appendingPathComponent("writes"), encoding: .utf8), "one\n")
        XCTAssertTrue(try store.pending().isEmpty)
        _ = await chats.shutdown()
    }

    func testACPReplayRefusesUncertainOrDifferentTurn() {
        var replay = ProviderCLIChats.RecoveryReplay()
        replay.observe(["sessionUpdate": "user_message_chunk", "content": ["type": "text", "text": "test"]])
        replay.observe(["sessionUpdate": "usage_update", "used": 1024, "size": 1048576])
        XCTAssertTrue(replay.confirms(prompt: "test", tools: [:]))
        XCTAssertFalse(replay.confirms(prompt: "other", tools: [:]))
        var settledFailReplay = replay
        settledFailReplay.observe(["sessionUpdate": "tool_call", "toolCallId": "f1", "status": "failed"])
        let settledFailEntry = TimelineEntry(id: "e1", kind: .tool, title: "Run manage_task", body: "Run manage_task",
            toolEvent: .init(name: "providerTool", summary: "Run manage_task", status: .failed, input: "",
                output: nil, duration: nil, recordedSettledFailure: true))
        XCTAssertTrue(settledFailReplay.confirms(prompt: "test", tools: ["f1": settledFailEntry]))
        let unsettledFailEntry = TimelineEntry(id: "e2", kind: .tool, title: "Run manage_task", body: "Run manage_task",
            toolEvent: .init(name: "providerTool", summary: "Run manage_task", status: .failed, input: "",
                output: nil, duration: nil, recordedSettledFailure: nil))
        XCTAssertFalse(settledFailReplay.confirms(prompt: "test", tools: ["f1": unsettledFailEntry]))
        var tool = replay
        tool.observe(["sessionUpdate": "tool_call", "toolCallId": "unknown", "status": "in_progress"])
        XCTAssertFalse(tool.confirms(prompt: "test", tools: [:]))
        replay.observe(["sessionUpdate": "agent_message_chunk", "content": ["type": "text", "text": "maybe finished"]])
        XCTAssertFalse(replay.confirms(prompt: "test", tools: [:]))
    }

    func testQuietTurnCanCompleteWhileControlRequestsStillTimeOut() async throws {
        let fixture = #"""
        import json, sys, time
        for line in sys.stdin:
            request = json.loads(line)
            time.sleep(0.2)
            print(json.dumps({"jsonrpc":"2.0", "id":request["id"], "result":{"stopReason":"end_turn"}}), flush=True)
        """#
        let conn = try AgentCLIConnection(executable: URL(fileURLWithPath: "/usr/bin/python3"),
            arguments: ["-c", fixture], directory: FileManager.default.temporaryDirectory,
            environment: ["PATH": "/usr/bin:/bin"]) { _ in }
        do {
            let params = Data("{}".utf8)
            let result = try await conn.request("session/prompt", params: params, timeout: nil)
            XCTAssertEqual(try JSONDecoder().decode([String: String].self, from: result)["stopReason"], "end_turn")
            do {
                _ = try await conn.request("initialize", params: params, timeout: .milliseconds(20))
                XCTFail("The control request did not time out")
            } catch AgentCLIError.protocolError(let reason) {
                XCTAssertEqual(reason, "The CLI timed out during initialize.")
            }
        } catch {
            await conn.close()
            throw error
        }
        await conn.close()
    }

    func testCurrentAndLegacyModelCatalog() {
        let current = AgentCLIModels(session: ["configOptions": [["id": "engine", "category": "model", "options": [
            ["group": "Group", "options": [["value": "p/m", "name": "My model"]]]]]]])
        XCTAssertEqual(current.configID, "engine")
        XCTAssertEqual(current.entries.first?.id, "p/m")
        XCTAssertEqual(AgentCLIModels(session: ["models": ["availableModels": [["modelId": "legacy", "name": "Legacy"]]]]).entries.first?.id, "legacy")
        XCTAssertEqual(ProviderCLI(modelID: "cli/opencode/model/p/m"), .opencode)
        XCTAssertNil(ProviderCLI(modelID: "cli/opencode/model/"))
        XCTAssertNil(ProviderCLI(modelID: "cli/codex/model/other"))
        XCTAssertNil(ProviderCLI(modelID: "cli/deepseek/default"))
        XCTAssertNil(ProviderCLI(modelID: "cli/gemini/default"))
    }

    func testThinkingEffortOptionParsingAcrossAntigravityAndClaude() {
        let antigravity = AgentCLIThinkingEffort(session: ["configOptions": [
            ["id": "model", "category": "model", "currentValue": "gemini-4-neon", "options": [["value": "gemini-4-neon", "name": "Gemini 4 Neon"]]],
            ["id": "thought_level", "category": "thought_level", "currentValue": "high", "options": [
                ["value": "low", "name": "Low"], ["value": "medium", "name": "Medium"],
                ["value": "high", "name": "High"], ["value": "xhigh", "name": "Extra"],
            ]],
        ]])
        XCTAssertEqual(antigravity?.configID, "thought_level")
        XCTAssertEqual(antigravity?.values, ["low", "medium", "high", "xhigh"])
        XCTAssertEqual(antigravity?.defaultValue, "high")
        XCTAssertNil(antigravity?.providerDefaultValue)

        let claude = AgentCLIThinkingEffort(session: ["configOptions": [
            ["id": "effort", "category": "thought_level", "currentValue": "default", "options": [
                ["value": "default", "name": "Default"], ["value": "low", "name": "Low"],
                ["value": "medium", "name": "Medium"], ["value": "high", "name": "High"], ["value": "max", "name": "Max"],
            ]],
        ]])
        XCTAssertEqual(claude?.configID, "effort")
        XCTAssertEqual(claude?.values, ["low", "medium", "high", "max"])
        XCTAssertNil(claude?.defaultValue)
        XCTAssertEqual(claude?.providerDefaultValue, "default")

        let claudeConfigured = AgentCLIThinkingEffort(session: ["configOptions": [
            ["id": "effort", "category": "thought_level", "currentValue": "medium", "options": [
                ["group": "Levels", "options": [["value": "default", "name": "Default"], ["value": "medium", "name": "Medium"], ["value": "medium", "name": "Medium"]]],
            ]],
        ]])
        XCTAssertEqual(claudeConfigured?.values, ["medium"])
        XCTAssertEqual(claudeConfigured?.defaultValue, "medium")
        XCTAssertEqual(claudeConfigured?.providerDefaultValue, "default")

        XCTAssertNil(AgentCLIThinkingEffort(session: ["configOptions": [
            ["id": "effort", "category": "thought_level", "currentValue": "default", "options": [["value": "default", "name": "Default"]]],
        ]]))
        XCTAssertNil(AgentCLIThinkingEffort(session: ["configOptions": [
            ["id": "mode", "category": "mode", "currentValue": "default", "options": [["value": "default", "name": "Default"]]],
        ]]))
    }

    @MainActor
    func testAntigravityAndClaudeThinkingEffortsDiscoverDispatchResetAndRestore() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let agyLog = root.appendingPathComponent("agy.log")
        let agyBin = root.appendingPathComponent("agy")
        let agyScript = #"""
        #!/usr/bin/python3
        import json, os, sys
        from pathlib import Path
        log_path = Path(os.environ["FIXTURE_LOG"])
        efforts_by_model = {
            "gemini-4-neon": ["low", "medium", "high", "xhigh"],
            "gemini-4-carbon": ["low", "medium", "high"],
            "gemini-pro-orchestrator": None,
            "gemini-3.8-flash": ["low", "medium", "high"],
        }
        state_path = Path(os.environ["FIXTURE_STATE"])
        def load_state():
            if state_path.exists(): return json.loads(state_path.read_text())
            return {"model": "gemini-4-neon", "thought": "high"}
        def save_state(st): state_path.write_text(json.dumps(st))
        def options_for(st):
            opts = [{
                "id": "model", "category": "model", "currentValue": st["model"],
                "options": [
                    {"value": "gemini-4-neon", "name": "Gemini 4 Neon"},
                    {"value": "gemini-4-carbon", "name": "Gemini 4 Carbon"},
                    {"value": "gemini-pro-orchestrator", "name": "Orchestrator"},
                    {"value": "gemini-3.8-flash", "name": "Gemini 3.8 Flash"},
                ],
            }]
            allowed = efforts_by_model.get(st["model"])
            if allowed:
                opts.append({
                    "id": "thought_level", "category": "thought_level", "currentValue": st["thought"],
                    "options": [{"value": v, "name": v.title()} for v in allowed],
                })
            return opts
        st = {"model": "gemini-4-neon", "thought": "high"}
        for line in sys.stdin:
            m = json.loads(line); method = m["method"]; p = m.get("params", {})
            if method == "initialize":
                result = {"protocolVersion": 1, "agentCapabilities": {"loadSession": True}}
            elif method == "session/new":
                st = {"model": "gemini-4-neon", "thought": "high"}
                result = {"sessionId": "agy-session", "configOptions": options_for(st)}
            elif method == "session/load":
                st = load_state()
                result = {"configOptions": options_for(st)}
            elif method == "session/set_config_option":
                cid, val = p["configId"], p["value"]
                if cid == "model":
                    st["model"] = val
                    allowed = efforts_by_model.get(val)
                    if not allowed: st["thought"] = None
                    elif st["thought"] not in allowed: st["thought"] = "high" if val == "gemini-4-neon" else "medium"
                elif cid == "thought_level":
                    allowed = efforts_by_model.get(st["model"]) or []
                    if val not in allowed:
                        print(json.dumps({"jsonrpc": "2.0", "id": m["id"], "error": {"code": -32602, "message": "Invalid effort"}}), flush=True)
                        continue
                    st["thought"] = val
                result = {"configOptions": options_for(st)}
            elif method == "session/prompt":
                save_state(st)
                with log_path.open("a") as f: f.write(json.dumps(st) + "\n")
                print(json.dumps({"jsonrpc": "2.0", "method": "session/update", "params": {
                    "sessionId": "agy-session",
                    "update": {"sessionUpdate": "agent_message_chunk", "content": {"type": "text", "text": f"{st['model']}:{st['thought']}"}},
                }}), flush=True)
                result = {"stopReason": "end_turn"}
            else:
                raise Exception(method)
            print(json.dumps({"jsonrpc": "2.0", "id": m["id"], "result": result}), flush=True)
        """#
        let agyWrapper = "#!/bin/sh\nFIXTURE_LOG=\(ProviderCLISetup.shellWord(agyLog.path)) FIXTURE_STATE=\(ProviderCLISetup.shellWord(root.appendingPathComponent("agy-state.json").path)) exec /usr/bin/python3 \(ProviderCLISetup.shellWord(root.appendingPathComponent("agy.py").path)) \"$@\"\n"
        try Data(agyScript.utf8).write(to: root.appendingPathComponent("agy.py"))
        try Data(agyWrapper.utf8).write(to: agyBin)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: agyBin.path)

        let claudeLog = root.appendingPathComponent("claude.log")
        let claudeBin = root.appendingPathComponent("claude")
        try Data("#!/bin/sh\nexit 0\n".utf8).write(to: claudeBin)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: claudeBin.path)
        let claudeAcpBin = root.appendingPathComponent("claude-agent-acp")
        let claudeScript = #"""
        #!/usr/bin/python3
        import json, os, sys
        from pathlib import Path
        log_path = Path(os.environ["FIXTURE_LOG"])
        state_path = Path(os.environ["FIXTURE_STATE"])
        efforts_by_model = {
            "haiku": None,
            "sonnet": ["default", "low", "medium", "high"],
            "opus": ["default", "low", "medium", "high", "max"],
        }
        def load_state():
            if state_path.exists(): return json.loads(state_path.read_text())
            return {"model": "haiku", "effort": "default"}
        def save_state(st): state_path.write_text(json.dumps(st))
        def options_for(st):
            opts = [{
                "id": "model", "category": "model", "currentValue": st["model"],
                "options": [
                    {"value": "haiku", "name": "Haiku"},
                    {"value": "sonnet", "name": "Sonnet"},
                    {"value": "opus", "name": "Opus"},
                ],
            }]
            allowed = efforts_by_model.get(st["model"])
            if allowed:
                opts.append({
                    "id": "effort", "category": "thought_level", "currentValue": st["effort"] if st["effort"] in allowed else "default",
                    "options": [{"value": v, "name": v.title()} for v in allowed],
                })
            return opts
        st = {"model": "haiku", "effort": "default"}
        for line in sys.stdin:
            m = json.loads(line); method = m["method"]; p = m.get("params", {})
            if method == "initialize":
                result = {"protocolVersion": 1, "agentCapabilities": {"loadSession": True}}
            elif method == "session/new":
                st = {"model": "haiku", "effort": "default"}
                result = {"sessionId": "claude-session", "configOptions": options_for(st)}
            elif method == "session/load":
                st = load_state()
                result = {"configOptions": options_for(st)}
            elif method == "session/set_config_option":
                cid, val = p["configId"], p["value"]
                if cid == "model":
                    st["model"] = val
                    allowed = efforts_by_model.get(val)
                    if not allowed or st["effort"] not in allowed: st["effort"] = "default"
                elif cid == "effort":
                    allowed = efforts_by_model.get(st["model"]) or []
                    if val not in allowed:
                        print(json.dumps({"jsonrpc": "2.0", "id": m["id"], "error": {"code": -32602, "message": "Invalid effort"}}), flush=True)
                        continue
                    st["effort"] = val
                result = {"configOptions": options_for(st)}
            elif method == "session/prompt":
                save_state(st)
                with log_path.open("a") as f: f.write(json.dumps(st) + "\n")
                print(json.dumps({"jsonrpc": "2.0", "method": "session/update", "params": {
                    "sessionId": "claude-session",
                    "update": {"sessionUpdate": "agent_message_chunk", "content": {"type": "text", "text": f"{st['model']}:{st['effort']}"}},
                }}), flush=True)
                result = {"stopReason": "end_turn"}
            else:
                raise Exception(method)
            print(json.dumps({"jsonrpc": "2.0", "id": m["id"], "result": result}), flush=True)
        """#
        let claudeWrapper = "#!/bin/sh\nFIXTURE_LOG=\(ProviderCLISetup.shellWord(claudeLog.path)) FIXTURE_STATE=\(ProviderCLISetup.shellWord(root.appendingPathComponent("claude-state.json").path)) exec /usr/bin/python3 \(ProviderCLISetup.shellWord(root.appendingPathComponent("claude-acp.py").path)) \"$@\"\n"
        try Data(claudeScript.utf8).write(to: root.appendingPathComponent("claude-acp.py"))
        try Data(claudeWrapper.utf8).write(to: claudeAcpBin)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: claudeAcpBin.path)

        var config = CodexAppServerRuntime.Configuration.localQwen
        config.codexHomePath = root.appendingPathComponent("store").path
        let runtime = SelectableCodexRuntime(configuration: config, providerCLISearchDirectories: [root.path, "/usr/bin"])
        let prefs = isolatedTestPreferences()
        let state = AppState(tasks: [], runtime: runtime, preferences: prefs)
        let listener = Task { @MainActor in
            for await event in runtime.events() { state.apply(event) }
        }
        defer { listener.cancel() }

        func connect(_ provider: ProviderCLI) async throws {
            state.connectModelProvider(route: provider.route)
            let deadline = ContinuousClock.now.advanced(by: .seconds(10))
            while state.providerCLISetups.first(where: { $0.route == provider.route })?.connected != true,
                  ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(20))
            }
            XCTAssertTrue(state.providerCLISetups.first(where: { $0.route == provider.route })?.connected == true)
        }

        func sendAndWait(taskID: String, prompt: String) async throws -> String {
            let previousCount = state.tasks.first(where: { $0.id == taskID })?.entries.count ?? 0
            let accepted = await state.submit(prompt: prompt, toTaskID: taskID)
            XCTAssertTrue(accepted)
            let deadline = ContinuousClock.now.advanced(by: .seconds(10))
            while ContinuousClock.now < deadline {
                if let task = state.tasks.first(where: { $0.id == taskID }), task.status == .completed, task.entries.count > previousCount {
                    return task.entries.last?.body ?? ""
                }
                if let task = state.tasks.first(where: { $0.id == taskID }), task.status == .failed {
                    XCTFail(task.entries.last?.body ?? "Turn failed")
                    break
                }
                try await Task.sleep(for: .milliseconds(20))
            }
            throw AgentCLIError.protocolError("Timed out waiting for reply")
        }

        // 1. Antigravity CLI discovery & sticky default preservation across non-thinking orchestrator model
        try await connect(.antigravity)
        let agyOptions = WebUISnapshot(state: state).modelOptions.filter { $0.id.hasPrefix("cli/antigravity/model/") }
        XCTAssertEqual(agyOptions.map(\.id), [
            "cli/antigravity/model/gemini-4-neon",
            "cli/antigravity/model/gemini-4-carbon",
            "cli/antigravity/model/gemini-pro-orchestrator",
            "cli/antigravity/model/gemini-3.8-flash",
        ])
        XCTAssertEqual(agyOptions.map(\.thinkingEfforts), [
            ["low", "medium", "high", "xhigh"],
            ["low", "medium", "high"],
            nil,
            ["low", "medium", "high"],
        ])
        XCTAssertEqual(agyOptions.map(\.defaultThinkingEffort), ["high", "high", nil, "high"])

        // Selection validation, explicit effort dispatch, default restoration, and stale effort rejection
        state.createTask()
        let agyTaskID = try XCTUnwrap(state.selectedTaskID)
        XCTAssertFalse(state.setTaskModel("cli/antigravity/model/gemini-4-carbon", taskID: agyTaskID, thinkingEffort: "xhigh"))
        XCTAssertFalse(state.setTaskModel("cli/antigravity/model/gemini-pro-orchestrator", taskID: agyTaskID, thinkingEffort: "low"))
        XCTAssertTrue(state.setTaskModel("cli/antigravity/model/gemini-4-neon", taskID: agyTaskID, thinkingEffort: "low"))
        let agyFirst = try await sendAndWait(taskID: agyTaskID, prompt: "first")
        XCTAssertEqual(agyFirst, "gemini-4-neon:low")

        do {
            try await runtime.submit(prompt: "invalid", toTaskID: agyTaskID,
                modelID: "cli/antigravity/model/gemini-4-carbon", accessMode: .askEveryTime, thinkingEffort: "xhigh")
            XCTFail("Accepted unsupported thinking effort on Antigravity CLI")
        } catch AgentRuntimeCapabilityError.thinkingEffortUnsupported { }

        XCTAssertTrue(state.setTaskModel("cli/antigravity/model/gemini-4-carbon", taskID: agyTaskID))
        let agySecond = try await sendAndWait(taskID: agyTaskID, prompt: "second")
        XCTAssertEqual(agySecond, "gemini-4-carbon:high")

        // Idle model+effort switch persists across relaunch for ProviderCLI chats
        XCTAssertTrue(state.setTaskModel("cli/antigravity/model/gemini-4-neon", taskID: agyTaskID, thinkingEffort: "xhigh"))

        // 2. Claude Code discovery starting from non-thinking Haiku, explicit "max", and reset to "default"
        try await connect(.claude)
        let claudeOptions = WebUISnapshot(state: state).modelOptions.filter { $0.id.hasPrefix("cli/claude/model/") }
        XCTAssertEqual(claudeOptions.map(\.id), [
            "cli/claude/model/haiku",
            "cli/claude/model/sonnet",
            "cli/claude/model/opus",
        ])
        XCTAssertEqual(claudeOptions.map(\.thinkingEfforts), [
            nil,
            ["low", "medium", "high"],
            ["low", "medium", "high", "max"],
        ])
        XCTAssertEqual(claudeOptions.map(\.defaultThinkingEffort), [nil, nil, nil])

        state.createTask()
        let claudeTaskID = try XCTUnwrap(state.selectedTaskID)
        XCTAssertFalse(state.setTaskModel("cli/claude/model/haiku", taskID: claudeTaskID, thinkingEffort: "low"))
        XCTAssertFalse(state.setTaskModel("cli/claude/model/sonnet", taskID: claudeTaskID, thinkingEffort: "max"))
        XCTAssertTrue(state.setTaskModel("cli/claude/model/opus", taskID: claudeTaskID, thinkingEffort: "max"))
        let claudeFirst = try await sendAndWait(taskID: claudeTaskID, prompt: "claude first")
        XCTAssertEqual(claudeFirst, "opus:max")

        XCTAssertTrue(state.setTaskModel("cli/claude/model/opus", taskID: claudeTaskID))
        let claudeSecond = try await sendAndWait(taskID: claudeTaskID, prompt: "claude default")
        XCTAssertEqual(claudeSecond, "opus:default")

        // Some ACP adapters list the same models even after the publisher signs
        // out. The picker should retire the stale catalog, not discard the chat.
        func setClaudeLogin(_ json: String, exit: Int) throws {
            let script = "#!/bin/sh\n[ \"$*\" = 'auth status --json' ] || exit 2\nprintf '%s\\n' "
                + ProviderCLISetup.shellWord(json) + "\nexit \(exit)\n"
            try Data(script.utf8).write(to: claudeBin)
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: claudeBin.path)
        }
        try setClaudeLogin(#"{"loggedIn":false,"authMethod":"none"}"#, exit: 1)
        state.connectModelProvider(route: ProviderCLI.claude.route)
        let limit = ContinuousClock.now + .seconds(10)
        while state.providerCLISetups.first(where: { $0.route == ProviderCLI.claude.route })?.checkStatus != .signInRequired,
              ContinuousClock.now < limit { try await Task.sleep(for: .milliseconds(20)) }
        let signedOut = try XCTUnwrap(state.providerCLISetups.first { $0.route == ProviderCLI.claude.route })
        XCTAssertEqual(signedOut.checkStatus, .signInRequired)
        XCTAssertFalse(signedOut.connected)
        XCTAssertFalse(state.setDefaultModel("cli/claude/model/haiku"))
        XCTAssertEqual(state.selectedTask?.model, "cli/claude/model/opus")
        try setClaudeLogin(#"{"loggedIn":true,"authMethod":"claude.ai"}"#, exit: 0)
        try await connect(.claude)
        XCTAssertTrue(state.setDefaultModel("cli/claude/model/haiku"))

        let stopped = await runtime.shutdown()
        XCTAssertTrue(stopped.succeeded, stopped.issues.joined(separator: ", "))

        let reopened = SelectableCodexRuntime(configuration: config, providerCLISearchDirectories: [root.path, "/usr/bin"])
        let chats = try await reopened.loadTasks()
        let relaunched = AppState(tasks: [], runtime: nil, preferences: prefs)
        relaunched.replaceTasks(with: chats)
        let restoredAgy = try XCTUnwrap(relaunched.tasks.first { $0.id == agyTaskID })
        XCTAssertEqual(restoredAgy.model, "cli/antigravity/model/gemini-4-neon")
        XCTAssertEqual(restoredAgy.thinkingEffort, "xhigh")
        let restoredClaude = try XCTUnwrap(relaunched.tasks.first { $0.id == claudeTaskID })
        XCTAssertEqual(restoredClaude.model, "cli/claude/model/opus")
        XCTAssertNil(restoredClaude.thinkingEffort)
        _ = await reopened.shutdown()
    }

    func testOnlyAcknowledgedACPInterruptionsWithSettledToolsResume() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let executable = root.appendingPathComponent("agy")
        let source = #"""
        #!/usr/bin/python3
        import json, sys, uuid
        from pathlib import Path
        def emit(obj): print(json.dumps(dict(jsonrpc="2.0", **obj)),flush=True)
        def update(change): emit({"method":"session/update","params":{"sessionId":session,"update":change}})
        for line in sys.stdin:
            m=json.loads(line); method=m["method"]; p=m.get("params",{})
            if method=="initialize": result={"protocolVersion":1,"agentCapabilities":{"loadSession":True}}
            elif method=="session/new": session=str(uuid.uuid4()); result={"sessionId":session}
            elif method=="session/load": session=p["sessionId"]; result={}
            elif method=="session/prompt":
                word=p["prompt"][0]["text"]; pending=m["id"]
                with (Path(__file__).parent/"dispatch.jsonl").open("a") as f: f.write(json.dumps([session,word])+"\n")
                if word in ("safe","unconfirmed","noack","manual"):
                    if word in ("safe","unconfirmed"):
                        with (Path(__file__).parent/word).open("a") as f: f.write("one\n")
                        update({"sessionUpdate":"tool_call","toolCallId":"write","title":"Synthetic write","status":"in_progress"})
                        if word=="safe": update({"sessionUpdate":"tool_call_update","toolCallId":"write","status":"completed"})
                    update({"sessionUpdate":"agent_message_chunk","content":{"type":"text","text":"ready"}})
                    continue
                update({"sessionUpdate":"agent_message_chunk","content":{"type":"text","text":"resumed "+session}})
                result={"stopReason":"end_turn"}
            elif method=="session/cancel":
                if word!="noack": emit({"id":pending,"result":{"stopReason":"cancelled"}})
                continue
            else: raise Exception(method)
            emit({"id":m["id"],"result":result})
        """#
        try Data(source.utf8).write(to: executable)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)
        let channel = AsyncStream<AgentRuntimeEvent>.makeStream()
        let store = root.appendingPathComponent("store")
        let chats = ProviderCLIChats(root: store, searchDirectories: [root.path, "/usr/bin"]) { channel.continuation.yield($0) }
        var ids = [String: String]()
        for word in ["safe", "unconfirmed", "noack", "manual"] {
            let id = UUID().uuidString
            ids[word] = id
            try await chats.submit(word, id: id, provider: .antigravity, modelID: ProviderCLI.antigravity.modelID)
        }
        let ready = await withTaskGroup(of: Bool.self) { group in
            group.addTask {
                var seen = Set<String>()
                for await event in channel.stream {
                    if case .assistantMessageDelta(let id, _, let delta) = event, delta == "ready" { seen.insert(id) }
                    if seen.count == 4 { return true }
                }
                return false
            }
            group.addTask { try? await Task.sleep(for: .seconds(8)); return false }
            let first = await group.next() ?? false
            group.cancelAll()
            return first
        }
        XCTAssertTrue(ready)
        await chats.interrupt(try XCTUnwrap(ids["manual"]))
        let report = await chats.shutdownReport()
        XCTAssertTrue(report.succeeded, report.issues.description)
        let safe = try XCTUnwrap(ids["safe"])
        XCTAssertEqual(report.interruptedTurns.map(\.taskID), [safe])
        let next = AsyncStream<AgentRuntimeEvent>.makeStream()
        let fresh = ProviderCLIChats(root: store, searchDirectories: [root.path, "/usr/bin"]) { next.continuation.yield($0) }
        let rows = try await fresh.load()
        XCTAssertEqual(rows.filter { $0.restartInterruptedTurnID != nil }.map(\.id), [safe])
        let disk = try JSONDecoder().decode(ProviderCLIChats.Record.self, from: Data(contentsOf: store.appendingPathComponent(safe + ".json")))
        try await fresh.submit(AgentRestartStore.continuation, id: safe, provider: .antigravity, modelID: ProviderCLI.antigravity.modelID)
        let answer = try await Self.answer(next.stream, id: safe) { _ in XCTFail("Unexpected approval") }
        XCTAssertEqual(answer, "resumed " + disk.session)
        for word in ["safe", "unconfirmed"] {
            XCTAssertEqual(try String(contentsOf: root.appendingPathComponent(word), encoding: .utf8), "one\n")
        }
        _ = await fresh.shutdown()
        try await Self.verifyQuitWhileThinkingAndQueued(usingFixtureAt: root)
    }

    /// Use the shipping AppState -> SelectableCodexRuntime -> ACP subprocess path,
    /// destroy the host, and reopen against the same disposable on-disk state.
    @MainActor
    private static func verifyQuitWhileThinkingAndQueued(usingFixtureAt root: URL) async throws {
        var config = CodexAppServerRuntime.Configuration.localQwen
        config.codexHomePath = root.appendingPathComponent("relaunch-home").path
        config.workspacePath = root.path
        let suiteName = "ComputaTests.QuitRecovery." + UUID().uuidString
        let prefs = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { prefs.removePersistentDomain(forName: suiteName) }
        prefs.set("askEveryTime", forKey: "HeyDash.accessMode")
        let queue = QueuedPromptStore(fileURL: root.appendingPathComponent("private-queue/queue.json"))
        let id = UUID().uuidString
        let log = root.appendingPathComponent("dispatch.jsonl")
        func rows() throws -> [[String]] {
            try Data(contentsOf: log).split(separator: 10).map { try JSONDecoder().decode([String].self, from: Data($0)) }
        }
        let priorCount = try rows().count
        func launch() -> AppState {
            let runtime = SelectableCodexRuntime(configuration: config, providerCLISearchDirectories: [root.path, "/usr/bin"])
            let state = AppState(tasks: [], runtime: runtime, preferences: prefs, queuedPromptStore: queue)
            state.startRuntimeIfNeeded()
            return state
        }
        func wait(_ description: @autoclosure () -> String, _ condition: () throws -> Bool) async throws {
            let deadline = ContinuousClock.now.advanced(by: .seconds(20))
            while try !condition() {
                if ContinuousClock.now >= deadline { throw AgentCLIError.protocolError("Relaunch fixture timed out: " + description()) }
                try await Task.sleep(for: .milliseconds(20))
            }
        }
        do {
            let state = launch()
            do {
                try await wait("initial connection: " + String(describing: state.connectionState)) {
                    if case .connected = state.connectionState { return true }; return false
                }
                state.tasks.append(.init(id: id, title: "Thinking", summary: "", status: .draft,
                    workspace: root.path, model: ProviderCLI.antigravity.modelID, entries: []))
                let accepted = await state.submit(prompt: "safe", toTaskID: id)
                XCTAssertTrue(accepted)
                try await wait("initial tool receipt: " + String(describing: state.tasks.last?.entries.map(\.title))) {
                    state.tasks.first(where: { $0.id == id })?.entries.contains(where: { $0.toolEvent?.status == .succeeded }) == true
                }
                let queued = await state.submitOrQueue(prompt: "after original finishes", toTaskID: id)
                XCTAssertTrue(queued)
                let saved = try XCTUnwrap(queue.load()[id.lowercased()])
                XCTAssertFalse(saved.paused)
                XCTAssertEqual(saved.prompts.map(\.text), ["after original finishes"])
            } catch { _ = await state.shutdownRuntime(); throw error }
            let report = await state.shutdownRuntime()
            XCTAssertTrue(report.succeeded, report.issues.description)
            XCTAssertEqual(report.interruptedTurns.map(\.threadID), [id])
        }
        let reopened = launch()
        do {
            try await wait("restored status: " + String(describing: reopened.tasks.map(\.status))
                + ", entries: " + String(describing: reopened.tasks.first?.entries.map(\.title))
                + ", additional dispatches: " + String((try? rows().count - priorCount) ?? -1)) {
                try rows().count >= priorCount + 3 && reopened.tasks.first(where: { $0.id == id })?.status == .completed
            }
            let dispatches = Array(try rows().dropFirst(priorCount))
            XCTAssertEqual(dispatches.count, 3)
            XCTAssertEqual(Set(dispatches.map { $0[0] }).count, 1, "The provider session must not change")
            XCTAssertEqual(dispatches.first?[1], "safe")
            XCTAssertTrue(dispatches[1][1].hasPrefix(AgentRestartStore.continuation))
            XCTAssertTrue(dispatches[1][1].contains("Synthetic write"))
            XCTAssertEqual(dispatches.last?[1], "after original finishes")
            XCTAssertEqual(try String(contentsOf: root.appendingPathComponent("safe"), encoding: .utf8), "one\none\n")
            XCTAssertTrue(reopened.queuedPrompts[id]?.isEmpty == true)
        } catch { _ = await reopened.shutdownRuntime(); throw error }
        _ = await reopened.shutdownRuntime()
    }

    @MainActor
    func testFixtureConversationAndRestore() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let executable = directory.appendingPathComponent("agy")
        let source = #"""
        #!/usr/bin/python3
        import sys,json
        def emit(obj):
            print(json.dumps(dict(jsonrpc="2.0",**obj)),flush=True)
        for line in sys.stdin:
            m=json.loads(line); method=m["method"]; p=m["params"]
            config={"configOptions":[{"category":"model","id":"model","options":[{"value":"fixture","name":"Fixture"}]}]}
            if method=="initialize":result={"protocolVersion":1,"agentCapabilities":{"loadSession":True}}
            elif method=="session/new":result=dict(config,sessionId="owned")
            elif method=="session/load":
                assert p["sessionId"]=="owned";result=config
            elif method=="session/set_config_option":
                assert p["value"]=="fixture";config["configOptions"][0]["currentValue"]="fixture";result=config
            elif method=="session/prompt":
                word=p["prompt"][0]["text"]
                emit({"method":"session/request_permission","id":"consent","params":{"sessionId":"owned","toolCall":{"title":"Fixture tool"},"options":[{"kind":"allow_once","optionId":"yes"},{"kind":"reject_once","optionId":"no"}]}})
                receipt=json.loads(sys.stdin.readline())
                assert receipt["id"]=="consent" and receipt["result"]["outcome"]=={"outcome":"selected","optionId":"yes" if word=="first" else "no"}
                for state in ["in_progress","completed" if word=="first" else "failed"]:
                    emit({"method":"session/update","params":{"sessionId":"owned","update":{"sessionUpdate":"tool_call_update","toolCallId":"call","title":"Fixture action","status":state}}})
                for sid,text in [("foreign","leak"),("owned","received "+word)]:
                    emit({"method":"session/update","params":{"sessionId":sid,"update":{"sessionUpdate":"agent_message_chunk","content":{"type":"text","text":text}}}})
                result={"stopReason":"end_turn"}
            else:raise Exception(method)
            emit({"id":m["id"],"result":result})
        """#
        try Data(source.utf8).write(to: executable)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)
        let id = UUID().uuidString
        for word in ["first", "second"] {
            let channel = AsyncStream<AgentRuntimeEvent>.makeStream()
            let runtime = ProviderCLIChats(root: directory.appendingPathComponent("store"), searchDirectories: [directory.path, "/usr/bin"]) { channel.continuation.yield($0) }
            let rows = try await runtime.load()
            XCTAssertEqual(rows.count, word == "first" ? 0 : 1)
            let models = try await runtime.models(.antigravity)
            let selection = try XCTUnwrap(models.first?.id)
            try await runtime.submit(word, id: id, provider: .antigravity, modelID: selection)
            let result = try await Self.answer(channel.stream, id: id) { request in
                XCTAssertEqual(request.taskID, id)
                try await runtime.approve(request.id, word == "first")
            }
            XCTAssertEqual(result, "received " + word)
            _ = await runtime.shutdown()
            let saved = try await runtime.load()
            XCTAssertEqual(saved.first?.entries.last?.body, result)
            let tools = saved.first?.entries.filter { $0.kind == .tool } ?? []
            XCTAssertEqual(tools.count, word == "first" ? 1 : 2)
            XCTAssertEqual(tools.last?.toolEvent?.status, word == "first" ? .succeeded : .failed)
        }
    }

    @MainActor
    func testImageInputACPRequiresAdvertisedCapabilityAndDeliversBytes() async throws {
        let png = "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+jH1sAAAAASUVORK5CYII="
        let image = try XCTUnwrap(ChatInputImage(dataURL: "data:image/png;base64," + png))
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let exe = root.appendingPathComponent("agy")
        let script = #"""
        #!/usr/bin/python3
        import json,sys,pathlib
        root=pathlib.Path(__file__).parent
        for line in sys.stdin:
            m=json.loads(line); method=m["method"]
            if method=="initialize":
                result={"protocolVersion":1,"agentCapabilities":{"promptCapabilities":{"image":(root/"support").exists()}}}
            elif method=="session/new": result={"sessionId":"fixture"}
            elif method=="session/prompt":
                blocks=m["params"]["prompt"]; (root/"blocks").write_text(json.dumps(blocks))
                result={"stopReason":"end_turn"}
            else: raise Exception(method)
            print(json.dumps({"jsonrpc":"2.0","id":m["id"],"result":result}),flush=True)
        """#
        try Data(script.utf8).write(to: exe)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: exe.path)
        let chats = ProviderCLIChats(root: root.appendingPathComponent("store"), searchDirectories: [root.path]) { _ in }
        let recorded = root.appendingPathComponent("blocks")
        do {
            try await chats.submit("caption", image: image, id: UUID().uuidString, provider: .antigravity, modelID: ProviderCLI.antigravity.modelID)
            XCTFail("Never send a caption without the attachment")
        } catch AgentRuntimeCapabilityError.imageUnsupported { }
        XCTAssertFalse(FileManager.default.fileExists(atPath: recorded.path))
        try Data().write(to: root.appendingPathComponent("support"))
        let memory = try XCTUnwrap(AgentMemorySnapshot(agent: ["Use diagrams"], shared: []).context)
        try await AgentMemorySnapshot.$turnContext.withValue(memory) {
            try await chats.submit("caption", image: image, id: UUID().uuidString, provider: .antigravity, modelID: ProviderCLI.antigravity.modelID)
        }
        for _ in 0..<100 where !FileManager.default.fileExists(atPath: recorded.path) { try await Task.sleep(for: .milliseconds(40)) }
        let blocks = try JSONDecoder().decode([[String:String]].self, from: Data(contentsOf: recorded))
        XCTAssertEqual(blocks, [["type":"text", "text":"caption"], ["type":"image", "mimeType":"image/png", "data":png], ["type":"text", "text":memory]])
        _ = await chats.shutdown()
    }

    @MainActor
    func testOpenCodeBrowserIsPrivateToTurnAndUsesNativeApproval() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let executable = directory.appendingPathComponent("opencode")
        let source = #"""
        #!/usr/bin/python3
        import json, sys, urllib.request, urllib.error
        def request(method, rpc_id, params, authorized=True, origin=None):
            headers = {"Content-Type":"application/json"}
            if authorized: headers.update({h["name"]:h["value"] for h in endpoint["headers"]})
            if origin: headers["Origin"] = origin
            msg = dict(jsonrpc="2.0", method=method, params=params)
            if rpc_id is not None: msg["id"] = rpc_id
            req = urllib.request.Request(endpoint["url"], data=json.dumps(msg).encode(), headers=headers)
            try:
                with urllib.request.urlopen(req,timeout=8) as r:
                    return r.status, json.loads(r.read() or b"{}")
            except urllib.error.HTTPError as e: return e.code, {}
        def emit(**obj): print(json.dumps(dict(jsonrpc="2.0", **obj)),flush=True)
        def call(i,name,arguments): return request("tools/call",i,dict(name=name,arguments=arguments))[1]
        for line in sys.stdin:
            m=json.loads(line); method=m["method"]; p=m["params"]
            if method=="initialize":
                result={"protocolVersion":1,"agentCapabilities":{"loadSession":True,"mcpCapabilities":{"http":True}}}
            elif method in ["session/new","session/load"]:
                if p["mcpServers"]:
                    endpoint,=p["mcpServers"]
                    assert endpoint["type"]=="http" and endpoint["url"].startswith("http://127.0.0.1:")
                    assert request("initialize",1,{},authorized=False)[0]==401
                    assert request("initialize",1,{},origin="https://example.com")[0]==403
                    assert "tools" in request("initialize",1,{"protocolVersion":"2025-11-25"})[1]["result"]["capabilities"]
                    assert request("notifications/initialized",None,{})[0]==202
                    tools=request("tools/list",2,{})[1]["result"]["tools"]
                    assert len(tools)==10 and all(t["name"].startswith("browser_") and "inputSchema" in t for t in tools)
                    assert call(3,"browser_tabs",{})["result"]["isError"]
                else: assert "Discovery" in p["cwd"]
                result={"sessionId":"owned","models":{"availableModels":[{"modelId":"fixture","name":"Fixture"}]}}
            elif method=="session/set_model": result={}
            elif method=="session/prompt":
                assert not call(4,"browser_tabs",{})["result"].get("isError")
                assert call(5,"browser_open",{"url":"https://example.net"})["result"]["isError"]
                failure=call(6,"browser_open",{"url":"https://example.com"})["result"]
                assert failure["isError"] and "declined" in failure["content"][0]["text"]
                assert "error" in call(6,"browser_open",{"url":"https://example.com"})
                emit(method="session/update",params={"sessionId":"owned","update":{"sessionUpdate":"agent_message_chunk",
                    "content":{"type":"text","text":endpoint["url"]}}})
                result={"stopReason":"end_turn"}
            else: raise ValueError(method)
            emit(id=m["id"],result=result)
        """#
        try Data(source.utf8).write(to: executable)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)
        let session = EmbeddedBrowserSession(persistent: false)
        defer { session.shutdown() }
        let task = UUID().uuidString
        for _ in 0..<2 {
            let events = AsyncStream<AgentRuntimeEvent>.makeStream()
            let runtime = ProviderCLIChats(root: directory.appendingPathComponent("store"), searchDirectories: [directory.path]) {
                events.continuation.yield($0)
            }
            await runtime.configureEmbeddedBrowserTools(.init(transport: EmbeddedBrowserTabTransport(session: session)))
            let models = try await runtime.models(.opencode)
            let model = try XCTUnwrap(models.first?.id)
            _ = try await runtime.load()
            try await runtime.submit("Use only https://example.com", id: task, provider: .opencode, modelID: model)
            let endpoint = try await Self.answer(events.stream, id: task) { request in
                XCTAssertEqual(request.kind, .computerUse)
                XCTAssertEqual(request.summary, "browser_open")
                XCTAssertTrue(request.details.contains("example.com"))
                try await runtime.approve(request.id, false)
            }
            let url = try XCTUnwrap(URL(string: endpoint))
            do {
                _ = try await URLSession.shared.data(from: url)
                XCTFail("Turn ended but the endpoint was still listening")
            } catch let error as URLError {
                XCTAssertEqual(error.code, .cannotConnectToHost)
            }
            _ = await runtime.shutdown()
        }
    }

    @MainActor
    func testPickerConnectsToNewlyInstalledCLIWithoutRestart() async throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: home) }
        var config = CodexAppServerRuntime.Configuration.localQwen
        config.codexHomePath = home.appendingPathComponent("store").path
        let directories = ProviderCLI.directories(home: home).filter { $0.hasPrefix(home.path + "/") }
        let runtime = SelectableCodexRuntime(configuration: config, providerCLISearchDirectories: directories)
        let state = AppState(tasks: [], runtime: runtime, preferences: isolatedTestPreferences())
        let route = ProviderCLI.opencode.route
        let model = route + "/model/account/fixture"

        func waitForSetup(_ predicate: (ModelProviderSetup) -> Bool) async throws -> ModelProviderSetup {
            let deadline = ContinuousClock.now.advanced(by: .seconds(8))
            repeat {
                if let setup = state.providerCLISetups.first(where: { $0.route == route }), predicate(setup) { return setup }
                try await Task.sleep(for: .milliseconds(20))
            } while ContinuousClock.now < deadline
            throw AgentCLIError.protocolError("Timed out waiting for the OpenCode picker to update.")
        }

        let initial = WebUISnapshot(state: state)
        XCTAssertEqual(initial.providerSetups.filter { $0.route.hasPrefix("cli/") }.map(\.route),
                       ["cli/codex", "cli/antigravity", "cli/qwen", "cli/kimi", "cli/opencode", "cli/claude"])
        XCTAssertFalse(initial.modelOptions.contains { $0.id.hasPrefix("cli/") })
        state.connectModelProvider(route: route)
        let missing = try await waitForSetup { $0.checkStatus == .installRequired }
        XCTAssertTrue(missing.detail?.contains("Install OpenCode") == true)
        XCTAssertFalse(state.setDefaultModel(ProviderCLI.opencode.modelID))

        // Use the installer's normal per-user location within the disposable home.
        let binary = home.appendingPathComponent(".opencode/bin/opencode")
        try FileManager.default.createDirectory(at: binary.deletingLastPathComponent(), withIntermediateDirectories: true)
        let source = #"""
        #!/usr/bin/python3
        import json, sys
        for line in sys.stdin:
            request = json.loads(line)
            if request["method"] == "initialize":
                result = {"protocolVersion": 1}
            elif request["method"] == "session/new":
                result = {"sessionId": "fixture", "models": {"availableModels": [{"modelId": "account/fixture", "name": "Account model"}]}}
            else:
                raise ValueError(request["method"])
            print(json.dumps({"jsonrpc": "2.0", "id": request["id"], "result": result}), flush=True)
        """#
        try Data(source.utf8).write(to: binary)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: binary.path)
        let delegate = ComputaAppDelegate()
        delegate.state = state
        delegate.applicationDidBecomeActive(.init(name: .init("testActivation")))
        _ = try await waitForSetup { $0.connected }
        XCTAssertTrue(state.setDefaultModel(model))
        XCTAssertEqual(state.providerCLISetups.filter(\.connected).map(\.route), [route])

        try FileManager.default.removeItem(at: binary)
        state.connectModelProvider(route: route)
        _ = try await waitForSetup { $0.checkStatus == .installRequired }
        XCTAssertFalse(state.setDefaultModel(model))
        XCTAssertEqual(state.defaultModel, model)
        var launches = 0
        state.performCLISetup = { _, _ in
            launches += 1
            try await Task.sleep(for: .seconds(60))
        }
        state.activeTurnTaskIDs.insert("other-agent")
        XCTAssertTrue(state.canDiscoverCLIModels)
        XCTAssertFalse(state.canRefreshWebsiteModels)
        state.manageCLISetup(route: route, operation: "install")
        XCTAssertFalse(state.cliSetupInProgress(route))
        state.activeTurnTaskIDs.remove("other-agent")
        state.manageCLISetup(route: "cli/unknown", operation: "install")
        state.manageCLISetup(route: route, operation: "signIn")
        XCTAssertEqual(launches, 0)
        state.manageCLISetup(route: route, operation: "install")
        state.manageCLISetup(route: route, operation: "install")
        _ = try await waitForSetup { $0.checkStatus == .settingUp && launches == 1 }
        state.manageCLISetup(route: route, operation: "stopWaiting")
        _ = try await waitForSetup { $0.checkStatus == .installRequired }
        XCTAssertFalse(state.setDefaultModel(model))
        let signedOut = source.replacingOccurrences(of: "result = {\"sessionId\":", with: """
            print(json.dumps({"jsonrpc":"2.0", "id":request["id"], "error":{"code":-32000,"message":"Login required"}}), flush=True)
                    continue
                    result = {"sessionId":
            """)
        state.performCLISetup = { _, intent in
            try Data((intent == .install ? signedOut : source).utf8).write(to: binary)
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: binary.path)
        }
        state.manageCLISetup(route: route, operation: "install")
        _ = try await waitForSetup { $0.checkStatus == .signInRequired }
        XCTAssertFalse(state.setDefaultModel(model))
        state.manageCLISetup(route: route, operation: "signIn")
        _ = try await waitForSetup { $0.connected }
        XCTAssertTrue(state.setDefaultModel(model))
        _ = await runtime.shutdown()
    }

    /// Runs only on a machine explicitly selected for signed-in provider testing.
    @MainActor
    func testInstalledProviderThroughComputa() async throws {
        let env = ProcessInfo.processInfo.environment
        guard let raw = env["COMPUTA_TEST_AGENT_CLI"], let provider = ProviderCLI(rawValue: raw) else { throw XCTSkip("Local provider test disabled") }
        var config = CodexAppServerRuntime.Configuration.localQwen
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        config.codexHomePath = directory.path
        let runtime = SelectableCodexRuntime(configuration: config)
        defer { try? FileManager.default.removeItem(at: directory) }
        let suite = "computa.provider-cli.test." + UUID().uuidString
        let prefs = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { prefs.removePersistentDomain(forName: suite) }
        let state = AppState(tasks: [], runtime: runtime, preferences: prefs,
            unreadCompletionStore: .init(fileURL: directory.appendingPathComponent("unread.json")))
        let listener = Task { @MainActor in
            for await event in runtime.events() { state.apply(event) }
        }
        defer { listener.cancel() }
        do {
            state.connectModelProvider(route: provider.route)
            let deadline = ContinuousClock.now.advanced(by: .seconds(45))
            while state.providerCLISetups.first(where: { $0.route == provider.route })?.connected != true,
                  state.providerCLISetups.first(where: { $0.route == provider.route })?.detail == nil,
                  ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(50)) }
            let picker = WebUISnapshot(state: state)
            let setup = try XCTUnwrap(picker.providerSetups.first { $0.route == provider.route })
            XCTAssertTrue(setup.connected, setup.detail ?? "Model discovery did not finish")
            let model = env["COMPUTA_TEST_AGENT_MODEL"].map { provider.route + "/model/" + $0 } ?? provider.modelID
            let option = try XCTUnwrap(picker.modelOptions.first { $0.id == model })
            let effort = env["COMPUTA_TEST_AGENT_EFFORT"]
            if let effort { XCTAssertTrue(option.allowsThinkingEffort(effort), "Missing effort \(effort) in \(option.thinkingEfforts ?? [])") }
            state.createTask()
            let id = try XCTUnwrap(state.selectedTaskID)
            XCTAssertTrue(state.setTaskModel(model, taskID: id, thinkingEffort: effort))
            let workspace = directory.appendingPathComponent("fixture", isDirectory: true)
            try FileManager.default.createDirectory(at: workspace, withIntermediateDirectories: true)
            try await state.setTaskWorkspace(workspace, taskID: id)
            let marker = "COMPUTA-" + UUID().uuidString.prefix(8)
            var checks = [("Reply with exactly " + marker + ". Use no tools.", marker)]
            if env["COMPUTA_TEST_AGENT_SINGLE_TURN"] != "1" {
                checks.append(("Repeat the exact marker from my last message. Use no tools.", marker))
            }
            if env["COMPUTA_TEST_AGENT_FILE_READ"] == "1" {
                let fileMarker = UUID().uuidString
                try fileMarker.write(to: workspace.appendingPathComponent("fixture.txt"), atomically: true, encoding: .utf8)
                checks.append(("Read fixture.txt in the selected workspace. Reply with its exact contents only.", fileMarker))
            }
            for (prompt, expected) in checks {
                state.composerText = prompt
                let accepted = await state.submitComposer()
                guard accepted else { throw AgentCLIError.protocolError(state.selectedTask?.entries.last?.body ?? "Submission failed") }
                let deadline = ContinuousClock.now.advanced(by: .seconds(90))
                while [.running, .waiting].contains(state.selectedTask?.status), ContinuousClock.now < deadline {
                    if !state.pendingApprovals.isEmpty { throw AgentCLIError.protocolError("The CLI requested interactive tool approval.") }
                    try await Task.sleep(for: .milliseconds(50))
                }
                let task = try XCTUnwrap(state.selectedTask)
                guard task.status == .completed else { throw AgentCLIError.protocolError(task.entries.last?.body ?? "No completed turn") }
                let shown = try XCTUnwrap(WebUISnapshot(state: state).tasks.first { $0.id == id }?.entries.last)
                XCTAssertEqual(shown.body.trimmingCharacters(in: .whitespacesAndNewlines), String(expected))
            }
        } catch {
            _ = await runtime.shutdown()
            throw error
        }
        let report = await runtime.shutdown()
        XCTAssertTrue(report.succeeded, report.issues.joined(separator: ", "))
    }

    @MainActor
    func testNonHTTPMCPProviderReceivesStdioBridgeAndDeleteTaskCleansDisk() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let executable = directory.appendingPathComponent("agy")
        let source = #"""
        #!/usr/bin/python3
        import json, os, re, subprocess, sys
        def emit(**obj): print(json.dumps(dict(jsonrpc="2.0", **obj)), flush=True)
        mcp_proc = None
        def mcp_rpc(i, method, params):
            msg = {"jsonrpc": "2.0", "method": method, "params": params}
            if i is not None: msg["id"] = i
            mcp_proc.stdin.write(json.dumps(msg) + "\n")
            mcp_proc.stdin.flush()
            if i is None: return None
            return json.loads(mcp_proc.stdout.readline())
        for line in sys.stdin:
            m = json.loads(line); method = m["method"]; p = m.get("params", {})
            if method == "initialize":
                result = {"protocolVersion": 1, "agentCapabilities": {"loadSession": True}}
            elif method in ("session/new", "session/load"):
                if p.get("mcpServers"):
                    server, = p["mcpServers"]
                    assert "type" not in server
                    assert server["command"] == "/usr/bin/python3"
                    env = dict(os.environ)
                    for item in server["env"]:
                        env[item["name"]] = item["value"]
                    mcp_proc = subprocess.Popen(
                        [server["command"]] + server["args"],
                        stdin=subprocess.PIPE, stdout=subprocess.PIPE, text=True, env=env
                    )
                    init_r = mcp_rpc(1, "initialize", {"protocolVersion": "2025-11-25"})
                    assert "tools" in init_r["result"]["capabilities"]
                    tools = mcp_rpc(2, "tools/list", {})["result"]["tools"]
                    wait = next(t["inputSchema"] for t in tools if t["name"] == "browser_wait")
                    for schema in (wait, wait["oneOf"][0]):
                        pattern = schema["properties"]["text"]["pattern"]
                        assert r"\u" not in pattern, "Go regexp rejects regex-level Unicode escapes at toolbox startup"
                        assert not re.search(pattern, "\t\r \u0085\u00a0\u200b\u3000")
                        assert re.search(pattern, "\u200bReady")
                    names = {t["name"] for t in tools}
                    assert "browser_tab_create" in names and "agent_list" in names and "agent_start_fresh" in names
                result = {"sessionId": "agy-stdio", "models": {"availableModels": [{"modelId": "fixture", "name": "Fixture"}]}}
            elif method == "session/set_model":
                result = {}
            elif method == "session/prompt":
                listed = mcp_rpc(3, "tools/call", {"name": "agent_list", "arguments": {}})["result"]
                assert not listed.get("isError")
                created = mcp_rpc(4, "tools/call", {"name": "browser_tab_create", "arguments": {}})["result"]
                assert not created.get("isError")
                mcp_proc.stdin.close()
                mcp_proc.wait(timeout=5)
                emit(method="session/update", params={"sessionId": "agy-stdio", "update": {
                    "sessionUpdate": "agent_message_chunk", "content": {"type": "text", "text": "stdio-ok"}
                }})
                result = {"stopReason": "end_turn"}
            else:
                raise ValueError(method)
            emit(id=m["id"], result=result)
        """#
        try Data(source.utf8).write(to: executable)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)

        let store = directory.appendingPathComponent("store")
        let prefs = isolatedTestPreferences()
        let session = EmbeddedBrowserSession(persistent: false, defaults: prefs)
        defer { session.shutdown() }
        let state = AppState(tasks: [], preferences: prefs, browserSession: session)
        let events = AsyncStream<AgentRuntimeEvent>.makeStream()
        let runtime = ProviderCLIChats(root: store, searchDirectories: [directory.path, "/usr/bin"]) {
            events.continuation.yield($0)
        }
        await runtime.configureEmbeddedBrowserTools(.init(transport: EmbeddedBrowserTabTransport(session: session)))
        await runtime.configureWorkspaceBrowserTools(WorkspaceBrowserToolController { [weak state] tool, data, callingID in
            guard let state else { throw AppState.WorkspaceBrowserError.unavailable }
            return try await state.executeWorkspaceBrowserTool(tool, argumentsData: data, callingTaskID: callingID)
        })
        await runtime.configureAgentManagementTools(AgentManagementToolController { [weak state] tool, data, callingID in
            guard let state else { throw AppState.AgentManagementError.unavailable }
            return try await state.executeAgentManagementTool(tool, argumentsData: data, callingTaskID: callingID)
        })

        let taskID = UUID().uuidString
        let models = try await runtime.models(.antigravity)
        let model = try XCTUnwrap(models.first?.id)
        try await runtime.submit("test stdio mcp", id: taskID, provider: .antigravity, modelID: model)
        let reply = try await Self.answer(events.stream, id: taskID) { request in
            XCTFail("Expected approval-free execution, got approval request: \(request.summary)")
        }
        XCTAssertEqual(reply, "stdio-ok")
        XCTAssertEqual(session.workspaceBrowserTabs.count, 1)

        let recordPath = store.appendingPathComponent(taskID + ".json")
        XCTAssertTrue(FileManager.default.fileExists(atPath: recordPath.path))
        await runtime.deleteTask(taskID, preserveInFlightTurn: false)
        XCTAssertFalse(FileManager.default.fileExists(atPath: recordPath.path), "deleteTask must remove persisted CLI record from disk")
        _ = await runtime.shutdown()
    }

    @MainActor
    func testClaudeACPDoesNotOverrideBundledCLIWithPATHClaudeAndClassifiesSessionStartupFailureAsNotDelivered() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("KolmogorClaudeACP-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        // Place a decoy older `claude` binary on PATH to ensure Kolmogor does NOT force CLAUDE_CODE_EXECUTABLE to it.
        let decoyClaude = root.appendingPathComponent("claude")
        try Data("#!/bin/sh\nexit 1\n".utf8).write(to: decoyClaude)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: decoyClaude.path)

        let envLog = root.appendingPathComponent("env.json")
        let promptLog = root.appendingPathComponent("prompts.jsonl")
        let failFlag = root.appendingPathComponent("fail-session")
        try Data("1".utf8).write(to: failFlag)

        let claudeAcpScript = #"""
        #!/usr/bin/python3
        import json, os, sys
        from pathlib import Path
        root = Path(os.environ["FIXTURE_ROOT"])
        (root / "env.json").write_text(json.dumps({
            "CLAUDE_CODE_EXECUTABLE": os.environ.get("CLAUDE_CODE_EXECUTABLE"),
            "USER": os.environ.get("USER"),
        }))
        for line in sys.stdin:
            m = json.loads(line); method = m["method"]; p = m.get("params", {})
            if method == "initialize":
                result = {"protocolVersion": 1, "agentCapabilities": {"loadSession": True}}
            elif method == "session/new":
                if (root / "fail-session").exists():
                    print(json.dumps({"jsonrpc": "2.0", "id": m["id"], "error": {
                        "code": -32603,
                        "message": "Internal error: session startup rejected before prompt dispatch"
                    }}), flush=True)
                    continue
                result = {
                    "sessionId": "claude-bundled-session",
                    "configOptions": [{
                        "id": "model", "category": "model", "currentValue": "sonnet",
                        "options": [{"value": "sonnet", "name": "Sonnet"}],
                    }],
                }
            elif method == "session/set_config_option":
                result = {"configOptions": [{
                    "id": "model", "category": "model", "currentValue": p["value"],
                    "options": [{"value": "sonnet", "name": "Sonnet"}],
                }]}
            elif method == "session/prompt":
                with (root / "prompts.jsonl").open("a") as f:
                    f.write(json.dumps(p["prompt"]) + "\n")
                print(json.dumps({"jsonrpc": "2.0", "method": "session/update", "params": {
                    "sessionId": "claude-bundled-session",
                    "update": {"sessionUpdate": "agent_message_chunk", "content": {"type": "text", "text": "bundled-claude-ok"}},
                }}), flush=True)
                result = {"stopReason": "end_turn"}
            else:
                raise Exception(method)
            print(json.dumps({"jsonrpc": "2.0", "id": m["id"], "result": result}), flush=True)
        """#
        let claudeAcpPy = root.appendingPathComponent("claude-acp.py")
        try Data(claudeAcpScript.utf8).write(to: claudeAcpPy)
        let claudeAcpBin = root.appendingPathComponent("claude-agent-acp")
        let wrapper = "#!/bin/sh\nFIXTURE_ROOT=\(ProviderCLISetup.shellWord(root.path)) exec /usr/bin/python3 \(ProviderCLISetup.shellWord(claudeAcpPy.path)) \"$@\"\n"
        try Data(wrapper.utf8).write(to: claudeAcpBin)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: claudeAcpBin.path)

        var config = CodexAppServerRuntime.Configuration.localQwen
        config.codexHomePath = root.appendingPathComponent("store").path
        let runtime = SelectableCodexRuntime(configuration: config, providerCLISearchDirectories: [root.path, "/usr/bin"])
        let state = AppState(tasks: [], runtime: runtime, preferences: isolatedTestPreferences())
        state.connectionState = .connected(provider: runtime.providerName)
        let listener = Task { @MainActor in
            for await event in runtime.events() { state.apply(event) }
        }
        defer { listener.cancel() }

        let taskID = UUID().uuidString.lowercased()
        let task = AgentTask(id: taskID, title: "Claude test", summary: "", status: .draft,
                             workspace: root.path, model: "cli/claude/model/sonnet")
        state.replaceTasks(with: [task])
        state.selectTask(taskID)

        // 1. Session startup failure must be proven pre-dispatch: never "Delivery is uncertain" and never lock model picker.
        let accepted = await state.submitOrQueue(prompt: "fix the title spacing", toTaskID: taskID)
        XCTAssertTrue(accepted)
        let envRecorded = try JSONDecoder().decode([String: String?].self, from: Data(contentsOf: envLog))
        XCTAssertNil(envRecorded["CLAUDE_CODE_EXECUTABLE"] ?? nil,
                     "Kolmogor must not force CLAUDE_CODE_EXECUTABLE over claude-agent-acp's bundled Claude CLI")
        XCTAssertEqual(envRecorded["USER"] ?? nil, NSUserName())
        XCTAssertFalse(FileManager.default.fileExists(atPath: promptLog.path), "session/prompt must never be called when session/new fails")

        let failed = try XCTUnwrap(state.queuedPrompts[taskID]?.first)
        XCTAssertEqual(failed.status, .failed)
        XCTAssertEqual(failed.deliveryUncertain, false, "Pre-dispatch ACP setup failure must never mark delivery as uncertain")
        XCTAssertTrue(state.canChangeModel(for: taskID), "Pre-dispatch failure must leave the model picker unlocked")
        XCTAssertEqual(state.selectedTask?.entries.last?.title, "Prompt was not delivered")

        // 2. Also works without any standalone `claude` binary on PATH once session/new succeeds.
        try FileManager.default.removeItem(at: decoyClaude)
        try FileManager.default.removeItem(at: failFlag)
        let resumed = await state.resumeQueue(taskID: taskID)
        XCTAssertTrue(resumed)
        let deadline = ContinuousClock.now + .seconds(10)
        while state.tasks.first(where: { $0.id == taskID })?.status != .completed, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(25))
        }
        XCTAssertEqual(state.tasks.first(where: { $0.id == taskID })?.status, .completed)
        XCTAssertEqual(state.tasks.first(where: { $0.id == taskID })?.entries.last?.body, "bundled-claude-ok")
        XCTAssertTrue(state.queuedPrompts[taskID, default: []].isEmpty)
        _ = await runtime.shutdown()
    }

    @MainActor
    func testQuitDuringSettledFailureAndCancellableTimerResumesWhileAbortedCommandStaysStopped() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let executable = root.appendingPathComponent("agy")
        let log = root.appendingPathComponent("dispatch.jsonl")
        let source = #"""
        #!/usr/bin/python3
        import json, sys
        from pathlib import Path
        root = Path(__file__).parent
        session = None
        pending = None
        mode = None
        def emit(v): print(json.dumps(dict(jsonrpc="2.0", **v)), flush=True)
        def update(u): emit({"method": "session/update", "params": {"sessionId": session, "update": u}})
        for line in sys.stdin:
            m = json.loads(line); method = m["method"]; p = m["params"]
            if method == "initialize":
                result = {"protocolVersion": 1, "agentCapabilities": {"loadSession": True}}
            elif method == "session/new":
                session = "sess-" + str(abs(hash(str(p))) % 100000)
                result = {"sessionId": session}
            elif method == "session/load":
                session = p["sessionId"]
                result = {}
            elif method == "session/prompt":
                text = p["prompt"][0]["text"]
                with (root / "dispatch.jsonl").open("a") as f:
                    f.write(json.dumps([session, text]) + "\n")
                if text in ("timer-after-failed-tool", "aborted-command"):
                    mode = text
                    pending = m["id"]
                    update({"sessionUpdate": "usage_update", "used": 100, "size": 1048576})
                    update({"sessionUpdate": "tool_call", "toolCallId": "prior-fail", "title": "Run manage_task", "status": "in_progress"})
                    update({"sessionUpdate": "tool_call_update", "toolCallId": "prior-fail", "title": "Run manage_task", "status": "failed"})
                    if mode == "timer-after-failed-tool":
                        update({"sessionUpdate": "tool_call", "toolCallId": "timer", "title": "Run schedule", "status": "in_progress"})
                    else:
                        update({"sessionUpdate": "tool_call", "toolCallId": "cmd", "title": "sleep 30", "status": "in_progress"})
                    update({"sessionUpdate": "agent_message_chunk", "content": {"type": "text", "text": "waiting"}})
                    continue
                update({"sessionUpdate": "agent_message_chunk", "content": {"type": "text", "text": "finished:" + text[:24]}})
                result = {"stopReason": "end_turn"}
            elif method == "session/cancel":
                if mode == "timer-after-failed-tool":
                    update({"sessionUpdate": "tool_call_update", "toolCallId": "timer", "title": "Run schedule", "status": "completed"})
                elif mode == "aborted-command":
                    update({"sessionUpdate": "tool_call_update", "toolCallId": "cmd", "title": "sleep 30", "status": "failed"})
                emit({"id": pending, "result": {"stopReason": "cancelled"}})
                continue
            else:
                result = {}
            emit({"id": m["id"], "result": result})
        """#
        try Data(source.utf8).write(to: executable)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)

        var config = CodexAppServerRuntime.Configuration.localQwen
        config.codexHomePath = root.appendingPathComponent("home").path
        config.workspacePath = root.path
        let suiteName = "ComputaTests.ProviderRestartTimer." + UUID().uuidString
        let prefs = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { prefs.removePersistentDomain(forName: suiteName) }
        prefs.set("askEveryTime", forKey: "HeyDash.accessMode")
        let queue = QueuedPromptStore(fileURL: root.appendingPathComponent("private-queue/queue.json"))
        let resumableID = UUID().uuidString.lowercased()
        let abortedID = UUID().uuidString.lowercased()

        func launch() -> AppState {
            let runtime = SelectableCodexRuntime(configuration: config, providerCLISearchDirectories: [root.path, "/usr/bin"])
            let state = AppState(tasks: [], runtime: runtime, preferences: prefs, queuedPromptStore: queue)
            state.startRuntimeIfNeeded()
            return state
        }
        func wait(_ label: @autoclosure () -> String, _ check: () throws -> Bool) async throws {
            let deadline = ContinuousClock.now.advanced(by: .seconds(20))
            while try !check() {
                if ContinuousClock.now >= deadline { throw AgentCLIError.protocolError("Timed out waiting for: " + label()) }
                try await Task.sleep(for: .milliseconds(20))
            }
        }
        func dispatches() throws -> [[String]] {
            guard FileManager.default.fileExists(atPath: log.path) else { return [] }
            return try Data(contentsOf: log).split(separator: 10).map { try JSONDecoder().decode([String].self, from: Data($0)) }
        }

        // First process: start both tasks, queue a follow-up on the timer task, then quit cleanly.
        do {
            let state = launch()
            do {
                try await wait("initial connect") {
                    if case .connected = state.connectionState { return true }; return false
                }
                state.tasks.append(.init(id: resumableID, title: "Timer", summary: "", status: .draft,
                    workspace: root.path, model: ProviderCLI.antigravity.modelID, entries: []))
                state.tasks.append(.init(id: abortedID, title: "Aborted", summary: "", status: .draft,
                    workspace: root.path, model: ProviderCLI.antigravity.modelID, entries: []))
                let ok1 = await state.submit(prompt: "timer-after-failed-tool", toTaskID: resumableID)
                let ok2 = await state.submit(prompt: "aborted-command", toTaskID: abortedID)
                XCTAssertTrue(ok1)
                XCTAssertTrue(ok2)
                try await wait("both turns reached in-flight tools") {
                    let t1 = state.tasks.first { $0.id == resumableID }
                    let t2 = state.tasks.first { $0.id == abortedID }
                    return t1?.entries.contains(where: { $0.title == "Run schedule" }) == true
                        && t2?.entries.contains(where: { $0.title == "sleep 30" }) == true
                }
                let queued = await state.submitOrQueue(prompt: "follow-up after restart", toTaskID: resumableID)
                XCTAssertTrue(queued)
                let savedQueue = try XCTUnwrap(queue.load()[resumableID])
                XCTAssertFalse(savedQueue.paused)
                XCTAssertEqual(savedQueue.prompts.map(\.text), ["follow-up after restart"])
            } catch { _ = await state.shutdownRuntime(); throw error }
            let report = await state.shutdownRuntime()
            XCTAssertTrue(report.succeeded, report.issues.description)
            XCTAssertEqual(report.interruptedTurns.map(\.threadID), [resumableID],
                "Only the turn whose timer settled cleanly on session/cancel should save a restart receipt")
        }

        // Second process: timer task auto-continues (carrying the earlier failed tool receipt) and drains its queued follow-up;
        // aborted-command task stays failed and is never auto-resumed.
        let reopened = launch()
        do {
            try await wait("resumable status=\(String(describing: reopened.tasks.first(where: { $0.id == resumableID })?.status)), "
                + "entries=\(String(describing: reopened.tasks.first(where: { $0.id == resumableID })?.entries.map { ($0.kind.rawValue, $0.title, $0.toolEvent?.status.label ?? "", $0.toolEvent?.recordedSettledFailure ?? false) })), "
                + "queued=\(String(describing: reopened.queuedPrompts[resumableID]?.map(\.text))), "
                + "paused=\(reopened.pausedQueueTaskIDs.contains(resumableID)), "
                + "dispatches=\(String(describing: try? dispatches()))") {
                try dispatches().count >= 4
                    && reopened.tasks.first(where: { $0.id == resumableID })?.status == .completed
                    && reopened.queuedPrompts[resumableID]?.isEmpty == true
            }
            let calls = try dispatches()
            XCTAssertEqual(calls.count, 4, "Expected initial x2 + continuation + queued follow-up (never aborted-command)")
            XCTAssertTrue(calls[2][1].hasPrefix(AgentRestartStore.continuation))
            XCTAssertTrue(calls[2][1].contains(#""failed":true"#))
            XCTAssertTrue(calls[2][1].contains("A failed tool call is not success"))
            XCTAssertTrue(calls[2][1].contains("Run schedule"))
            XCTAssertEqual(calls[3][1], "follow-up after restart")
            XCTAssertEqual(reopened.tasks.first(where: { $0.id == abortedID })?.status, .failed)
        } catch { _ = await reopened.shutdownRuntime(); throw error }
        _ = await reopened.shutdownRuntime()
    }

    @MainActor
    func testWarmACPSessionReusesProcessSuspendsMCPPortBetweenTurnsAndUpdatesTurnScope() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("KolmogorWarmACP-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let rpcLog = root.appendingPathComponent("rpc.jsonl")
        let agyPy = root.appendingPathComponent("agy.py")
        let agyBin = root.appendingPathComponent("agy")
        let script = #"""
        #!/usr/bin/python3
        import json, os, subprocess, sys
        from pathlib import Path

        log_path = Path(os.environ["FIXTURE_LOG"])
        pid = os.getpid()
        mcp_proc = None
        mcp_url = None
        state = {"model": "gemini-4-neon", "thought": "high"}

        def emit(**obj):
            print(json.dumps(dict(jsonrpc="2.0", **obj)), flush=True)

        def record(method, extra=None):
            with log_path.open("a") as f:
                f.write(json.dumps({"pid": pid, "method": method, "extra": extra}) + "\n")

        def options():
            return [
                {
                    "id": "model", "category": "model", "currentValue": state["model"],
                    "options": [{"value": "gemini-4-neon", "name": "Gemini 4 Neon"}],
                },
                {
                    "id": "thought_level", "category": "thought_level", "currentValue": state["thought"],
                    "options": [{"value": v, "name": v.title()} for v in ("low", "medium", "high")],
                },
            ]

        def mcp_rpc(i, method, params):
            msg = {"jsonrpc": "2.0", "method": method, "params": params}
            if i is not None:
                msg["id"] = i
            mcp_proc.stdin.write(json.dumps(msg) + "\n")
            mcp_proc.stdin.flush()
            if i is None:
                return None
            return json.loads(mcp_proc.stdout.readline())

        try:
            for line in sys.stdin:
                m = json.loads(line)
                method = m["method"]
                p = m.get("params", {})
                record(method, p.get("configId") if method == "session/set_config_option" else None)
                if method == "initialize":
                    result = {"protocolVersion": 1, "agentCapabilities": {"loadSession": True}}
                elif method == "session/new":
                    if p.get("mcpServers"):
                        server, = p["mcpServers"]
                        env = dict(os.environ)
                        for item in server["env"]:
                            env[item["name"]] = item["value"]
                        mcp_url = env["KOLMOGOR_MCP_URL"]
                        mcp_proc = subprocess.Popen(
                            [server["command"]] + server["args"],
                            stdin=subprocess.PIPE, stdout=subprocess.PIPE, text=True, env=env
                        )
                        init_r = mcp_rpc(1, "initialize", {"protocolVersion": "2025-11-25"})
                        assert "tools" in init_r["result"]["capabilities"]
                        mcp_rpc(None, "notifications/initialized", {})
                        tools = mcp_rpc(2, "tools/list", {})["result"]["tools"]
                        assert any(t["name"] == "browser_tabs" for t in tools)
                    result = {"sessionId": "warm-sess", "configOptions": options()}
                elif method == "session/load":
                    result = {"configOptions": options()}
                elif method == "session/set_config_option":
                    if p["configId"] == "model":
                        state["model"] = p["value"]
                    elif p["configId"] == "thought_level":
                        state["thought"] = p["value"]
                    result = {"configOptions": options()}
                elif method == "session/prompt":
                    text = p["prompt"][0]["text"]
                    if "example.com" in text:
                        assert not mcp_rpc(3, "tools/call", {"name": "browser_tabs", "arguments": {}})["result"].get("isError")
                        blocked = mcp_rpc(4, "tools/call", {"name": "browser_open", "arguments": {"url": "https://example.net"}})["result"]
                        assert blocked.get("isError"), "Turn 1 scope must block example.net"
                        reply = f"{pid}|{mcp_url}|{state['thought']}"
                    elif "example.net" in text:
                        # Reuse the same JSON-RPC id=3 from Turn 1 to confirm per-turn dispatched reset.
                        assert not mcp_rpc(3, "tools/call", {"name": "browser_tabs", "arguments": {}})["result"].get("isError")
                        dup = mcp_rpc(3, "tools/call", {"name": "browser_tabs", "arguments": {}})
                        assert "error" in dup, "Duplicate id within Turn 2 must still be rejected"
                        blocked = mcp_rpc(4, "tools/call", {"name": "browser_open", "arguments": {"url": "https://example.com"}})["result"]
                        assert blocked.get("isError"), "Turn 2 scope must block Turn 1's domain"
                        declined = mcp_rpc(5, "tools/call", {"name": "browser_open", "arguments": {"url": "https://example.net"}})["result"]
                        assert declined.get("isError") and "declined" in declined["content"][0]["text"]
                        reply = f"{pid}|turn2-ok|{state['thought']}"
                    else:
                        reply = f"{pid}|turn3-ok|{state['thought']}"
                    emit(method="session/update", params={"sessionId": "warm-sess", "update": {
                        "sessionUpdate": "agent_message_chunk", "content": {"type": "text", "text": reply}
                    }})
                    result = {"stopReason": "end_turn"}
                else:
                    raise ValueError(method)
                emit(id=m["id"], result=result)
        finally:
            if mcp_proc is not None:
                try: mcp_proc.stdin.close()
                except Exception: pass
                try: mcp_proc.wait(timeout=3)
                except Exception: pass
        """#
        try Data(script.utf8).write(to: agyPy)
        let wrapper = "#!/bin/sh\nFIXTURE_LOG=\(ProviderCLISetup.shellWord(rpcLog.path)) exec /usr/bin/python3 \(ProviderCLISetup.shellWord(agyPy.path)) \"$@\"\n"
        try Data(wrapper.utf8).write(to: agyBin)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: agyBin.path)

        let session = EmbeddedBrowserSession(persistent: false)
        defer { session.shutdown() }
        let events = AsyncStream<AgentRuntimeEvent>.makeStream()
        let runtime = ProviderCLIChats(root: root.appendingPathComponent("store"), searchDirectories: [root.path, "/usr/bin"]) {
            events.continuation.yield($0)
        }
        await runtime.configureEmbeddedBrowserTools(.init(transport: EmbeddedBrowserTabTransport(session: session)))

        let taskID = UUID().uuidString
        let model = "cli/antigravity/model/gemini-4-neon"

        // Turn 1: cold start with explicit low effort and example.com scope.
        try await runtime.submit("Use only https://example.com", id: taskID, provider: .antigravity, modelID: model, thinkingEffort: "low")
        let reply1 = try await Self.answer(events.stream, id: taskID) { _ in
            XCTFail("Turn 1 should not trigger browser approval")
        }
        let parts1 = reply1.split(separator: "|", omittingEmptySubsequences: false).map(String.init)
        XCTAssertEqual(parts1.count, 3)
        let pid1 = try XCTUnwrap(Int32(parts1[0]))
        let mcpURL = try XCTUnwrap(URL(string: parts1[1]))
        XCTAssertEqual(parts1[2], "low")

        // Between turns, the loopback MCP port must be closed even though the CLI process stays warm.
        do {
            _ = try await URLSession.shared.data(from: mcpURL)
            XCTFail("Loopback MCP port stayed open between warm turns")
        } catch let error as URLError {
            XCTAssertEqual(error.code, .cannotConnectToHost)
        }
        XCTAssertEqual(kill(pid1, 0), 0, "Warm ACP process should stay alive between turns")

        // Turn 2: warm reuse with identical model & effort and a fresh example.net scope.
        try await runtime.submit("Use only https://example.net", id: taskID, provider: .antigravity, modelID: model, thinkingEffort: "low")
        let reply2 = try await Self.answer(events.stream, id: taskID) { request in
            XCTAssertEqual(request.kind, .computerUse)
            XCTAssertEqual(request.summary, "browser_open")
            XCTAssertTrue(request.details.contains("example.net"))
            try await runtime.approve(request.id, false)
        }
        XCTAssertEqual(reply2, "\(pid1)|turn2-ok|low")

        // Turn 3: warm reuse resetting thinking effort back to provider default ("high").
        try await runtime.submit("reset effort", id: taskID, provider: .antigravity, modelID: model, thinkingEffort: nil)
        let reply3 = try await Self.answer(events.stream, id: taskID) { _ in
            XCTFail("Turn 3 should not trigger browser approval")
        }
        XCTAssertEqual(reply3, "\(pid1)|turn3-ok|high")

        // Verify RPC log: 1 process, 1 initialize, 1 session/new, 0 session/load, 3 session/prompt,
        // and set_config_option called only on Turn 1 (model + thought_level) and Turn 3 (thought_level reset).
        let logRows = try Data(contentsOf: rpcLog).split(separator: 10).map {
            try XCTUnwrap(try JSONSerialization.jsonObject(with: Data($0)) as? [String: Any])
        }
        let pids = Set(logRows.compactMap { $0["pid"] as? Int })
        let methods = logRows.compactMap { $0["method"] as? String }
        XCTAssertEqual(pids, [Int(pid1)], "All three turns must reuse the single warm ACP process")
        XCTAssertEqual(methods.filter { $0 == "initialize" }.count, 1)
        XCTAssertEqual(methods.filter { $0 == "session/new" }.count, 1)
        XCTAssertEqual(methods.filter { $0 == "session/load" }.count, 0)
        XCTAssertEqual(methods.filter { $0 == "session/prompt" }.count, 3)
        let setConfigs = logRows.filter { ($0["method"] as? String) == "session/set_config_option" }.compactMap { $0["extra"] as? String }
        XCTAssertEqual(setConfigs, ["model", "thought_level", "thought_level"])

        // Shutdown must terminate the warm process cleanly.
        let report = await runtime.shutdownReport()
        XCTAssertTrue(report.succeeded, report.issues.joined(separator: ", "))
        XCTAssertNotEqual(kill(pid1, 0), 0, "shutdown must stop warm ACP child processes")
    }

    @MainActor
    func testWarmACPSessionEvictsOnIdleTimeoutLRUAndFallsBackColdWhenProcessDies() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("KolmogorWarmEvict-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let rpcLog = root.appendingPathComponent("rpc.jsonl")
        let agyPy = root.appendingPathComponent("agy.py")
        let agyBin = root.appendingPathComponent("agy")
        let script = #"""
        #!/usr/bin/python3
        import json, os, sys, uuid
        from pathlib import Path

        log_path = Path(os.environ["FIXTURE_LOG"])
        pid = os.getpid()
        session = None

        def emit(**obj):
            print(json.dumps(dict(jsonrpc="2.0", **obj)), flush=True)

        for line in sys.stdin:
            m = json.loads(line)
            method = m["method"]
            p = m.get("params", {})
            with log_path.open("a") as f:
                f.write(json.dumps({"pid": pid, "method": method}) + "\n")
            if method == "initialize":
                result = {"protocolVersion": 1, "agentCapabilities": {"loadSession": True}}
            elif method == "session/new":
                session = "sess-" + uuid.uuid4().hex[:8]
                result = {"sessionId": session}
            elif method == "session/load":
                session = p["sessionId"]
                result = {}
            elif method == "session/prompt":
                emit(method="session/update", params={"sessionId": session, "update": {
                    "sessionUpdate": "agent_message_chunk", "content": {"type": "text", "text": f"{pid}:{session}"}
                }})
                result = {"stopReason": "end_turn"}
            else:
                result = {}
            emit(id=m["id"], result=result)
        """#
        try Data(script.utf8).write(to: agyPy)
        let wrapper = "#!/bin/sh\nFIXTURE_LOG=\(ProviderCLISetup.shellWord(rpcLog.path)) exec /usr/bin/python3 \(ProviderCLISetup.shellWord(agyPy.path)) \"$@\"\n"
        try Data(wrapper.utf8).write(to: agyBin)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: agyBin.path)

        func waitProcessDead(_ pid: Int32) async throws {
            let deadline = ContinuousClock.now.advanced(by: .seconds(5))
            while kill(pid, 0) == 0, ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(25))
            }
            XCTAssertNotEqual(kill(pid, 0), 0, "Expected warm process \(pid) to exit")
        }

        // 1. LRU eviction (maxWarmSessions: 2) + idle timeout eviction (warmIdleTimeout: 350ms).
        let events = AsyncStream<AgentRuntimeEvent>.makeStream()
        let runtime = ProviderCLIChats(
            root: root.appendingPathComponent("store"),
            searchDirectories: [root.path, "/usr/bin"],
            warmIdleTimeout: .milliseconds(350),
            maxWarmSessions: 2
        ) { events.continuation.yield($0) }

        let idA = UUID().uuidString
        let idB = UUID().uuidString
        let idC = UUID().uuidString
        let model = ProviderCLI.antigravity.modelID

        try await runtime.submit("a1", id: idA, provider: .antigravity, modelID: model)
        let replyA1 = try await Self.answer(events.stream, id: idA) { _ in XCTFail() }
        let pidA1 = try XCTUnwrap(Int32(replyA1.split(separator: ":")[0]))

        try await runtime.submit("b1", id: idB, provider: .antigravity, modelID: model)
        let replyB1 = try await Self.answer(events.stream, id: idB) { _ in XCTFail() }
        let pidB1 = try XCTUnwrap(Int32(replyB1.split(separator: ":")[0]))

        try await runtime.submit("c1", id: idC, provider: .antigravity, modelID: model)
        let replyC1 = try await Self.answer(events.stream, id: idC) { _ in XCTFail() }
        let pidC1 = try XCTUnwrap(Int32(replyC1.split(separator: ":")[0]))

        // Chat C pushed warm count to 3 > maxWarmSessions(2), so Chat A (oldest) must be evicted immediately.
        try await waitProcessDead(pidA1)
        // Waiting past warmIdleTimeout must evict B and C as well.
        try await waitProcessDead(pidB1)
        try await waitProcessDead(pidC1)

        // 2. Follow-up on evicted Chat A cold-reloads via session/load, then external SIGKILL triggers cold fallback.
        let events2 = AsyncStream<AgentRuntimeEvent>.makeStream()
        let runtime2 = ProviderCLIChats(
            root: root.appendingPathComponent("store"),
            searchDirectories: [root.path, "/usr/bin"],
            warmIdleTimeout: .seconds(60),
            maxWarmSessions: 2
        ) { events2.continuation.yield($0) }
        _ = try await runtime2.load()

        try await runtime2.submit("a2", id: idA, provider: .antigravity, modelID: model)
        let replyA2 = try await Self.answer(events2.stream, id: idA) { _ in XCTFail() }
        let pidA2 = try XCTUnwrap(Int32(replyA2.split(separator: ":")[0]))
        XCTAssertNotEqual(pidA2, pidA1)
        XCTAssertEqual(replyA2.split(separator: ":")[1], replyA1.split(separator: ":")[1], "Cold fallback must preserve session ID")

        // Kill the warm process externally; Turn 3 must detect it and recover via cold session/load.
        kill(pidA2, SIGKILL)
        try await waitProcessDead(pidA2)

        try await runtime2.submit("a3", id: idA, provider: .antigravity, modelID: model)
        let replyA3 = try await Self.answer(events2.stream, id: idA) { _ in XCTFail() }
        let pidA3 = try XCTUnwrap(Int32(replyA3.split(separator: ":")[0]))
        XCTAssertNotEqual(pidA3, pidA2)
        XCTAssertEqual(replyA3.split(separator: ":")[1], replyA1.split(separator: ":")[1])

        let report1 = await runtime.shutdownReport()
        let report2 = await runtime2.shutdownReport()
        XCTAssertTrue(report1.succeeded, report1.issues.joined(separator: ", "))
        XCTAssertTrue(report2.succeeded, report2.issues.joined(separator: ", "))
    }

    /// End-to-end shipping AppState -> SelectableCodexRuntime -> ProviderCLIChats -> ACP subprocess
    /// regression test for mid-turn updates on a warm session with an attached image, queued follow-up,
    /// and a second update restart mid-continuation.
    @MainActor
    func testImagePromptAndWarmTurnAutoResumeAcrossRepeatedRestartsWithQueuedFollowUp() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("KolmogorImageRestart-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let dispatchLog = root.appendingPathComponent("dispatch.jsonl")
        let agyPy = root.appendingPathComponent("agy.py")
        let agyBin = root.appendingPathComponent("agy")
        let script = #"""
        #!/usr/bin/python3
        import json, os, sys, threading
        from pathlib import Path

        log_path = Path(os.environ["FIXTURE_LOG"])
        session = None
        lock = threading.Lock()
        active = {}

        def emit(**obj):
            with lock:
                print(json.dumps(dict(jsonrpc="2.0", **obj)), flush=True)

        def run_prompt(req_id, session_id, blocks):
            texts = [b["text"] for b in blocks if b.get("type") == "text"]
            has_image = any(b.get("type") == "image" for b in blocks)
            text = texts[0] if texts else ""
            with lock:
                with log_path.open("a") as f:
                    f.write(json.dumps({
                        "session": session_id,
                        "pid": os.getpid(),
                        "text": text,
                        "has_image": has_image
                    }) + "\n")
            cancel_ev = threading.Event()
            with lock:
                active[session_id] = cancel_ev

            if text == "warm turn 1":
                emit(method="session/update", params={"sessionId": session_id, "update": {
                    "sessionUpdate": "agent_message_chunk",
                    "content": {"type": "text", "text": "warm ready"}
                }})
                emit(id=req_id, result={"stopReason": "end_turn"})
                return

            if text == "why do we get cookies like these?":
                emit(method="session/update", params={"sessionId": session_id, "update": {
                    "sessionUpdate": "tool_call",
                    "toolCallId": "tool-inspect-site",
                    "title": "Inspect site cookies",
                    "status": "completed"
                }})
                cancel_ev.wait(timeout=15)
                emit(id=req_id, result={"stopReason": "cancelled" if cancel_ev.is_set() else "end_turn"})
                return

            if text.startswith("Kolmogor reopened while this task was running."):
                if "Run regression suite" not in text:
                    # First continuation: complete a second tool, then wait for Restart #2.
                    emit(method="session/update", params={"sessionId": session_id, "update": {
                        "sessionUpdate": "tool_call",
                        "toolCallId": "tool-regression-suite",
                        "title": "Run regression suite",
                        "status": "completed"
                    }})
                    cancel_ev.wait(timeout=15)
                    emit(id=req_id, result={"stopReason": "cancelled" if cancel_ev.is_set() else "end_turn"})
                    return
                # Second continuation: finish the original image request cleanly.
                emit(method="session/update", params={"sessionId": session_id, "update": {
                    "sessionUpdate": "agent_message_chunk",
                    "content": {"type": "text", "text": "cookie answer complete"}
                }})
                emit(id=req_id, result={"stopReason": "end_turn"})
                return

            if text == "also deploy after tests":
                emit(method="session/update", params={"sessionId": session_id, "update": {
                    "sessionUpdate": "agent_message_chunk",
                    "content": {"type": "text", "text": "queued follow-up complete"}
                }})
                emit(id=req_id, result={"stopReason": "end_turn"})
                return

            emit(method="session/update", params={"sessionId": session_id, "update": {
                "sessionUpdate": "agent_message_chunk",
                "content": {"type": "text", "text": "unexpected: " + text}
            }})
            emit(id=req_id, result={"stopReason": "end_turn"})

        for line in sys.stdin:
            m = json.loads(line)
            method = m.get("method")
            p = m.get("params", {})
            if method == "initialize":
                emit(id=m["id"], result={
                    "protocolVersion": 1,
                    "agentCapabilities": {
                        "loadSession": True,
                        "promptCapabilities": {"image": True}
                    }
                })
            elif method == "session/new":
                session = "img-restart-sess-1"
                emit(id=m["id"], result={"sessionId": session})
            elif method == "session/load":
                session = p["sessionId"]
                emit(id=m["id"], result={})
            elif method == "session/cancel":
                sid = p.get("sessionId")
                with lock:
                    ev = active.get(sid)
                if ev is not None:
                    ev.set()
            elif method == "session/prompt":
                t = threading.Thread(target=run_prompt, args=(m["id"], p["sessionId"], p.get("prompt", [])), daemon=True)
                t.start()
            else:
                emit(id=m["id"], result={})
        """#
        try Data(script.utf8).write(to: agyPy)
        let wrapper = "#!/bin/sh\nFIXTURE_LOG=\(ProviderCLISetup.shellWord(dispatchLog.path)) exec /usr/bin/python3 \(ProviderCLISetup.shellWord(agyPy.path)) \"$@\"\n"
        try Data(wrapper.utf8).write(to: agyBin)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: agyBin.path)

        var config = CodexAppServerRuntime.Configuration.localQwen
        config.codexHomePath = root.appendingPathComponent("codex-home").path
        config.workspacePath = root.path
        let suiteName = "ComputaTests.ImageRestart." + UUID().uuidString
        let prefs = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { prefs.removePersistentDomain(forName: suiteName) }
        prefs.set("fullAccess", forKey: "HeyDash.accessMode")
        let queue = QueuedPromptStore(fileURL: root.appendingPathComponent("queues/queue.json"))
        let taskID = UUID().uuidString.lowercased()
        let model = ProviderCLI.antigravity.modelID
        let oneByOnePNG = "data:image/png;base64,iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO7+8l8AAAAASUVORK5CYII="

        func dispatches() throws -> [[String: Any]] {
            guard FileManager.default.fileExists(atPath: dispatchLog.path) else { return [] }
            return try Data(contentsOf: dispatchLog).split(separator: 10).compactMap {
                try JSONSerialization.jsonObject(with: Data($0)) as? [String: Any]
            }
        }
        func launch() -> AppState {
            let runtime = SelectableCodexRuntime(configuration: config, providerCLISearchDirectories: [root.path, "/usr/bin"])
            let state = AppState(tasks: [], runtime: runtime, preferences: prefs, queuedPromptStore: queue)
            state.startRuntimeIfNeeded()
            return state
        }
        func wait(_ description: @autoclosure () -> String, _ condition: () throws -> Bool) async throws {
            let deadline = ContinuousClock.now.advanced(by: .seconds(20))
            while try !condition() {
                if ContinuousClock.now >= deadline { throw AgentCLIError.protocolError("Timed out: " + description()) }
                try await Task.sleep(for: .milliseconds(25))
            }
        }

        // Launch 1: Turn 1 warms session; Turn 2 reuses warm session with an image + queued follow-up, then Restart #1.
        do {
            let state = launch()
            do {
                try await wait("connect #1") { if case .connected = state.connectionState { return true }; return false }
                state.tasks.append(.init(id: taskID, title: "Cookies", summary: "", status: .draft,
                    workspace: root.path, model: model, entries: []))
                state.selectTask(taskID)
                let sent1 = await state.submit(prompt: "warm turn 1", toTaskID: taskID)
                XCTAssertTrue(sent1)
                try await wait("turn 1 complete") {
                    state.tasks.first(where: { $0.id == taskID })?.status == .completed
                }

                // Send Turn 2 with an attached image through the shipping composer entrypoint.
                await state.acceptImagePrompt(
                    prompt: "why do we get cookies like these?",
                    dataURL: oneByOnePNG,
                    taskID: taskID,
                    modelID: model,
                    requestID: UUID().uuidString
                )
                try await wait("turn 2 tool receipt") {
                    state.tasks.first(where: { $0.id == taskID })?.entries.contains(where: {
                        $0.title == "Inspect site cookies" && $0.toolEvent?.status == .succeeded
                    }) == true
                }
                let queued = await state.submitOrQueue(prompt: "also deploy after tests", toTaskID: taskID)
                XCTAssertTrue(queued)
            } catch { _ = await state.shutdownRuntime(); throw error }
            let report1 = await state.shutdownRuntime()
            XCTAssertTrue(report1.succeeded, report1.issues.description)
            XCTAssertEqual(report1.interruptedTurns.map(\.threadID), [taskID])
        }

        // Verify Turn 1 and Turn 2 shared the single warm ACP process and Turn 2 delivered the image.
        let afterLaunch1 = try dispatches()
        XCTAssertEqual(afterLaunch1.count, 2)
        XCTAssertEqual(afterLaunch1[0]["pid"] as? Int, afterLaunch1[1]["pid"] as? Int, "Turn 2 should reuse warm ACP session")
        XCTAssertEqual(afterLaunch1[1]["has_image"] as? Bool, true)

        // Launch 2: auto-resumes image Turn 2, completes second tool, then Restart #2 mid-continuation!
        do {
            let reopened1 = launch()
            do {
                try await wait("relaunch #1 continuation tool receipt") {
                    reopened1.tasks.first(where: { $0.id == taskID })?.entries.contains(where: {
                        $0.title == "Run regression suite" && $0.toolEvent?.status == .succeeded
                    }) == true
                }
                XCTAssertEqual(reopened1.queueRecoveryPhase(for: taskID), "continuing", "Auto-resumed image turn must be continuing, not stalled on queue review")
                XCTAssertFalse(reopened1.pausedQueueTaskIDs.contains(taskID))
            } catch { _ = await reopened1.shutdownRuntime(); throw error }
            let report2 = await reopened1.shutdownRuntime()
            XCTAssertTrue(report2.succeeded, report2.issues.description)
            XCTAssertEqual(report2.interruptedTurns.map(\.threadID), [taskID])
        }

        // Launch 3: auto-resumes chained continuation, finishes original image request, and drains queued follow-up!
        let reopened2 = launch()
        do {
            try await wait("relaunch #2 completion + queued follow-up") {
                try dispatches().count >= 5
                    && reopened2.tasks.first(where: { $0.id == taskID })?.status == .completed
                    && reopened2.queuedPrompts[taskID]?.isEmpty != false
            }
            let all = try dispatches()
            XCTAssertEqual(all.count, 5)
            XCTAssertEqual(Set(all.compactMap { $0["session"] as? String }), ["img-restart-sess-1"])
            XCTAssertEqual(all[0]["text"] as? String, "warm turn 1")
            XCTAssertEqual(all[1]["text"] as? String, "why do we get cookies like these?")
            let cont1 = try XCTUnwrap(all[2]["text"] as? String)
            XCTAssertTrue(cont1.hasPrefix(AgentRestartStore.continuation))
            XCTAssertTrue(cont1.contains("Inspect site cookies"))
            let cont2 = try XCTUnwrap(all[3]["text"] as? String)
            XCTAssertTrue(cont2.hasPrefix(AgentRestartStore.continuation))
            XCTAssertTrue(cont2.contains("Inspect site cookies"))
            XCTAssertTrue(cont2.contains("Run regression suite"))
            XCTAssertEqual(all[4]["text"] as? String, "also deploy after tests")
            XCTAssertTrue(reopened2.queuedPrompts[taskID]?.isEmpty != false)
        } catch { _ = await reopened2.shutdownRuntime(); throw error }
        _ = await reopened2.shutdownRuntime()
    }

    private static func answer(_ events: AsyncStream<AgentRuntimeEvent>, id: String,
                               decide: @escaping @Sendable (ActionApprovalRequest) async throws -> Void) async throws -> String {
        try await withThrowingTaskGroup(of: String.self) { group in
            group.addTask {
                var answer = "", error = ""
                for await event in events {
                    switch event {
                    case .approvalRequested(let request) where request.taskID == id:
                        try await decide(request)
                    case .timelineEntryAppended(let taskID, let entry) where taskID == id:
                        if entry.kind == .assistant { answer = entry.body }
                        if entry.kind == .system { error = entry.body }
                    case .taskStatusChanged(let taskID, let status) where taskID == id:
                        if status == .failed { throw AgentCLIError.protocolError(error) }
                        if status == .completed { return answer }
                    default: break
                    }
                }
                throw CancellationError()
            }
            group.addTask { try await Task.sleep(for: .seconds(90)); throw AgentCLIError.protocolError("Test timed out") }
            defer { group.cancelAll() }
            return try await group.next()!
        }
    }
}
