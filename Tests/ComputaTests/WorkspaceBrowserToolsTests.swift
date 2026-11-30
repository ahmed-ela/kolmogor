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
        XCTAssertNoThrow(try WorkspaceBrowserTools.validate(tool: "browser_pane", arguments: ["visible": true]))

        XCTAssertTrue(WorkspaceBrowserTools.requiresApproval(tool: "browser_tab_create"))
        XCTAssertTrue(WorkspaceBrowserTools.requiresApproval(tool: "browser_tab_close"))
        XCTAssertTrue(WorkspaceBrowserTools.requiresApproval(tool: "browser_tab_navigate"))
        XCTAssertFalse(WorkspaceBrowserTools.requiresApproval(tool: "browser_tab_list"))
        XCTAssertFalse(WorkspaceBrowserTools.requiresApproval(tool: "browser_tab_select"))
        XCTAssertFalse(WorkspaceBrowserTools.requiresApproval(tool: "browser_tab_pin"))
        XCTAssertFalse(WorkspaceBrowserTools.requiresApproval(tool: "browser_pane"))

        XCTAssertThrowsError(try WorkspaceBrowserTools.validate(tool: "browser_tab_create", arguments: ["url": "file:///etc/passwd"]))
        XCTAssertThrowsError(try WorkspaceBrowserTools.validate(tool: "browser_tab_create", arguments: ["url": "javascript:alert(1)"]))
        XCTAssertThrowsError(try WorkspaceBrowserTools.validate(tool: "browser_tab_select", arguments: ["tab_id": "not-a-uuid"]))
        XCTAssertThrowsError(try WorkspaceBrowserTools.validate(tool: "browser_tab_navigate", arguments: ["action": "url"]))
        XCTAssertThrowsError(try WorkspaceBrowserTools.validate(tool: "browser_tab_navigate", arguments: ["action": "reload", "url": "https://example.com"]))
        XCTAssertThrowsError(try WorkspaceBrowserTools.validate(tool: "browser_tab_pin", arguments: ["tab_id": UUID().uuidString]))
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
        let tabOne = try XCTUnwrap(createdOne["tab"] as? [String: Any])
        let tabOneID = try XCTUnwrap(tabOne["tab_id"] as? String)
        XCTAssertEqual(tabOne["selected"] as? Bool, true)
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

        // 4. Switch to tab two via browser_tab_select and unpin it via browser_tab_pin.
        let selectedTwo = try await call("browser_tab_select", ["tab_id": tabTwoID])
        XCTAssertEqual((selectedTwo["tab"] as? [String: Any])?["tab_id"] as? String, tabTwoID)
        XCTAssertEqual(session.selectedTabID?.uuidString, tabTwoID)

        let unpinned = try await call("browser_tab_pin", ["tab_id": tabTwoID, "pinned": false])
        XCTAssertEqual((unpinned["tab"] as? [String: Any])?["pinned"] as? Bool, false)

        // 5. Navigate tab one to pageTwoURL, then test reload & back navigation.
        let navigated = try await call("browser_tab_navigate", [
            "tab_id": tabOneID, "action": "url", "url": pageTwoURL,
        ])
        XCTAssertEqual((navigated["tab"] as? [String: Any])?["url"] as? String, pageTwoURL)
        _ = try await call("browser_tab_navigate", ["tab_id": tabOneID, "action": "reload"])
        let wentBack = try await call("browser_tab_navigate", ["tab_id": tabOneID, "action": "back"])
        XCTAssertEqual((wentBack["tab"] as? [String: Any])?["url"] as? String, pageOneURL)

        // 6. Seamless handoff to EmbeddedBrowserToolController: read page DOM of the visible tab created above!
        let embedded = EmbeddedBrowserToolController(transport: EmbeddedBrowserTabTransport(session: session))
        let tabsJSON = try await embedded.execute(taskKey: "turn-1", tool: "browser_tabs", arguments: Data("{}".utf8))
        XCTAssertTrue(tabsJSON.contains(tabOneID), "Visible tab created via browser_tab_create must be listed by browser_tabs")
        let bindArgs = try JSONSerialization.data(withJSONObject: ["tab_id": tabOneID])
        _ = try await embedded.execute(taskKey: "turn-1", tool: "browser_bind", arguments: bindArgs)
        let readOutput = try await embedded.execute(taskKey: "turn-1", tool: "browser_read", arguments: Data(#"{"view":"overview"}"#.utf8))
        XCTAssertTrue(readOutput.contains("Page One Heading"), "Agent should read DOM of visible workspace tab")
        _ = await embedded.release(taskKey: "turn-1")
        // Turn cleanup must NOT destroy the visible workspace tab!
        XCTAssertEqual(session.workspaceBrowserTabs.count, 2, "Visible workspace tabs must survive turn release")

        // 7. Toggle browser pane closed and reopened.
        let hidden = try await call("browser_pane", ["visible": false])
        XCTAssertEqual(hidden["browser_pane_open"] as? Bool, false)
        XCTAssertFalse(state.isBrowserPresented)
        let shown = try await call("browser_pane", ["visible": true])
        XCTAssertEqual(shown["browser_pane_open"] as? Bool, true)
        XCTAssertTrue(state.isBrowserPresented)

        // 8. Close tab two explicitly, then close active tab (tab one) with omitted tab_id.
        let closedTwo = try await call("browser_tab_close", ["tab_id": tabTwoID])
        XCTAssertEqual(closedTwo["closed_tab_id"] as? String, tabTwoID)
        XCTAssertEqual(closedTwo["remaining_count"] as? Int, 1)
        XCTAssertTrue(state.canReopenClosedTab, "Closed workspace tab should remain undoable for user")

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
