import Darwin
import Foundation
import XCTest
@testable import Computa

@MainActor
final class InstalledCLIHistoryMigrationTests: XCTestCase {
    private let id = UUID().uuidString.lowercased()
    private let model = "cli/codex/model/gpt-5.3-codex"

    private func seedRollout(in desktop: URL) throws -> URL {
        let dir = desktop.appendingPathComponent("sessions/2026/12/01")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let file = dir.appendingPathComponent("rollout-2026-12-01T09-00-00-\(id).jsonl")
        let ts = "2026-12-01T09:00:00.000Z"
        let turn = UUID().uuidString.lowercased()
        let records: [(String, [String: Any])] = [
            ("session_meta", ["id": id, "session_id": id, "timestamp": ts, "cwd": desktop.path,
                              "originator": "kolmogor_test", "cli_version": "0.171.0", "source": "vscode",
                              "model_provider": "openai", "history_mode": "paginated", "base_instructions": ["text": ""]]),
            ("event_msg", ["type": "task_started", "turn_id": turn, "started_at": 1796115600]),
            ("event_msg", ["type": "item_completed", "thread_id": id, "turn_id": turn,
                           "item": ["type": "UserMessage", "id": "u0", "content": [["type": "text", "text": "original-marker", "text_elements": []]]]]),
            ("event_msg", ["type": "item_completed", "thread_id": id, "turn_id": turn,
                           "item": ["type": "AgentMessage", "id": "a0", "content": [["type": "Text", "text": "original-reply"]]]]),
            ("event_msg", ["type": "task_complete", "turn_id": turn, "last_agent_message": "original-reply", "completed_at": 1796115601]),
        ]
        var data = Data()
        for (ordinal, record) in records.enumerated() {
            data.append(try JSONSerialization.data(withJSONObject: ["timestamp": ts, "ordinal": ordinal, "type": record.0, "payload": record.1]))
            data.append(10)
        }
        try data.write(to: file)
        return file
    }

    func testInstalledCLIReadsOrphanedUnfinishedTurnFromDisposablePrivateRollout() async throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["KOLMOGOR_PRIVATE_CLI_TEST"] == "1")
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let profile = root.appendingPathComponent("private"), sandbox = root.appendingPathComponent("workspace")
        try FileManager.default.createDirectory(at: sandbox, withIntermediateDirectories: true)
        let file = try seedRollout(in: profile)
        let interrupted = try Data(contentsOf: file).split(separator: 10).prefix(3)
        let start = try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(interrupted[1])) as? [String: Any])
        let turn = try XCTUnwrap((start["payload"] as? [String: Any])?["turn_id"] as? String)
        var unfinished = Data(interrupted.joined(separator: [10])) + Data([10])
        var ids = Set<String>()
        for index in 0..<71 {
            let key = "cmd-\(index)"
            ids.insert(key)
            let command: [String: Any] = ["type": "CommandExecution", "id": key, "process_id": "1",
                "command": ["/bin/echo", "fixture"], "cwd": sandbox.absoluteString, "parsed_cmd": [],
                "source": "unified_exec_startup", "status": index == 32 ? "failed" : "completed",
                "aggregated_output": "", "exit_code": index == 32 ? 1 : 0, "duration": ["secs": 0, "nanos": 10]]
            unfinished.append(try JSONSerialization.data(withJSONObject: ["timestamp": "2026-12-01T09:00:00.000Z",
                "ordinal": 3 + index, "type": "event_msg", "payload": ["type": "item_completed",
                "thread_id": id, "turn_id": turn, "item": command]]))
            unfinished.append(10)
        }
        try unfinished.write(to: file)
        let store = AgentRestartStore(directory: root.appendingPathComponent("receipts"))
        try store.save(.init(threadID: id, turnID: turn, model: model, accessMode: .askEveryTime,
            requestDigest: AgentRestartStore.digest("original-marker"), inferenceID: UUID(), cliProcessGroup: Int32.max,
            cliSettledDigest: AgentRestartStore.settledDigest(ids)))
        let client = PrivateCodexCLIClient(candidates: InstalledCodexCLI.candidateURLs, home: sandbox, codexHome: profile)
        do { try await client.indexPrivateRollout(file, id: id) }
        catch { await client.close(); throw error }
        await client.close()
        var config = CodexAppServerRuntime.Configuration.localQwen
        config.executable = .installedCLI()
        config.installedCLIProfile = profile
        config.legacyCLIProfile = root.appendingPathComponent("empty")
        config.backend = .external
        config.modelProvider = "openai"
        config.crashRestartStore = store
        config.codexHomePath = root.appendingPathComponent("InstalledCLI").path
        config.workspacePath = sandbox.path
        try InstalledCodexCLI.Threads(home: config.codexHomePath).save(threadID: id, modelID: model)
        let runtime = CodexAppServerRuntime(configuration: config)
        do {
            let history = try await runtime.loadWorkspaceHistory(including: [id], excluding: [])
            let task = try XCTUnwrap(history.tasks.first)
            XCTAssertNil(task.historyLoadError)
            XCTAssertEqual(task.entries.last(where: { $0.kind == .user })?.body, "original-marker")
            XCTAssertEqual(task.entries.filter { $0.kind == .tool }.count, 71)
            XCTAssertEqual(task.entries.compactMap { $0.toolEvent?.recordedNonzeroExit }, [1])
            XCTAssertEqual(task.restartInterruptedTurnID, turn, "Restored status: \(task.status)")
            XCTAssertEqual(task.status, .waiting)
        } catch { _ = await runtime.shutdown(); throw error }
        _ = await runtime.shutdown()
    }

    func testNestedToolMustReturnEvenAfterAllItsCommandItemsHaveExited() throws {
        let profile = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: profile) }
        let file = try seedRollout(in: profile)
        var data = Data(try Data(contentsOf: file).split(separator: 10).prefix(3).joined(separator: [10])) + Data([10])
        let turn = try XCTUnwrap(((try JSONSerialization.jsonObject(with: Data(data.split(separator: 10)[1])) as? [String: Any])?["payload"] as? [String: Any])?["turn_id"] as? String)
        func append(_ type: String, _ payload: [String: Any]) throws {
            data.append(try JSONSerialization.data(withJSONObject: ["type":type, "payload":payload]))
            data.append(10)
            try data.write(to: file)
        }
        func eligible() -> Bool { InstalledCLIHistoryMigration.confirmedCallReturns(profile: profile, thread: id, turn: turn) }
        try append("response_item", ["type":"custom_tool_call", "call_id":"poll"])
        try append("event_msg", ["type":"item_completed", "item":["type":"CommandExecution","status":"completed"]])
        XCTAssertFalse(eligible())
        try append("response_item", ["type":"custom_tool_call_output", "call_id":"poll"])
        XCTAssertTrue(eligible())
        XCTAssertFalse(InstalledCLIHistoryMigration.confirmedCallReturns(profile: profile, thread: id, turn: "older"))
        try append("event_msg", ["type":"task_complete", "turn_id":turn])
        XCTAssertFalse(eligible())
    }

    func testBusySourceDefersAndRetryNeverOverwritesThePrivateHistory() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let desktop = root.appendingPathComponent("desktop")
        let profile = InstalledCodexCLI.privateProfile(appHome: root.path)
        let source = try seedRollout(in: desktop)
        let original = try Data(contentsOf: source)
        let locks = desktop.appendingPathComponent("thread-writer-locks")
        try FileManager.default.createDirectory(at: locks, withIntermediateDirectories: true)
        let writer = Darwin.open(locks.appendingPathComponent(id + ".lock").path, O_CREAT | O_RDWR, 0o600)
        XCTAssertGreaterThanOrEqual(writer, 0)
        defer { close(writer) }
        XCTAssertEqual(flock(writer, LOCK_EX), 0)
        let inProgress = original + Data(#"{"type":"event_msg","payload":{"type":"task_started"}}"#.utf8) + Data([10])
        try inProgress.write(to: source)
        XCTAssertThrowsError(try InstalledCLIHistoryMigration.copyIfNeeded(id: id, from: desktop, to: profile))
        XCTAssertFalse(FileManager.default.fileExists(atPath: profile.path))
        try original.write(to: source)
        let destination = try InstalledCLIHistoryMigration.copyIfNeeded(id: id, from: desktop, to: profile)
        XCTAssertEqual(try Data(contentsOf: destination), original)
        let privateUpdate = original + Data("private edit".utf8)
        try privateUpdate.write(to: destination)
        XCTAssertEqual(flock(writer, LOCK_EX), 0)
        _ = try InstalledCLIHistoryMigration.copyIfNeeded(id: id, from: desktop, to: profile)
        XCTAssertEqual(try Data(contentsOf: destination), privateUpdate)
        XCTAssertEqual(try Data(contentsOf: source), original)
    }

    func testLinkUserAuthSymlinksAuthAndLocksWithoutSharingChatsOrOverwritingPrivateLogin() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let desktop = root.appendingPathComponent("desktop")
        let profile = InstalledCodexCLI.privateProfile(appHome: root.path)
        try FileManager.default.createDirectory(at: desktop, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: profile, withIntermediateDirectories: true)

        // Invalid sentinel auth files are ignored.
        let desktopAuth = desktop.appendingPathComponent("auth.json")
        try Data("test credential sentinel".utf8).write(to: desktopAuth)
        InstalledCodexCLI.linkUserAuthIfNeeded(from: desktop, to: profile)
        XCTAssertFalse(FileManager.default.fileExists(atPath: profile.appendingPathComponent("auth.json").path))

        // Valid auth.json + lock files are symlinked, replacing an empty local lock file.
        let profileLock = profile.appendingPathComponent("auth.lock")
        try Data().write(to: profileLock)
        try Data(#"{"auth_mode":"chatgpt","tokens":{"access_token":"a","refresh_token":"r"}}"#.utf8).write(to: desktopAuth)
        InstalledCodexCLI.linkUserAuthIfNeeded(from: desktop, to: profile)
        let profileAuth = profile.appendingPathComponent("auth.json")
        XCTAssertEqual(
            try FileManager.default.destinationOfSymbolicLink(atPath: profileAuth.path),
            desktopAuth.resolvingSymlinksInPath().path
        )
        XCTAssertEqual(
            try FileManager.default.destinationOfSymbolicLink(atPath: profileLock.path),
            desktop.resolvingSymlinksInPath().appendingPathComponent("auth.lock").path
        )
        XCTAssertEqual(
            try FileManager.default.destinationOfSymbolicLink(atPath: profile.appendingPathComponent("auth.json.lock").path),
            desktop.resolvingSymlinksInPath().appendingPathComponent("auth.json.lock").path
        )

        // An existing independent private auth.json is never overwritten.
        let secondProfile = root.appendingPathComponent("private-custom")
        try FileManager.default.createDirectory(at: secondProfile, withIntermediateDirectories: true)
        let customAuth = secondProfile.appendingPathComponent("auth.json")
        let customPayload = Data(#"{"OPENAI_API_KEY":"custom-private-key"}"#.utf8)
        try customPayload.write(to: customAuth)
        InstalledCodexCLI.linkUserAuthIfNeeded(from: desktop, to: secondProfile)
        var st = stat()
        XCTAssertEqual(lstat(customAuth.path, &st), 0)
        XCTAssertEqual(st.st_mode & S_IFMT, S_IFREG)
        XCTAssertEqual(try Data(contentsOf: customAuth), customPayload)

        // Batch RolloutIndex locates rollouts in a single scan.
        let source = try seedRollout(in: desktop)
        let index = try InstalledCLIHistoryMigration.RolloutIndex(desktop: desktop)
        let copied = try InstalledCLIHistoryMigration.copyIfNeeded(id: id, from: desktop, to: secondProfile, sourceIndex: index)
        XCTAssertEqual(try Data(contentsOf: copied), try Data(contentsOf: source))
    }

    func testDetachUserAuthAndSignOutPreserveStandaloneAuthAndPreventRelink() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let desktop = root.appendingPathComponent("desktop")
        let profile = InstalledCodexCLI.privateProfile(appHome: root.path)
        try FileManager.default.createDirectory(at: desktop, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: profile, withIntermediateDirectories: true)

        let desktopAuth = desktop.appendingPathComponent("auth.json")
        let desktopPayload = Data(#"{"auth_mode":"chatgpt","tokens":{"access_token":"desktop-a","refresh_token":"desktop-r"}}"#.utf8)
        try desktopPayload.write(to: desktopAuth)
        InstalledCodexCLI.linkUserAuthIfNeeded(from: desktop, to: profile)
        XCTAssertTrue(FileManager.default.fileExists(atPath: profile.appendingPathComponent("auth.json").path))

        let logFile = root.appendingPathComponent("logout.log")
        let fakeCodex = root.appendingPathComponent("fake-codex")
        let script = """
        #!/bin/sh
        printf '%s|%s\\n' "$CODEX_HOME" "$*" >> \(ProviderCLISetup.shellWord(logFile.path))
        rm -f "$CODEX_HOME/auth.json"
        exit "${FAKE_LOGOUT_EXIT:-0}"
        """
        try Data(script.utf8).write(to: fakeCodex)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: fakeCodex.path)

        // Signing out a symlinked profile removes only the symlink, leaves ~/.codex/auth.json intact,
        // and prevents linkUserAuthIfNeeded from silently re-linking the old account.
        try await InstalledCodexCLI.signOut(profile: profile, executable: fakeCodex, home: root)
        XCTAssertFalse(FileManager.default.fileExists(atPath: profile.appendingPathComponent("auth.json").path))
        XCTAssertEqual(try Data(contentsOf: desktopAuth), desktopPayload)
        var lockStat = stat()
        XCTAssertNotEqual(lstat(profile.appendingPathComponent("auth.lock").path, &lockStat), 0)
        XCTAssertNotEqual(lstat(profile.appendingPathComponent("auth.json.lock").path, &lockStat), 0)
        XCTAssertTrue(FileManager.default.fileExists(atPath: profile.appendingPathComponent(InstalledCodexCLI.detachedAuthMarkerName).path))

        InstalledCodexCLI.linkUserAuthIfNeeded(from: desktop, to: profile)
        XCTAssertFalse(FileManager.default.fileExists(atPath: profile.appendingPathComponent("auth.json").path))

        // Signing out a private regular auth.json lets `codex logout` clear it cleanly.
        let privateAuth = profile.appendingPathComponent("auth.json")
        try Data(#"{"auth_mode":"chatgpt","tokens":{"access_token":"private-b","refresh_token":"private-r"}}"#.utf8).write(to: privateAuth)
        try await InstalledCodexCLI.signOut(profile: profile, executable: fakeCodex, home: root)
        XCTAssertFalse(FileManager.default.fileExists(atPath: privateAuth.path))
        let logged = try String(contentsOf: logFile, encoding: .utf8)
        XCTAssertTrue(logged.contains("\(profile.path)|logout"))

        // Non-zero exit from `codex logout` fails closed.
        let failingCodex = root.appendingPathComponent("failing-codex")
        try Data("#!/bin/sh\nexit 2\n".utf8).write(to: failingCodex)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: failingCodex.path)
        do {
            try await InstalledCodexCLI.signOut(profile: profile, executable: failingCodex, home: root)
            XCTFail("Expected non-zero codex logout exit to fail")
        } catch ProviderCLISetup.Failure.command { }
    }

    func testCodexAppServerOAuthOpensBuiltInBrowserCompletesAndCancelsCleanly() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let profile = InstalledCodexCLI.privateProfile(appHome: root.path)
        try FileManager.default.createDirectory(at: profile, withIntermediateDirectories: true)

        func makeFakeServer(mode: String, cancelLog: URL? = nil) throws -> URL {
            let script = root.appendingPathComponent("fake-codex-\(mode).py")
            let body = """
            #!/usr/bin/env python3
            import json, os, sys
            mode = \(ProviderCLISetup.shellWord(mode))
            cancel_log = \(ProviderCLISetup.shellWord(cancelLog?.path ?? ""))
            for raw in sys.stdin:
                line = raw.strip()
                if not line:
                    continue
                msg = json.loads(line)
                method = msg.get("method")
                req_id = msg.get("id")
                if method == "initialize":
                    print(json.dumps({"id": req_id, "result": {"userAgent": "codex_cli_rs/0.172.0"}}), flush=True)
                elif method == "account/login/start":
                    if mode == "unsupported":
                        print(json.dumps({"id": req_id, "error": {"code": -32601, "message": "Method not found"}}), flush=True)
                        continue
                    print(json.dumps({"id": req_id, "result": {
                        "type": "chatgpt",
                        "loginId": "login-123",
                        "authUrl": "https://auth.openai.com/oauth/authorize?state=test"
                    }}), flush=True)
                    if mode == "success":
                        print(json.dumps({"method": "account/login/completed", "params": {"loginId": "login-123", "success": True, "error": None}}), flush=True)
                    elif mode == "failed":
                        print(json.dumps({"method": "account/login/completed", "params": {"loginId": "login-123", "success": False, "error": "Access denied"}}), flush=True)
                elif method == "account/login/cancel":
                    if cancel_log:
                        with open(cancel_log, "w") as f:
                            f.write(msg.get("params", {}).get("loginId", ""))
                    print(json.dumps({"id": req_id, "result": {"status": "canceled"}}), flush=True)
            """
            try Data(body.utf8).write(to: script)
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: script.path)
            return script
        }

        // 1. Happy path opens authUrl in-app and finishes on account/login/completed.
        var openedURL: URL?
        let successServer = try makeFakeServer(mode: "success")
        try await InstalledCodexCLI.signInWithAppServer(profile: profile, executable: successServer, home: root) { url in
            openedURL = url
        }
        XCTAssertEqual(openedURL?.absoluteString, "https://auth.openai.com/oauth/authorize?state=test")

        // 2. Failure notification surfaces provider message.
        let failedServer = try makeFakeServer(mode: "failed")
        do {
            try await InstalledCodexCLI.signInWithAppServer(profile: profile, executable: failedServer, home: root) { _ in }
            XCTFail("Expected failed login notification to throw")
        } catch ProviderCLISetup.Failure.message(let message) {
            XCTAssertEqual(message, "Access denied")
        }

        // 3. Cancellation sends account/login/cancel with the active loginId.
        let cancelLog = root.appendingPathComponent("cancelled-login-id")
        let waitServer = try makeFakeServer(mode: "wait", cancelLog: cancelLog)
        var didOpen = false
        let loginTask = Task {
            try await InstalledCodexCLI.signInWithAppServer(profile: profile, executable: waitServer, home: root) { _ in
                didOpen = true
            }
        }
        let deadline = ContinuousClock.now + .seconds(5)
        while !didOpen, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertTrue(didOpen)
        loginTask.cancel()
        do {
            try await loginTask.value
            XCTFail("Expected cancelled login to throw")
        } catch is CancellationError { }
        XCTAssertEqual(try String(contentsOf: cancelLog, encoding: .utf8), "login-123")

        // 4. Older CLIs returning -32601 trigger the clean fallback signal.
        let legacyServer = try makeFakeServer(mode: "unsupported")
        do {
            try await InstalledCodexCLI.signInWithAppServer(profile: profile, executable: legacyServer, home: root) { _ in }
            XCTFail("Expected unsupported RPC to request fallback")
        } catch InstalledCodexCLI.LoginFallback.unsupportedRPC { }
    }

    func testLazyLoadingClosedPrivateCLIThreadsAndSharedAuth() async throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["KOLMOGOR_PRIVATE_CLI_TEST"] == "1", "Opt in to the installed Codex app-server with disposable profiles.")
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let desktop = root.appendingPathComponent("desktop")
        let profile = InstalledCodexCLI.privateProfile(appHome: root.path)
        let openID = id
        let closedID = UUID().uuidString.lowercased()

        func seed(threadID: String, marker: String) throws {
            let dir = desktop.appendingPathComponent("sessions/2026/12/01")
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let file = dir.appendingPathComponent("rollout-2026-12-01T09-00-00-\(threadID).jsonl")
            let ts = "2026-12-01T09:00:00.000Z"
            let turn = UUID().uuidString.lowercased()
            let records: [(String, [String: Any])] = [
                ("session_meta", ["id": threadID, "session_id": threadID, "timestamp": ts, "cwd": desktop.path,
                                  "originator": "kolmogor_test", "cli_version": "0.171.0", "source": "vscode",
                                  "model_provider": "openai", "history_mode": "paginated", "base_instructions": ["text": ""]]),
                ("event_msg", ["type": "task_started", "turn_id": turn, "started_at": 1796115600]),
                ("event_msg", ["type": "item_completed", "thread_id": threadID, "turn_id": turn,
                               "item": ["type": "UserMessage", "id": "u0", "content": [["type": "text", "text": marker, "text_elements": []]]]]),
                ("event_msg", ["type": "item_completed", "thread_id": threadID, "turn_id": turn,
                               "item": ["type": "AgentMessage", "id": "a0", "content": [["type": "Text", "text": "reply-" + marker]]]]),
                ("event_msg", ["type": "task_complete", "turn_id": turn, "last_agent_message": "reply-" + marker, "completed_at": 1796115601]),
            ]
            var data = Data()
            for (ordinal, record) in records.enumerated() {
                data.append(try JSONSerialization.data(withJSONObject: ["timestamp": ts, "ordinal": ordinal, "type": record.0, "payload": record.1]))
                data.append(10)
            }
            try data.write(to: file)
        }
        try seed(threadID: openID, marker: "open-marker")
        try seed(threadID: closedID, marker: "closed-marker")
        try Data(#"{"OPENAI_API_KEY":"synthetic-shared-auth"}"#.utf8).write(to: desktop.appendingPathComponent("auth.json"))

        var config = CodexAppServerRuntime.Configuration.localQwen
        config.executable = .installedCLI()
        config.installedCLIProfile = profile
        config.legacyCLIProfile = desktop
        config.backend = .external
        config.modelProvider = "openai"
        config.codexHomePath = root.appendingPathComponent("InstalledCLI").path
        config.workspacePath = root.appendingPathComponent("workspace").path
        let owned = InstalledCodexCLI.Threads(home: config.codexHomePath)
        try FileManager.default.createDirectory(at: owned.directory, withIntermediateDirectories: true)
        try Data(model.utf8).write(to: owned.directory.appendingPathComponent(openID))
        try Data(model.utf8).write(to: owned.directory.appendingPathComponent(closedID))

        // First boot migrates both threads and links desktop/auth.json automatically.
        let first = CodexAppServerRuntime(configuration: config)
        do {
            let migrated = try await first.loadWorkspaceHistory(including: [openID], excluding: [], eagerFirstPage: true)
            XCTAssertEqual(Set(migrated.tasks.map(\.id)), [openID, closedID])
            let options = try await first.installedCLIModels()
            XCTAssertFalse(options.isEmpty)
        } catch { _ = await first.shutdown(); throw error }
        _ = await first.shutdown()
        XCTAssertEqual(
            try FileManager.default.destinationOfSymbolicLink(atPath: profile.appendingPathComponent("auth.json").path),
            desktop.resolvingSymlinksInPath().appendingPathComponent("auth.json").path
        )

        // Second boot with eagerFirstPage=false loads only openID eagerly and defers closedID to savedChats.
        let second = CodexAppServerRuntime(configuration: config)
        do {
            let history = try await second.loadWorkspaceHistory(including: [openID], excluding: [], eagerFirstPage: false)
            XCTAssertEqual(history.tasks.map(\.id), [openID])
            XCTAssertEqual(history.savedChats.map(\.id), [closedID])
            let hydrated = try await second.readSavedChat(closedID)
            XCTAssertEqual(hydrated.entries.filter { $0.kind == .assistant }.map(\.body), ["reply-closed-marker"])
        } catch { _ = await second.shutdown(); throw error }
        _ = await second.shutdown()
    }

    func testCompressedOwnedHistoryExpandsOnlyInPrivateProfile() async throws {
        let paths = ["/opt/homebrew/bin/zstd", "/usr/local/bin/zstd", "/usr/bin/zstd"]
        guard ProcessInfo.processInfo.environment["KOLMOGOR_PRIVATE_CLI_TEST"] == "1",
              let zstd = paths.first(where: { FileManager.default.isExecutableFile(atPath: $0) }) else {
            throw XCTSkip("Requires the installed CLI and zstd to generate a compressed fixture.")
        }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let desktop = root.appendingPathComponent("desktop")
        let profile = InstalledCodexCLI.privateProfile(appHome: root.path)
        let source = try seedRollout(in: desktop)
        let process = Process()
        process.executableURL = URL(fileURLWithPath: zstd)
        process.arguments = ["-q", "--rm", source.path]
        try process.run()
        process.waitUntilExit()
        XCTAssertEqual(process.terminationStatus, 0)
        let compressed = source.appendingPathExtension("zst")
        let original = try Data(contentsOf: compressed)
        let privatePath = try InstalledCLIHistoryMigration.copyIfNeeded(id: id, from: desktop, to: profile)
        XCTAssertEqual(privatePath.pathExtension, "jsonl")
        let client = PrivateCodexCLIClient(candidates: InstalledCodexCLI.candidateURLs, home: root, codexHome: profile)
        do { try await client.indexPrivateRollout(privatePath, id: id) }
        catch { await client.close(); throw error }
        await client.close()
        XCTAssertTrue(try String(contentsOf: privatePath, encoding: .utf8).contains("original-reply"))
        XCTAssertFalse(FileManager.default.fileExists(atPath: source.path))
        XCTAssertEqual(try Data(contentsOf: compressed), original)
    }

    func testInstalledCLIReindexesOnlyOwnedPaginatedHistoryAndReopensItWithDesktopWriter() async throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["KOLMOGOR_PRIVATE_CLI_TEST"] == "1", "Opt in to the installed Codex app-server with disposable profiles.")
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let desktop = root.appendingPathComponent("desktop")
        let profile = InstalledCodexCLI.privateProfile(appHome: root.path)
        let source = try seedRollout(in: desktop)
        let original = try Data(contentsOf: source)
        try Data("test credential sentinel".utf8).write(to: desktop.appendingPathComponent("auth.json"))
        let unowned = source.deletingLastPathComponent().appendingPathComponent("rollout-2026-12-01T09-00-00-" + UUID().uuidString + ".jsonl")
        try original.write(to: unowned)
        var config = CodexAppServerRuntime.Configuration.localQwen
        config.executable = .installedCLI()
        config.installedCLIProfile = profile
        config.legacyCLIProfile = desktop
        config.backend = .external
        config.modelProvider = "openai"
        config.codexHomePath = root.appendingPathComponent("InstalledCLI").path
        config.workspacePath = root.appendingPathComponent("workspace").path
        let owned = InstalledCodexCLI.Threads(home: config.codexHomePath)
        try FileManager.default.createDirectory(at: owned.directory, withIntermediateDirectories: true)
        try Data(model.utf8).write(to: owned.directory.appendingPathComponent(id))

        let runtime = CodexAppServerRuntime(configuration: config)
        do {
            let deleted = try await runtime.loadWorkspaceHistory(including: [id], excluding: [id])
            XCTAssertTrue(deleted.tasks.isEmpty)
            XCTAssertFalse(FileManager.default.fileExists(atPath: profile.appendingPathComponent("sessions/2026/12/01/" + source.lastPathComponent).path))
            let tasks = try await runtime.loadTasks()
            XCTAssertEqual(tasks.map(\.id), [id])
            let task = try XCTUnwrap(tasks.first)
            XCTAssertNil(task.historyLoadError, task.summary)
            XCTAssertEqual(task.entries.filter { $0.kind == .user }.map(\.body), ["original-marker"])
            XCTAssertEqual(task.entries.filter { $0.kind == .assistant }.map(\.body), ["original-reply"])
            XCTAssertEqual(try owned.entry(threadID: id)?.isPrivate, true)
        } catch { _ = await runtime.shutdown(); throw error }
        _ = await runtime.shutdown()
        let sourceLock = desktop.appendingPathComponent("thread-writer-locks")
        try FileManager.default.createDirectory(at: sourceLock, withIntermediateDirectories: true)
        let writer = Darwin.open(sourceLock.appendingPathComponent(id + ".lock").path, O_CREAT | O_RDWR, 0o600)
        defer { close(writer) }
        XCTAssertEqual(flock(writer, LOCK_EX), 0)
        XCTAssertFalse(FileManager.default.fileExists(atPath: profile.appendingPathComponent("auth.json").path))
        let reply = "private-reply-" + UUID().uuidString
        let server = try APILoopbackFixture { request in
            guard request.path.hasSuffix("/responses"), request.method == "POST" else {
                return .init(status: "404 Not Found", headers: [:], body: Data())
            }
            let body = String(decoding: request.body, as: UTF8.self)
            let answer = body.contains("Return to Codex") && body.contains("provider-confirmed") && body.contains("original-marker")
                ? "return-confirmed" : reply
            let text = Self.responseStream(answer: answer)
            return .init(status: "200 OK", headers: ["Content-Type": "text/event-stream"], body: Data(text.utf8))
        }
        let endpoint = try await server.start()
        defer { server.stop() }
        try Data(#"{"OPENAI_API_KEY":"synthetic-loopback-test"}"#.utf8).write(to: profile.appendingPathComponent("auth.json"))
        try Data("openai_base_url = \"\(endpoint.absoluteString)\"\n".utf8).write(to: profile.appendingPathComponent("config.toml"))
        let reopened = CodexAppServerRuntime(configuration: config)
        do {
            let tasks = try await reopened.loadTasks()
            XCTAssertEqual(tasks.flatMap(\.entries).filter { $0.kind == .assistant }.map(\.body), ["original-reply"])
            let options = try await reopened.installedCLIModels()
            let selected = try XCTUnwrap(options.first?.id)
            let lock = profile.appendingPathComponent("thread-writer-locks/" + id + ".lock")
            let otherWriter = Darwin.open(lock.path, O_CREAT | O_RDWR, 0o600)
            XCTAssertGreaterThanOrEqual(otherWriter, 0)
            defer { close(otherWriter) }
            XCTAssertEqual(flock(otherWriter, LOCK_EX | LOCK_NB), 0)
            do {
                try await reopened.submit(prompt: "Rejected before dispatch", toTaskID: id, modelID: selected)
                XCTFail("An existing private writer must reject a concurrent resume.")
            } catch let rejection as CodexAppServerRuntime.PromptNotDispatched {
                XCTAssertTrue(rejection.localizedDescription.contains("open for writing"))
            }
            XCTAssertEqual(flock(otherWriter, LOCK_UN), 0)
            try await reopened.submit(prompt: "Follow up in private", toTaskID: id, modelID: selected)
            let deadline = ContinuousClock.now + .seconds(40)
            var received = false
            while !received && ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(150))
                let saved = try await reopened.readSavedChat(id)
                received = saved.entries.contains { $0.kind == .assistant && $0.body == reply }
            }
            XCTAssertTrue(received, "The private CLI should finish while the desktop writer stays open.")
        } catch { _ = await reopened.shutdown(); throw error }
        _ = await reopened.shutdown()
        let restarter = CodexAppServerRuntime(configuration: config)
        do {
            let tasks = try await restarter.loadTasks()
            XCTAssertEqual(tasks.map(\.id), [id])
            XCTAssertEqual(tasks.flatMap(\.entries).filter { $0.kind == .assistant }.map(\.body), ["original-reply", reply])
            XCTAssertEqual(tasks.flatMap(\.entries).filter { $0.kind == .user }.map(\.body), ["original-marker", "Follow up in private"])
        } catch { _ = await restarter.shutdown(); throw error }
        _ = await restarter.shutdown()
        XCTAssertEqual(try Data(contentsOf: source), original)
        XCTAssertFalse(FileManager.default.fileExists(atPath: profile.appendingPathComponent("sessions/2026/12/01/" + unowned.lastPathComponent).path))

        try await checkProviderRoundTrip(root: root, desktop: desktop)
        XCTAssertEqual(try Data(contentsOf: source), original)
    }

    private func checkProviderRoundTrip(root: URL, desktop: URL) async throws {
        let bin = root.appendingPathComponent("bin")
        try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
        let executable = bin.appendingPathComponent("agy")
        let script = #"""
        #!/usr/bin/python3
        import json,sys
        def emit(**fields):
            print(json.dumps(dict(jsonrpc="2.0", **fields)), flush=True)
        config = {"configOptions":[{"category":"model","id":"model","currentValue":"fixture",
                 "options":[{"value":"fixture","name":"Fixture"}]}]}
        for line in sys.stdin:
            msg = json.loads(line)
            method = msg["method"]
            if method == "initialize":
                result = {"protocolVersion":1,"agentCapabilities":{"loadSession":True}}
            elif method == "session/new":
                result = dict(config, sessionId="fixture-session")
            elif method in ("session/set_config_option","session/load"):
                result = config
            elif method == "session/prompt":
                prompt = msg["params"]["prompt"][0]["text"]
                answer = "provider-confirmed" if all(x in prompt for x in ["original-marker","original-reply","Follow up in private"]) else "missing-context"
                emit(method="session/update", params={"sessionId":"fixture-session","update":{
                    "sessionUpdate":"agent_message_chunk","content":{"type":"text","text":answer}}})
                result = {"stopReason":"end_turn"}
            else:
                raise ValueError(method)
            emit(id=msg["id"], result=result)
        """#
        try Data(script.utf8).write(to: executable)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)
        var configuration = CodexAppServerRuntime.Configuration.localQwen
        configuration.codexHomePath = root.path
        configuration.workspacePath = root.appendingPathComponent("workspace").path
        configuration.legacyCLIProfile = desktop
        let prefs = isolatedTestPreferences()
        func open() -> AppState {
            let runtime = SelectableCodexRuntime(configuration: configuration, providerCLISearchDirectories: [bin.path, "/usr/bin"])
            let state = AppState(tasks: [], runtime: runtime, preferences: prefs,
                browserSession: EmbeddedBrowserSession(persistent: false, defaults: prefs),
                modelSwitchTranscriptStore: .init(directory: root.appendingPathComponent("Switches")))
            state.startRuntimeIfNeeded()
            return state
        }
        let first = open()
        do {
            try await waitFor("initial history", in: first) { first.tasks.contains { $0.id == self.id } && !first.isBusy(taskID: self.id) }
            first.connectModelProvider(route: ProviderCLI.antigravity.route)
            let target = ProviderCLI.antigravity.route + "/model/fixture"
            try await waitFor("provider discovery", in: first) { first.modelOptions.contains { $0.id == target } }
            XCTAssertTrue(first.setTaskModel(target, taskID: id))
            let sent = await first.submit(prompt: "Switch providers and recall our conversation", toTaskID: id)
            XCTAssertTrue(sent)
            try await waitFor("provider turn", in: first) { first.tasks.first?.entries.contains { $0.kind == .assistant && $0.body == "provider-confirmed" } == true && !first.isBusy(taskID: self.id) }
        } catch { _ = await first.shutdownRuntime(); throw error }
        _ = await first.shutdownRuntime()

        let reopened = open()
        do {
            try await waitFor("restored provider history", in: reopened) { reopened.tasks.first?.entries.contains { $0.kind == .assistant && $0.body == "provider-confirmed" } == true }
            XCTAssertEqual(reopened.tasks.count, 1)
            let logical = try XCTUnwrap(reopened.tasks.first?.id)
            await reopened.refreshInstalledCLIModels()
            let target = try XCTUnwrap(reopened.modelOptions.first { InstalledCodexCLI.slug($0.id) != nil }?.id)
            XCTAssertTrue(reopened.setTaskModel(target, taskID: logical))
            let sent = await reopened.submit(prompt: "Return to Codex", toTaskID: logical)
            XCTAssertTrue(sent, reopened.tasks.first?.entries.last?.body ?? "")
            try await waitFor("return to Codex", in: reopened) { reopened.tasks.first?.entries.contains { $0.kind == .assistant && $0.body == "return-confirmed" } == true }
            XCTAssertEqual(reopened.tasks.count, 1)
            let entries = try XCTUnwrap(reopened.tasks.first?.entries)
            for prompt in ["original-marker", "Follow up in private", "Switch providers and recall our conversation", "Return to Codex"] {
                XCTAssertEqual(entries.filter { $0.kind == .user && $0.body == prompt }.count, 1, prompt)
            }
        } catch { _ = await reopened.shutdownRuntime(); throw error }
        _ = await reopened.shutdownRuntime()
    }

    private func waitFor(_ stage: String, in state: AppState, _ predicate: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(40)
        while !predicate() {
            guard ContinuousClock.now < deadline else {
                let summaries = state.tasks.map { task in task.entries.map { "\($0.kind)[\($0.id)] \($0.body.prefix(160))" } }
                throw AgentCLIError.unavailable("Timed out during \(stage). \(state.connectionState) \(summaries)")
            }
            try await Task.sleep(for: .milliseconds(100))
        }
    }

    private nonisolated static func responseStream(answer: String) -> String {
        // Two provider sessions may return the same message ID.
        let itemID = "msg_private"
        let responseID = "resp_" + UUID().uuidString
        let message = #"{"type":"message","role":"assistant","id":"\#(itemID)","status":"completed","content":[{"type":"output_text","text":"\#(answer)","annotations":[]}]}"#
        let events = [
            #"{"type":"response.created","response":{"id":"\#(responseID)","status":"in_progress","output":[]}}"#,
            #"{"type":"response.output_item.added","output_index":0,"item":{"type":"message","role":"assistant","id":"\#(itemID)","content":[]}}"#,
            #"{"type":"response.output_text.delta","output_index":0,"content_index":0,"item_id":"\#(itemID)","delta":"\#(answer)"}"#,
            #"{"type":"response.output_item.done","output_index":0,"item":\#(message)}"#,
            #"{"type":"response.completed","response":{"id":"\#(responseID)","status":"completed","output":[\#(message)],"usage":{"input_tokens":8,"output_tokens":4,"total_tokens":12}}}"#,
        ]
        return events.map { "data: " + $0 + "\n\n" }.joined()
    }

}
