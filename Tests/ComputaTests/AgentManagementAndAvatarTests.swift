import AppKit
import Foundation
import SwiftUI
import WebKit
import XCTest
@testable import Computa

final class AgentManagementAndAvatarTests: XCTestCase {
    private func temporaryAvatarStore() throws -> (AgentAvatarStore, URL) {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("ComputaAvatarTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return (AgentAvatarStore(directory: dir), dir)
    }

    private func samplePNGData(width: Int = 320, height: Int = 200) throws -> Data {
        let rep = try XCTUnwrap(NSBitmapImageRep(
            bitmapDataPlanes: nil,
            pixelsWide: width,
            pixelsHigh: height,
            bitsPerSample: 8,
            samplesPerPixel: 4,
            hasAlpha: true,
            isPlanar: false,
            colorSpaceName: .deviceRGB,
            bytesPerRow: 0,
            bitsPerPixel: 0
        ))
        NSGraphicsContext.saveGraphicsState()
        defer { NSGraphicsContext.restoreGraphicsState() }
        let ctx = try XCTUnwrap(NSGraphicsContext(bitmapImageRep: rep))
        NSGraphicsContext.current = ctx
        NSColor.systemBlue.setFill()
        NSRect(x: 0, y: 0, width: width, height: height).fill()
        return try XCTUnwrap(rep.representation(using: .png, properties: [:]))
    }

    @MainActor
    func testAvatarStoreNormalizesRasterAndSVGAvatarsAndRejectsUnsafeInputs() async throws {
        let (store, dir) = try temporaryAvatarStore()
        defer { try? FileManager.default.removeItem(at: dir) }

        XCTAssertFalse(AgentAvatarStore.isValidFilename("../escape.png"))
        XCTAssertFalse(AgentAvatarStore.isValidFilename("not-a-uuid.png"))
        XCTAssertFalse(AgentAvatarStore.isValidFilename("\(UUID().uuidString).jpg"))

        let png = try samplePNGData(width: 400, height: 280)
        let saved = try store.saveRasterImage(data: png)
        XCTAssertTrue(AgentAvatarStore.isValidFilename(saved))
        let storedBytes = try XCTUnwrap(store.data(forFilename: saved))
        let storedRep = try XCTUnwrap(NSBitmapImageRep(data: storedBytes))
        XCTAssertEqual(storedRep.pixelsWide, 256)
        XCTAssertEqual(storedRep.pixelsHigh, 256)
        XCTAssertEqual(AgentAvatarStore.webURL(forFilename: saved), "localcodex-app://ui/agent-avatar/\(saved)")

        let fileURL = dir.appendingPathComponent("input.png")
        try png.write(to: fileURL)
        let fromPath = try await store.saveImage(fromFilePath: fileURL.path)
        XCTAssertNotNil(store.data(forFilename: fromPath))

        let fromBase64 = try await store.saveImage(fromBase64: "data:image/png;base64," + png.base64EncodedString())
        XCTAssertNotNil(store.data(forFilename: fromBase64))

        let svg = ##"<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 64 64"><circle cx="32" cy="32" r="28" fill="#3b82f6"/></svg>"##
        let fromSVG = try await store.saveSVG(svg)
        let svgBytes = try XCTUnwrap(store.data(forFilename: fromSVG))
        let svgRep = try XCTUnwrap(NSBitmapImageRep(data: svgBytes))
        XCTAssertEqual(svgRep.pixelsWide, 256)
        XCTAssertEqual(svgRep.pixelsHigh, 256)

        do {
            _ = try await store.saveSVG("<svg><script>alert(1)</script></svg>")
            XCTFail("Script-bearing SVG must be rejected")
        } catch let error as AgentAvatarStore.Failure {
            XCTAssertEqual(error, .invalidSVG)
        }

        store.delete(filename: saved)
        XCTAssertNil(store.data(forFilename: saved))
    }

    @MainActor
    func testAgentManagementToolsCreateRenameAvatarAndDeleteAgents() async throws {
        let (store, dir) = try temporaryAvatarStore()
        defer { try? FileManager.default.removeItem(at: dir) }
        let prefs = isolatedTestPreferences()
        let session = EmbeddedBrowserSession(persistent: false, defaults: prefs)
        defer { session.shutdown() }
        let initial = AgentTask(id: "agent-main", title: "Initial chat", summary: "", status: .draft, workspace: "/tmp", model: "local")
        let state = AppState(tasks: [initial], preferences: prefs, browserSession: session, agentAvatarStore: store)
        state.selectTask(initial.id)

        let controller = AgentManagementToolController { [weak state] tool, data, callingID in
            guard let state else { throw AppState.AgentManagementError.unavailable }
            return try await state.executeAgentManagementTool(tool, argumentsData: data, callingTaskID: callingID)
        }

        func callTool(_ tool: String, _ args: [String: Any], callingTaskID: AgentTask.ID?) async throws -> String {
            let data = try JSONSerialization.data(withJSONObject: args, options: [.sortedKeys])
            return try await controller.execute(tool: tool, argumentsData: data, callingTaskID: callingTaskID)
        }

        // 1. List agents: default has no custom avatar.
        let listRaw = try await callTool("agent_list", [:], callingTaskID: initial.id)
        let listJSON = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(listRaw.utf8)) as? [String: Any])
        XCTAssertEqual(listJSON["current_agent_id"] as? String, initial.id)
        let listed = try XCTUnwrap(listJSON["agents"] as? [[String: Any]])
        XCTAssertEqual(listed.count, 1)
        XCTAssertEqual(listed[0]["has_custom_avatar"] as? Bool, false)

        // 2. Rename current agent (defaulting to callingTaskID) and set instructions.
        _ = try await callTool(
            "agent_rename",
            ["name": "Release Bot", "instructions": "Keep releases tidy."],
            callingTaskID: initial.id
        )
        let renamedSnap = WebUISnapshot(state: state)
        XCTAssertEqual(renamedSnap.agentNames[initial.id], "Release Bot")
        XCTAssertEqual(state.workspaceTabs.agent(for: initial)?.instructions, "Keep releases tidy.")

        // 3. Set custom avatar via inline SVG, then replace via PNG file path, then delete avatar.
        let svg = ##"<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 64 64"><rect width="64" height="64" rx="32" fill="#10b981"/></svg>"##
        _ = try await callTool("agent_set_avatar", ["svg": svg], callingTaskID: initial.id)
        let firstAvatarFile = try XCTUnwrap(state.workspaceTabs.agent(for: initial)?.avatarFile)
        XCTAssertNotNil(store.data(forFilename: firstAvatarFile))
        XCTAssertEqual(WebUISnapshot(state: state).agentAvatars[initial.id], AgentAvatarStore.webURL(forFilename: firstAvatarFile))

        let replacementPath = dir.appendingPathComponent("replacement.png")
        try samplePNGData().write(to: replacementPath)
        _ = try await callTool("agent_set_avatar", ["image_path": replacementPath.path], callingTaskID: initial.id)
        let secondAvatarFile = try XCTUnwrap(state.workspaceTabs.agent(for: initial)?.avatarFile)
        XCTAssertNotEqual(secondAvatarFile, firstAvatarFile)
        XCTAssertNil(store.data(forFilename: firstAvatarFile), "Replacing an avatar should clean up the old image file")
        XCTAssertNotNil(store.data(forFilename: secondAvatarFile))

        _ = try await callTool("agent_delete_avatar", [:], callingTaskID: initial.id)
        XCTAssertNil(state.workspaceTabs.agent(for: initial)?.avatarFile)
        XCTAssertNil(store.data(forFilename: secondAvatarFile))
        XCTAssertNil(WebUISnapshot(state: state).agentAvatars[initial.id])

        // 4. Create a second agent with name, instructions, and base64 avatar.
        let pngBase64 = try samplePNGData().base64EncodedString()
        let createRaw = try await callTool(
            "agent_create",
            [
                "name": "Research Bot",
                "instructions": "Verify sources.",
                "avatar_base64": pngBase64,
                "select": true,
            ],
            callingTaskID: initial.id
        )
        let createJSON = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(createRaw.utf8)) as? [String: Any])
        let createdAgent = try XCTUnwrap(createJSON["agent"] as? [String: Any])
        let createdID = try XCTUnwrap(createdAgent["id"] as? String)
        XCTAssertEqual(createdAgent["name"] as? String, "Research Bot")
        XCTAssertEqual(createdAgent["has_custom_avatar"] as? Bool, true)
        XCTAssertEqual(state.selectedTaskID, createdID)
        let createdAvatarFile = try XCTUnwrap(state.workspaceTabs.agent(forKey: createdID)?.avatarFile)
        XCTAssertNotNil(store.data(forFilename: createdAvatarFile))

        // 5. Select another agent via agent_select and start a fresh thread via agent_start_fresh.
        _ = try await callTool("agent_select", ["agent_id": initial.id], callingTaskID: createdID)
        XCTAssertEqual(state.selectedTaskID, initial.id)

        // Attach a bound thread ID to initial so agent_start_fresh can roll it over into history.
        if let idx = state.tasks.firstIndex(where: { $0.id == initial.id }) {
            state.tasks[idx].runtimeThreadID = "thread-initial"
        }
        let freshRaw = try await callTool("agent_start_fresh", ["agent_id": initial.id, "select": true], callingTaskID: createdID)
        let freshJSON = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(freshRaw.utf8)) as? [String: Any])
        XCTAssertEqual(freshJSON["previous_agent_id"] as? String, initial.id)
        let freshAgent = try XCTUnwrap(freshJSON["agent"] as? [String: Any])
        let freshID = try XCTUnwrap(freshAgent["id"] as? String)
        XCTAssertNotEqual(freshID, initial.id)
        XCTAssertEqual(freshAgent["name"] as? String, "Release Bot")
        XCTAssertEqual(freshAgent["instructions"] as? String, "Keep releases tidy.")
        XCTAssertEqual(state.selectedTaskID, freshID)
        XCTAssertEqual(state.workspaceTabs.agent(forKey: freshID)?.history.first?.id, "thread-initial")

        // Multi-window scoping: agent_create invoked by a primary-window agent while a secondary window is focused still opens in primary.
        let secondaryWindow = state.workspaceWindows.createTemporary()
        state.workspaceWindows.focus(secondaryWindow)
        let scopedRaw = try await callTool("agent_create", ["name": "Scoped Bot"], callingTaskID: freshID)
        let scopedJSON = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(scopedRaw.utf8)) as? [String: Any])
        let scopedID = try XCTUnwrap((scopedJSON["agent"] as? [String: Any])?["id"] as? String)
        XCTAssertTrue(state.workspaceWindows.primary.order.contains(.agent(scopedID)))
        XCTAssertFalse(secondaryWindow.order.contains(.agent(scopedID)))
        state.workspaceWindows.focus(state.workspaceWindows.primary)
        state.workspaceWindows.remove(secondaryWindow)

        // newAgentDraft profile name must populate snapshot.agentNames.
        let draft = state.presentNewAgent()
        state.workspaceTabs.newAgentDraft?.profile = SavedWorkspace.Agent(name: "Draft Name")
        XCTAssertEqual(WebUISnapshot(state: state).agentNames[draft.id], "Draft Name")
        state.selectTask(freshID)

        // 6. Delete the newly created agent: removes it from tasks/open tabs, deletes avatar, persists tombstone,
        // and blocks late .taskUpserted resurrection.
        _ = try await callTool("agent_delete", ["agent_id": createdID], callingTaskID: freshID)
        XCTAssertFalse(state.tasks.contains { $0.id == createdID })
        XCTAssertFalse(state.openWorkspaceTabs.contains(.agent(createdID)))
        XCTAssertNil(store.data(forFilename: createdAvatarFile))
        XCTAssertTrue(state.workspaceTabs.deletedAgentIDs.contains(createdID.lowercased()))
        XCTAssertEqual(state.selectedTaskID, freshID)

        state.apply(.taskUpserted(AgentTask(id: createdID, title: "Ghost", summary: "", status: .completed, workspace: "/tmp", model: "local")))
        XCTAssertFalse(state.tasks.contains { $0.id == createdID }, "Deleted agent must not be resurrected by taskUpserted")

        // Verify developer instructions include workspace browser & agent management sections only when enabled,
        // without altering the default instructions output.
        let baselineInstructions = ComputaAgentInstructions.developerInstructions(embeddedBrowserTools: true)
        XCTAssertFalse(baselineInstructions.contains("browser_tab_create"))
        XCTAssertFalse(baselineInstructions.contains("agent_start_fresh"))
        let fullInstructions = ComputaAgentInstructions.developerInstructions(
            embeddedBrowserTools: true,
            workspaceBrowserTools: true,
            agentManagementTools: true
        )
        XCTAssertTrue(fullInstructions.hasPrefix(baselineInstructions))
        XCTAssertTrue(fullInstructions.contains("browser_tab_create"))
        XCTAssertTrue(fullInstructions.contains("browser_tab_reopen"))
        XCTAssertTrue(fullInstructions.contains("agent_start_fresh"))

        let reopenedSession = EmbeddedBrowserSession(persistent: false, defaults: prefs)
        defer { reopenedSession.shutdown() }
        let reopened = AppState(tasks: [initial], preferences: prefs, browserSession: reopenedSession, agentAvatarStore: store)
        XCTAssertTrue(reopened.workspaceTabs.deletedAgentIDs.contains(createdID.lowercased()))
    }

    @MainActor
    func testAgentModeDisablesAgentPinningAndRightClickMenuOffersAvatarAndDelete() async throws {
        let (store, dir) = try temporaryAvatarStore()
        defer { try? FileManager.default.removeItem(at: dir) }
        let prefs = isolatedTestPreferences()
        let session = EmbeddedBrowserSession(persistent: false, defaults: prefs)
        defer { session.shutdown() }
        let first = AgentTask(id: "agent-one", title: "Alpha", summary: "", status: .draft, workspace: "", model: "local")
        let second = AgentTask(id: "agent-two", title: "Beta", summary: "", status: .draft, workspace: "", model: "local")
        let state = AppState(tasks: [first, second], preferences: prefs, browserSession: session, agentAvatarStore: store)
        state.selectTask(first.id)
        state.selectTask(second.id)

        // Pinning an agent is disabled in agent mode, while pinning a browser tab still works.
        state.setWorkspaceTabPinned(.agent(first.id), pinned: true)
        XCTAssertFalse(state.workspaceTabs.pinnedTabs.contains(.agent(first.id)))
        XCTAssertEqual(WebUISnapshot(state: state).workspacePinnedCount, 0)

        let pageID = try XCTUnwrap(state.newWorkspaceBrowserTab())
        state.setWorkspaceTabPinned(.browser(pageID), pinned: true)
        XCTAssertTrue(state.workspaceTabs.pinnedTabs.contains(.browser(pageID)))

        // Right-click menu on an agent shows Change Avatar… and Delete Agent (no Pin Tab),
        // adds Remove Avatar when a custom avatar exists, and Delete Agent deletes the agent.
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 800, height: 600),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let webView = WKWebView(frame: NSRect(x: 0, y: 0, width: 800, height: 600))
        window.contentView = webView
        defer { window.close() }

        let bridge = WebBridge(state: state, window: state.workspaceTabs)
        bridge.attach(webView: webView)
        var capturedMenu: NSMenu?
        bridge.presentTabMenu = { menu in capturedMenu = menu }

        // Simulate receiving showWorkspaceTabMenu directly via bridge action.
        let openMenu: (String) -> NSMenu? = { id in
            capturedMenu = nil
            bridge.receiveForTesting(["action": "showWorkspaceTabMenu", "tab": ["kind": "agent", "id": id]])
            return capturedMenu
        }

        let initialMenu = try XCTUnwrap(openMenu(second.id))
        let initialTitles = initialMenu.items.compactMap { $0.isSeparatorItem ? nil : $0.title }
        XCTAssertEqual(initialTitles, ["Change Avatar…", "Delete Agent"])
        XCTAssertFalse(initialTitles.contains("Pin Tab"))
        XCTAssertFalse(initialTitles.contains("Unpin Tab"))

        let avatarFile = try store.saveRasterImage(data: samplePNGData())
        _ = try state.setAgentAvatar(id: second.id, filename: avatarFile)
        let withAvatarMenu = try XCTUnwrap(openMenu(second.id))
        let withAvatarTitles = withAvatarMenu.items.compactMap { $0.isSeparatorItem ? nil : $0.title }
        XCTAssertEqual(withAvatarTitles, ["Change Avatar…", "Remove Avatar", "Delete Agent"])

        let deleteItem = try XCTUnwrap(withAvatarMenu.items.first { $0.title == "Delete Agent" })
        _ = deleteItem.target?.perform(deleteItem.action, with: deleteItem)
        XCTAssertFalse(state.tasks.contains { $0.id == second.id })
        XCTAssertNil(store.data(forFilename: avatarFile))
    }

    func testMCPBridgeExposesAndExecutesAgentManagementTools() async throws {
        actor Spy {
            var observedTool: String?
            func record(_ tool: String) { observedTool = tool }
        }
        let spy = Spy()
        let bridge = OpenCodeBrowserBridge(includeBrowserTools: false, includeAgentManagementTools: true) { tool, _ in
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
            XCTAssertEqual(Set(tools.compactMap { $0["name"] as? String }), AgentManagementTools.names)

            let call = try await post([
                "jsonrpc": "2.0", "id": 3, "method": "tools/call",
                "params": ["name": "agent_list", "arguments": [:]],
            ])
            let observedTool = await spy.observedTool
            XCTAssertEqual(observedTool, "agent_list")
            XCTAssertNotNil(call["result"])
        } catch {
            await bridge.close()
            throw error
        }
        await bridge.close()
    }

    @MainActor
    func testWebKitServesCustomAgentAvatarAndHidesPinAndCloseControls() async throws {
        let (store, dir) = try temporaryAvatarStore()
        defer { try? FileManager.default.removeItem(at: dir) }
        let prefs = isolatedTestPreferences()
        let session = EmbeddedBrowserSession(persistent: false, defaults: prefs)
        let task = AgentTask(id: "agent-webkit", title: "WebKit Bot", summary: "", status: .draft, workspace: "/tmp", model: "local")
        let state = AppState(tasks: [task], preferences: prefs, browserSession: session, agentAvatarStore: store)
        state.selectTask(task.id)

        let host = NSHostingView(rootView: WebWorkspaceView(state: state, window: state.workspaceTabs))
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 1100, height: 700),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.layoutIfNeeded()
        defer { window.close(); session.shutdown() }

        func findWebView(in view: NSView) -> WKWebView? {
            if let wv = view as? WKWebView,
               wv.configuration.urlSchemeHandler(forURLScheme: WebUIResourceLocator.scheme) != nil {
                return wv
            }
            for sub in view.subviews {
                if let found = findWebView(in: sub) { return found }
            }
            return nil
        }

        let deadline = ContinuousClock.now + .seconds(10)
        var webView: WKWebView?
        while webView == nil, ContinuousClock.now < deadline {
            webView = findWebView(in: host)
            try await Task.sleep(for: .milliseconds(30))
        }
        let wv = try XCTUnwrap(webView)

        func eval(_ js: String) async throws -> Any? {
            try await wv.evaluateJavaScript(js)
        }

        func checkThreadTitle() async throws {
            let title = try await eval("document.querySelector('.toolbar-title-block strong')?.textContent") as? String
            let avatars = try await eval("document.querySelectorAll('.toolbar-title-block .agent-avatar').length") as? Int
            XCTAssertEqual(title, "WebKit Bot")
            XCTAssertEqual(avatars, 0, "The sidebar avatar must not be duplicated next to the thread title")
        }

        // Wait for sidebar row to render with default robot placeholder and no pin/close controls.
        var rendered = false
        while !rendered, ContinuousClock.now < deadline {
            let count = (try? await eval("document.querySelectorAll('.workspace-tab-row').length")) as? Int ?? 0
            if count > 0 { rendered = true; break }
            try await Task.sleep(for: .milliseconds(40))
        }
        XCTAssertTrue(rendered, "WebUI sidebar row should render")
        let handlers = try await eval("""
            [typeof window.webkit.messageHandlers.codexConversation,
             typeof window.webkit.messageHandlers.agentCLIUsage?.postMessage]
        """) as? [String]
        XCTAssertEqual(handlers, ["undefined", "function"])
        let pinCount = try await eval("document.querySelectorAll('.workspace-pin').length") as? Int
        let closeCount = try await eval("document.querySelectorAll('.workspace-close').length") as? Int
        let defaultCount = try await eval("document.querySelectorAll('.task-row-chat.selected .agent-avatar-default').length") as? Int
        XCTAssertEqual(pinCount, 0)
        XCTAssertEqual(closeCount, 0)
        XCTAssertEqual(defaultCount, 1, "The selected chat tab should show its default avatar")
        try await checkThreadTitle()

        // Upload a custom avatar and verify localcodex-app://ui/agent-avatar/<UUID>.png loads in <img>.
        let avatarFile = try store.saveRasterImage(data: samplePNGData(width: 128, height: 128))
        _ = try state.setAgentAvatar(id: task.id, filename: avatarFile)

        var loadedImages = 0
        let imgDeadline = ContinuousClock.now + .seconds(8)
        while ContinuousClock.now < imgDeadline {
            loadedImages = (try? await eval("""
                Array.from(document.querySelectorAll('.task-row-chat.selected img.agent-avatar-img'))
                  .filter(img => img.complete && img.naturalWidth > 0).length
            """)) as? Int ?? 0
            if loadedImages == 1 { break }
            try await Task.sleep(for: .milliseconds(40))
        }
        XCTAssertEqual(loadedImages, 1, "The custom avatar should load in the selected chat tab")
        try await checkThreadTitle()

        // Delete the custom avatar and verify it reverts to the robot placeholder.
        _ = try state.deleteAgentAvatar(id: task.id)
        var reverted = false
        let revertDeadline = ContinuousClock.now + .seconds(5)
        while ContinuousClock.now < revertDeadline {
            let defaults = (try? await eval("document.querySelectorAll('.task-row-chat.selected .agent-avatar-default').length")) as? Int ?? 0
            if defaults == 1 { reverted = true; break }
            try await Task.sleep(for: .milliseconds(40))
        }
        XCTAssertTrue(reverted, "Removing avatar should revert to robot icon placeholder")
        try await checkThreadTitle()
    }
}
