import AppKit
import Foundation
import Network
import XCTest
@testable import Computa

final class WorkspaceBrowserToolsTests: XCTestCase {
    func testValidationRejectsUnsafeURLsAndMalformedArguments() {
        XCTAssertNoThrow(try WorkspaceBrowserTools.validate(tool: "browser_tab_list", arguments: [:]))
        XCTAssertNoThrow(try WorkspaceBrowserTools.validate(tool: "browser_tab_create", arguments: [:]))
        XCTAssertNoThrow(try WorkspaceBrowserTools.validate(tool: "browser_tab_create", arguments: [
            "url": "https://example.com", "select": true, "show_browser": true, "pinned": false,
        ]))
        XCTAssertNoThrow(try WorkspaceBrowserTools.validate(tool: "browser_tab_navigate", arguments: [
            "action": "back",
        ]))
        XCTAssertNoThrow(try WorkspaceBrowserTools.validate(tool: "browser_tab_reopen", arguments: [:]))
        XCTAssertNoThrow(try WorkspaceBrowserTools.validate(tool: "browser_tab_reopen", arguments: ["show_browser": false]))
        XCTAssertNoThrow(try WorkspaceBrowserTools.validate(tool: "browser_tab_reorder", arguments: [
            "tab_id": UUID().uuidString, "index": 0,
        ]))
        XCTAssertNoThrow(try WorkspaceBrowserTools.validate(tool: "browser_pane", arguments: ["visible": true]))

        for name in WorkspaceBrowserTools.names {
            XCTAssertFalse(WorkspaceBrowserTools.requiresApproval(tool: name), "\(name) should not require user approval")
        }

        XCTAssertThrowsError(try WorkspaceBrowserTools.validate(tool: "browser_tab_create", arguments: ["url": "file:///etc/passwd"]))
        XCTAssertThrowsError(try WorkspaceBrowserTools.validate(tool: "browser_tab_create", arguments: ["url": "javascript:alert(1)"]))
        XCTAssertThrowsError(try WorkspaceBrowserTools.validate(tool: "browser_tab_select", arguments: ["tab_id": "not-a-uuid"]))
        XCTAssertThrowsError(try WorkspaceBrowserTools.validate(tool: "browser_tab_navigate", arguments: ["action": "url"]))
        XCTAssertThrowsError(try WorkspaceBrowserTools.validate(tool: "browser_tab_navigate", arguments: ["action": "reload", "url": "https://example.com"]))
        XCTAssertThrowsError(try WorkspaceBrowserTools.validate(tool: "browser_tab_pin", arguments: ["tab_id": UUID().uuidString]))
        XCTAssertThrowsError(try WorkspaceBrowserTools.validate(tool: "browser_tab_reorder", arguments: ["tab_id": UUID().uuidString, "index": -1]))
        XCTAssertThrowsError(try WorkspaceBrowserTools.validate(tool: "browser_tab_reorder", arguments: ["tab_id": UUID().uuidString, "index": true]))
        XCTAssertThrowsError(try WorkspaceBrowserTools.validate(tool: "browser_tab_reorder", arguments: ["tab_id": UUID().uuidString, "index": 1.5]))
        XCTAssertThrowsError(try WorkspaceBrowserTools.validate(tool: "browser_pane", arguments: ["visible": "yes"]))
        XCTAssertThrowsError(try WorkspaceBrowserTools.validate(tool: "browser_tab_list", arguments: ["extra": 1]))
    }

    @MainActor
    func testWorkspaceBrowserToolsCreateSelectNavigatePinPaneAndCloseTabs() async throws {
        let prefs = isolatedTestPreferences()
        let session = EmbeddedBrowserSession(persistent: false, defaults: prefs)
        let renderWindow = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1_024, height: 768),
                                    styleMask: [], backing: .buffered, defer: false)
        renderWindow.isReleasedWhenClosed = false
        let renderHost = EmbeddedModelRenderContainer(session: session)
        renderHost.frame = NSRect(x: 0, y: 0, width: 1_024, height: 768)
        renderWindow.contentView = renderHost
        session.installModelRenderHost(renderHost)
        defer { renderWindow.close(); session.shutdown() }
        let task = AgentTask(id: "agent-browser", title: "Browser Bot", summary: "", status: .draft, workspace: "/tmp", model: "local")
        let state = AppState(tasks: [task], preferences: prefs, browserSession: session)
        state.selectTask(task.id)

        let controller = WorkspaceBrowserToolController { [weak state] tool, data, callingID in
            guard let state else { throw AppState.WorkspaceBrowserError.unavailable }
            return try await state.executeWorkspaceBrowserTool(tool, argumentsData: data, callingTaskID: callingID)
        }

        func call(_ tool: String, _ args: [String: Any]) async throws -> [String: Any] {
            let data = try JSONSerialization.data(withJSONObject: args, options: [.sortedKeys])
            let raw = try await controller.execute(tool: tool, argumentsData: data, callingTaskID: task.id)
            return try XCTUnwrap(JSONSerialization.jsonObject(with: Data(raw.utf8)) as? [String: Any])
        }

        // Start a tiny local HTTP fixture server serving two pages so navigation/history/read work offline.
        let server = try await LoopbackFixtureServer.start()
        defer { server.stop() }
        let pageOneURL = "http://127.0.0.1:\(server.port)/one"
        let pageTwoURL = "http://127.0.0.1:\(server.port)/two"

        // 1. Initially empty and pane closed.
        let initial = try await call("browser_tab_list", [:])
        XCTAssertEqual(initial["count"] as? Int, 0)
        XCTAssertEqual(initial["browser_pane_open"] as? Bool, false)

        // 2. Create first visible tab navigating to pageOneURL.
        let createdOne = try await call("browser_tab_create", ["url": pageOneURL, "select": true, "show_browser": true])
        XCTAssertEqual(createdOne["success"] as? Bool, true)
        XCTAssertEqual(createdOne["browser_pane_open"] as? Bool, true)
        XCTAssertEqual(createdOne["ready_timed_out"] as? Bool, false)
        let tabOne = try XCTUnwrap(createdOne["tab"] as? [String: Any])
        let tabOneID = try XCTUnwrap(tabOne["tab_id"] as? String)
        XCTAssertEqual(tabOne["selected"] as? Bool, true)
        XCTAssertEqual(tabOne["busy"] as? Bool, false)
        XCTAssertTrue(state.isBrowserPresented)
        XCTAssertEqual(session.workspaceBrowserTabs.count, 1)
        XCTAssertEqual(session.workspaceBrowserTabs[0].id.uuidString, tabOneID)

        // 3. Create a second background pinned tab without stealing selection.
        let createdTwo = try await call("browser_tab_create", [
            "url": pageTwoURL, "select": false, "show_browser": true, "pinned": true,
        ])
        let tabTwo = try XCTUnwrap(createdTwo["tab"] as? [String: Any])
        let tabTwoID = try XCTUnwrap(tabTwo["tab_id"] as? String)
        XCTAssertEqual(tabTwo["pinned"] as? Bool, true)
        XCTAssertEqual(session.workspaceBrowserTabs.count, 2)
        XCTAssertEqual(session.selectedTabID?.uuidString, tabOneID)

        // Reordering an unpinned tab across the pin boundary must fail cleanly.
        do {
            _ = try await call("browser_tab_reorder", ["tab_id": tabOneID, "index": 0])
            XCTFail("Expected pin-boundary reorder rejection")
        } catch let error as AppState.WorkspaceBrowserError {
            if case .cannotReorder = error {} else { XCTFail("Unexpected error: \(error)") }
        }

        // 4. Switch to tab two via browser_tab_select and unpin it via browser_tab_pin.
        let selectedTwo = try await call("browser_tab_select", ["tab_id": tabTwoID])
        XCTAssertEqual((selectedTwo["tab"] as? [String: Any])?["tab_id"] as? String, tabTwoID)
        XCTAssertEqual(session.selectedTabID?.uuidString, tabTwoID)

        let unpinned = try await call("browser_tab_pin", ["tab_id": tabTwoID, "pinned": false])
        XCTAssertEqual((unpinned["tab"] as? [String: Any])?["pinned"] as? Bool, false)

        // Reorder unpinned tab one ahead of unpinned tab two.
        let reordered = try await call("browser_tab_reorder", ["tab_id": tabOneID, "index": 0])
        let reorderedTabs = try XCTUnwrap(reordered["tabs"] as? [[String: Any]])
        XCTAssertEqual(reorderedTabs.first?["tab_id"] as? String, tabOneID)

        // 5. Navigate tab one to pageTwoURL, then test reload & back navigation.
        let navigated = try await call("browser_tab_navigate", [
            "tab_id": tabOneID, "action": "url", "url": pageTwoURL,
        ])
        XCTAssertEqual(navigated["ready_timed_out"] as? Bool, false)
        XCTAssertEqual((navigated["tab"] as? [String: Any])?["url"] as? String, pageTwoURL)
        _ = try await call("browser_tab_navigate", ["tab_id": tabOneID, "action": "reload"])
        let wentBack = try await call("browser_tab_navigate", ["tab_id": tabOneID, "action": "back"])
        XCTAssertEqual((wentBack["tab"] as? [String: Any])?["url"] as? String, pageOneURL)

        // 6. Seamless handoff to EmbeddedBrowserToolController AND busy-tab lease protection.
        let embedded = state.embeddedBrowserTools
        let tabsJSON = try await embedded.execute(taskKey: "turn-other", tool: "browser_tabs", arguments: Data("{}".utf8), ownerTaskID: "other-agent")
        XCTAssertTrue(tabsJSON.contains(tabOneID), "Visible tab created via browser_tab_create must be listed by browser_tabs")
        let bindArgs = try JSONSerialization.data(withJSONObject: ["tab_id": tabOneID])
        _ = try await embedded.execute(taskKey: "turn-other", tool: "browser_bind", arguments: bindArgs, ownerTaskID: "other-agent")
        let readOutput = try await embedded.execute(taskKey: "turn-other", tool: "browser_read", arguments: Data(#"{"view":"overview"}"#.utf8), ownerTaskID: "other-agent")
        XCTAssertTrue(readOutput.contains("Page One Heading"), "Agent should read DOM of visible workspace tab")

        // Another agent sees tabOne as busy and cannot close or navigate it while leased.
        let listedWhileBusy = try await call("browser_tab_list", [:])
        let listedTabs = try XCTUnwrap(listedWhileBusy["tabs"] as? [[String: Any]])
        let busyTabOne = try XCTUnwrap(listedTabs.first { $0["tab_id"] as? String == tabOneID })
        XCTAssertEqual(busyTabOne["busy"] as? Bool, true)
        do {
            _ = try await call("browser_tab_close", ["tab_id": tabOneID])
            XCTFail("Closing a tab leased by another active agent must be rejected")
        } catch let error as AppState.WorkspaceBrowserError {
            XCTAssertEqual(error, .tabBusy(tabOneID))
        }
        do {
            _ = try await call("browser_tab_navigate", ["tab_id": tabOneID, "action": "reload"])
            XCTFail("Navigating a tab leased by another active agent must be rejected")
        } catch let error as AppState.WorkspaceBrowserError {
            XCTAssertEqual(error, .tabBusy(tabOneID))
        }
        // The owning agent itself sees busy=false.
        let ownerListRaw = try await controller.execute(tool: "browser_tab_list", argumentsData: Data("{}".utf8), callingTaskID: "other-agent")
        let ownerListJSON = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(ownerListRaw.utf8)) as? [String: Any])
        let ownerTabs = try XCTUnwrap(ownerListJSON["tabs"] as? [[String: Any]])
        XCTAssertEqual(ownerTabs.first { $0["tab_id"] as? String == tabOneID }?["busy"] as? Bool, false)

        _ = await embedded.release(taskKey: "turn-other")
        // Turn cleanup must NOT destroy the visible workspace tab!
        XCTAssertEqual(session.workspaceBrowserTabs.count, 2, "Visible workspace tabs must survive turn release")

        // 7. Toggle browser pane closed and reopened, and verify multi-window scoping.
        let secondaryWindow = state.workspaceWindows.createTemporary()
        state.workspaceWindows.focus(secondaryWindow)
        let hidden = try await call("browser_pane", ["visible": false])
        XCTAssertEqual(hidden["browser_pane_open"] as? Bool, false)
        XCTAssertFalse(state.workspaceWindows.primary.browserSidePaneOpen, "Tool should target calling agent's owning window")
        let shown = try await call("browser_pane", ["visible": true])
        XCTAssertEqual(shown["browser_pane_open"] as? Bool, true)
        XCTAssertTrue(state.workspaceWindows.primary.browserSidePaneOpen)
        XCTAssertFalse(secondaryWindow.browserSidePaneOpen)
        state.workspaceWindows.focus(state.workspaceWindows.primary)
        state.workspaceWindows.remove(secondaryWindow)

        // 8. Close tab two explicitly, reopen it with browser_tab_reopen, then close all tabs.
        let closedTwo = try await call("browser_tab_close", ["tab_id": tabTwoID])
        XCTAssertEqual(closedTwo["closed_tab_id"] as? String, tabTwoID)
        XCTAssertEqual(closedTwo["remaining_count"] as? Int, 1)
        XCTAssertTrue(state.canReopenClosedTab, "Closed workspace tab should remain undoable for user")

        let reopenedTwo = try await call("browser_tab_reopen", [:])
        XCTAssertEqual(reopenedTwo["success"] as? Bool, true)
        XCTAssertEqual((reopenedTwo["tab"] as? [String: Any])?["url"] as? String, pageTwoURL)
        XCTAssertEqual(session.workspaceBrowserTabs.count, 2)
        let reopenedTwoID = try XCTUnwrap((reopenedTwo["tab"] as? [String: Any])?["tab_id"] as? String)

        _ = try await call("browser_tab_close", ["tab_id": reopenedTwoID])
        let closedOne = try await call("browser_tab_close", [:])
        XCTAssertEqual(closedOne["closed_tab_id"] as? String, tabOneID)
        XCTAssertEqual(closedOne["remaining_count"] as? Int, 0)
        XCTAssertEqual(session.workspaceBrowserTabs.count, 0)
    }

    func testMCPBridgeExposesAndExecutesWorkspaceBrowserTools() async throws {
        actor Spy {
            var observedTools: [String] = []
            func record(_ tool: String) { observedTools.append(tool) }
        }
        let spy = Spy()
        let bridge = OpenCodeBrowserBridge(
            includeBrowserTools: true,
            includeWorkspaceBrowserTools: true,
            includeAgentManagementTools: true
        ) { tool, _ in
            await spy.record(tool)
            return [#"{"success":true}"#]
        }
        let endpoint = try await bridge.start()
        do {
            func post(_ body: [String: Any]) async throws -> [String: Any] {
                var request = URLRequest(url: endpoint.url)
                request.httpMethod = "POST"
                request.setValue("application/json", forHTTPHeaderField: "Content-Type")
                request.setValue("Bearer " + endpoint.credential, forHTTPHeaderField: "Authorization")
                request.httpBody = try JSONSerialization.data(withJSONObject: body)
                let (data, _) = try await URLSession.shared.data(for: request)
                return try XCTUnwrap(try JSONSerialization.jsonObject(with: data) as? [String: Any])
            }

            _ = try await post(["jsonrpc": "2.0", "id": 1, "method": "initialize", "params": ["protocolVersion": "2025-11-25"]])
            let list = try await post(["jsonrpc": "2.0", "id": 2, "method": "tools/list", "params": [:]])
            let result = try XCTUnwrap(list["result"] as? [String: Any])
            let tools = try XCTUnwrap(result["tools"] as? [[String: Any]])
            let names = Set(tools.compactMap { $0["name"] as? String })
            XCTAssertEqual(names, EmbeddedBrowserTools.names.union(WorkspaceBrowserTools.names).union(AgentManagementTools.names))

            let call = try await post([
                "jsonrpc": "2.0", "id": 3, "method": "tools/call",
                "params": ["name": "browser_tab_create", "arguments": ["url": "https://example.com"]],
            ])
            let observed = await spy.observedTools
            XCTAssertEqual(observed, ["browser_tab_create"])
            XCTAssertNotNil(call["result"])

            // Concurrent distinct tool calls must queue cleanly in order without spurious rejection.
            async let firstParallel = post([
                "jsonrpc": "2.0", "id": 4, "method": "tools/call",
                "params": ["name": "agent_list", "arguments": [:]],
            ])
            async let secondParallel = post([
                "jsonrpc": "2.0", "id": 5, "method": "tools/call",
                "params": ["name": "browser_tab_list", "arguments": [:]],
            ])
            let (firstResult, secondResult) = try await (firstParallel, secondParallel)
            XCTAssertNotNil(firstResult["result"])
            XCTAssertNotNil(secondResult["result"])
            XCTAssertNil(firstResult["error"])
            XCTAssertNil(secondResult["error"])

            // Duplicate request IDs are still rejected cleanly.
            let duplicate = try await post([
                "jsonrpc": "2.0", "id": 5, "method": "tools/call",
                "params": ["name": "browser_tab_list", "arguments": [:]],
            ])
            XCTAssertNotNil(duplicate["error"])

            // Stdio ACP fallback descriptor must bridge stdin/stdout JSON-RPC to the same endpoint.
            let stdio = endpoint.stdioDescriptor
            XCTAssertNil(stdio["type"], "ACP McpServerStdio uses the untagged variant without type")
            let command = try XCTUnwrap(stdio["command"] as? String)
            let args = try XCTUnwrap(stdio["args"] as? [String])
            let envList = try XCTUnwrap(stdio["env"] as? [[String: String]])
            let proc = Process()
            proc.executableURL = URL(fileURLWithPath: command)
            proc.arguments = args
            var env = ProcessInfo.processInfo.environment
            for entry in envList {
                if let name = entry["name"], let value = entry["value"] {
                    env[name] = value
                }
            }
            proc.environment = env
            let stdinPipe = Pipe()
            let stdoutPipe = Pipe()
            proc.standardInput = stdinPipe
            proc.standardOutput = stdoutPipe
            try proc.run()
            let payload = """
            {"jsonrpc":"2.0","id":10,"method":"tools/list","params":{}}
            {"jsonrpc":"2.0","id":11,"method":"tools/call","params":{"name":"agent_list","arguments":{}}}
            """ + "\n"
            stdinPipe.fileHandleForWriting.write(Data(payload.utf8))
            stdinPipe.fileHandleForWriting.closeFile()
            proc.waitUntilExit()
            let stdoutData = stdoutPipe.fileHandleForReading.readDataToEndOfFile()
            let lines = String(decoding: stdoutData, as: UTF8.self)
                .split(separator: "\n")
                .compactMap { try? JSONSerialization.jsonObject(with: Data($0.utf8)) as? [String: Any] }
            XCTAssertEqual(lines.count, 2)
            XCTAssertNotNil(lines.first?["result"])
            XCTAssertNotNil(lines.last?["result"])
        } catch {
            await bridge.close()
            throw error
        }
        await bridge.close()
    }
}

private final class LoopbackFixtureServer: @unchecked Sendable {
    let port: UInt16
    private let listener: NWListener
    private let queue = DispatchQueue(label: "ComputaTests.LoopbackFixtureServer")

    private init(listener: NWListener, port: UInt16) {
        self.listener = listener
        self.port = port
    }

    static func start() async throws -> LoopbackFixtureServer {
        let params = NWParameters.tcp
        params.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: .any)
        let listener = try NWListener(using: params)
        let queue = DispatchQueue(label: "ComputaTests.LoopbackFixtureServer")
        listener.newConnectionHandler = { conn in
            conn.start(queue: queue)
            conn.receive(minimumIncompleteLength: 1, maximumLength: 4096) { data, _, _, _ in
                let req = data.flatMap { String(data: $0, encoding: .utf8) } ?? ""
                let isTwo = req.contains("GET /two ")
                let body = isTwo
                    ? "<!doctype html><html><head><title>Page Two</title></head><body><h1>Page Two Heading</h1></body></html>"
                    : "<!doctype html><html><head><title>Page One</title></head><body><h1>Page One Heading</h1><button>Go</button></body></html>"
                let payload = Data(body.utf8)
                let response = "HTTP/1.1 200 OK\r\nContent-Type: text/html; charset=utf-8\r\nContent-Length: \(payload.count)\r\nConnection: close\r\n\r\n"
                conn.send(content: Data(response.utf8) + payload, completion: .contentProcessed { _ in
                    conn.cancel()
                })
            }
        }
        let port = try await LoopbackHTTP.start(listener, queue: queue)
        return LoopbackFixtureServer(listener: listener, port: port)
    }

    func stop() {
        listener.cancel()
    }
}
