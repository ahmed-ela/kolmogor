import AppKit
import SwiftUI
import WebKit
import XCTest
@testable import Computa

final class EmbeddedBrowserPaneStateTests: XCTestCase {
    /// Exercise ordered and pre-order lifecycle states without ordering a real desktop window.
    private final class DetachTestWindow: NSWindow {
        var reportsOrdered = false
        override var isVisible: Bool { reportsOrdered }
    }

    @MainActor
    func testDetachingTabDoesNotOverwriteWindowManagerPlacement() async throws {
        let area = try XCTUnwrap(NSScreen.main).visibleFrame
        // The offline test can also consume a frame exported by AeroSpace's
        // layoutWorkspace() using two test windows and its horizontal tiles command.
        let tile: CGRect
        if let raw = ProcessInfo.processInfo.environment["KOLMOGOR_TEST_WINDOW_MANAGER_TILE"] {
            let values = try JSONDecoder().decode([CGFloat].self, from: Data(raw.utf8))
            guard values.count == 4, values.allSatisfy(\.isFinite), values[2] > 0, values[3] > 0 else {
                return XCTFail("Expected a window-manager frame [x,y,width,height]")
            }
            tile = CGRect(x: values[0], y: values[1], width: values[2], height: values[3])
        } else {
            tile = CGRect(x: area.midX, y: area.minY, width: floor(area.width / 2), height: area.height)
        }
        for alreadyOrdered in [false, true] {
            let prefs = isolatedTestPreferences()
            let session = EmbeddedBrowserSession(persistent: false, defaults: prefs)
            defer { session.shutdown() }
            let state = AppState(tasks: [], preferences: prefs, browserSession: session)
            let tabs = state.workspaceWindows.primary
            let hosting = WorkspaceWindowHosting(state: state)
            let id = try session.createTab()
            let page = try XCTUnwrap(session.humanTab(id: id))
            let tab = WorkspaceTabID.browser(page.workspaceID)
            state.selectWorkspaceTab(tab)
            let windows = (0..<2).map { _ in
                let w = DetachTestWindow(contentRect: CGRect(x: 80, y: 80, width: 560, height: 520),
                                         styleMask: [.titled, .closable, .resizable, .miniaturizable], backing: .buffered, defer: true)
                w.isReleasedWhenClosed = false
                return w
            }
            let bars = [WKWebView(), WKWebView()]
            defer { for w in windows { w.reportsOrdered = false; w.close() } }
            windows[0].reportsOrdered = true
            hosting.attach(windows[0], tabs: tabs, sidebar: bars[0], width: { 0 })
            var requested: UUID?
            hosting.openScene = { requested = $0 }
            let drop = CGPoint(x: area.minX + 24, y: area.maxY - 30)
            hosting.detach(tab, from: tabs, at: drop)
            let moved = try XCTUnwrap(state.workspaceWindows.temporary.first { $0.id == requested })
            let w = windows[1]
            if alreadyOrdered { w.setFrame(tile, display: false); w.reportsOrdered = true }
            let placementBeforeAttach = w.frame
            hosting.attach(w, tabs: moved, sidebar: bars[1], width: { 0 })
            if alreadyOrdered {
                XCTAssertEqual(w.frame, placementBeforeAttach, "A tile assigned before attach belongs to the window manager")
            } else {
                let expectedX = min(max(area.minX, drop.x - 64), area.maxX - w.frame.width)
                XCTAssertEqual(w.frame.minX, max(area.minX, expectedX), accuracy: 1,
                               "The drop point still places an ordinary new window before presentation")
                w.setFrame(tile, display: false)
                w.reportsOrdered = true
            }
            let assigned = w.frame
            for _ in 0..<50 where !moved.order.contains(tab) { await Task.yield() }
            XCTAssertTrue(moved.order.contains(tab))
            XCTAssertFalse(tabs.order.contains(tab))
            XCTAssertEqual(w.frame, assigned, "Completing a tab transfer must not reposition its window")
        }
    }


    @MainActor
    func testAddressPreferenceFieldsAndLiveUpgradeOffscreen() async throws {
        let live = ProcessInfo.processInfo.environment["KOLMOGOR_TEST_ADDRESS_HTTPS"] == "1"
        let prefs = isolatedTestPreferences()
        let session = try makePersistentBrowserTestSession(profileID: UUID(), defaults: prefs)
        defer { session.shutdown() }
        let library = try XCTUnwrap(session.historyLibrary)
        let state = AppState(tasks: [], preferences: prefs, browserSession: session)
        let url = URL(string: live ? "https://docs.python.org/3/tutorial/" : "https://docs.example.test/Team/Guide")!
        let shown = String(url.absoluteString.dropFirst(8))
        let prefix = "doc"
        let hostName = try XCTUnwrap(url.host)
        try library.recordVisit(url: url, title: "Guide")
        let choice = try XCTUnwrap(ChromeProfileLibrary.AddressChoice(prefix, picking: XCTUnwrap(library.matches(prefix).first)))
        if !live {
            for _ in 0..<2 { try library.recordVisit(url: url, typed: true, choice: choice) }
        }
        enum Surface: CaseIterable { case pane, palette, launcher }
        for surface in Surface.allCases {
            let id = try session.createTab()
            let tab = try XCTUnwrap(session.humanTab(id: id))
            state.selectWorkspaceTab(.browser(tab.workspaceID))
            var received: (URL, ChromeProfileLibrary.AddressChoice?)?
            var action: (NewTabDestination, String)?
            let root: AnyView
            switch surface {
            case .pane:
                root = AnyView(EmbeddedBrowserPane(session: session, onCloseTab: { _ in }, onClose: {}))
            case .palette:
                root = AnyView(BrowserAddressPalette(state: state, window: state.workspaceTabs, tab: tab, focusRequest: 1, close: {}))
            case .launcher:
                root = AnyView(WorkspaceTabLauncher(library: library, error: nil, launch: { action = ($0, $1) },
                                                   openPage: { received = ($0, $1) }, cancel: {}))
            }
            let host = NSHostingView(rootView: root)
            let window = NSWindow(contentRect: NSRect(x: -4000, y: -4000, width: 780, height: 520),
                                  styleMask: [.titled], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = host
            defer { window.close(); session.closeTab(id) }
            await settleLayout(host)
            let tag = surface == .launcher ? "workspace-tab-launcher" : "browser-address"
            let field = try XCTUnwrap(nativeViews(in: host).compactMap { $0 as? NSTextField }.first { $0.identifier?.rawValue == tag })
            field.selectText(nil)
            let editor = try XCTUnwrap(field.currentEditor() as? NSTextView)
            await settleLayout(host)
            let board = NSPasteboard.withUniqueName()
            defer { board.releaseGlobally() }
            let literal = hostName + "/" + (live ? "3/" : "Team/")
            board.setString(literal, forType: .string)
            XCTAssertTrue(editor.readSelection(from: board, type: .string))
            await settleLayout(host)
            XCTAssertEqual(editor.string, literal, "\(surface) must leave pasted text alone")
            editor.selectAll(nil)
            editor.insertText(prefix, replacementRange: editor.selectedRange())
            let expected = !live || surface == .launcher ? shown : hostName
            for _ in 0..<80 where editor.string != expected { try await Task.sleep(for: .milliseconds(20)) }
            XCTAssertEqual(editor.string, expected, "\(surface)")
            XCTAssertEqual(editor.selectedRange(), NSRange(location: 3, length: expected.utf16.count - 3), "\(surface)")
            editor.doCommand(by: #selector(NSResponder.deleteBackward(_:)))
            await settleLayout(host)
            XCTAssertEqual(editor.string, prefix, "\(surface) must dismiss the suffix")
            XCTAssertNil(session.webView(for: id)?.url)
            if surface == .launcher {
                editor.doCommand(by: #selector(NSResponder.moveDown(_:)))
                await settleLayout(host)
            }
            editor.doCommand(by: #selector(NSResponder.moveDown(_:)))
            await settleLayout(host)
            if surface != .pane {
                editor.doCommand(by: #selector(NSResponder.insertTab(_:)))
                await settleLayout(host)
                XCTAssertEqual(editor.string, url.absoluteString, "\(surface)")
                XCTAssertNil(session.webView(for: id)?.url)
                XCTAssertNil(received)
            }
            if live || surface == .launcher {
                editor.doCommand(by: #selector(NSResponder.insertNewline(_:)))
                await settleLayout(host)
                if surface == .launcher {
                    XCTAssertEqual(received?.0, url)
                    XCTAssertEqual(received?.1?.prefix, prefix)
                    XCTAssertNil(action)
                } else {
                    let page = try XCTUnwrap(session.webView(for: id))
                    for _ in 0..<300 where page.url != url || page.isLoading { try await Task.sleep(for: .milliseconds(50)) }
                    XCTAssertEqual(page.url, url)
                    await session.flushHistoryWrites()
                    let preferred = try library.matches(prefix).first?.preferredPrefix
                    XCTAssertEqual(preferred, surface == .palette ? prefix : nil, "\(surface) completed picks")
                }
            } else {
                editor.doCommand(by: #selector(NSResponder.cancelOperation(_:)))
                XCTAssertNil(session.webView(for: id)?.url)
            }
            XCTAssertFalse(window.isVisible)
        }
    }

    @MainActor
    func testAddressSuggestionEnterOpensAndTabOnlyFillsInBothLayouts() async throws {
        let site = try InitialRequestHTTPFixture(finalStatus: 200, finalHTML: "<title>Address keys fixture</title>")
        defer { site.stop() }
        let url = try await site.start().appendingPathComponent("human/final")
        let shown = String(url.absoluteString.dropFirst("http://".count))
        for palette in [false, true] {
            for selectRow in [false, true] {
                for useTab in [false, true] {
                    let scenario = "palette=\(palette) row=\(selectRow) tab=\(useTab)"
                    let prefs = isolatedTestPreferences()
                    let session = try makePersistentBrowserTestSession(profileID: UUID(), defaults: prefs)
                    defer { session.shutdown() }
                    let library = try XCTUnwrap(session.historyLibrary)
                    try library.recordVisit(url: url, title: "Address keys fixture", typed: true)
                    let state = AppState(tasks: [], preferences: prefs, browserSession: session)
                    let id = try session.createTab()
                    let tab = try XCTUnwrap(session.humanTab(id: id))
                    state.selectWorkspaceTab(.browser(tab.workspaceID))
                    let web = try XCTUnwrap(session.webView(for: id))
                    let root = palette
                        ? AnyView(BrowserAddressPalette(state: state, window: state.workspaceTabs, tab: tab, focusRequest: 1, close: {}))
                        : AnyView(EmbeddedBrowserPane(session: session, onCloseTab: { _ in }, onClose: {}))
                    let host = NSHostingView(rootView: root)
                    let window = NSWindow(contentRect: .init(x: 0, y: 0, width: 640, height: 420),
                                          styleMask: [.titled], backing: .buffered, defer: false)
                    window.isReleasedWhenClosed = false
                    window.contentView = host
                    defer { window.close() }
                    await settleLayout(host)
                    let field = try XCTUnwrap(nativeViews(in: host).compactMap { $0 as? NSTextField }
                        .first { $0.identifier?.rawValue == "browser-address" })
                    field.selectText(nil) // This fixture window is never ordered on screen.
                    let editor = try XCTUnwrap(field.currentEditor() as? NSTextView)
                    let initialURL = web.url
                    let prefix = String(shown.dropLast(3))
                    editor.insertText(prefix, replacementRange: editor.selectedRange())
                    for _ in 0..<100 where editor.string != shown {
                        try await Task.sleep(for: .milliseconds(15))
                    }
                    XCTAssertEqual(editor.string, shown, scenario)
                    XCTAssertEqual(editor.selectedRange(), NSRange(location: prefix.utf16.count, length: 3), scenario)
                    if selectRow {
                        editor.doCommand(by: #selector(NSResponder.moveDown(_:)))
                        await settleLayout(host)
                    }
                    var destination = url
                    if useTab {
                        editor.doCommand(by: #selector(NSResponder.insertTab(_:)))
                        await settleLayout(host)
                        let expected = selectRow ? url.absoluteString : shown
                        XCTAssertEqual(editor.string, expected, scenario)
                        XCTAssertEqual(editor.selectedRange(), NSRange(location: expected.utf16.count, length: 0), scenario)
                        XCTAssertTrue(window.firstResponder === editor, scenario)
                        XCTAssertEqual(web.url, initialURL, "Tab must not navigate: " + scenario)
                        if selectRow {
                            editor.insertText("#edited", replacementRange: editor.selectedRange())
                            XCTAssertEqual(editor.string, expected + "#edited", scenario)
                            destination = try XCTUnwrap(URL(string: url.absoluteString + "#edited"))
                        }
                    }
                    editor.doCommand(by: #selector(NSResponder.insertNewline(_:)))
                    let loaded = await waitForScriptBool(on: web, script: "document.title === 'Address keys fixture'")
                    XCTAssertTrue(loaded, scenario)
                    XCTAssertEqual(web.url, destination, scenario)
                    XCTAssertFalse(window.isVisible)
                }
            }
        }
    }

    @MainActor
    func testShippingSidebarOmitsSpacesAndMoveMenuEvenWithSavedGroups() async throws {
        let prefs = isolatedTestPreferences()
        let session = EmbeddedBrowserSession(persistent: false, defaults: prefs)
        defer { session.shutdown() }
        let state = AppState(tasks: [], preferences: prefs, browserSession: session)
        let a = try state.createAgent(name: "Planner", select: true)
        state.workspaceTabs.spaces.append(.init(name: "Archived", members: [.agent(a.id)]))
        let host = NSHostingView(rootView: WebWorkspaceView(state: state))
        let window = NSWindow(contentRect: .init(x: 0, y: 0, width: 1120, height: 700), styleMask: [.titled, .fullSizeContentView], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        defer { window.close() }
        await settleLayout(host)
        let ui = try XCTUnwrap(nativeViews(in: host).compactMap { $0 as? WKWebView }.first {
            $0.configuration.urlSchemeHandler(forURLScheme: WebUIResourceLocator.scheme) != nil
        })
        let row = "document.querySelector('[data-drag-id=\"\(a.id)\"]')"
        let absent = "!document.querySelector('.space-switcher,.space-welcome')"
        let ready = await waitForScriptBool(on: ui, script: "!!\(row) && \(absent)")
        XCTAssertTrue(ready)
        let bridge = try XCTUnwrap(ui.navigationDelegate as? WebBridge)
        var items: [String]?
        bridge.presentTabMenu = { items = $0.items.map(\.title) }
        _ = try await ui.evaluateJavaScript("\(row).dispatchEvent(new MouseEvent('contextmenu',{bubbles:true,cancelable:true,button:2})); true")
        await settleLayout(host)
        XCTAssertFalse(try XCTUnwrap(items).contains("Move to Space"))
        let notConsumed = try await ui.evaluateJavaScript("document.querySelector('.sidebar').dispatchEvent(new WheelEvent('wheel',{bubbles:true,cancelable:true,deltaX:90}))")
        XCTAssertEqual(notConsumed as? Bool, true)
        state.isTaskSidebarCollapsed = true
        let collapsed = await waitForScriptBool(on: ui, script: "!!document.querySelector('.agent-rail') && \(absent)")
        XCTAssertTrue(collapsed)
        XCTAssertFalse(window.isVisible)
    }

    @MainActor
    func testSpacesSidebarOffscreenMenuArrowsSwipeAndIsolation() async throws {
        let prefs = isolatedTestPreferences()
        let session = EmbeddedBrowserSession(persistent: false, defaults: prefs)
        defer { session.shutdown() }
        let state = AppState(tasks: [], preferences: prefs, browserSession: session, spacesEnabled: true)
        let initial = state.workspaceTabs.activeSpace.id
        let a = try state.createAgent(name: "Planner", select: true)
        let research = try XCTUnwrap(state.createSpace(named: "Research"))
        _ = try state.createAgent(name: "Reader", select: true)
        _ = try XCTUnwrap(state.createSpace(named: "Personal"))
        state.selectSpace(initial)
        state.appearance = .light
        state.isTaskSidebarCollapsed = false
        let host = NSHostingView(rootView: WebWorkspaceView(state: state))
        let window = NSWindow(contentRect: .init(x: 0, y: 0, width: 1120, height: 700), styleMask: [.titled, .fullSizeContentView], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        defer { window.close() }
        await settleLayout(host)
        let ui = try XCTUnwrap(nativeViews(in: host).compactMap { $0 as? WKWebView }.first {
            $0.configuration.urlSchemeHandler(forURLScheme: WebUIResourceLocator.scheme) != nil
        })
        func check(_ js: String, line: UInt = #line) async throws {
            let ok = await waitForScriptBool(on: ui, script: js)
            XCTAssertTrue(ok, js, line: line)
            if !ok { throw CocoaError(.coderInvalidValue) }
        }
        let title = "document.querySelector('.space-current')?.getAttribute('aria-label')"
        try await check("\(title) === 'Spaces: Main' && !!document.querySelector('[aria-label=Planner]')")
        let bridge = try XCTUnwrap(ui.navigationDelegate as? WebBridge)
        var menus = [[String]]()
        bridge.presentTabMenu = { menu in menus.append(menu.items.map(\.title)) } // No system menu or pointer.
        _ = try await ui.evaluateJavaScript("document.querySelector('.space-current').click(); true")
        await settleLayout(host)
        XCTAssertTrue(menus.last?.contains("Research") == true && menus.last?.contains("New Space…") == true)
        func wheel(_ x: Int, _ y: Int) async throws {
            _ = try await ui.evaluateJavaScript("document.querySelector('.sidebar').dispatchEvent(new WheelEvent('wheel',{bubbles:true,cancelable:true,deltaX:\(x),deltaY:\(y)})); true")
        }
        try await wheel(3, 80)
        await settleLayout(host)
        XCTAssertEqual(state.workspaceTabs.activeSpace.id, initial)
        try await wheel(65, 2)
        try await check("\(title) === 'Spaces: Research' && !!document.querySelector('[aria-label=Reader]') && !document.querySelector('[aria-label=Planner]')")
        try await wheel(75, 0)
        XCTAssertEqual(state.workspaceTabs.activeSpace.id, research, "Inertial tail must not skip a space")
        _ = try await ui.evaluateJavaScript("document.querySelector('[aria-label=\"Previous space\"]').click(); true")
        try await check("\(title) === 'Spaces: Main'")
        XCTAssertEqual(state.selectedTaskID, a.id)
        bridge.presentTabMenu = { menu in
            guard let moves = menu.item(withTitle: "Move to Space")?.submenu, moves.indexOfItem(withTitle: "Research") >= 0 else {
                return XCTFail("Missing Move to Space → Research")
            }
            moves.performActionForItem(at: moves.indexOfItem(withTitle: "Research"))
        }
        _ = try await ui.evaluateJavaScript("document.querySelector('[data-drag-id=\"\(a.id)\"]').dispatchEvent(new MouseEvent('contextmenu',{bubbles:true,cancelable:true,button:2})); true")
        try await check("!!document.querySelector('[aria-label=\"Space overview\"]') && !document.querySelector('[aria-label=Planner]')")
        XCTAssertNil(state.selectedTaskID)
        XCTAssertEqual(state.workspaceTabs.activeSpace.id, initial)
        bridge.presentTabMenu = { menu in
            let index = menu.indexOfItem(withTitle: "Research")
            if index >= 0 { menu.performActionForItem(at: index) } else { XCTFail("Missing space in picker") }
        }
        _ = try await ui.evaluateJavaScript("document.querySelector('.space-current').click(); true")
        try await check("\(title) === 'Spaces: Research' && !!document.querySelector('[data-drag-id=\"\(a.id)\"]')")
        _ = try await ui.evaluateJavaScript("document.querySelector('[aria-label=\"Next space\"]').click(); true")
        try await check("\(title) === 'Spaces: Personal' && !!document.querySelector('[aria-label=\"Space overview\"]')")
        _ = try await ui.evaluateJavaScript("document.querySelector('[aria-label=\"Previous space\"]').click(); true")
        try await check("\(title) === 'Spaces: Research'")
        try await check("document.querySelector('.space-current').getBoundingClientRect().width > 40 && document.querySelector('.space-switcher').getBoundingClientRect().bottom <= innerHeight - 30")
        if let path = ProcessInfo.processInfo.environment["KOLMOGOR_SPACES_RENDER"] {
            try await writeWebSnapshot(ui, path: path)
        }
        state.isTaskSidebarCollapsed = true
        try await check("!!document.querySelector('.agent-rail') && !document.querySelector('[aria-label=\"Next space\"]') && !!document.querySelector('.space-current')")
        try await Task.sleep(for: .milliseconds(240))
        try await wheel(-65, 1)
        try await check("\(title) === 'Spaces: Main'")
        // Exercise the real picker actions, field and completion without ordering a sheet on screen.
        var menuCommand = "New Space…", enteredName = "Design"
        bridge.presentTabMenu = { menu in
            let i = menu.indexOfItem(withTitle: menuCommand)
            if i >= 0 { menu.performActionForItem(at: i) } else { XCTFail("Missing \(menuCommand)") }
        }
        bridge.presentSpaceNameSheet = { alert, owner, finish in
            XCTAssertTrue(owner === window)
            let field = alert.accessoryView as? NSTextField
            XCTAssertNotNil(field)
            field?.stringValue = enteredName
            finish(.alertFirstButtonReturn)
        }
        func openPicker() async throws { _ = try await ui.evaluateJavaScript("document.querySelector('.space-current').click(); true") }
        try await openPicker()
        try await check("\(title) === 'Spaces: Design'")
        menuCommand = "Rename Space…"; enteredName = "Studio"
        try await openPicker()
        try await check("\(title) === 'Spaces: Studio'")
        menuCommand = "Remove Empty Space"
        try await openPicker()
        try await check("\(title) === 'Spaces: Personal'")
        XCTAssertFalse(state.workspaceTabs.spaces.contains { $0.name == "Studio" })
    }

    func testBrowserSitePreviewPreservesTheActualAddressAndTrustSignals() throws {
        for (url, preview) in [
            ("https://example.com/", "example.com"),
            ("https://xn--bcher-kva.example:8443/a%2Fb?q=x%20y#here", "xn--bcher-kva.example:8443/a%2Fb?q=x%20y#here"),
            ("http://example.com/path", "http://example.com/path"),
            ("https://user@example.com/", "https://user@example.com/"),
            ("about:blank", "about:blank"), ("not a URL", "not a URL")
        ] { XCTAssertEqual(BrowserAddressPreview.text(url), preview) }
        let url = try XCTUnwrap(URL(string: "https://docs.example.com:8443/"))
        XCTAssertEqual(BrowserSiteConnection.classify(url: url, settled: false, trusted: true, onlySecureContent: true), .unknown)
        XCTAssertEqual(BrowserSiteConnection.classify(url: url, settled: true, trusted: false, onlySecureContent: true), .unknown)
        XCTAssertEqual(BrowserSiteConnection.classify(url: url, settled: true, trusted: true, onlySecureContent: false), .mixed)
        XCTAssertEqual(BrowserSiteConnection.classify(url: url, settled: true, trusted: true, onlySecureContent: true), .secure)
        let site = try XCTUnwrap(BrowserSiteDocument(tabID: UUID(), documentID: UUID(), url: url))
        XCTAssertEqual(site.authority, "docs.example.com:8443")
        XCTAssertTrue(site.includesDataGroup("example.com"))
        for other in ["", "com", "ample.com", "other.example.com", "example.com.evil"] {
            XCTAssertFalse(site.includesDataGroup(other))
        }
    }

    @MainActor
    func testBrowserSiteSettingsAndWebsiteDataOffscreen() async throws {
        let prefs = isolatedTestPreferences()
        let session = EmbeddedBrowserSession(persistent: false, defaults: prefs)
        defer { session.shutdown() }
        let state = AppState(tasks: [], preferences: prefs, browserSession: session)
        let fixture = try InitialRequestHTTPFixture(finalStatus: 200, finalHTML: "<title>Site control test</title>")
        let url = try await fixture.start().appendingPathComponent("human/final")
        defer { fixture.stop() }
        let id = try session.createTab(url: url)
        let page = try XCTUnwrap(session.webView(for: id))
        let tab = try XCTUnwrap(session.humanTab(id: id))
        state.isBrowserPresented = true
        let hosting = NSHostingView(rootView: WebWorkspaceView(state: state))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1200, height: 700), styleMask: [.titled, .fullSizeContentView], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = hosting
        defer { window.close() }
        await settleLayout(hosting)
        let shell = try XCTUnwrap(nativeViews(in: hosting).compactMap { $0 as? WKWebView }.first {
            $0.configuration.urlSchemeHandler(forURLScheme: WebUIResourceLocator.scheme) != nil
        })
        for _ in 0..<100 where session.siteDocument(tabID: id) == nil { try await Task.sleep(for: .milliseconds(30)) }
        let current = try XCTUnwrap(session.siteDocument(tabID: id))
        XCTAssertEqual(tab.siteConnection, .http)
        XCTAssertEqual(current.url, url)
        _ = try await page.evaluateJavaScript("localStorage.setItem('fixture', 'test-only'); true")
        let data = await session.siteDataSummary(for: current)
        XCTAssertTrue(data?.contains(where: { $0.contains("Local storage") }) == true, String(describing: data))
        let info = NSHostingView(rootView: BrowserSitePanel(session: session, tab: tab, site: current))
        let panel = NSWindow(contentRect: .init(x: 0, y: 0, width: 280, height: 155), styleMask: [.borderless], backing: .buffered, defer: false)
        panel.isReleasedWhenClosed = false
        panel.contentView = info
        defer { panel.close() }
        await settleLayout(info)
        if let path = ProcessInfo.processInfo.environment["KOLMOGOR_SITE_PANEL_PNG"] { try writeWorkspacePNG(info, path: path) }

        // Compare the real button at rest and on hover without moving the system pointer.
        func iconInk(hovered: Bool) async throws -> Int {
            let icon = NSHostingView(rootView: BrowserSiteButton(session: session, tab: tab, hovered: hovered)
                .frame(width: 48, height: 32).background(Color.white).environment(\.colorScheme, .light))
            let canvas = NSWindow(contentRect: .init(x: 0, y: 0, width: 48, height: 32), styleMask: [.borderless], backing: .buffered, defer: false)
            canvas.isReleasedWhenClosed = false
            canvas.contentView = icon
            defer { canvas.close() }
            await settleLayout(icon)
            let bitmap = try XCTUnwrap(icon.bitmapImageRepForCachingDisplay(in: icon.bounds))
            icon.cacheDisplay(in: icon.bounds, to: bitmap)
            var count = 0
            for y in 0..<bitmap.pixelsHigh {
                for x in 0..<bitmap.pixelsWide {
                    if let c = bitmap.colorAt(x: x, y: y)?.usingColorSpace(.deviceRGB),
                       c.alphaComponent > 0.5 && c.redComponent < 0.85 { count += 1 }
                }
            }
            return count
        }
        let idle = try await iconInk(hovered: false)
        let hover = try await iconInk(hovered: true)
        XCTAssertLessThanOrEqual(idle, 2, "The idle leading slot should be empty.")
        XCTAssertGreaterThan(hover, idle + 5, "Hover should reveal the site controls glyph.")

        state.presentSettings()
        func choose(_ label: String, _ value: String) async throws {
            let q = "document.querySelector('select[aria-label=\"\(label)\"]')"
            let ready = await waitForScriptBool(on: shell, script: "!!\(q)")
            XCTAssertTrue(ready)
            _ = try await shell.evaluateJavaScript("\(q).value = '\(value)'; \(q).dispatchEvent(new Event('change', {bubbles:true})); true")
            await settleLayout(hosting)
        }
        try await choose("Browser pane tabs", "vertical")
        XCTAssertTrue(state.usesVerticalBrowserTabs)
        try await choose("Vertical tab bar", "pinned")
        XCTAssertTrue(state.keepsVerticalBrowserTabsExpanded)
        let other = EmbeddedBrowserSession(persistent: false)
        defer { other.shutdown() }
        let reopened = AppState(tasks: [], preferences: prefs, browserSession: other)
        XCTAssertTrue(reopened.usesVerticalBrowserTabs && reopened.keepsVerticalBrowserTabsExpanded)
        try await choose("Vertical tab bar", "hover")
        try await choose("Browser pane tabs", "horizontal")
        XCTAssertFalse(state.usesVerticalBrowserTabs || state.keepsVerticalBrowserTabsExpanded)
        try session.navigate(tabID: id, to: url.appendingPathComponent("other"))
        let stale = await session.siteDataSummary(for: current)
        XCTAssertNil(stale, "A menu for the previous document must not read the next document's data.")
    }

    @MainActor
    func testLiveHTTPSAddressSelectionAndSiteInfoOffscreen() async throws {
        guard let raw = ProcessInfo.processInfo.environment["KOLMOGOR_TEST_SITE_INFO_HTTPS_URL"],
              let url = URL(string: raw), url.scheme == "https" else { throw XCTSkip("Opt in with a public HTTPS test URL") }
        let session = EmbeddedBrowserSession(persistent: false, defaults: isolatedTestPreferences())
        defer { session.shutdown() }
        let id = try session.createTab(url: url)
        let tab = try XCTUnwrap(session.humanTab(id: id))
        let host = NSHostingView(rootView: EmbeddedBrowserPane(session: session, onCloseTab: { _ in }, onClose: {}))
        let window = NSWindow(contentRect: .init(x: 0, y: 0, width: 700, height: 440), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        defer { window.close() }
        for _ in 0..<300 where session.siteDocument(tabID: id) == nil { try await Task.sleep(for: .milliseconds(100)) }
        let site = try XCTUnwrap(session.siteDocument(tabID: id), "No committed site: host=\(tab.url?.host ?? "-"), loading=\(tab.isLoading), error=\(tab.error ?? "-")")
        XCTAssertEqual(tab.siteConnection, .secure)
        let origin = try XCTUnwrap(BrowserSavedLogins.origin(for: site.url))
        session.setSitePasswordPrompts(false, for: site)
        XCTAssertTrue(session.isNeverSaveOrigin(origin))
        session.setSitePasswordPrompts(true, for: site)
        XCTAssertFalse(session.isNeverSaveOrigin(origin))
        await settleLayout(host)
        let field = try XCTUnwrap(nativeViews(in: host).compactMap { $0 as? NSTextField }.first { $0.identifier?.rawValue == "browser-address" })
        window.makeFirstResponder(nil)
        await settleLayout(host)
        XCTAssertEqual(field.stringValue, BrowserAddressPreview.text(site.url.absoluteString))
        field.selectText(nil) // Only the private, never-ordered test window's editor.
        let editor = try XCTUnwrap(field.currentEditor())
        XCTAssertEqual(editor.string, site.url.absoluteString)
        XCTAssertEqual(editor.selectedRange, NSRange(location: 0, length: site.url.absoluteString.utf16.count))
        session.closeTab(id)
        session.setSitePasswordPrompts(false, for: site)
        XCTAssertFalse(session.isNeverSaveOrigin(origin))
    }

    @MainActor
    func testBrowserExpansionRestoresEachWindowsLayoutAndHonorsGates() throws {
        let session = EmbeddedBrowserSession(persistent: false)
        defer { session.shutdown() }
        let task = AgentTask(title: "Keep my chat", summary: "", status: .draft, workspace: "", model: "local")
        let state = AppState(tasks: [task], preferences: isolatedTestPreferences(), browserSession: session)
        state.selectTask(task.id)
        let window = state.workspaceTabs
        let other = state.workspaceWindows.createTemporary()
        for open in [false, true] {
            for collapsed in [false, true] {
                state.isBrowserPresented = open
                state.isTaskSidebarCollapsed = collapsed
                state.toggleBrowserExpansion()
                XCTAssertTrue(state.shouldPresentBrowserPane)
                XCTAssertTrue(WebUISnapshot(state: state).isBrowserExpanded)
                XCTAssertTrue(state.isTaskSidebarCollapsed)
                XCTAssertFalse(other.isBrowserExpanded)
                state.isTaskSidebarCollapsed = false
                XCTAssertEqual(window.isSidebarCollapsed, collapsed, "Pinning the expanded rail must not overwrite the ordinary layout")
                state.toggleBrowserExpansion()
                XCTAssertEqual(state.isBrowserPresented, open)
                XCTAssertEqual(state.isTaskSidebarCollapsed, collapsed)
                XCTAssertEqual(state.selectedTaskID, task.id)
            }
        }
        state.toggleBrowserExpansion()
        state.selectSidebarChat(task.id)
        XCTAssertFalse(window.isBrowserExpanded)
        XCTAssertTrue(state.isBrowserPresented)
        state.toggleBrowserExpansion()
        state.toggleWorkspaceBrowser()
        XCTAssertFalse(state.shouldPresentBrowserPane)
        XCTAssertFalse(window.isBrowserExpanded)
        state.presentedSheet = .settings
        state.toggleBrowserExpansion()
        XCTAssertFalse(window.isBrowserExpanded)
        state.presentedSheet = nil
        state.pendingApprovals = [.init(id: "gate", taskID: nil, kind: .computerUse, title: "Approve", summary: "", details: "")]
        state.toggleBrowserExpansion()
        XCTAssertFalse(window.isBrowserExpanded)
    }

    @MainActor
    func testCompactPaneSwitchesKeepThePageAndRespectExplicitExpansion() throws {
        let session = EmbeddedBrowserSession(persistent: false)
        defer { session.shutdown() }
        let task = AgentTask(title: "Chat", summary: "", status: .draft, workspace: "", model: "local")
        let state = AppState(tasks: [task], preferences: isolatedTestPreferences(), browserSession: session)
        state.selectTask(task.id)
        let page = try session.createTab()
        let tabs = state.workspaceTabs
        state.isTaskSidebarCollapsed = false
        state.isBrowserPresented = true
        tabs.usesCompactPanes = true
        XCTAssertTrue(WebUISnapshot(state: state).isBrowserExpanded)
        XCTAssertTrue(state.isTaskSidebarCollapsed)
        state.isTaskSidebarCollapsed = false
        XCTAssertNil(tabs.expandedBrowserRailCollapsed)
        XCTAssertFalse(state.isTaskSidebarCollapsed)
        tabs.usesCompactPanes = false
        XCTAssertFalse(tabs.isBrowserExpanded)
        XCTAssertTrue(state.shouldPresentBrowserPane)

        tabs.usesCompactPanes = true
        state.selectSidebarChat(task.id)
        XCTAssertFalse(state.shouldPresentBrowserPane)
        XCTAssertEqual(state.selectedTaskID, task.id)
        state.toggleWorkspaceBrowser()
        XCTAssertTrue(tabs.isBrowserExpanded)
        state.toggleBrowserExpansion()
        XCTAssertFalse(state.shouldPresentBrowserPane)
        state.toggleBrowserExpansion()
        tabs.usesCompactPanes = false
        XCTAssertTrue(tabs.isBrowserExpanded, "An explicit expansion must survive widening")
        tabs.usesCompactPanes = true
        let draft = state.presentNewAgent()
        state.composerText = "Keep this draft"
        XCTAssertFalse(state.shouldPresentBrowserPane)
        state.toggleAgentPane()
        XCTAssertTrue(tabs.isBrowserExpanded)
        state.toggleAgentPane()
        XCTAssertFalse(state.shouldPresentBrowserPane)
        XCTAssertEqual(tabs.presentedTaskID, draft.id)
        XCTAssertEqual(state.composerText, "Keep this draft")
        XCTAssertEqual(state.displayedBrowserTab?.id, page)
    }

    @MainActor
    func testBrowserExpansionSwitchesPagesWithoutReplacingTheChatSelection() throws {
        let session = EmbeddedBrowserSession(persistent: false)
        defer { session.shutdown() }
        let task = AgentTask(title: "Draft", summary: "", status: .draft, workspace: "", model: "local")
        let state = AppState(tasks: [task], preferences: isolatedTestPreferences(), browserSession: session, workspaceLayout: .mixedTabsWithSidePane)
        let first = try session.createTab(), second = try session.createTab()
        let firstPage = try XCTUnwrap(session.humanTab(id: first)).workspaceID
        state.selectTask(task.id)
        state.toggleBrowserExpansion()
        state.selectWorkspaceTab(.browser(firstPage))
        XCTAssertTrue(state.tabNavigationTargetsBrowserPane)
        XCTAssertEqual(state.addressableBrowserPage(in: state.workspaceTabs), firstPage)
        XCTAssertTrue(state.displayedBrowserTab === session.humanTab(id: first))
        state.toggleBrowserExpansion()
        XCTAssertFalse(state.tabNavigationTargetsBrowserPane)
        XCTAssertEqual(state.selectedWorkspaceTab, .agent(task.id))
        XCTAssertFalse(state.isBrowserPresented)
        XCTAssertEqual(session.workspaceBrowserTabs.count, 2)
        XCTAssertNotNil(session.humanTab(id: second))
    }

    @MainActor
    private final class FindMenuHarness: NSObject {
        private let previousMenu: NSMenu?
        private let action: () -> Void
        private(set) var invocations = 0

        init(action: @escaping () -> Void) {
            self.previousMenu = NSApp.mainMenu
            self.action = action
            super.init()
            let mainMenu = NSMenu()
            let editItem = NSMenuItem()
            let editMenu = NSMenu(title: "Edit")
            let findItem = NSMenuItem(title: "Find in Focused Pane…", action: #selector(triggerFind(_:)), keyEquivalent: "f")
            findItem.keyEquivalentModifierMask = .command
            findItem.target = self
            editMenu.addItem(findItem)
            editItem.submenu = editMenu
            mainMenu.addItem(editItem)
            NSApp.mainMenu = mainMenu
        }

        @objc private func triggerFind(_ sender: Any?) {
            invocations += 1
            action()
        }

        @discardableResult
        func dispatch(_ event: NSEvent, in window: NSWindow, hosting: WorkspaceWindowHosting) -> Bool {
            if hosting.handleReservedBrowserShortcut(event) { return true }
            if window.performKeyEquivalent(with: event) { return true }
            return NSApp.mainMenu?.performKeyEquivalent(with: event) == true
        }

        func restore() {
            NSApp.mainMenu = previousMenu
        }
    }

    @MainActor
    func testCommandFFollowsPaneClicksWithoutResponderTransfer() async throws {
        let prefs = isolatedTestPreferences()
        let session = EmbeddedBrowserSession(persistent: false, defaults: prefs)
        defer { session.shutdown() }
        let task = AgentTask(title: "Find routing", summary: "", status: .completed, workspace: "/tmp", model: "local",
                             entries: [.init(kind: .assistant, title: "Agent", body: "Conversation fixture")])
        let nextTask = AgentTask(title: "Next agent", summary: "", status: .completed, workspace: "/tmp", model: "local",
                                 entries: [.init(kind: .assistant, title: "Agent", body: "Next agent content")])
        let state = AppState(tasks: [task, nextTask], preferences: prefs, browserSession: session)
        let tab = try session.createTab()
        state.selectTask(task.id)
        state.isBrowserPresented = true
        let host = NSHostingView(rootView: WebWorkspaceView(state: state))
        let window = NSWindow(contentRect: .init(x: 0, y: 0, width: 1200, height: 720),
                              styleMask: [.titled, .resizable, .fullSizeContentView], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        defer { window.close() }
        let findMenu = FindMenuHarness { state.windowHosting.findInFocusedPane(in: window) }
        defer { findMenu.restore() }
        await settleLayout(host)
        let chat = try XCTUnwrap(nativeViews(in: host).compactMap { $0 as? WKWebView }.first {
            $0.configuration.urlSchemeHandler(forURLScheme: WebUIResourceLocator.scheme) != nil
        })
        let page = try XCTUnwrap(session.webView(for: tab))
        page.loadHTMLString("<p>Page fixture</p>", baseURL: nil)
        let chatReady = await waitForScriptBool(on: chat, script: "!!document.querySelector('.assistant-copy')")
        let pageReady = await waitForScriptBool(on: page, script: "document.body.textContent==='Page fixture'")
        XCTAssertTrue(chatReady && pageReady)
        let key = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: .command, timestamp: 0,
            windowNumber: window.windowNumber, context: nil, characters: "f", charactersIgnoringModifiers: "f", isARepeat: false, keyCode: 3))
        // Call the same observation and command handlers as the local event monitor.
        // Nonediting clicks need not move AppKit's first responder. Don't post
        // input, order a window on screen or use the system's key window here.
        func click(_ view: NSView) {
            state.windowHosting.recordPaneClick(in: window, at: view.convert(NSPoint(x: view.bounds.midX, y: view.bounds.midY), to: nil))
        }
        func pageField() -> NSTextField? {
            nativeViews(in: host).first { $0.identifier?.rawValue == "browser-page-find" } as? NSTextField
        }
        func waitForPageField() async -> NSTextField? {
            for _ in 0..<80 {
                if let field = pageField() { return field }
                try? await Task.sleep(for: .milliseconds(25))
            }
            return pageField()
        }
        XCTAssertTrue(window.makeFirstResponder(chat))
        click(page)
        XCTAssertTrue(findMenu.dispatch(key, in: window, hosting: state.windowHosting))
        let clickedPageField = await waitForPageField()
        XCTAssertNotNil(clickedPageField, "Clicked webpage, stale chat responder: Find must open on the page")

        XCTAssertTrue(window.makeFirstResponder(page))
        click(chat)
        XCTAssertTrue(state.windowHosting.handleReservedBrowserShortcut(key))
        let chatFind = await waitForScriptBool(on: chat, script: "document.activeElement.matches('.chat-find input')")
        XCTAssertTrue(chatFind, "Clicked transcript, stale page responder: Find must focus the conversation search")
        XCTAssertNil(pageField())

        click(chat)
        XCTAssertTrue(window.makeFirstResponder(page)) // subsequent keyboard focus supersedes the click
        XCTAssertTrue(findMenu.dispatch(key, in: window, hosting: state.windowHosting))
        let focusedPageField = await waitForPageField()
        XCTAssertNotNil(focusedPageField)
        // Native selection is synchronous, but the trusted WKWebView may not
        // have received the next conversation's snapshot or mounted its Find UI.
        XCTAssertTrue(window.makeFirstResponder(chat))
        state.selectTask(nextTask.id)
        XCTAssertTrue(state.windowHosting.handleReservedBrowserShortcut(key))
        let nextReady = await waitForScriptBool(on: chat, script: "document.querySelector('.assistant-copy')?.textContent.includes('Next agent content')")
        XCTAssertTrue(nextReady)
        let nextFind = await waitForScriptBool(on: chat, script: "document.activeElement.matches('.chat-find input')")
        XCTAssertTrue(nextFind, "Find must survive the native-to-WebKit handoff for the newly selected agent")
        _ = try await chat.evaluateJavaScript("""
            const f=document.querySelector('.chat-find input'); f.value='Next agent'; f.dispatchEvent(new Event('input',{bubbles:true})); true
            """)
        let matched = await waitForScriptBool(on: chat, script: "document.querySelector('.chat-find [aria-live]')?.textContent==='1 of 1'")
        XCTAssertTrue(matched)
        let prior = try XCTUnwrap(state.workspaceTabs.conversationFind?.id)
        XCTAssertTrue(state.windowHosting.handleReservedBrowserShortcut(key))
        _ = try await chat.callAsyncJavaScript("""
            window.webkit.messageHandlers.localCodex.postMessage({action:'closeConversationFind', taskID:task, requestID:prior}); return true
            """, arguments: ["task": nextTask.id, "prior": prior.uuidString], in: nil, contentWorld: .page)
        let selected = await waitForScriptBool(on: chat, script: """
            (()=>{const f=document.querySelector('.chat-find input');return f===document.activeElement &&
                f.value==='Next agent' && f.selectionStart===0 && f.selectionEnd===10})()
            """)
        XCTAssertTrue(selected, "Repeating Find must select the existing query; a stale close cannot dismiss it")
        _ = try await chat.evaluateJavaScript("document.activeElement.dispatchEvent(new KeyboardEvent('keydown',{key:'Escape',bubbles:true})); true")
        let closed = await waitForScriptBool(on: chat, script: "!document.querySelector('.chat-find')")
        XCTAssertTrue(closed)
        XCTAssertNil(state.workspaceTabs.conversationFind)
        // If the user resumes typing in the still-focused chat, that keyboard
        // interaction supersedes a pointer-only visit to the browser.
        XCTAssertTrue(window.makeFirstResponder(chat))
        click(page)
        let letter = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
            windowNumber: window.windowNumber, context: nil, characters: "x", charactersIgnoringModifiers: "x", isARepeat: false, keyCode: 7))
        XCTAssertFalse(state.windowHosting.handleReservedBrowserShortcut(letter))
        XCTAssertTrue(state.windowHosting.handleReservedBrowserShortcut(key))
        let keyboardOwned = await waitForScriptBool(on: chat, script: "document.activeElement.matches('.chat-find input')")
        XCTAssertTrue(keyboardOwned)
        XCTAssertNil(pageField())
        state.selectTask(task.id)
        let switched = await waitForScriptBool(on: chat, script: "document.querySelector('.assistant-copy')?.textContent.includes('Conversation fixture') && !document.querySelector('.chat-find')")
        XCTAssertTrue(switched)
        XCTAssertNil(state.workspaceTabs.conversationFind)
        XCTAssertFalse(window.isVisible)
    }

    @MainActor
    func testCommandFDefersToWebpagePreventDefaultBeforeNativeFind() async throws {
        let prefs = isolatedTestPreferences()
        let session = EmbeddedBrowserSession(persistent: false, defaults: prefs)
        defer { session.shutdown() }
        let task = AgentTask(title: "Docs find", summary: "", status: .completed, workspace: "/tmp", model: "local",
                             entries: [.init(kind: .assistant, title: "Agent", body: "Conversation fixture")])
        let state = AppState(tasks: [task], preferences: prefs, browserSession: session)
        let tab = try session.createTab()
        state.selectTask(task.id)
        state.isBrowserPresented = true
        let host = NSHostingView(rootView: WebWorkspaceView(state: state))
        let window = NSWindow(contentRect: .init(x: 0, y: 0, width: 1200, height: 720),
                              styleMask: [.titled, .resizable, .fullSizeContentView], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        defer { window.close() }
        let findMenu = FindMenuHarness { state.windowHosting.findInFocusedPane(in: window) }
        defer { findMenu.restore() }
        await settleLayout(host)
        let chat = try XCTUnwrap(nativeViews(in: host).compactMap { $0 as? WKWebView }.first {
            $0.configuration.urlSchemeHandler(forURLScheme: WebUIResourceLocator.scheme) != nil
        })
        let page = try XCTUnwrap(session.webView(for: tab))
        func require(_ web: WKWebView, _ script: String, line: UInt = #line) async throws {
            let ok = await waitForScriptBool(on: web, script: script)
            XCTAssertTrue(ok, script, line: line)
            if !ok { throw CocoaError(.coderInvalidValue) }
        }
        func pageField() -> NSTextField? {
            nativeViews(in: host).first { $0.identifier?.rawValue == "browser-page-find" } as? NSTextField
        }
        func waitForPageField() async -> NSTextField? {
            for _ in 0..<80 {
                if let field = pageField() { return field }
                try? await Task.sleep(for: .milliseconds(25))
            }
            return pageField()
        }
        func click(_ view: NSView) {
            state.windowHosting.recordPaneClick(in: window, at: view.convert(NSPoint(x: view.bounds.midX, y: view.bounds.midY), to: nil))
        }
        let key = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: .command, timestamp: 0,
            windowNumber: window.windowNumber, context: nil, characters: "f", charactersIgnoringModifiers: "f", isARepeat: false, keyCode: 3))

        // 1. Top-level webpage calling event.preventDefault() (e.g., Notion, editors, Google Docs toolbar/canvas).
        page.loadHTMLString("""
        <title>Docs Canvas</title>
        <input id='docs-find' type='text'>
        <script>
        window.__docsFindCount = 0;
        document.addEventListener('keydown', e => {
            if (e.metaKey && !e.ctrlKey && !e.altKey && e.key.toLowerCase() === 'f') {
                e.preventDefault();
                window.__docsFindCount += 1;
                document.getElementById('docs-find').focus();
            }
        });
        </script>
        """, baseURL: URL(string: "https://docs.example/document/1"))
        try await require(chat, "!!document.querySelector('.assistant-copy')")
        try await require(page, "document.title === 'Docs Canvas'")

        // Open Chat Find first, then click the Google Docs page (even with stale chat responder) and press Cmd+F.
        XCTAssertTrue(window.makeFirstResponder(chat))
        XCTAssertTrue(state.windowHosting.handleReservedBrowserShortcut(key))
        try await require(chat, "document.activeElement.matches('.chat-find input')")
        click(page)
        XCTAssertFalse(state.windowHosting.handleReservedBrowserShortcut(key),
                       "Cmd+F targeting a live webpage must defer to WebKit instead of swallowing the event")
        XCTAssertTrue(window.performKeyEquivalent(with: key))
        try await require(page, "window.__docsFindCount === 1 && document.activeElement?.id === 'docs-find'")
        try await require(chat, "!document.querySelector('.chat-find')")
        try await Task.sleep(for: .milliseconds(250))
        XCTAssertNil(pageField(), "Native Find bar must not open when the webpage prevented default on Cmd+F")
        XCTAssertEqual(findMenu.invocations, 0)

        // Expanded browser mode must also defer Cmd+F to the webpage first.
        state.toggleBrowserExpansion()
        await settleLayout(host)
        XCTAssertTrue(findMenu.dispatch(key, in: window, hosting: state.windowHosting))
        try await require(page, "window.__docsFindCount === 2")
        try await Task.sleep(for: .milliseconds(250))
        XCTAssertNil(pageField())
        state.toggleBrowserExpansion()
        await settleLayout(host)

        // Explicit menu invocation (Edit -> Find in Focused Pane…) still opens Kolmogor's native Find bar,
        // and pressing Cmd+F while focused inside that bar selects its text without re-sending Cmd+F to the page.
        XCTAssertTrue(state.windowHosting.findInFocusedPane(in: window))
        let nativeField = try XCTUnwrap(pageField())
        nativeField.stringValue = "needle"
        XCTAssertTrue(state.windowHosting.handleReservedBrowserShortcut(key))
        let editor = try XCTUnwrap(nativeField.currentEditor() as? NSTextView)
        XCTAssertEqual(editor.selectedRange(), NSRange(location: 0, length: "needle".utf16.count))
        try await Task.sleep(for: .milliseconds(150))
        try await require(page, "window.__docsFindCount === 2")
        editor.doCommand(by: #selector(NSResponder.cancelOperation(_:)))
        XCTAssertNil(pageField())

        // 2. Hidden contenteditable iframe calling event.preventDefault() (Google Docs' docs-texteventtarget-iframe pattern).
        page.loadHTMLString("""
        <title>Docs Iframe</title>
        <script>window.__iframeFindCount = 0;</script>
        <iframe id='text-target' srcdoc="<div id='ed' contenteditable='true'>doc</div><script>
            const ed = document.getElementById('ed');
            ed.focus();
            document.addEventListener('keydown', e => {
                if (e.metaKey && e.key.toLowerCase() === 'f') {
                    e.preventDefault();
                    parent.__iframeFindCount += 1;
                }
            });
            parent.__iframeReady = true;
        </script>"></iframe>
        """, baseURL: URL(string: "https://docs.example/document/2"))
        try await require(page, "window.__iframeReady === true")
        XCTAssertTrue(window.makeFirstResponder(page))
        XCTAssertTrue(findMenu.dispatch(key, in: window, hosting: state.windowHosting))
        try await require(page, "window.__iframeFindCount === 1")
        try await Task.sleep(for: .milliseconds(250))
        XCTAssertNil(pageField(), "Native Find bar must not open when a focused iframe prevented default on Cmd+F")

        // Switching focus back to Chat handles Cmd+F synchronously without delivering it to the webpage.
        XCTAssertTrue(window.makeFirstResponder(chat))
        XCTAssertTrue(state.windowHosting.handleReservedBrowserShortcut(key))
        try await require(chat, "document.activeElement.matches('.chat-find input')")
        try await Task.sleep(for: .milliseconds(150))
        try await require(page, "window.__iframeFindCount === 1")

        // 3. Ordinary page (and focused iframe) that does NOT call preventDefault() falls back to Kolmogor's Find bar.
        page.loadHTMLString("""
        <title>Ordinary Page</title>
        <script>
        window.__ordinarySeen = 0;
        document.addEventListener('keydown', e => { if (e.metaKey && e.key.toLowerCase() === 'f') window.__ordinarySeen += 1; });
        </script>
        <p>Regular article text</p>
        """, baseURL: URL(string: "https://article.example/"))
        try await require(page, "document.title === 'Ordinary Page'")
        XCTAssertTrue(window.makeFirstResponder(page))
        XCTAssertTrue(findMenu.dispatch(key, in: window, hosting: state.windowHosting))
        try await require(page, "window.__ordinarySeen === 1")
        let fallbackField = await waitForPageField()
        XCTAssertNotNil(fallbackField, "Unhandled Cmd+F on an ordinary page must fall back to Kolmogor's native Find bar")
        XCTAssertGreaterThanOrEqual(findMenu.invocations, 1)
        XCTAssertFalse(window.isVisible)
    }

    @MainActor
    func testCommandFFindsOnlyInFocusedConversationOrHumanPage() async throws {
        let prefs = isolatedTestPreferences()
        let session = EmbeddedBrowserSession(persistent: false, defaults: prefs)
        defer { session.shutdown() }
        let task = AgentTask(title: "SidebarOnly", summary: "", status: .completed, workspace: "/tmp", model: "local",
            entries: [.init(kind: .user, title: "User", body: "AgentNeedle one"),
                      .init(kind: .assistant, title: "Agent", body: "Agent**Needle** two; literal [a.b]")])
        let state = AppState(tasks: [task], preferences: prefs, browserSession: session)
        let page = try session.createTab()
        state.selectTask(task.id)
        state.isBrowserPresented = true
        let host = NSHostingView(rootView: WebWorkspaceView(state: state))
        let window = NSWindow(contentRect: .init(x: 0, y: 0, width: 1200, height: 720), styleMask: [.titled, .resizable, .fullSizeContentView],
                              backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        defer { window.close() }
        let findMenu = FindMenuHarness { state.windowHosting.findInFocusedPane(in: window) }
        defer { findMenu.restore() }
        await settleLayout(host)
        let chat = try XCTUnwrap(nativeViews(in: host).compactMap { $0 as? WKWebView }.first {
            $0.configuration.urlSchemeHandler(forURLScheme: WebUIResourceLocator.scheme) != nil
        })
        let browser = try XCTUnwrap(session.webView(for: page))
        browser.loadHTMLString("""
        <title>Find fixture</title><style>body{background:white;color:black}</style>
        <p><span id='first'>BrowserNeedle</span></p><div style='height:3500px'></div>
        <p><span id='second'>Browser<b>Needle</b></span> again</p>
        <script>onmessage=e=>{if(e.data==='frame-ready')document.body.dataset.frameReady='yes'}</script>
        <iframe id='child' sandbox='allow-scripts' style='border:0;width:230px;height:65px' srcdoc="<p>FrameNeedle</p><script>parent.postMessage('frame-ready','*')</script>"></iframe>
        """, baseURL: URL(string: "https://find-fixture.example/"))
        func require(_ web: WKWebView, _ script: String, line: UInt = #line) async throws {
            let ok = await waitForScriptBool(on: web, script: script)
            XCTAssertTrue(ok, script, line: line)
            if !ok { throw CocoaError(.coderInvalidValue) }
        }
        try await require(browser, "document.title === 'Find fixture'")
        try await require(chat, "document.querySelector('.assistant-copy')?.textContent.includes('AgentNeedle')")
        let key = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: .command, timestamp: 0,
            windowNumber: window.windowNumber, context: nil, characters: "f", charactersIgnoringModifiers: "f", isARepeat: false, keyCode: 3))
        XCTAssertTrue(window.makeFirstResponder(chat))
        XCTAssertTrue(state.windowHosting.handleReservedBrowserShortcut(key))
        try await require(chat, "document.activeElement.matches('.chat-find input')")
        func chatQuery(_ query: String) async throws {
            _ = try await chat.callAsyncJavaScript("const f=document.querySelector('.chat-find input'); f.value=q; f.dispatchEvent(new Event('input',{bubbles:true})); return true",
                                                  arguments: ["q":query], in: nil, contentWorld: .page)
        }
        // Check the compositor output at the actual hit, not a Find status or
        // a registered Range. Keep the find field focused as it is when typing.
        func paintedPixels(_ view: WKWebView, rectExpression: String) async throws -> Int {
            let script = "(() => { const r=(" + rectExpression + "); return [r.x,r.y,r.width,r.height] })()"
            let box = try await view.evaluateJavaScript(script) as? [Double]
            let b = try XCTUnwrap(box)
            let crop = WKSnapshotConfiguration()
            crop.rect = CGRect(x: b[0], y: b[1], width: b[2], height: b[3]).integral.intersection(view.bounds)
            guard !crop.rect.isEmpty else { XCTFail("Match is outside the viewport"); return 0 }
            let image = try await view.takeSnapshot(configuration: crop)
            let bitmap = try XCTUnwrap(NSBitmapImageRep(data: XCTUnwrap(image.tiffRepresentation)))
            var count = 0
            for y in 0..<bitmap.pixelsHigh {
                for x in 0..<bitmap.pixelsWide {
                    if let c = bitmap.colorAt(x: x, y: y)?.usingColorSpace(.sRGB), c.alphaComponent > 0.8,
                       max(c.redComponent, c.greenComponent, c.blueComponent) - min(c.redComponent, c.greenComponent, c.blueComponent) > 0.23 {
                        count += 1
                    }
                }
            }
            return count
        }
        let activeRect = "[...CSS.highlights.get('agent-find-active')][0].getBoundingClientRect()"
        // WebKit's find reply, frame selection signals and compositor commits
        // are asynchronous. A result that never becomes visible still fails.
        func settledPaint(_ view: WKWebView, _ expression: String, visible: Bool = true) async throws -> Int {
            var pixels = 0
            for _ in 0..<20 {
                pixels = try await paintedPixels(view, rectExpression: expression)
                if visible ? pixels > 50 : pixels < 10 { break }
                try await Task.sleep(for: .milliseconds(50))
            }
            return pixels
        }
        let label = "document.querySelector('.chat-find [aria-live]')?.textContent"
        try await chatQuery("agentneedle")
        try await require(chat, "\(label) === '1 of 2' && CSS.highlights.get('agent-find-active').size === 1")
        let chatPaint = try await paintedPixels(chat, rectExpression: activeRect)
        XCTAssertGreaterThan(chatPaint, 50, "The current chat result must actually be painted")
        _ = try await chat.evaluateJavaScript("document.activeElement.dispatchEvent(new KeyboardEvent('keydown',{key:'Enter',bubbles:true})); true")
        try await require(chat, "\(label) === '2 of 2'")
        _ = try await chat.evaluateJavaScript("document.activeElement.dispatchEvent(new KeyboardEvent('keydown',{key:'Enter',shiftKey:true,bubbles:true})); true")
        try await require(chat, "\(label) === '1 of 2'")
        for absent in ["SidebarOnly", "BrowserNeedle"] {
            try await chatQuery(absent)
            try await require(chat, "\(label) === 'No matches'")
        }
        try await chatQuery("[a.b]")
        try await require(chat, "\(label) === '1 of 1'")
        _ = try await chat.evaluateJavaScript("document.querySelector('.assistant-copy p').append(document.createTextNode(' [a.b]')); true")
        try await require(chat, "\(label) === '1 of 2'")

        XCTAssertTrue(window.makeFirstResponder(browser))
        XCTAssertTrue(findMenu.dispatch(key, in: window, hosting: state.windowHosting))
        try await require(chat, "!document.querySelector('.chat-find') && !CSS.highlights.has('agent-find-active')")
        func findField(_ id: String) -> NSTextField? { nativeViews(in: host).first { $0.identifier?.rawValue == id } as? NSTextField }
        var maybeField: NSTextField?
        for _ in 0..<80 {
            if let f = findField("browser-page-find") { maybeField = f; break }
            try await Task.sleep(for: .milliseconds(25))
        }
        let field = try XCTUnwrap(maybeField)
        _ = try await browser.evaluateJavaScript("CSS.highlights.set('site-owned', new Highlight()); true")
        let status = try XCTUnwrap(findField("browser-page-find-status"))
        XCTAssertIdentical(window.firstResponder, field.currentEditor())
        func checkPage(_ text: String, _ expected: String) async {
            field.stringValue = text
            field.delegate?.controlTextDidChange?(.init(name: NSControl.textDidChangeNotification, object: field))
            for _ in 0..<80 where status.stringValue != expected { try? await Task.sleep(for: .milliseconds(25)) }
            XCTAssertEqual(status.stringValue, expected)
        }
        await checkPage("AgentNeedle", "No matches")
        await checkPage("browserneedle", "Found")
        let firstRect = "document.querySelector('#first').getBoundingClientRect()"
        let firstPaint = try await settledPaint(browser, firstRect)
        XCTAssertGreaterThan(firstPaint, 50, "A found browser result must stay visibly highlighted while typing")
        XCTAssertIdentical(window.firstResponder, field.currentEditor())
        XCTAssertTrue(state.windowHosting.handleReservedBrowserShortcut(key))
        let editor = try XCTUnwrap(field.currentEditor() as? NSTextView)
        XCTAssertEqual(editor.selectedRange(), NSRange(location: 0, length: "browserneedle".utf16.count))
        let next = try XCTUnwrap(nativeViews(in: host).compactMap { $0 as? NSButton }.first { $0.toolTip == "Next match" })
        next.performClick(nil)
        try await require(browser, "window.scrollY > 1000")
        let nextPaint = try await settledPaint(browser, "document.querySelector('#second').getBoundingClientRect()")
        XCTAssertGreaterThan(nextPaint, 50, "The visible highlight must move to the next match")
        let previous = try XCTUnwrap(nativeViews(in: host).compactMap { $0 as? NSButton }.first { $0.toolTip == "Previous match" })
        previous.performClick(nil)
        try await require(browser, "window.scrollY < 1000")
        let backPaint = try await settledPaint(browser, firstRect)
        XCTAssertGreaterThan(backPaint, 50)
        // A sandboxed frame has its own opaque origin. The parent cannot walk
        // its DOM; the UI must paint WebKit's hit within that document.
        try await require(browser, "document.body.dataset.frameReady === 'yes' && document.querySelector('#child').contentDocument === null")
        await checkPage("FrameNeedle", "Found")
        try await require(browser, "window.scrollY > 1000")
        let frameRect = "document.querySelector('#child').getBoundingClientRect()"
        let framePaint = try await settledPaint(browser, frameRect)
        XCTAssertGreaterThan(framePaint, 50, "The selected match inside a cross-origin frame should be painted")
        await checkPage("NothingHere", "No matches")
        let cleared = try await settledPaint(browser, frameRect, visible: false)
        XCTAssertLessThan(cleared, 10, "A failed search must not leave the previous match highlighted")
        await checkPage("BrowserNeedle", "Found")
        editor.doCommand(by: #selector(NSResponder.cancelOperation(_:)))
        XCTAssertNil(findField("browser-page-find"))
        try await require(browser, "CSS.highlights.has('site-owned') && ![...CSS.highlights.keys()].some(k => k.startsWith('kolmogor-find-'))")
        let address = try XCTUnwrap(findField("browser-address"))
        XCTAssertTrue(window.makeFirstResponder(address))
        XCTAssertTrue(state.windowHosting.handleReservedBrowserShortcut(key))
        XCTAssertNotNil(findField("browser-page-find"), "A browser address editor belongs to the page, not the chat.")
        XCTAssertTrue(window.makeFirstResponder(chat))
        XCTAssertTrue(state.windowHosting.handleReservedBrowserShortcut(key))
        try await require(chat, "document.activeElement.matches('.chat-find input') && document.activeElement.value === ''")
        XCTAssertNil(findField("browser-page-find"))
        _ = try await chat.evaluateJavaScript("document.activeElement.dispatchEvent(new KeyboardEvent('keydown',{key:'Escape',bubbles:true})); true")
        try await require(chat, "!document.querySelector('.chat-find')")
        state.presentedSheet = .settings
        XCTAssertFalse(state.windowHosting.handleReservedBrowserShortcut(key))
    }

    @MainActor
    func testBrowserFindFrameSignalIsIsolatedAndSharedOnlyWhileNeeded() async throws {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        EmbeddedBrowserFindHighlight.prepare(config.userContentController)
        EmbeddedBrowserFindHighlight.prepare(config.userContentController)
        XCTAssertEqual(config.userContentController.userScripts.count, 1)
        let a = WKWebView(frame: .zero, configuration: config), b = WKWebView(frame: .zero, configuration: config)
        a.loadHTMLString("<title>Find bridge fixture</title>", baseURL: nil)
        let ready = await waitForScriptBool(on: a, script: "document.title === 'Find bridge fixture'")
        XCTAssertTrue(ready)
        let privateWorld = WKContentWorld.world(name: "kolmogor.human-page-find")
        func hasPort(_ world: WKContentWorld) async throws -> Bool {
            try await a.callAsyncJavaScript("return !!window.webkit?.messageHandlers?.kolmogorFindFrame",
                                            arguments: [:], in: nil, contentWorld: world) as? Bool == true
        }
        let before = try await hasPort(privateWorld)
        XCTAssertFalse(before)
        let first = EmbeddedBrowserFindHighlight(a), second = EmbeddedBrowserFindHighlight(b)
        let websiteAccess = try await hasPort(.page), whileFinding = try await hasPort(privateWorld)
        XCTAssertFalse(websiteAccess)
        XCTAssertTrue(whileFinding)
        first.dismiss()
        let stillActive = try await hasPort(privateWorld)
        XCTAssertTrue(stillActive, "Closing one popup's Find must not break another on the same controller")
        second.dismiss()
        let after = try await hasPort(privateWorld)
        XCTAssertFalse(after)
    }

    @MainActor
    func testAgentPaneShortcutRoundTripInOffscreenBrowserWindow() async throws {
        let prefs = isolatedTestPreferences()
        let session = EmbeddedBrowserSession(persistent: false, defaults: prefs)
        defer { session.shutdown() }
        let task = AgentTask(title: "Keep this agent", summary: "", status: .draft, workspace: "", model: "local")
        let state = AppState(tasks: [task], preferences: prefs, browserSession: session)
        let page = try session.createTab()
        state.selectTask(task.id)
        state.isTaskSidebarCollapsed = true
        state.toggleBrowserExpansion() // Start where the user starts: the browser fills the window.
        let host = NSHostingView(rootView: WebWorkspaceView(state: state))
        let window = NSWindow(contentRect: .init(x: 0, y: 0, width: 1220, height: 720),
                              styleMask: [.titled, .resizable, .fullSizeContentView], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        defer { window.close() }
        await settleLayout(host)
        let chat = try XCTUnwrap(nativeViews(in: host).compactMap { $0 as? WKWebView }.first {
            $0.configuration.urlSchemeHandler(forURLScheme: WebUIResourceLocator.scheme) != nil
        })
        let browser = try XCTUnwrap(session.webView(for: page))
        let other = state.workspaceWindows.createTemporary()
        func key(_ flags: NSEvent.ModifierFlags, repeatKey: Bool = false) throws -> NSEvent {
            try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags,
                timestamp: 0, windowNumber: window.windowNumber, context: nil, characters: "B",
                charactersIgnoringModifiers: "B", isARepeat: repeatKey, keyCode: 11))
        }
        let shortcut = try key([.command, .shift])
        XCTAssertFalse(state.windowHosting.handleReservedBrowserShortcut(try key(.command)))
        XCTAssertFalse(state.windowHosting.handleReservedBrowserShortcut(try key([.command, .option, .shift])))
        XCTAssertTrue(state.windowHosting.handleReservedBrowserShortcut(shortcut))
        let shown = await waitForScriptBool(on: chat, script: "document.querySelector('.workspace')?.getBoundingClientRect().width > 0 && !document.querySelector('.app-shell[data-browser-primary]')")
        XCTAssertTrue(shown)
        XCTAssertFalse(state.isTaskSidebarCollapsed)
        XCTAssertTrue(state.shouldPresentBrowserPane)
        XCTAssertEqual(state.selectedTaskID, task.id)
        XCTAssertTrue(state.windowHosting.handleReservedBrowserShortcut(try key([.command, .shift], repeatKey: true)))
        XCTAssertFalse(state.workspaceTabs.isBrowserExpanded)
        XCTAssertTrue(state.windowHosting.handleReservedBrowserShortcut(shortcut))
        let hidden = await waitForScriptBool(on: chat, script: "document.querySelector('.workspace')?.getBoundingClientRect().width === 0 && !!document.querySelector('.app-shell[data-browser-primary]')")
        XCTAssertTrue(hidden)
        await settleLayout(host)
        XCTAssertEqual(chat.bounds.width, SidebarRailGeometry.agents.width, accuracy: 1)
        XCTAssertTrue(chat.window === window)
        XCTAssertTrue(session.webView(for: page) === browser)
        XCTAssertEqual(state.displayedBrowserTab?.id, page)
        XCTAssertFalse(other.isBrowserExpanded)
        state.presentedSheet = .settings
        XCTAssertFalse(state.windowHosting.handleReservedBrowserShortcut(shortcut))
        XCTAssertTrue(state.workspaceTabs.isBrowserExpanded)
    }

    @MainActor
    func testAgentPaneShortcutPreservesDraftAcrossLayoutsAndHonorsGates() throws {
        for layout: WorkspaceLayout in [.chatListWithSidePane, .mixedTabsWithSidePane, .mixedTabs] {
            let prefs = isolatedTestPreferences()
            let session = EmbeddedBrowserSession(persistent: false, defaults: prefs)
            defer { session.shutdown() }
            let state = AppState(tasks: [], preferences: prefs, browserSession: session, workspaceLayout: layout)
            let page = try session.createTab()
            let tab = try XCTUnwrap(session.humanTab(id: page))
            state.selectWorkspaceTab(.browser(tab.workspaceID))
            if !state.mixesBrowserTabsInSidebar { state.toggleBrowserExpansion() }
            state.toggleAgentPane()
            XCTAssertFalse(state.workspaceTabs.isBrowserExpanded)
            XCTAssertNil(state.primaryBrowserID)
            let draft = try XCTUnwrap(state.workspaceTabs.presentedTaskID)
            state.composerText = "Unsent"
            state.toggleAgentPane()
            XCTAssertTrue(state.workspaceTabs.isBrowserExpanded)
            XCTAssertTrue(state.isTaskSidebarCollapsed)
            XCTAssertTrue(state.shouldPresentBrowserPane)
            state.workspaceTabs.isAPIProvidersPresented = true
            state.toggleAgentPane()
            XCTAssertTrue(state.workspaceTabs.isBrowserExpanded)
            state.workspaceTabs.isAPIProvidersPresented = false
            state.pendingApprovals = [.init(id: "gate", taskID: draft, kind: .computerUse, title: "Approve", summary: "", details: "")]
            state.toggleAgentPane()
            XCTAssertTrue(state.workspaceTabs.isBrowserExpanded)
            state.pendingApprovals = []
            state.toggleAgentPane()
            XCTAssertFalse(state.workspaceTabs.isBrowserExpanded)
            XCTAssertFalse(state.isTaskSidebarCollapsed)
            XCTAssertEqual(state.workspaceTabs.presentedTaskID, draft)
            XCTAssertEqual(state.composerText, "Unsent")
            XCTAssertEqual(state.shouldPresentBrowserPane, layout.allowsBrowserSidePane)
            XCTAssertTrue(state.displayedBrowserTab === tab)
            XCTAssertEqual(session.workspaceBrowserTabs.count, 1)
        }
    }

    @MainActor
    func testBrowserExpansionKeepsHoverAndChatWebViewAlive() async throws {
        let session = EmbeddedBrowserSession(persistent: false)
        defer { session.shutdown() }
        let state = AppState(tasks: [], preferences: isolatedTestPreferences(), browserSession: session)
        let host = NSHostingView(rootView: WebWorkspaceView(state: state))
        let window = NSWindow(contentRect: .init(x: 0, y: 0, width: 1220, height: 720),
                              styleMask: [.titled, .resizable, .fullSizeContentView], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        defer { window.close() }
        await settleLayout(host)
        let chat = try XCTUnwrap(nativeViews(in: host).compactMap { $0 as? WKWebView }.first {
            $0.configuration.urlSchemeHandler(forURLScheme: WebUIResourceLocator.scheme) != nil
        })
        func waitForWidth(_ width: CGFloat, line: UInt = #line) async {
            for _ in 0..<50 {
                host.layoutSubtreeIfNeeded()
                if abs(chat.bounds.width - width) <= 1 { return }
                try? await Task.sleep(for: .milliseconds(20))
            }
            XCTAssertEqual(chat.bounds.width, width, accuracy: 1, line: line)
        }
        state.toggleBrowserExpansion()
        await waitForWidth(SidebarRailGeometry.agents.width)
        let hidesChat = await waitForScriptBool(on: chat, script:
            "document.querySelector('.workspace')?.getBoundingClientRect().width === 0 && !!document.querySelector('.app-shell[data-browser-primary]')")
        XCTAssertTrue(hidesChat)
        let rail = try XCTUnwrap(chat.trackingAreas.compactMap { $0.owner as? SidebarRail }.first)
        rail.onHover(true)
        await waitForWidth(SidebarRailGeometry.agents.expandedWidth)
        rail.onHover(false)
        await waitForWidth(SidebarRailGeometry.agents.width)
        state.toggleBrowserExpansion()
        await settleLayout(host)
        XCTAssertTrue(chat.window === window)
        XCTAssertGreaterThan(chat.bounds.width, SidebarRailGeometry.agents.expandedWidth)
        let restoresChat = await waitForScriptBool(on: chat, script: "document.querySelector('.workspace')?.getBoundingClientRect().width > 0")
        XCTAssertTrue(restoresChat)
    }

    @MainActor
    func testFaviconSpinnerHasATransparentCenterAndVisibleRim() throws {
        let index = try XCTUnwrap(WebUIResourceLocator.indexURL)
        let url = index.deletingLastPathComponent().appendingPathComponent("icons/favicon-loading.svg")
        let icon = try XCTUnwrap(NSImage(contentsOf: url))
        let pixels = try XCTUnwrap(NSBitmapImageRep(data: XCTUnwrap(icon.tiffRepresentation)))
        let centerY = pixels.pixelsHigh / 2
        let center = try XCTUnwrap(pixels.colorAt(x: pixels.pixelsWide / 2, y: centerY))
        let rim = try XCTUnwrap(pixels.colorAt(x: pixels.pixelsWide * 14 / 16, y: centerY))
        XCTAssertEqual(center.alphaComponent, 0)
        XCTAssertGreaterThan(rim.alphaComponent, 0.5)
    }

    @MainActor
    func testExternalWebLinksOpenInSelectedHumanTabsOnly() throws {
        let prefs = isolatedTestPreferences()
        let session = EmbeddedBrowserSession(profileID: UUID(), defaults: prefs)
        defer { session.shutdown() }
        let state = AppState(tasks: [], preferences: prefs, browserSession: session, workspaceLayout: .mixedTabs)
        let receiver = state.workspaceWindows.createTemporary()
        let primary = state.workspaceWindows.primary

        for invalid in ["file:///tmp/private", "localcodex-app://ui/index.html", "about:blank", "https://user@example.test/"] {
            state.openExternalWebsite(try XCTUnwrap(URL(string: invalid)), in: receiver)
        }
        XCTAssertTrue(session.workspaceBrowserTabs.isEmpty)
        let links = ["http://example.test/path", "https://example.test/sign-in?next=%2Fdocs#start"]
        for link in links {
            state.openExternalWebsite(try XCTUnwrap(URL(string: link)), in: receiver)
            let page = try XCTUnwrap(session.humanTab(id: XCTUnwrap(session.selectedTabID)))
            XCTAssertEqual(receiver.selectedPage, page.workspaceID)
            XCTAssertNil(primary.selectedPage)
        }
        XCTAssertEqual(session.restorablePages.map { $0.url?.absoluteString }, links)
    }

    @MainActor
    func testAvatarSpinnerUsesNeutralColorInBothAppearances() async throws {
        let session = EmbeddedBrowserSession(persistent: false)
        defer { session.shutdown() }
        let task = AgentTask(title: "Working", summary: "", status: .running, workspace: "", model: "local")
        let state = AppState(tasks: [task], preferences: isolatedTestPreferences(), browserSession: session)
        state.workspaceTabs.open(.agent(task.id))
        state.isTaskSidebarCollapsed = true
        let host = NSHostingView(rootView: WebWorkspaceView(state: state))
        let window = NSWindow(contentRect: .init(x: 0, y: 0, width: 980, height: 640),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        defer { window.close() }
        await settleLayout(host)
        let web = try XCTUnwrap(nativeViews(in: host).compactMap { $0 as? WKWebView }.first {
            $0.configuration.urlSchemeHandler(forURLScheme: WebUIResourceLocator.scheme) != nil
        })
        for (appearance, expected) in [("light", "rgb(113, 113, 122)"), ("dark", "rgb(161, 161, 170)")] {
            state.appearance = appearance == "light" ? .light : .dark
            let matches = await waitForScriptBool(on: web, script: """
                (() => {
                    const glyph = document.querySelector('.agent-rail .task-row-spinner-badge > .task-row-spinner');
                    return document.documentElement.dataset.appearance === '\(appearance)' && glyph
                        && getComputedStyle(glyph).backgroundColor === '\(expected)';
                })()
                """)
            XCTAssertTrue(matches, "The avatar must show the neutral spinner in \(appearance) mode")
        }
    }

    @MainActor
    func testNewWorkspaceTabOpensGoogleAndExplicitLinkOpensItsDestination() throws {
        let prefs = isolatedTestPreferences()
        let session = EmbeddedBrowserSession(profileID: UUID(), defaults: prefs)
        defer { session.shutdown() }
        let state = AppState(tasks: [], preferences: prefs, browserSession: session)

        state.newWorkspaceBrowserTab()
        let first = try XCTUnwrap(session.workspaceBrowserTabs.first?.workspaceID)
        XCTAssertNil(state.primaryBrowserID)
        XCTAssertTrue(state.shouldPresentBrowserPane)
        let link = try XCTUnwrap(URL(string: "https://example.test/article"))
        state.newWorkspaceBrowserTab(url: link)
        let second = try XCTUnwrap(session.humanTab(id: XCTUnwrap(session.selectedTabID))?.workspaceID)

        XCTAssertNotEqual(first, second)
        XCTAssertEqual(session.restorablePages.map(\.id), [first, second])
        XCTAssertEqual(session.restorablePages.map { $0.url?.absoluteString },
                       ["https://www.google.com/", link.absoluteString])
        XCTAssertEqual(state.commandTab(inBrowserPane: true), .browser(second))
        state.selectAdjacentWorkspaceTab(.previous, inBrowserPane: true)
        XCTAssertEqual(state.commandTab(inBrowserPane: true), .browser(first))
        state.closeWorkspaceTab(.browser(first))
        XCTAssertEqual(state.commandTabs(inBrowserPane: true), [.browser(second)])
        XCTAssertTrue(state.openWorkspaceTabs.isEmpty)
        XCTAssertTrue(WebUISnapshot(state: state).workspaceBrowsers.isEmpty)
    }

    @MainActor
    func testReloadTargetsOnlyTheSelectedVisibleWorkspacePage() async throws {
        let site = try InitialRequestHTTPFixture(finalStatus: 200, finalHTML: "<title>Reload fixture</title>")
        let url = try await site.start().appendingPathComponent("human/final")
        defer { site.stop() }
        let preferences = isolatedTestPreferences()
        let session = EmbeddedBrowserSession(persistent: false, defaults: preferences)
        defer { session.shutdown() }
        let agent = AgentTask(title: "Agent", summary: "", status: .draft, workspace: "", model: "local")
        let state = AppState(tasks: [agent], preferences: preferences, browserSession: session, workspaceLayout: .mixedTabs)
        let id = try session.createTab(url: url)
        let tab = try XCTUnwrap(session.humanTab(id: id))
        let page = try XCTUnwrap(session.webView(for: id))
        state.selectWorkspaceTab(.browser(tab.workspaceID))
        let loaded = await waitForScriptBool(on: page, script: "document.title === 'Reload fixture' && document.readyState === 'complete'")
        XCTAssertTrue(loaded)
        XCTAssertEqual(state.reloadableBrowserTabID(inBrowserPane: false), id)

        state.selectTask(agent.id)
        XCTAssertNil(state.reloadableBrowserTabID(inBrowserPane: false))
        state.selectWorkspaceTab(.browser(tab.workspaceID))
        state.presentedSheet = .settings
        XCTAssertNil(state.reloadableBrowserTabID(inBrowserPane: true))
        state.presentedSheet = nil
        let blank = try session.createTab()
        state.selectWorkspaceTab(.browser(try XCTUnwrap(session.humanTab(id: blank)).workspaceID))
        XCTAssertNil(state.reloadableBrowserTabID(inBrowserPane: false))
        state.selectWorkspaceTab(.browser(tab.workspaceID))
        state.pendingApprovals = [.init(id: "gate", taskID: nil, kind: .computerUse, title: "Approve", summary: "", details: "")]
        XCTAssertNil(state.reloadableBrowserTabID(inBrowserPane: false))
    }

    @MainActor
    func testCycleWorkspaceTabsFollowsMixedOrderAndWraps() throws {
        let session = EmbeddedBrowserSession(persistent: false)
        defer { session.shutdown() }
        let tasks = ["First", "Second", "History"].map {
            AgentTask(title: $0, summary: "", status: .draft, workspace: "", model: "local")
        }
        let state = AppState(tasks: tasks, preferences: isolatedTestPreferences(), browserSession: session, workspaceLayout: .mixedTabs)
        let first = WorkspaceTabID.agent(tasks[0].id)
        let second = WorkspaceTabID.agent(tasks[1].id)
        state.selectTask(tasks[1].id)
        let page = try session.createTab()
        let browser = WorkspaceTabID.browser(try XCTUnwrap(session.humanTab(id: page)).workspaceID)
        state.workspaceTabs.move(first, to: browser)
        XCTAssertEqual(state.openWorkspaceTabs, [first, browser, second])
        state.selectWorkspaceTab(first)
        for expected in [browser, second, first] {
            state.selectAdjacentWorkspaceTab(.next)
            XCTAssertEqual(state.selectedWorkspaceTab, expected)
        }
        for expected in [second, browser, first] {
            state.selectAdjacentWorkspaceTab(.previous)
            XCTAssertEqual(state.selectedWorkspaceTab, expected)
        }
        state.presentedSheet = .settings
        state.selectAdjacentWorkspaceTab(.next)
        XCTAssertEqual(state.selectedWorkspaceTab, first)
        state.presentedSheet = nil

        state.closeWorkspaceTab(browser)
        state.isTaskSidebarCollapsed = true
        state.selectAdjacentWorkspaceTab(.previous)
        XCTAssertEqual(state.selectedWorkspaceTab, second)
        state.closeWorkspaceTab(first)
        state.selectAdjacentWorkspaceTab(.next)
        XCTAssertEqual(state.selectedWorkspaceTab, second)
        state.closeWorkspaceTab(second)
        state.selectAdjacentWorkspaceTab(.previous)
        XCTAssertNil(state.selectedWorkspaceTab)
        XCTAssertTrue(state.openWorkspaceTabs.isEmpty)
    }

    @MainActor
    func testReopenRestoresBrowserAndAgentTabsInReverseCloseOrder() async throws {
        let site = try InitialRequestHTTPFixture(finalStatus: 200, finalHTML: "<title>Reopened page</title>")
        let origin = try await site.start()
        let url = try XCTUnwrap(URL(string: "human/final#article", relativeTo: origin)?.absoluteURL)
        defer { site.stop() }
        let prefs = isolatedTestPreferences()
        let session = EmbeddedBrowserSession(persistent: false, defaults: prefs)
        defer { session.shutdown() }
        let task = AgentTask(title: "Active agent", summary: "", status: .running, workspace: "", model: "local")
        let state = AppState(tasks: [task], preferences: prefs, browserSession: session, workspaceLayout: .mixedTabs)
        let originalID = try session.createTab(url: url, requestsMobileSite: true)
        let original = try XCTUnwrap(session.humanTab(id: originalID))
        let originalView = try XCTUnwrap(session.webView(for: originalID))
        let second = try session.createTab()
        let secondBrowser = WorkspaceTabID.browser(try XCTUnwrap(session.humanTab(id: second)).workspaceID)
        let sidebar = state.openWorkspaceTabs
        let strip = session.workspaceBrowserTabs.map(\.workspaceID)
        let browser = WorkspaceTabID.browser(original.workspaceID)
        state.closeWorkspaceTab(browser)
        state.closeWorkspaceTab(secondBrowser)
        state.closeWorkspaceTab(.agent(task.id))
        state.reopenClosedTab()
        XCTAssertEqual(state.selectedWorkspaceTab, .agent(task.id))
        XCTAssertEqual(state.tasks.first { $0.id == task.id }?.status, .running)
        XCTAssertTrue(session.workspaceBrowserTabs.isEmpty)
        state.reopenClosedTab()
        XCTAssertEqual(state.selectedWorkspaceTab, secondBrowser)
        XCTAssertEqual(session.workspaceBrowserTabs.count, 1)
        state.reopenClosedTab()
        XCTAssertEqual(state.selectedWorkspaceTab, browser)
        XCTAssertEqual(state.openWorkspaceTabs, sidebar)
        XCTAssertEqual(session.workspaceBrowserTabs.map(\.workspaceID), strip)
        let restored = try XCTUnwrap(session.humanTab(id: XCTUnwrap(session.selectedTabID)))
        XCTAssertNotEqual(restored.id, originalID)
        XCTAssertTrue(restored.requestsMobileSite)
        let view = try XCTUnwrap(session.webView(for: restored.id))
        XCTAssertFalse(view === originalView)
        let loaded = await waitForScriptBool(on: view, script: "document.title === 'Reopened page' && location.hash === '#article'")
        XCTAssertTrue(loaded)
        XCTAssertEqual(view.url, url)
        XCTAssertFalse(state.canReopenClosedTab)
        state.reopenClosedTab()
        XCTAssertEqual(session.workspaceBrowserTabs.count, 2)
    }

    @MainActor
    func testReopenHonorsSheetAndRemainsAvailableAtAgentLimit() throws {
        let prefs = isolatedTestPreferences()
        let session = EmbeddedBrowserSession(persistent: false, maximumAgentTabs: 1, defaults: prefs)
        defer { session.shutdown() }
        let state = AppState(tasks: [], preferences: prefs, browserSession: session)
        let id = try session.createTab(url: URL(string: "https://example.test/callback?code=private&state=flow"))
        let original = try XCTUnwrap(session.humanTab(id: id))
        state.closeWorkspaceTab(.browser(original.workspaceID))
        state.presentedSheet = .settings
        state.reopenClosedTab()
        XCTAssertTrue(session.workspaceBrowserTabs.isEmpty)
        XCTAssertFalse(state.canReopenClosedTab)
        state.presentedSheet = nil
        let tool = try session.createToolTab(url: XCTUnwrap(URL(string: "about:blank")))
        state.reopenClosedTab()
        XCTAssertFalse(state.canReopenClosedTab)
        XCTAssertEqual(session.workspaceBrowserTabs.count, 1)
        session.closeTab(tool)
        let reopened = try XCTUnwrap(session.humanTab(id: XCTUnwrap(session.selectedTabID)))
        XCTAssertEqual(reopened.workspaceID, original.workspaceID)
        XCTAssertNil(session.restorablePage(for: reopened)?.url)
        XCTAssertTrue(state.shouldPresentBrowserPane)
        XCTAssertFalse(state.canReopenClosedTab)
    }

    @MainActor
    func testCycleRevealsOffscreenTabAndPreservesComposerFocus() async throws {
        let session = EmbeddedBrowserSession(persistent: false)
        defer { session.shutdown() }
        let tasks = (1...150).map { AgentTask(title: "Agent \($0)", summary: "", status: .draft, workspace: "", model: "local") }
        let state = AppState(tasks: tasks, preferences: isolatedTestPreferences(), browserSession: session)
        for task in tasks.dropFirst() { state.selectTask(task.id) }

        let host = NSHostingView(rootView: WebWorkspaceView(state: state))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1000, height: 680), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.orderBack(nil)
        defer { window.close() }
        await settleLayout(host)
        let chat = try XCTUnwrap(nativeViews(in: host).compactMap { $0 as? WKWebView }
            .first { $0.configuration.urlSchemeHandler(forURLScheme: WebUIResourceLocator.scheme) != nil })
        let loaded = await waitForScriptBool(on: chat, script: "document.querySelector('.task-list')?.scrollHeight >= 150 * 28 && document.querySelectorAll('[data-tab-kind]').length < 80")
        XCTAssertTrue(loaded)
        _ = try await chat.evaluateJavaScript("document.querySelector('.composer-shell textarea').focus(); true")
        state.selectAdjacentWorkspaceTab(.previous)
        let revealed = await waitForScriptBool(on: chat, script: """
            (() => {
                const list = document.querySelector('.task-list');
                const row = list.querySelector('[aria-current="page"]');
                return row?.getAttribute('aria-label') === 'Agent 1' && list.scrollTop > 0
                    && row.getBoundingClientRect().bottom <= list.getBoundingClientRect().bottom + 1
                    && document.activeElement === document.querySelector('.composer-shell textarea');
            })()
            """)
        XCTAssertTrue(revealed)
    }

    @MainActor
    func testTwoWorkspaceWindowsKeepTheirOwnSidebarBrowserViewsAndUnsentDraft() async throws {
        let prefs = isolatedTestPreferences()
        let session = EmbeddedBrowserSession(persistent: false, defaults: prefs)
        defer { session.shutdown() }
        let state = AppState(tasks: [], preferences: prefs, browserSession: session, workspaceLayout: .mixedTabs)
        let windows = state.workspaceWindows
        let primary = windows.primary, detached = windows.createTemporary()
        state.createTask()
        let agent = try XCTUnwrap(primary.selection)
        let first = try session.createTab()
        let firstTab = try XCTUnwrap(session.humanTab(id: first))
        let second = try session.createTab()
        let secondTab = try XCTUnwrap(session.humanTab(id: second))
        state.selectWorkspaceTab(agent)
        XCTAssertTrue(state.transferTabs([.browser(secondTab.workspaceID)], from: primary, to: detached))

        func show(_ tabs: WorkspaceTabs) async throws -> (NSWindow, WKWebView) {
            let host = NSHostingView(rootView: WebWorkspaceView(state: state, window: tabs))
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1000, height: 680),
                                  styleMask: [.titled], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = host
            window.orderBack(nil)
            await settleLayout(host)
            let shell = try XCTUnwrap(nativeViews(in: host).compactMap { $0 as? WKWebView }.first {
                $0.configuration.urlSchemeHandler(forURLScheme: WebUIResourceLocator.scheme) != nil
            })
            return (window, shell)
        }
        let (mainWindow, mainUI) = try await show(primary)
        defer { mainWindow.close() }
        let (otherWindow, otherUI) = try await show(detached)
        defer { otherWindow.close() }
        let mainReady = await waitForScriptBool(on: mainUI, script: "document.querySelectorAll('.workspace-tab-row').length === 2 && !!document.querySelector('#task-prompt')")
        let otherReady = await waitForScriptBool(on: otherUI, script: "document.querySelectorAll('.workspace-tab-row').length === 1 && !document.querySelector('#task-prompt')")
        XCTAssertTrue(mainReady && otherReady)
        _ = try await mainUI.evaluateJavaScript("""
            const field = document.querySelector('#task-prompt'); field.value = 'Keep my draft';
            field.dispatchEvent(new Event('input', {bubbles:true})); true
            """)
        for _ in 0..<100 where state.composerDrafts[agent.id] == nil { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual(state.composerDrafts[agent.id], "Keep my draft")
        windows.withWindow(primary) { state.selectWorkspaceTab(.browser(firstTab.workspaceID)) }
        for _ in 0..<100 where session.webView(for: first)?.window !== mainWindow || session.webView(for: second)?.window !== otherWindow {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertTrue(session.webView(for: first)?.window === mainWindow)
        XCTAssertTrue(session.webView(for: second)?.window === otherWindow)
        XCTAssertTrue(state.transferTabs([agent], from: primary, to: detached))
        let received = await waitForScriptBool(on: otherUI, script: "document.querySelector('#task-prompt')?.value === 'Keep my draft'")
        XCTAssertTrue(received)
        let mainStillBrowser = await waitForScriptBool(on: mainUI, script: "document.querySelectorAll('.workspace-tab-row').length === 1 && !document.querySelector('#task-prompt')")
        XCTAssertTrue(mainStillBrowser)
        XCTAssertEqual(primary.selection, .browser(firstTab.workspaceID))
        XCTAssertEqual(detached.selection, agent)
    }

    @MainActor
    func testComposerHeightTracksRewrapAndClearedDraftWithoutAnotherKeystroke() async throws {
        let task = AgentTask(title: "Composer sizing", summary: "", status: .draft, workspace: "/tmp", model: "local")
        let session = EmbeddedBrowserSession(persistent: false, defaults: isolatedTestPreferences())
        defer { session.shutdown() }
        let state = AppState(tasks: [task], preferences: isolatedTestPreferences(), browserSession: session)
        let host = NSHostingView(rootView: WebWorkspaceView(state: state))
        let w = NSWindow(contentRect: .init(x: 0, y: 0, width: 1200, height: 760),
                         styleMask: [.titled, .resizable], backing: .buffered, defer: false)
        w.isReleasedWhenClosed = false
        w.contentView = host
        defer { w.close() }
        await settleLayout(host)
        let chat = try XCTUnwrap(nativeViews(in: host).compactMap { $0 as? WKWebView }.first {
            $0.configuration.urlSchemeHandler(forURLScheme: WebUIResourceLocator.scheme) != nil
        })
        let ready = await waitForScriptBool(on: chat, script: "!!document.querySelector('#task-prompt')")
        XCTAssertTrue(ready)
        guard ready else { return }
        let measure = """
            const field = document.querySelector('#task-prompt'), shell = field.closest('.composer-shell');
            const layout = () => new Promise(resolve => setTimeout(resolve, 100));
            const height = () => Math.round(field.getBoundingClientRect().height);
            const type = async text => { field.value = text; field.dispatchEvent(new Event('input',{bubbles:true})); await layout(); };
            shell.style.width = '240px';
            await type('word '.repeat(40));
            field.setSelectionRange(4, 9);
            const narrow = height();
            shell.style.width = '660px'; await layout();
            const wide = height();
            shell.style.width = '240px'; await layout();
            const narrowAgain = height(), selectionKept = Number(field.selectionStart === 4 && field.selectionEnd === 9);
            await type('line\\n'.repeat(80));
            const capped = height(), overflow = field.scrollHeight - field.clientHeight;
            await type('');
            shell.style.width = '116px'; await layout();
            const empty = height(), minimum = parseFloat(getComputedStyle(field).minHeight);
            shell.parentElement.classList.add('is-reviewing'); await layout();
            return [narrow, wide, narrowAgain, capped, overflow, empty, minimum, height(), selectionKept];
            """
        for legacy in [false, true] {
            if legacy {
                // Exercise the real fallback component on a modern WKWebView.
                chat.configuration.userContentController.addUserScript(WKUserScript(source: """
                    const originalSupports = CSS.supports.bind(CSS);
                    CSS.supports = (...args) => args[0] === 'field-sizing' ? false : originalSupports(...args);
                    """, injectionTime: .atDocumentStart, forMainFrameOnly: true))
                chat.reload()
                let loaded = await waitForScriptBool(on: chat, script: "!!document.querySelector('.composer-input-mirrored textarea')")
                XCTAssertTrue(loaded)
                guard loaded else { return }
            }
            let dimensions = try await chat.callAsyncJavaScript(measure, arguments: [:], in: nil, contentWorld: .page) as? [Int]
            let h = try XCTUnwrap(dimensions)
            XCTAssertEqual(h.count, 9)
            guard h.count == 9 else { return }
            XCTAssertGreaterThan(h[0], h[1] + 25, "Widening the pane must release unused input space: \(h), legacy=\(legacy)")
            XCTAssertEqual(h[0], h[2], accuracy: 1)
            XCTAssertEqual(h[3], 200)
            XCTAssertGreaterThan(h[4], 0, "Long drafts must scroll rather than displace the conversation")
            XCTAssertEqual(h[5], h[6], "An empty draft must return to its normal minimum")
            XCTAssertEqual(h[7], 48, "A long placeholder must not enlarge the compact review field")
            XCTAssertEqual(h[8], 1, "Resizing must not replace the draft or change the selection")
        }
    }

    @MainActor
    func testComposerCommandEnterSteersDraftWhileEnterQueues() async throws {
        let runtime = QueueControlledRuntime()
        let task = AgentTask(title: "Shortcut fixture", summary: "", status: .draft, workspace: "/tmp", model: "local")
        let session = EmbeddedBrowserSession(persistent: false)
        defer { session.shutdown() }
        let state = AppState(tasks: [task], runtime: runtime, preferences: isolatedTestPreferences(), browserSession: session)
        state.connectionState = .connected(provider: runtime.providerName)
        _ = await state.submitOrQueue(prompt: "Original", toTaskID: task.id)
        state.apply(.taskStatusChanged(taskID: task.id, status: .running))
        let host = NSHostingView(rootView: WebWorkspaceView(state: state))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1000, height: 680), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        defer { window.close() }
        await settleLayout(host)
        let chat = try XCTUnwrap(nativeViews(in: host).compactMap { $0 as? WKWebView }.first {
            $0.configuration.urlSchemeHandler(forURLScheme: WebUIResourceLocator.scheme) != nil
        })
        let ready = await waitForScriptBool(on: chat, script: "document.querySelector('#task-prompt')?.placeholder.includes('⌘Enter')")
        XCTAssertTrue(ready)
        guard ready else { return }
        for (text, modifier) in [("Later", false), ("Right now", true)] {
            _ = try await chat.evaluateJavaScript("""
                (() => { const t = document.querySelector('#task-prompt'); t.value = '\(text)';
                    t.dispatchEvent(new Event('input', {bubbles:true})); })(); true
                """)
            let editable = await waitForScriptBool(on: chat, script: "document.querySelector('.composer-action')?.disabled === false && document.querySelector('.composer-action')?.getAttribute('aria-label') === 'Queue prompt'")
            XCTAssertTrue(editable)
            _ = try await chat.evaluateJavaScript("""
                document.querySelector('#task-prompt').dispatchEvent(new KeyboardEvent('keydown',
                    {key:'Enter', metaKey:\(modifier), bubbles:true, cancelable:true})); true
                """)
            let cleared = await waitForScriptBool(on: chat, script: "document.querySelector('#task-prompt')?.value === ''")
            XCTAssertTrue(cleared)
        }
        let settled = await waitForScriptBool(on: chat, script: "document.querySelector('.queue-disclosure')?.getAttribute('aria-expanded') === 'false' && document.querySelector('.queue-header span')?.textContent === '1' && !document.querySelector('.queue-item') && document.querySelector('.conversation-content')?.textContent.includes('Right now')")
        XCTAssertTrue(settled)
        XCTAssertEqual(state.queuedPrompts[task.id]?.map(\.text), ["Later"])
        let steers = await runtime.steers, starts = await runtime.submissions, stops = await runtime.interruptions
        XCTAssertEqual(steers.map(\.prompt), ["Right now"])
        XCTAssertEqual(starts.map(\.prompt), ["Original"])
        XCTAssertTrue(stops.isEmpty)
    }

    @MainActor
    func testLongQueueAutoscrollsDuringOneDragAndDropsAtTheVisibleRow() async throws {
        let runtime = QueueControlledRuntime()
        let task = AgentTask(title: "Queue scroll", summary: "", status: .running, workspace: "/tmp", model: "local")
        let session = EmbeddedBrowserSession(persistent: false)
        defer { session.shutdown() }
        let state = AppState(tasks: [task], runtime: runtime, preferences: isolatedTestPreferences(), browserSession: session)
        state.connectionState = .connected(provider: runtime.providerName)
        state.activeTurnTaskIDs.insert(task.id)
        let initial = (1...16).map { "Message \($0)" }
        for prompt in initial { _ = await state.submitOrQueue(prompt: prompt, toTaskID: task.id) }
        let host = NSHostingView(rootView: WebWorkspaceView(state: state))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1100, height: 820), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        defer { window.close() }
        await settleLayout(host)
        let chat = try XCTUnwrap(nativeViews(in: host).compactMap { $0 as? WKWebView }.first {
            $0.configuration.urlSchemeHandler(forURLScheme: WebUIResourceLocator.scheme) != nil
        })
        // Exercise the shipped WebKit document and native queue bridge without
        // sending mouse events to the desktop or altering a real conversation.
        chat.configuration.preferences.inactiveSchedulingPolicy = .none
        func check(_ script: String, _ message: String, seconds: Int = 6, line: UInt = #line) async throws {
            let deadline = ContinuousClock.now + .seconds(seconds)
            repeat {
                if try await chat.evaluateJavaScript(script) as? Bool == true { return }
                try await Task.sleep(for: .milliseconds(80))
            } while ContinuousClock.now < deadline
            let position = try? await chat.evaluateJavaScript("String(window.q?.scrollTop)")
            XCTFail("\(message) (scrollTop: \(position ?? "unknown"))", line: line)
            throw CocoaError(.coderInvalidValue)
        }
        try await check("!!document.querySelector('.queue-disclosure')", "Queue is ready")
        _ = try await chat.evaluateJavaScript("document.querySelector('.queue-disclosure').click(); true")
        try await check("document.querySelectorAll('.queue-item').length === 16", "Expanded queue")
        _ = try await chat.evaluateJavaScript("""
            window.q = document.querySelector('.queue-list');
            window.dispatchQueueDrag = (kind, where, target) => {
                const r = q.getBoundingClientRect(), x = r.left + r.width / 2;
                const y = where === 'top' ? r.top + 2 : where === 'bottom' ? r.bottom - 2 : r.top + r.height / 2;
                const hit = document.elementFromPoint(x, y);
                if (!target && !q.contains(hit)) throw Error('No queue hit');
                const e = new DragEvent(kind, {bubbles:true, cancelable:true, clientX:x, clientY:y});
                (target || hit).dispatchEvent(e);
            };
            q.scrollTop = q.scrollHeight;
            window.sourceRow = q.lastElementChild;
            dispatchQueueDrag('dragstart', 'bottom', sourceRow); true
            """)
        try await check("!!q.querySelector('.is-dragging')", "Internal drag started")
        _ = try await chat.evaluateJavaScript("dispatchQueueDrag('dragover','top'); dispatchQueueDrag('dragleave','top',sourceRow); true")
        // Some WebKit versions coalesce timers to 1 Hz in an unordered test window.
        try await check("q.scrollTop <= 1", "A stationary pointer at the top must reveal the first message without a drop", seconds: 55)
        XCTAssertEqual(state.queuedPrompts[task.id]?.map(\.text), initial)
        _ = try await chat.evaluateJavaScript("dispatchQueueDrag('drop','top',sourceRow); true")
        try await check("q.firstElementChild.querySelector('.queue-item-text').textContent === 'Message 16'", "Use the row now under the pointer")
        XCTAssertEqual(state.queuedPrompts[task.id]?.map(\.text), [initial.last!] + Array(initial.dropLast()))
        _ = try await chat.evaluateJavaScript("window.sourceRow = q.firstElementChild; dispatchQueueDrag('dragstart','top',sourceRow); true")
        try await check("!!q.querySelector('.is-dragging')", "Second drag started")
        _ = try await chat.evaluateJavaScript("dispatchQueueDrag('dragover','bottom'); true")
        try await check("q.scrollTop + q.clientHeight >= q.scrollHeight - 1", "A stationary pointer at the bottom must reveal the last message", seconds: 55)
        _ = try await chat.evaluateJavaScript("dispatchQueueDrag('drop','bottom',sourceRow); true")
        try await check("q.lastElementChild.querySelector('.queue-item-text').textContent === 'Message 16'", "Append on release at the bottom")
        XCTAssertEqual(state.queuedPrompts[task.id]?.map(\.text), initial)
        _ = try await chat.evaluateJavaScript("""
            q.scrollTop = Math.floor((q.scrollHeight - q.clientHeight) / 2);
            const r = q.getBoundingClientRect();
            window.sourceRow = document.elementFromPoint(r.left + r.width / 2, r.top + r.height / 2).closest('.queue-item');
            window.startAt = q.scrollTop; dispatchQueueDrag('dragstart','middle',sourceRow); true
            """)
        try await check("!!q.querySelector('.is-dragging')", "Cancellation fixture started")
        _ = try await chat.evaluateJavaScript("dispatchQueueDrag('dragover','top'); true")
        try await check("q.scrollTop < startAt", "Scrolling before leaving the edge")
        _ = try await chat.evaluateJavaScript("dispatchQueueDrag('dragover','middle'); window.stoppedAt = q.scrollTop; true")
        try await Task.sleep(for: .milliseconds(1250))
        try await check("q.scrollTop === stoppedAt", "Returning to the center must stop scrolling")
        _ = try await chat.evaluateJavaScript("dispatchQueueDrag('dragover','bottom'); true")
        try await check("q.scrollTop > stoppedAt", "Dragging back to an edge resumes scrolling")
        _ = try await chat.evaluateJavaScript("dispatchQueueDrag('dragend','bottom',sourceRow); window.stoppedAt = q.scrollTop; dispatchQueueDrag('dragover','bottom'); true")
        try await Task.sleep(for: .milliseconds(1250))
        try await check("q.scrollTop === stoppedAt && !q.querySelector('.is-dragging')", "Cancellation stops without moving a message")
        XCTAssertEqual(state.queuedPrompts[task.id]?.map(\.text), initial)
        let submissions = await runtime.submissions
        XCTAssertTrue(submissions.isEmpty)
    }

    @MainActor
    func testSendNowInSecondQueueRowSteersOnlyThatPrompt() async throws {
        try await verifySecondQueueRow(afterFailure: false)
    }

    @MainActor
    func testContinueControlInChatDispatchesOriginalWorkNotQueuedFollowUp() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let queue = QueuedPromptStore(fileURL: root.appendingPathComponent("queue.json"))
        let id = UUID().uuidString.lowercased()
        var row = AgentTask(id: id, runtimeThreadID: id, title: "Example", summary: "", status: .waiting,
            workspace: "/synthetic", model: "model", entries: [.init(kind: .user, title: "You", body: "Current work", turnID: "t1")])
        row.restartInterruptedTurnID = "t1"
        try queue.save([id: .init(prompts: [.init(text: "Follow-up")], paused: true, updatedAtMs: 1)])
        let runtime = RestartTestRuntime(store: .init(directory: root.appendingPathComponent("receipts")), rows: [row])
        let session = EmbeddedBrowserSession(persistent: false)
        let state = AppState(tasks: [], runtime: runtime, preferences: isolatedTestPreferences(), queuedPromptStore: queue, browserSession: session)
        await state.startRuntime()
        state.selectTask(id)
        let host = NSHostingView(rootView: WebWorkspaceView(state: state))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1000, height: 680), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        defer { window.close() }
        await settleLayout(host)
        let chat = try XCTUnwrap(nativeViews(in: host).compactMap { $0 as? WKWebView }.first {
            $0.configuration.urlSchemeHandler(forURLScheme: WebUIResourceLocator.scheme) != nil
        })
        let control = "Array.from(document.querySelectorAll('.composer-zone button')).find(b => b.textContent.trim() === 'Continue current request')"
        let visible = await waitForScriptBool(on: chat, script: "Boolean(" + control + ") && !document.querySelector('.queue-resume-button')")
        XCTAssertTrue(visible)
        if visible {
            _ = try await chat.evaluateJavaScript(control + ".click(); true")
            let consumed = await waitForScriptBool(on: chat, script: "!(" + control + ")")
            XCTAssertTrue(consumed)
            let locked = await waitForScriptBool(on: chat, script:
                "document.querySelector('.queue-warning')?.textContent.includes('Continuing the current request') && !document.querySelector('.queue-resume-button, .queue-review-button')")
            XCTAssertTrue(locked, "A recovered turn owns the queue; no queue action should take its place.")
            let calls = await runtime.submissions
            XCTAssertEqual(calls.map(\.authority), ["Current work"])
            XCTAssertEqual(calls.map(\.prompt), [AgentRestartStore.continuation])
            XCTAssertEqual(state.queuedPrompts[id]?.map(\.text), ["Follow-up"])
            XCTAssertTrue(state.pausedQueueTaskIDs.contains(id), "An explicit queue pause survives the click")
        }
        _ = await state.shutdownRuntime()
    }

    @MainActor
    func testSendNowInSecondQueueRowAfterErrorStartsOnlyThatPrompt() async throws {
        try await verifySecondQueueRow(afterFailure: true)
    }

    @MainActor
    private func verifySecondQueueRow(afterFailure: Bool) async throws {
        let runtime = QueueControlledRuntime()
        let task = AgentTask(title: "Queue fixture", summary: "", status: .running, workspace: "/tmp", model: "local")
        let session = EmbeddedBrowserSession(persistent: false)
        defer { session.shutdown() }
        let state = AppState(tasks: [task], runtime: runtime, preferences: isolatedTestPreferences(), browserSession: session)
        state.activeTurnTaskIDs.insert(task.id)
        state.connectionState = .connected(provider: runtime.providerName)
        for prompt in ["First", "Second", "Third"] { _ = await state.submitOrQueue(prompt: prompt, toTaskID: task.id) }
        if afterFailure {
            state.apply(.taskStatusChanged(taskID: task.id, status: .failed))
        }

        let host = NSHostingView(rootView: WebWorkspaceView(state: state))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1000, height: 680), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        defer { window.close() }
        await settleLayout(host)
        let chat = try XCTUnwrap(nativeViews(in: host).compactMap { $0 as? WKWebView }.first {
            $0.configuration.urlSchemeHandler(forURLScheme: WebUIResourceLocator.scheme) != nil
        })
        let buttons = "Array.from(document.querySelectorAll('.queue-item-actions button[aria-label^=\"Send queued message\"]'))"
        func check(_ script: String, line: UInt = #line) async throws {
            let matched = await waitForScriptBool(on: chat, script: script)
            XCTAssertTrue(matched, script, line: line)
            if !matched { throw CocoaError(.coderInvalidValue) }
        }
        let compact = """
            (() => {
                const b = document.querySelector('button[aria-label="Expand queue"]');
                const list = b && document.getElementById(b.getAttribute('aria-controls'));
                const header = b?.closest('.queue-header');
                return b?.getAttribute('aria-expanded') === 'false' && list?.hidden && !list.getClientRects().length
                    && !list.querySelector('.queue-item') && header.querySelector('span').textContent === '3'
                    && b.getBoundingClientRect().left > header.getBoundingClientRect().right - 48;
            })()
            """
        let show = "document.querySelector('.queue-disclosure').click(); true"
        try await check(compact)
        if afterFailure {
            try await check("!!document.querySelector('.queue-warning')?.getClientRects().length && !!document.querySelector('.queue-resume-button')?.getClientRects().length")
        }
        _ = try await chat.evaluateJavaScript(show)
        try await check("document.querySelector('[aria-label=\"Collapse queue\"]')?.getAttribute('aria-expanded') === 'true' && document.querySelectorAll('.queue-item').length === 3")
        _ = try await chat.evaluateJavaScript(show)
        try await check(compact)
        XCTAssertEqual(state.queuedPrompts[task.id]?.map(\.text), ["First", "Second", "Third"])
        _ = try await chat.evaluateJavaScript(show)
        let ready = await waitForScriptBool(on: chat, script: """
            (() => {
                const buttons = \(buttons);
                return buttons.length === 3 && buttons.every(b => !b.disabled && b.textContent.trim() === 'Send'
                    && b.firstElementChild?.tagName.toLowerCase() === 'svg' && b.getBoundingClientRect().width > 0);
            })()
            """)
        XCTAssertTrue(ready, "Expected an enabled Send button on each queued row")
        guard ready else { return }
        if afterFailure { await runtime.holdNextSubmission() }
        else { await runtime.holdNextSteer() }
        _ = try await chat.evaluateJavaScript(buttons + "[1].click(); true")
        let awaitingDelivery = await waitForScriptBool(on: chat, script: """
            document.querySelector('.queue-item-sending .queue-item-text')?.textContent === 'Second'
                && \(buttons).length === 2 && \(buttons).every(b => b.disabled)
            """)
        if afterFailure { await runtime.finishSubmission() }
        else { await runtime.finishSteer() }
        XCTAssertTrue(awaitingDelivery)
        let updated = await waitForScriptBool(on: chat, script: """
            Array.from(document.querySelectorAll('.queue-item-text'), row => row.textContent).join(',') === 'First,Third'
            """)
        XCTAssertTrue(updated)
        let steers = await runtime.steers
        let starts = await runtime.submissions
        XCTAssertEqual(steers.map(\.prompt), afterFailure ? [] : ["Second"])
        XCTAssertEqual(starts.map(\.prompt), afterFailure ? ["Second"] : [])
        XCTAssertEqual((afterFailure ? starts : steers).first?.taskID, task.id)
        XCTAssertEqual(state.pausedQueueTaskIDs.contains(task.id), afterFailure)
        XCTAssertEqual(state.selectedTask?.entries.filter { $0.kind == .user }.map(\.body), ["Second"])
    }

    @MainActor
    func testImageInputPasteAndTranscriptDrop() async throws {
        let prefs = isolatedTestPreferences()
        let session = EmbeddedBrowserSession(persistent: false, defaults: prefs)
        let task = AgentTask(title: "Image chat", summary: "", status: .draft, workspace: "", model: "local")
        let runtime = QueueControlledRuntime()
        let state = AppState(tasks: [task], runtime: runtime, preferences: prefs, browserSession: session)
        state.connectionState = .connected(provider: runtime.providerName)
        let host = NSHostingView(rootView: WebWorkspaceView(state: state))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1000, height: 680),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        defer { window.close(); session.shutdown() }
        await settleLayout(host)
        let web = try XCTUnwrap(nativeViews(in: host).compactMap { $0 as? WKWebView }.first {
            $0.configuration.urlSchemeHandler(forURLScheme: WebUIResourceLocator.scheme) != nil
        })
        let ready = await waitForScriptBool(on: web, script: "!!document.querySelector('#task-prompt')")
        XCTAssertTrue(ready)
        for (kind, selector) in [("paste", "#task-prompt"), ("drop", ".conversation-scroll")] {
            let handled = try await web.callAsyncJavaScript("""
                const canvas = document.createElement('canvas'); canvas.width = canvas.height = 2;
                const blob = await new Promise(resolve => canvas.toBlob(resolve));
                const data = new DataTransfer(); data.items.add(new File([blob], 'sample.png', {type:'image/png'}));
                const event = new Event(kind, {bubbles:true, cancelable:true});
                Object.defineProperty(event, kind === 'drop' ? 'dataTransfer' : 'clipboardData', {value:data});
                document.querySelector(selector).dispatchEvent(event);
                return event.defaultPrevented;
                """, arguments: ["kind": kind, "selector": selector], in: nil, contentWorld: .page)
            XCTAssertEqual(handled as? Bool, true, kind)
            let preview = await waitForScriptBool(on: web, script: "document.querySelector('img[alt=\"Attached image\"]')?.naturalWidth === 2")
            XCTAssertTrue(preview, kind + " must attach without sending")
            if preview { _ = try await web.evaluateJavaScript("document.querySelector('[aria-label=\"Remove image\"]').click(); true") }
        }
        XCTAssertTrue(state.tasks[0].entries.isEmpty)
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let canvasURL = try await web.evaluateJavaScript("""
            (() => { const c = document.createElement('canvas'); c.width = 3; c.height = 2; return c.toDataURL(); })()
            """)
        let pixels = try XCTUnwrap(ChatInputImage(dataURL: try XCTUnwrap(canvasURL as? String)))
        XCTAssertTrue(board.setData(pixels.data, forType: .png))
        let source = try XCTUnwrap(web as? ChatPasteboardSource)
        source.pasteboardForImagePaste = { board }
        // Never activate or order this test window, or send events through NSApp.
        XCTAssertTrue(window.makeFirstResponder(web))
        let key = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: .command,
            timestamp: 0, windowNumber: window.windowNumber, context: nil, characters: "v",
            charactersIgnoringModifiers: "v", isARepeat: false, keyCode: 9))
        let tiff = try XCTUnwrap(NSBitmapImageRep(data: pixels.data)?.tiffRepresentation)
        board.clearContents()
        XCTAssertTrue(board.setData(tiff, forType: .tiff))
        XCTAssertTrue(web.performKeyEquivalent(with: key))
        let tiffAttached = await waitForScriptBool(on: web, script: "document.querySelector('.composer-image img')?.naturalWidth === 3")
        XCTAssertTrue(tiffAttached, "AppKit TIFF clipboard images must be normalized for the chat")
        if tiffAttached { _ = try await web.evaluateJavaScript("document.querySelector('[aria-label=\"Remove image\"]').click(); true") }
        let copied = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".png")
        try pixels.data.write(to: copied)
        defer { try? FileManager.default.removeItem(at: copied) }
        board.clearContents()
        XCTAssertTrue(board.writeObjects([copied as NSURL]))
        XCTAssertTrue(web.performKeyEquivalent(with: key))
        let fileAttached = await waitForScriptBool(on: web, script: "document.querySelector('.composer-image img')?.naturalWidth === 3")
        XCTAssertTrue(fileAttached, "Command-V should also accept a Finder-copied image file")
        if fileAttached { _ = try await web.evaluateJavaScript("document.querySelector('[aria-label=\"Remove image\"]').click(); true") }
        board.clearContents()
        XCTAssertTrue(board.setData(pixels.data, forType: .png))
        XCTAssertTrue(web.performKeyEquivalent(with: key))
        let attached = await waitForScriptBool(on: web, script: "document.querySelector('.composer-image img')?.naturalWidth === 3 && document.querySelector('.composer-action')?.disabled === false")
        XCTAssertTrue(attached, "Command-V must attach the clipboard image and enable image-only Send")
        guard attached else { return }
        let beforeSend = await runtime.submissions
        XCTAssertTrue(beforeSend.isEmpty)
        _ = try await web.evaluateJavaScript("document.querySelector('.composer-action').click(); true")
        let cleared = await waitForScriptBool(on: web, script: "!document.querySelector('.composer-image')")
        XCTAssertTrue(cleared)
        let images = await runtime.images
        let starts = await runtime.submissions
        XCTAssertEqual(images.map(\.data), [pixels.data])
        XCTAssertEqual(starts.map(\.taskID), [task.id])
        XCTAssertEqual(starts.map(\.prompt), ["Please inspect the attached image."])
        // This controlled runtime has no event stream. Deliver the same
        // running-turn confirmation the app server sends after turn/start.
        state.apply(.taskStatusChanged(taskID: task.id, status: .running))
        XCTAssertTrue(state.canSteer(taskID: task.id), "A text steer would be eligible on this turn")
        // Queue normally; only an explicit Send now should steer this image.
        XCTAssertTrue(web.performKeyEquivalent(with: key))
        let canQueue = await waitForScriptBool(on: web, script: """
            document.querySelector('.composer-image img')?.naturalWidth === 3 &&
            document.querySelector('.composer-action[aria-label="Queue prompt"]')?.disabled === false
            """)
        XCTAssertTrue(canQueue)
        guard canQueue else { return }
        _ = try await web.evaluateJavaScript("""
            document.querySelector('#task-prompt').dispatchEvent(new KeyboardEvent('keydown', {key:'Enter', bubbles:true, cancelable:true})); true
            """)
        let queued = await waitForScriptBool(on: web, script: "!document.querySelector('.composer-image') && !!document.querySelector('.prompt-queue')")
        XCTAssertTrue(queued)
        XCTAssertEqual(state.queuedPrompts[task.id]?.count, 1)
        let whileBusy = await runtime.images
        XCTAssertEqual(whileBusy.count, 1)
        _ = try await web.evaluateJavaScript("document.querySelector('.queue-disclosure').click(); true")
        let send = "document.querySelector('[aria-label=\"Send queued message 1 now\"]')"
        let visible = await waitForScriptBool(on: web, script: "!!" + send)
        XCTAssertTrue(visible)
        let enabled = try await web.evaluateJavaScript(send + "?.disabled === false") as? Bool
        XCTAssertEqual(enabled, true, "Send now must accept a queued image during a steerable turn")
        guard enabled == true else { return }
        _ = try await web.evaluateJavaScript(send + ".click(); true")
        let emptied = await waitForScriptBool(on: web, script: "!document.querySelector('.prompt-queue')")
        XCTAssertTrue(emptied)
        state.apply(.taskStatusChanged(taskID: task.id, status: .completed))
        let afterCompletion = await runtime.images
        XCTAssertEqual(afterCompletion.map(\.data), [pixels.data, pixels.data])
        let steers = await runtime.steers
        let submissions = await runtime.submissions
        XCTAssertEqual(steers.map(\.prompt), ["Please inspect the attached image."])
        XCTAssertEqual(submissions.count, 1, "Steering must not start a second turn")
        XCTAssertFalse(window.isVisible)
    }

    @MainActor
    func testLongNativePublicAnswerDoesNotResendHistoryWhileTyping() async throws {
        let session = EmbeddedBrowserSession(persistent: false, defaults: isolatedTestPreferences())
        let line = "A paragraph with **emphasis**, a [reference](https://example.com), and \u{60}inline code\u{60}. "
        var task = AgentTask(title: "Live public reply", summary: "", status: .running, workspace: "", model: "local")
        for i in 0..<180 {
            task.entries.append(.init(kind: .user, title: "You", body: "Question \(i)"))
            task.entries.append(.init(kind: .assistant, title: "Assistant", body: String(repeating: line + "\n\n", count: 8)))
        }
        let state = AppState(tasks: [task], preferences: isolatedTestPreferences(), browserSession: session)
        state.apply(.assistantMessageDelta(taskID: task.id, itemID: "live", delta: String(repeating: line + "\n\n", count: 220) + "start"))
        let host = NSHostingView(rootView: WebWorkspaceView(state: state))
        let window = NSWindow(contentRect: .init(x: 0, y: 0, width: 1000, height: 680), styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        defer { window.close(); session.shutdown() }
        await settleLayout(host)
        let web = try XCTUnwrap(nativeViews(in: host).compactMap { $0 as? WKWebView }.first {
            $0.configuration.urlSchemeHandler(forURLScheme: WebUIResourceLocator.scheme) != nil
        })
        let ready = await waitForScriptBool(on: web, script: "!!document.querySelector('[data-entry-id=\"live\"] .assistant-copy')")
        XCTAssertTrue(ready); guard ready else { return }
        _ = try await web.evaluateJavaScript("""
            window.fullFrames = 0; window.historyRows = 0;
            window.originalComposer = document.querySelector('#task-prompt');
            window.composerTop = window.originalComposer.getBoundingClientRect().top;
            const receive = window.__localCodexReceiveState;
            window.__localCodexReceiveState = s => {
                window.fullFrames++; window.historyRows += s.tasks.find(t=>t.id===s.selectedTaskID)?.entries.length ?? 0;
                return receive(s);
            }; true
            """)
        var measurements = [Double]()
        for n in 0..<24 {
            let start = ProcessInfo.processInfo.systemUptime
            state.apply(.assistantMessageDelta(taskID: task.id, itemID: "live", delta: " token\(n)."))
            host.layoutSubtreeIfNeeded()
            _ = try await web.evaluateJavaScript("""
                (()=>{const f=document.querySelector('#task-prompt'); f.setRangeText('x',f.value.length,f.value.length,'end');
                f.dispatchEvent(new Event('input',{bubbles:true})); return f.getBoundingClientRect().height;})()
                """)
            measurements.append((ProcessInfo.processInfo.systemUptime - start) * 1000)
            try await Task.sleep(for: .milliseconds(18))
        }
        let delivered = await waitForScriptBool(on: web, script: "document.querySelector('[data-entry-id=\"live\"] .assistant-copy').textContent.endsWith('token23.')")
        XCTAssertTrue(delivered)
        let data = try await web.evaluateJavaScript("[window.fullFrames,window.historyRows,document.querySelector('#task-prompt').value]")
        let metrics = try XCTUnwrap(data as? [Any])
        print("LIVE_REPLY_INPUT fullFrames=\(metrics[0]) historyRows=\(metrics[1]) p95ms=\(measurements.sorted()[22]) maxMs=\(measurements.max() ?? 0)")
        XCTAssertEqual(metrics[0] as? Int, 0, "A pure public-answer append must not retransmit the workspace")
        XCTAssertLessThan(measurements.sorted()[22], 33.4, "95% of composer round trips should fit in two 60Hz frames")
        XCTAssertEqual(metrics[2] as? String, String(repeating: "x", count: 24))
        let stableEditor = try await web.evaluateJavaScript("""
            document.querySelector('#task-prompt') === window.originalComposer &&
            window.originalComposer.selectionStart === 24 && window.originalComposer.selectionEnd === 24 &&
            Math.abs(window.originalComposer.getBoundingClientRect().top - window.composerTop) < 1
            """)
        XCTAssertEqual(stableEditor as? Bool, true, "The editor, caret and composer position must stay put as the answer grows")
        // The bridge may have one append in WebKit and one pending contiguous
        // suffix. A producer burst must neither grow its IPC backlog nor lose text.
        _ = try await web.evaluateJavaScript("""
            window.appendCalls = 0;
            window.savedAppend = window.__localCodexAppendReply;
            window.__localCodexAppendReply = (...args) => { window.appendCalls++; return window.savedAppend(...args); };
            window.firstParagraph = document.querySelector('[data-entry-id="live"] strong'); true
            """)
        for _ in 0..<256 {
            state.apply(.assistantMessageDelta(taskID: task.id, itemID: "live", delta: "🐈"))
        }
        let burst = await waitForScriptBool(on: web, script: """
            document.querySelector('[data-entry-id="live"] .assistant-copy').textContent.endsWith('🐈'.repeat(256)) &&
            !!window.firstParagraph && window.firstParagraph === document.querySelector('[data-entry-id="live"] strong')
            """)
        XCTAssertTrue(burst)
        let calls = try await web.evaluateJavaScript("window.appendCalls") as? Int
        XCTAssertLessThanOrEqual(try XCTUnwrap(calls), 2)
        // A stale web baseline must recover from canonical native state, not
        // replay tokens, clear the user's draft or reissue a provider prompt.
        _ = try await web.evaluateJavaScript("window.__localCodexAppendReply = () => { window.__localCodexAppendReply = window.savedAppend; return false; }; true")
        state.apply(.assistantMessageDelta(taskID: task.id, itemID: "live", delta: " recovered"))
        let recovered = await waitForScriptBool(on: web, script: """
            window.fullFrames === 1 &&
            document.querySelector('[data-entry-id="live"] .assistant-copy').textContent.endsWith('🐈'.repeat(256) + ' recovered') &&
            document.querySelector('#task-prompt').value === 'x'.repeat(24)
            """)
        XCTAssertTrue(recovered)
        state.apply(.timelineEntryAppended(taskID: task.id, entry: .init(id: "live", kind: .assistant, title: "Assistant", body: "Authoritative **done**.")))
        let finalized = await waitForScriptBool(on: web, script: "document.querySelector('[data-entry-id=\"live\"] strong')?.textContent==='done'")
        XCTAssertTrue(finalized)
    }

    @MainActor
    func testTypingDuringStreamingDoesNotRebuildUnchangedHistory() async throws {
        let prefs = isolatedTestPreferences()
        let session = EmbeddedBrowserSession(persistent: false, defaults: prefs)
        let task = AgentTask(title: "Typing fixture", summary: "", status: .running, workspace: "", model: "local")
        let state = AppState(tasks: [task], preferences: prefs, browserSession: session)
        let host = NSHostingView(rootView: WebWorkspaceView(state: state))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1000, height: 680),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host // Offscreen fixture: no focus, global input, or provider request.
        defer { window.close(); session.shutdown() }
        await settleLayout(host)
        let web = try XCTUnwrap(nativeViews(in: host).compactMap { $0 as? WKWebView }.first {
            $0.configuration.urlSchemeHandler(forURLScheme: WebUIResourceLocator.scheme) != nil
        })
        let ready = await waitForScriptBool(on: web, script: "!!document.querySelector('#task-prompt')")
        XCTAssertTrue(ready)
        let json = try JSONEncoder().encode(WebUISnapshot(state: state))
        let result = try await web.callAsyncJavaScript(#"""
            const snapshot = JSON.parse(json), task = snapshot.tasks.find(t => t.id === snapshot.selectedTaskID);
            const history = count, samples = 20, stamp = 1700000000;
            const line = 'A paragraph with **emphasis**, a [link](https://example.com), and `inline code`.';
            task.entries = Array.from({length: history}, (_, i) => [
              {id:'user-'+i, kind:'user', title:'You', timestamp:stamp+i, body:'Request '+i},
              {id:'reason-'+i, kind:'reasoning', title:'Activity', timestamp:stamp+i, body:line},
              {id:'tool-'+i, kind:'tool', title:'Tool', timestamp:stamp+i, body:'',
               tool:{name:'commandExecution',status:'Succeeded',tone:'green',summary:'Fixture result',input:'fixture',output:line}},
              {id:'old-'+i, kind:'assistant', title:'Assistant', timestamp:stamp+i,
               body:'Answer '+i+'\n\n'+Array(3).fill(line).join('\n\n')}
            ]).flat();
            task.entries.push({id:'live', kind:'assistant', title:'Assistant', body:'Streaming', isStreaming:true, timestamp:stamp+history});
            snapshot.revision = 100000;
            const send = () => { snapshot.revision++; window.__localCodexReceiveState(structuredClone(snapshot)); };
            const pause = ms => new Promise(r => setTimeout(r, ms));
            // Hidden WebKit windows clamp timers to ~1s. A posted task measures
            // how long the event loop is unavailable, not the background timer policy.
            const channel = new MessageChannel();
            const turn = () => new Promise(resolve => {
              channel.port1.onmessage = resolve;
              channel.port2.postMessage(0);
            });
            send();
            for (let i=0; i<100 && !document.querySelector('[data-entry-id="live"]'); i++) await pause(10);
            if (!document.querySelector('[data-entry-id="old-'+(history-1)+'"]')) throw Error('Fixture history did not mount');
            const fmt = Date.prototype.toLocaleTimeString;
            let oldFormats = 0;
            Date.prototype.toLocaleTimeString = function(...args) {
              if (+this >= stamp*1000 && +this < (stamp+history)*1000) oldFormats++;
              return fmt.apply(this,args);
            };
            try {
              const measure = async streaming => {
                const delays = [];
                for (let n=0; n<samples; n++) {
                  const due = performance.now();
                  const input = turn();
                  if (streaming) { task.entries.at(-1).body += ' chunk'; send(); }
                  await input;
                  const field = document.querySelector('#task-prompt');
                  field.value += 'x';
                  field.dispatchEvent(new Event('input',{bubbles:true}));
                  await turn();
                  delays.push(performance.now()-due);
                }
                return delays.sort((a,b)=>a-b)[Math.ceil(samples*0.95)-1];
              };
              const idle = await measure(false);
              const idleFormats = oldFormats;
              oldFormats = 0;
              const stream = await measure(true);
              const streamFormats = oldFormats;
              const disclosure = document.querySelector('.reasoning-disclosure');
              disclosure.querySelector('summary').click(); await turn();
              const expanded = disclosure.open && disclosure.querySelector('.tool-title')?.textContent === 'Command';
              disclosure.querySelector('summary').click(); await turn();
              return {idle,stream,oldFormats:streamFormats,idleFormats,history,expanded,collapsed:!disclosure.open,
                draft:document.querySelector('#task-prompt').value,
                live:document.querySelector('[data-entry-id="live"] .assistant-copy').textContent};
            } finally { Date.prototype.toLocaleTimeString = fmt; channel.port1.close(); channel.port2.close(); }
            """#, arguments: ["json": String(decoding: json, as: UTF8.self),
                               "count": ProcessInfo.processInfo.environment["KOLMOGOR_SHORT_TYPING_FIXTURE"] == "1" ? 4 : 240], in: nil, contentWorld: .page)
        let metrics = try XCTUnwrap(result as? [String: Any])
        print("Typing fixture \(metrics["history"] ?? "?") turns (ms, p95): idle=\(metrics["idle"] ?? "?") streaming=\(metrics["stream"] ?? "?") history formats idle=\(metrics["idleFormats"] ?? "?") streaming=\(metrics["oldFormats"] ?? "?")")
        XCTAssertEqual(metrics["idleFormats"] as? Int, 0, "Editing the draft must not render settled activity")
        XCTAssertEqual(metrics["expanded"] as? Bool, true, "A collapsed tool receipt remains accessible on demand")
        XCTAssertEqual(metrics["collapsed"] as? Bool, true)
        XCTAssertEqual(metrics["draft"] as? String, String(repeating: "x", count: 40))
        XCTAssertEqual(metrics["live"] as? String, "Streaming" + String(repeating: " chunk", count: 20))
        XCTAssertEqual(metrics["oldFormats"] as? Int, 0, "Updating one answer must not render settled messages again")
    }

    @MainActor
    func testColdStartRendersLastAgentWithoutShowingChooserInWebKit() async throws {
        let prefs = isolatedTestPreferences()
        let order: [WorkspaceTabID] = [.agent("first"), .agent("last")]
        let saved = SavedWorkspace(agents: ["last": .init(name: "Release agent")], order: order,
            selectedAgent: "last", drafts: [:], pages: [], browserIsPrimary: false, showsBrowserPane: false)
        WorkspaceTabs(defaults: prefs).save(saved)
        let session = EmbeddedBrowserSession(persistent: false, defaults: prefs)
        let state = AppState(tasks: [], preferences: prefs, browserSession: session, workspaceLayout: .mixedTabs)
        let host = NSHostingView(rootView: WebWorkspaceView(state: state))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1000, height: 680),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host // Never order the test window on screen.
        defer { window.close(); session.shutdown() }
        await settleLayout(host)
        let web = try XCTUnwrap(nativeViews(in: host).compactMap { $0 as? WKWebView }.first {
            $0.configuration.urlSchemeHandler(forURLScheme: WebUIResourceLocator.scheme) != nil
        })
        // Withhold all history. This samples the actual shipping UI, not a fast-machine race.
        let ready = await waitForScriptBool(on: web, script: "!!document.querySelector('main.workspace')")
        XCTAssertTrue(ready)
        let before = try await web.evaluateJavaScript("document.querySelector('main.workspace').innerText") as? String
        XCTAssertTrue(before?.contains("Release agent") == true, "First pane: " + (before ?? "missing"))
        XCTAssertFalse(before?.contains("Choose a model for your next task") == true)
        let count = try await web.evaluateJavaScript("document.querySelectorAll('.task-row').length") as? Int
        XCTAssertEqual(count, 2)
        state.replaceTasks(with: [AgentTask(id: "last", title: "Release agent", summary: "", status: .completed,
            workspace: "", model: "local", entries: [.init(kind: .user, title: "You", body: "Last conversation restored")])])
        let hydrated = await waitForScriptBool(on: web, script: "document.querySelector('main.workspace')?.textContent.includes('Last conversation restored') === true")
        XCTAssertTrue(hydrated, "The selected transcript must appear without a click")
    }

    @MainActor
    func testSearchAndReopenOldestSavedChatInWebKit() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("KolmogorSidebar-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let source = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Fixtures/SidebarHistoryAppServer.ts")
        let executable = root.appendingPathComponent("fixture.ts")
        try FileManager.default.copyItem(at: source, to: executable)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)
        var config = CodexAppServerRuntime.Configuration.localQwen
        config.executable = .fixture(path: executable.path)
        config.codexHomePath = root.path
        config.workspacePath = root.path
        let runtime = SelectableCodexRuntime(configuration: config)
        let prefs = isolatedTestPreferences()
        let session = EmbeddedBrowserSession(persistent: false, defaults: prefs)
        let state = AppState(tasks: [], runtime: runtime, preferences: prefs, browserSession: session)
        let host = NSHostingView(rootView: WebWorkspaceView(state: state))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1000, height: 680),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        defer { window.close(); session.shutdown() }
        await settleLayout(host)
        let web = try XCTUnwrap(nativeViews(in: host).compactMap { $0 as? WKWebView }
            .first { $0.configuration.urlSchemeHandler(forURLScheme: WebUIResourceLocator.scheme) != nil })
        func require(_ condition: String) async throws {
            let matched = await waitForScriptBool(on: web, script: condition)
            if !matched {
                let rows = try await web.evaluateJavaScript("document.querySelectorAll('.task-row').length")
                XCTFail("Condition failed: \(condition); connection=\(state.connectionState), tasks=\(state.tasks.count), saved=\(state.savedChats.count), rows=\(String(describing: rows))")
                throw CocoaError(.coderReadCorrupt)
            }
        }
        state.startRuntimeIfNeeded()
        do {
            try await require("!document.querySelector('[data-section=saved]') && document.querySelector('nav[aria-label=Agents]')?.scrollHeight >= 1717 * 28")
            _ = try await web.evaluateJavaScript("const field = document.querySelector('#task-search'); field.value = 'Saved chat'; field.dispatchEvent(new Event('input', {bubbles:true})); true")
            try await require("document.querySelector('nav[aria-label=Agents]')?.scrollHeight >= 1717 * 28")
            XCTAssertEqual(state.tasks.count + state.savedChats.count, 1717)
            try await require("document.querySelectorAll('.task-row').length < 80")
            _ = try await web.evaluateJavaScript("const list = document.querySelector('.task-list'); list.scrollTop = list.scrollHeight; true")
            try await require("""
                (() => {
                  const list = document.querySelector('.task-list');
                  const row = list.querySelector('[aria-label="Saved chat 1717"]');
                  return row && row.getBoundingClientRect().bottom <= list.getBoundingClientRect().bottom + 1
                    && row.getBoundingClientRect().top >= list.getBoundingClientRect().top
                    && list.querySelectorAll('.task-row').length < 80;
                })()
                """)
            func reads() throws -> [Substring] {
                try String(contentsOf: root.appendingPathComponent("read-ids"), encoding: .utf8).split(separator: "\n")
            }
            XCTAssertEqual(try reads().count, 100)
            _ = try await web.evaluateJavaScript("document.querySelector('#task-search').focus(); true")
            try await require("document.activeElement?.id === 'task-search'")
            _ = try await web.evaluateJavaScript("""
                const search = document.querySelector('#task-search'); search.value = 'Saved chat 1717';
                search.dispatchEvent(new Event('input', {bubbles: true})); true
                """)
            try await require("document.querySelectorAll('.task-row').length === 1 && !document.querySelector('.workspace-close')")
            _ = try await web.evaluateJavaScript("document.querySelector('.task-row').click(); true")
            try await require("!!document.querySelector('.no-task-view[role=alert] button') && !document.querySelector('.composer-shell')")
            _ = try await web.evaluateJavaScript("document.querySelector('.no-task-view button').click(); true")
            try await require("document.querySelector('main.workspace')?.textContent.includes('Transcript for Saved chat 1717') === true")
            try await require("document.querySelectorAll('.task-row').length === 1 && !!document.querySelector('.task-row[aria-current=page]')")
            // The dedicated agent rail has no inline Close button. Close the
            // open tab through the workspace, then reopen its row in the UI.
            let selectedID = try XCTUnwrap(state.selectedTaskID)
            state.closeWorkspaceTab(.agent(selectedID))
            try await require("!!document.querySelector('.task-row:not([aria-current])') && !document.querySelector('.workspace-close')")
            _ = try await web.evaluateJavaScript("document.querySelector('.task-row').click(); true")
            try await require("document.querySelector('main.workspace')?.textContent.includes('Transcript for Saved chat 1717') === true")
            let opened = try XCTUnwrap(state.selectedTask)
            XCTAssertEqual(opened.title, "Saved chat 1717")
            let threadID = try XCTUnwrap(opened.runtimeThreadID)
            XCTAssertEqual(try reads().filter { $0 == threadID }.count, 2)
            XCTAssertEqual(try reads().count, 102)
            // Clear the search after reopening. The oldest row must still be
            // last in the complete virtualized list, not first among open tabs.
            _ = try await web.evaluateJavaScript("document.querySelector('.clear-search').click(); true")
            try await require("document.querySelector('.task-list').scrollHeight >= 1717 * 28")
            _ = try await web.evaluateJavaScript("document.querySelector('.task-list').scrollTop = document.querySelector('.task-list').scrollHeight; true")
            try await require("Array.from(document.querySelectorAll('.task-row')).at(-1)?.getAttribute('aria-label') === 'Saved chat 1717'")
        } catch {
            _ = await state.shutdownRuntime()
            throw error
        }
        _ = await state.shutdownRuntime()
    }

    @MainActor
    private func commandEditor(_ identifier: String, in host: NSView, window: NSWindow) async throws -> NSTextView {
        for _ in 0..<100 {
            host.layoutSubtreeIfNeeded()
            if let field = nativeViews(in: host).compactMap({ $0 as? NSTextField })
                .first(where: { $0.identifier?.rawValue == identifier }),
               let editor = field.currentEditor() as? NSTextView, editor === window.firstResponder {
                return editor
            }
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTFail("The \(identifier) field did not receive keyboard focus")
        throw CocoaError(.coderInvalidValue)
    }

    @MainActor
    func testMixedTabsHideSidePaneControlsAndOpenProviderSetupAsATab() async throws {
        let prefs = isolatedTestPreferences()
        let task = AgentTask(title: "First chat", summary: "", status: .draft, workspace: "", model: "local")
        WorkspaceTabs(defaults: prefs).save(SavedWorkspace(order: [.agent(task.id)], selectedAgent: task.id,
            drafts: [:], pages: [], browserIsPrimary: false, showsBrowserPane: true))
        let session = EmbeddedBrowserSession(persistent: false, maximumAgentTabs: 1, defaults: prefs)
        let state = AppState(tasks: [task], preferences: prefs, browserSession: session, workspaceLayout: .mixedTabs)
        let host = NSHostingView(rootView: WebWorkspaceView(state: state))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1100, height: 680),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.orderBack(nil)
        defer { window.close(); session.shutdown() }
        await settleLayout(host)
        let web = try XCTUnwrap(nativeViews(in: host).compactMap { $0 as? WKWebView }.first {
            $0.configuration.urlSchemeHandler(forURLScheme: WebUIResourceLocator.scheme) != nil
        })
        let fullChat = """
            !!document.querySelector('#task-prompt') && innerWidth > 1000 &&
              !document.querySelector('[data-browser-primary], [data-browser-pane], [aria-label="New agent"], [aria-label="Toggle browser"]')
            """
        let restored = await waitForScriptBool(on: web, script: fullChat)
        XCTAssertTrue(restored)
        XCTAssertFalse(state.isBrowserPresented)
        XCTAssertTrue(window.titlebarAccessoryViewControllers.allSatisfy(\.isHidden))
        XCTAssertFalse(nativeViews(in: host).contains { $0.identifier?.rawValue == "chat-new" })

        state.connectModelProvider(route: "browser/chatgpt")
        let setup = try XCTUnwrap(session.setupTab(for: .chatgpt))
        let showingSetup = await waitForScriptBool(on: web, script:
            "!!document.querySelector('[data-browser-primary=native] [data-tab-kind=browser][aria-current=page]') && innerWidth < 300")
        XCTAssertTrue(showingSetup)
        XCTAssertEqual(state.primaryBrowserID, setup.workspaceID)
        XCTAssertFalse(state.isBrowserPresented)
        let page = try XCTUnwrap(session.webView(for: setup.id))
        XCTAssertTrue(page.isDescendant(of: host))
        state.toggleWorkspaceBrowser()
        XCTAssertEqual(state.primaryBrowserID, setup.workspaceID)

        state.selectTask(task.id)
        let switched = await waitForScriptBool(on: web, script: fullChat)
        XCTAssertTrue(switched)
        XCTAssertFalse(state.shouldPresentBrowserPane)
        XCTAssertTrue(session.webView(for: setup.id) === page)

        state.newWorkspaceBrowserTab()
        XCTAssertNil(state.browserTabOpenError)
        let newPage = try XCTUnwrap(state.primaryBrowserID)
        XCTAssertNotEqual(newPage, setup.workspaceID)
        XCTAssertEqual(state.selectedWorkspaceTab, .browser(newPage))
    }

    @MainActor
    func testDirectNewItemCommandsFocusTheDestinationInTheCorrectWindow() async throws {
        let prefs = isolatedTestPreferences()
        let session = EmbeddedBrowserSession(persistent: false, defaults: prefs)
        defer { session.shutdown() }
        let state = AppState(tasks: [], preferences: prefs, browserSession: session, workspaceLayout: .mixedTabs)
        func show(_ tabs: WorkspaceTabs, typeImmediately: Bool = false) async throws -> (NSWindow, NSView, WKWebView) {
            let host = NSHostingView(rootView: WebWorkspaceView(state: state, window: tabs))
            let window = NSWindow(contentRect: .init(x: 0, y: 0, width: 1050, height: 700),
                                  styleMask: [.titled, .closable], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = host
            window.makeKeyAndOrderFront(nil)
            host.layoutSubtreeIfNeeded()
            let shell = try XCTUnwrap(nativeViews(in: host).compactMap { $0 as? WKWebView }.first {
                $0.configuration.urlSchemeHandler(forURLScheme: WebUIResourceLocator.scheme) != nil
            })
            if typeImmediately {
                // Send keys before the new WebKit process can acknowledge composer focus.
                XCTAssertNotNil(tabs.launcherChat)
                XCTAssertTrue(window.makeFirstResponder(shell))
                for (character, code): (String, UInt16) in [("a", 0), ("b", 11), ("c", 8)] {
                    for kind: NSEvent.EventType in [.keyDown, .keyUp] {
                        let event = try XCTUnwrap(NSEvent.keyEvent(with: kind, location: .zero, modifierFlags: [],
                            timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil,
                            characters: character, charactersIgnoringModifiers: character, isARepeat: false, keyCode: code))
                        window.sendEvent(event)
                    }
                }
            }
            await settleLayout(host)
            let focused = await waitForScriptBool(on: shell, script: "document.activeElement?.id === 'task-prompt'")
            XCTAssertTrue(focused)
            if typeImmediately {
                let fullInput = await waitForScriptBool(on: shell, script: "document.activeElement?.value === 'abc'")
                XCTAssertTrue(fullInput, "A cold window should preserve every keystroke in order")
            }
            return (window, host, shell)
        }
        let primary = state.workspaceWindows.primary
        state.windowHosting.open(.window, from: nil) { XCTAssertTrue($0 === primary) }
        let originalDraft = try XCTUnwrap(primary.newAgentDraft?.task.id)
        let (main, host, shell) = try await show(primary)
        defer { main.close() }
        let type = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
            timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: main.windowNumber, context: nil,
            characters: "z", charactersIgnoringModifiers: "z", isARepeat: false, keyCode: 6))
        main.sendEvent(type)
        let typed = await waitForScriptBool(on: shell, script: "document.querySelector('#task-prompt')?.value === 'z'")
        XCTAssertTrue(typed)

        state.windowHosting.open(.browser, from: main) { _ in XCTFail("A browser tab belongs in the current window") }
        let editor = try await commandEditor("browser-address", in: host, window: main)
        XCTAssertEqual(editor.selectedRange(), NSRange(location: 0, length: editor.string.utf16.count))
        let tabID = try XCTUnwrap(session.selectedTabID)
        let page = try XCTUnwrap(session.webView(for: tabID))
        XCTAssertEqual(page.url, EmbeddedBrowserURLPolicy.newTabURL)
        XCTAssertFalse(nativeViews(in: host).contains { $0.identifier?.rawValue == "workspace-tab-launcher" })
        XCTAssertEqual(editor.string, EmbeddedBrowserURLPolicy.newTabURL.absoluteString)
        // Reproduce WebKit taking the native responder after a navigation. Typing must
        // keep using the actual window responder, including an in-progress selection.
        XCTAssertFalse(page.acceptsFirstResponder)
        _ = main.makeFirstResponder(page)
        main.sendEvent(type)
        XCTAssertEqual(editor.string, "z")
        editor.insertText("123", replacementRange: editor.selectedRange())
        let selection = NSRange(location: 1, length: 2)
        editor.setSelectedRange(selection)
        _ = main.makeFirstResponder(page)
        XCTAssertTrue(main.firstResponder === editor)
        XCTAssertEqual(editor.string, "z123")
        XCTAssertEqual(editor.selectedRange(), selection)
        editor.selectAll(nil)
        let query = "C++ & train times"
        editor.insertText(query, replacementRange: editor.selectedRange())
        editor.doCommand(by: #selector(NSResponder.insertNewline(_:)))
        XCTAssertEqual(page.url, try EmbeddedBrowserURLPolicy.searchURL(for: query))
        await settleLayout(host)
        XCTAssertTrue(page.acceptsFirstResponder)
        XCTAssertTrue(main.firstResponder === page || (main.firstResponder as? NSView)?.isDescendant(of: page) == true)
        let oldBrowser = try XCTUnwrap(primary.selectedPage)
        XCTAssertEqual(primary.order, [.browser(oldBrowser)])

        var created: WorkspaceTabs?
        state.windowHosting.open(.window, from: main) { created = $0 }
        let other = try XCTUnwrap(created)
        XCTAssertFalse(other === primary)
        XCTAssertNotEqual(other.newAgentDraft?.task.id, originalDraft)
        let (otherWindow, otherHost, _) = try await show(other, typeImmediately: true)
        defer { otherWindow.close() }
        XCTAssertTrue(other.order.isEmpty)
        XCTAssertEqual(primary.selection, .browser(oldBrowser))

        state.windowHosting.open(.browser, from: otherWindow) { _ in XCTFail("Unexpected window") }
        _ = try await commandEditor("browser-address", in: otherHost, window: otherWindow)
        let otherPage = try XCTUnwrap(other.selectedPage)
        XCTAssertNotEqual(otherPage, oldBrowser)
        XCTAssertEqual(other.order, [.browser(otherPage)])
        XCTAssertEqual(primary.order, [.browser(oldBrowser)])
        main.makeKeyAndOrderFront(nil)
        main.makeFirstResponder(page)
        WorkspaceTabLauncher.request(in: main)
        _ = try await commandEditor("workspace-tab-launcher", in: host, window: main)
        state.windowHosting.open(.agent, from: main) { _ in XCTFail("New Agent belongs in the current window") }
        let returned = await waitForScriptBool(on: shell, script: "document.activeElement?.id === 'task-prompt' && document.activeElement.value === 'z'")
        XCTAssertTrue(returned)
        XCTAssertFalse(nativeViews(in: host).contains { $0.identifier?.rawValue == "workspace-tab-launcher" })
        XCTAssertEqual(primary.presentedTaskID, originalDraft)
        XCTAssertEqual(other.selection, .browser(otherPage))
        XCTAssertTrue(state.tasks.isEmpty)
        state.workspaceWindows.withWindow(primary) { XCTAssertTrue(state.presentSettings()) }
        let focusRequest = primary.launcherChat
        for command: WorkspaceWindowHosting.NewItem in [.browser, .agent, .window] {
            state.windowHosting.open(command, from: main) { _ in XCTFail("Shortcuts must respect the open settings sheet") }
        }
        XCTAssertEqual(primary.launcherChat, focusRequest)
        XCTAssertEqual(primary.order, [.browser(oldBrowser)])
        XCTAssertEqual(primary.presentedTaskID, originalDraft)
    }

    @MainActor
    func testNewTabRoutesKeyboardInputToGoogleOrTheNewChatsComposer() async throws {
        let prefs = isolatedTestPreferences()
        let browser = EmbeddedBrowserSession(persistent: false, defaults: prefs)
        let runtime = TabLauncherRuntime()
        WebsiteModelCatalog.save([syntheticQwenChoice], to: prefs)
        let state = AppState(tasks: [], runtime: runtime, preferences: prefs,
                             browserSession: browser, workspaceLayout: .mixedTabs)
        state.connectionState = .connected(provider: runtime.providerName)
        let host = NSHostingView(rootView: WebWorkspaceView(state: state))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1050, height: 680),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.makeKeyAndOrderFront(nil)
        defer { window.close(); browser.shutdown() }
        await settleLayout(host)
        let web = try XCTUnwrap(nativeViews(in: host).compactMap { $0 as? WKWebView }.first {
            $0.configuration.urlSchemeHandler(forURLScheme: WebUIResourceLocator.scheme) != nil
        })
        func open() async throws -> NSTextView {
            let ready = await waitForScriptBool(on: web, script: "!!document.querySelector('button[aria-label=\"New tab\"]')")
            XCTAssertTrue(ready)
            _ = try await web.evaluateJavaScript("document.querySelector('button[aria-label=\"New tab\"]').click(); true")
            return try await commandEditor("workspace-tab-launcher", in: host, window: window)
        }
        func press(_ char: String, code: UInt16) throws {
            let event = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil,
                characters: char, charactersIgnoringModifiers: char, isARepeat: false, keyCode: code))
            window.sendEvent(event)
        }

        _ = try await open()
        XCTAssertEqual(NewTabDestination.allCases.map(\.label), ["Browser", "Agent"])
        XCTAssertEqual(NewTabDestination.allCases.map(\.shortcutLabel), ["⌘T", "⇧⌘N"])
        let resources = try XCTUnwrap(WebUIResourceLocator.indexURL).deletingLastPathComponent()
        let agentIcon = try XCTUnwrap(NSImage(contentsOf: resources.appendingPathComponent("icons/agent.svg")))
        XCTAssertEqual(agentIcon.size, NSSize(width: 20, height: 20))
        try press("\r", code: 36)
        XCTAssertEqual(browser.webView(for: try XCTUnwrap(browser.selectedTabID))?.url, EmbeddedBrowserURLPolicy.newTabURL)
        XCTAssertTrue(state.tasks.isEmpty)

        let search = "C++ & coffee"
        let address = try await open()
        address.insertText(search, replacementRange: address.selectedRange())
        try press("\u{f701}", code: 125)
        try press("\u{f700}", code: 126)
        try press("\r", code: 36)
        let url = try XCTUnwrap(browser.webView(for: XCTUnwrap(browser.selectedTabID))?.url)
        XCTAssertEqual(url.host, "www.google.com")
        XCTAssertEqual(URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems, [URLQueryItem(name: "q", value: search)])
        XCTAssertTrue(state.tasks.isEmpty)

        _ = try await open()
        try press("\u{f701}", code: 125)
        try press("\r", code: 36)
        let empty = try XCTUnwrap(state.selectedTaskID)
        XCTAssertTrue(state.tasks.isEmpty)
        XCTAssertEqual(state.openWorkspaceTabs.map(\.kind), [.browser, .browser])
        let focused = await waitForScriptBool(on: web, script: "document.activeElement?.id === 'task-prompt'")
        XCTAssertTrue(focused)
        try press("z", code: 6)
        let typed = await waitForScriptBool(on: web, script: "document.querySelector('#task-prompt')?.value === 'z'")
        XCTAssertTrue(typed)

        _ = try await web.evaluateJavaScript("""
            window.webkit.messageHandlers.localCodex.postMessage({
                action: 'setTaskModel', taskID: '\(empty)', modelID: '\(syntheticQwenChoice.modelID)'
            }); true
            """)
        let picked = await waitForScriptBool(on: web, script: "document.querySelector('.model-selector-trigger')?.textContent.includes('Qwen3.7-Plus') === true")
        XCTAssertTrue(picked)

        let message = "Compare the two train routes"
        let input = try await open()
        input.insertText(message, replacementRange: input.selectedRange())
        try press("\u{f701}", code: 125)
        try press("\r", code: 36)
        let sent = try XCTUnwrap(state.selectedTaskID)
        XCTAssertNotEqual(sent, empty)
        let received = await waitForScriptBool(on: web, script: "document.querySelector('.user-message')?.textContent.includes('Compare the two train routes') === true")
        XCTAssertTrue(received)
        let calls = await runtime.submissions
        XCTAssertEqual(calls.map(\.id), [sent])
        XCTAssertEqual(calls.map(\.prompt), [message])
        XCTAssertEqual(calls.map(\.modelID), [syntheticQwenChoice.modelID])
        XCTAssertEqual(state.tasks.count, 1)
        XCTAssertEqual(browser.workspaceBrowserTabs.count, 2)
        XCTAssertEqual(state.presentNewAgent().id, empty)
        let preserved = await waitForScriptBool(on: web, script: "document.querySelector('#task-prompt')?.value === 'z'")
        XCTAssertTrue(preserved)
        _ = try await open()
        try press("\u{1b}", code: 53)
        XCTAssertEqual(state.selectedTaskID, empty)
        XCTAssertEqual(state.tasks.count, 1)
        XCTAssertEqual(browser.workspaceBrowserTabs.count, 2)

        await settleLayout(host)
        XCTAssertFalse(nativeViews(in: host).contains { $0.identifier?.rawValue == "workspace-tab-launcher" })

        // Leave the new chat before WebKit paints it. Submission is already bound to its ID.
        let quick = try await open()
        quick.insertText("Keep working", replacementRange: quick.selectedRange())
        try press("\u{f701}", code: 125)
        try press("\r", code: 36)
        let background = try XCTUnwrap(state.selectedTaskID)
        XCTAssertEqual(state.presentNewAgent().id, empty)
        for _ in 0..<100 where await runtime.submissions.count < 2 {
            try await Task.sleep(for: .milliseconds(20))
        }
        let completed = await runtime.submissions
        XCTAssertEqual(completed.map(\.id), [sent, background])
        XCTAssertEqual(completed.map(\.prompt), [message, "Keep working"])

        state.defaultModel = "browser/unavailable-fixture"
        let disconnected = try await open()
        disconnected.insertText("Save this draft", replacementRange: disconnected.selectedRange())
        try press("\u{f701}", code: 125)
        try press("\r", code: 36)
        XCTAssertEqual(disconnected.string, "Save this draft")
        XCTAssertEqual(state.composerDrafts[empty], "z")
        XCTAssertEqual(state.tasks.count, 2)
        try press("\u{1b}", code: 53)
        XCTAssertEqual(state.selectedTaskID, empty)
        let canSendDraft = await waitForScriptBool(on: web, script: """
            document.querySelector('#task-prompt')?.value === 'z'
                && document.querySelector('button[aria-label="Send prompt"]')?.disabled === false
            """)
        XCTAssertTrue(canSendDraft)
        _ = try await web.evaluateJavaScript("document.querySelector('button[aria-label=\"Send prompt\"]').click(); true")
        let sentDraft = await waitForScriptBool(on: web, script: """
            Array.from(document.querySelectorAll('.user-message')).some(row => row.textContent.includes('z'))
                && document.querySelector('#task-prompt')?.value === ''
            """)
        XCTAssertTrue(sentDraft)
        let finalCalls = await runtime.submissions
        XCTAssertEqual(finalCalls.map(\.id), [sent, background, empty])
        XCTAssertEqual(finalCalls.map(\.prompt), [message, "Keep working", "z"])
        XCTAssertEqual(state.openWorkspaceTabs.filter { $0.kind == .agent }.count, 3)
        XCTAssertNil(state.workspaceTabs.newAgentDraft)

    }

    @MainActor
    func testPinButtonsMoveAgentAndBrowserTabsAndRestoreTheSelectedTab() async throws {
        let prefs = isolatedTestPreferences(), profile = UUID()
        let browser = EmbeddedBrowserSession(profileID: profile, defaults: prefs)
        let state = AppState(tasks: [], preferences: prefs, browserSession: browser, workspaceLayout: .mixedTabs)
        state.createTask()
        let agent = try XCTUnwrap(state.selectedTaskID)
        let page = try XCTUnwrap(browser.humanTab(id: try browser.createTab())?.workspaceID)
        state.createTask()
        let selected = try XCTUnwrap(state.selectedTaskID)
        let host = NSHostingView(rootView: WebWorkspaceView(state: state))
        let window = NSWindow(contentRect: .init(x: 0, y: 0, width: 1000, height: 680), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.orderBack(nil)
        defer { window.close(); browser.shutdown() }
        await settleLayout(host)
        let ui = try XCTUnwrap(nativeViews(in: host).compactMap { $0 as? WKWebView }.first {
            $0.configuration.urlSchemeHandler(forURLScheme: WebUIResourceLocator.scheme) != nil
        })
        func inspect(_ condition: String, line: UInt = #line) async throws {
            let matched = await waitForScriptBool(on: ui, script: condition)
            XCTAssertTrue(matched, condition, line: line)
            if !matched { throw CocoaError(.coderInvalidValue) }
        }
        func pressPin(_ tab: String) async throws {
            _ = try await ui.evaluateJavaScript("document.querySelector('[data-drag-id=\"\(tab)\"] .workspace-pin').click(); true")
        }
        try await inspect("document.querySelectorAll('.workspace-pin').length === 3 && !document.querySelector('.sidebar-section-heading')")
        try await inspect("Array.from(document.querySelectorAll('.workspace-pin')).every(button => getComputedStyle(button).pointerEvents === 'auto')")
        // Exercise the shipped row's secondary-click through the bridge, including the icon-only rail.
        let bridge = try XCTUnwrap(ui.navigationDelegate as? WebBridge)
        var menuTitles: [String] = []
        bridge.presentTabMenu = { menu in
            guard let item = menu.items.first else { return XCTFail("Missing pin action") }
            menuTitles.append(item.title)
            menu.performActionForItem(at: 0)
        }
        for compact in [true, false] {
            state.isTaskSidebarCollapsed = compact
            try await inspect(compact ? "!!document.querySelector('.agent-rail')" : "!document.querySelector('.agent-rail')")
            for id in [agent, page.uuidString] {
                for pinned in [true, false] {
                    let row = "document.querySelector('[data-drag-id=\"\(id)\"]')"
                    _ = try await ui.evaluateJavaScript("\(row).dispatchEvent(new MouseEvent('contextmenu', {bubbles:true, cancelable:true, button:2}));true")
                    try await inspect("(\(row).dataset.pinned === 'true') === \(pinned)")
                    XCTAssertEqual(menuTitles.last, pinned ? "Pin Tab" : "Unpin Tab")
                    XCTAssertEqual(state.selectedWorkspaceTab, .agent(selected))
                }
            }
        }
        XCTAssertEqual(menuTitles.count, 8)
        try await pressPin(agent)
        try await inspect("document.querySelector('h2[data-section=pinned] .lucide-pin') && document.querySelectorAll('[data-pinned=true]').length === 1")
        try await inspect("""
            (() => {
                const divider = document.querySelector('[data-section=tabs]');
                const label = divider?.querySelector('span');
                return label && getComputedStyle(label).clipPath === 'inset(50%)'
                    && getComputedStyle(divider, '::before').height === '1px';
            })()
            """)
        try await pressPin(page.uuidString)
        try await inspect("document.querySelectorAll('[data-pinned=true] .lucide-pin-off').length === 2")
        XCTAssertEqual(state.openWorkspaceTabs, [.agent(agent), .browser(page), .agent(selected)])
        XCTAssertEqual(state.selectedWorkspaceTab, .agent(selected))

        try await pressPin(agent)
        try await inspect("document.querySelectorAll('[data-pinned=true]').length === 1")
        try await pressPin(page.uuidString)
        try await inspect("!document.querySelector('h2[data-section=pinned]')")
        try await pressPin(page.uuidString)
        try await inspect("document.querySelector('[data-pinned=true][data-drag-kind=browser]') !== null")
        try await pressPin(agent)
        try await inspect("document.querySelectorAll('[data-pinned=true]').length === 2")
        _ = await state.shutdownRuntime()

        let nextBrowser = EmbeddedBrowserSession(profileID: profile, defaults: prefs)
        defer { nextBrowser.shutdown() }
        let next = AppState(tasks: [], preferences: prefs, browserSession: nextBrowser, workspaceLayout: .mixedTabs)
        XCTAssertEqual(next.openWorkspaceTabs, [.browser(page), .agent(agent), .agent(selected)])
        XCTAssertEqual(WebUISnapshot(state: next).workspacePinnedCount, 2)
        XCTAssertEqual(next.selectedWorkspaceTab, .agent(selected))
        next.selectAdjacentWorkspaceTab(.next)
        XCTAssertEqual(next.selectedWorkspaceTab, .browser(page))
    }

    @MainActor
    func testUnpinnedArticleOpenedByWebsiteSurvivesQuitAndRetainsSelection() async throws {
        let site = try InitialRequestHTTPFixture(finalStatus: 200, finalHTML: """
            <title>Article</title><a href="/model/start" target="_blank">Read more</a>
            """)
        let root = try await site.start()
        defer { site.stop() }
        let prefs = isolatedTestPreferences(), profile = UUID()
        let session = try makePersistentBrowserTestSession(profileID: profile, defaults: prefs)
        let state = AppState(tasks: [], preferences: prefs, browserSession: session, workspaceLayout: .mixedTabs)
        let parentID = try session.createTab(url: root.appendingPathComponent("human/final"))
        let parent = try XCTUnwrap(session.humanTab(id: parentID))
        let view = try XCTUnwrap(session.webView(for: parentID))
        let ready = await waitForScriptBool(on: view, script: "!!document.querySelector('a')")
        XCTAssertTrue(ready)
        _ = try await view.evaluateJavaScript("document.querySelector('a').click(); true")
        for _ in 0..<150 where session.workspaceBrowserTabs.count == 1 { try await Task.sleep(for: .milliseconds(20)) }
        let child = try XCTUnwrap(session.workspaceBrowserTabs.first { $0.isPopup })
        let article = try XCTUnwrap(session.webView(for: child.id))
        let loaded = await waitForScriptBool(on: article, script: "location.pathname === '/model/final' && document.title === 'Article'")
        XCTAssertTrue(loaded)
        _ = try await article.evaluateJavaScript("history.pushState({}, '', '#reading');true")
        let address = try XCTUnwrap(URL(string: "model/final#reading", relativeTo: root)?.absoluteURL)
        let childTab = WorkspaceTabID.browser(child.workspaceID)
        state.selectWorkspaceTab(childTab)
        for _ in 0..<150 where state.workspaceTabs.saved?.pages.first(where: { $0.id == child.workspaceID })?.url != address {
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertEqual(state.workspaceTabs.saved?.pages.first(where: { $0.id == child.workspaceID })?.url, address)
        _ = await state.shutdownRuntime()

        let nextBrowser = try makePersistentBrowserTestSession(profileID: profile, defaults: prefs)
        defer { nextBrowser.shutdown() }
        let next = AppState(tasks: [], preferences: prefs, browserSession: nextBrowser, workspaceLayout: .mixedTabs)
        XCTAssertEqual(next.openWorkspaceTabs, [childTab, .browser(parent.workspaceID)])
        XCTAssertEqual(next.workspaceTabs.pinnedCount, 0)
        XCTAssertEqual(next.selectedWorkspaceTab, childTab)
        XCTAssertEqual(nextBrowser.restorablePages.first { $0.id == child.workspaceID }?.url, address)
    }

    @MainActor
    func testPinnedLinkAndScriptOpenedPagesRestoreWithoutSignInPopups() async throws {
        let site = try InitialRequestHTTPFixture(finalStatus: 200, finalHTML: """
            <title>Popup pin fixture</title>
            <a id="link" target="_blank" href="/human/start">Read article</a>
            """)
        let root = try await site.start()
        defer { site.stop() }
        let prefs = isolatedTestPreferences(), profile = UUID()
        let browser = try makePersistentBrowserTestSession(profileID: profile, defaults: prefs)
        let state = AppState(tasks: [], preferences: prefs, browserSession: browser, workspaceLayout: .mixedTabs)
        let openerID = try browser.createTab(url: root.appendingPathComponent("human/final"))
        let opener = try XCTUnwrap(browser.webView(for: openerID))
        let host = NSHostingView(rootView: WebWorkspaceView(state: state))
        let window = NSWindow(contentRect: .init(x: 0, y: 0, width: 1000, height: 680), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.orderBack(nil)
        defer { window.close(); browser.shutdown() }
        await settleLayout(host)
        let ui = try XCTUnwrap(nativeViews(in: host).compactMap { $0 as? WKWebView }.first {
            $0.configuration.urlSchemeHandler(forURLScheme: WebUIResourceLocator.scheme) != nil
        })
        func check(_ view: WKWebView, _ expression: String, line: UInt = #line) async throws {
            let ok = await waitForScriptBool(on: view, script: expression)
            XCTAssertTrue(ok, expression, line: line)
            if !ok { throw CocoaError(.coderInvalidValue) }
        }
        func openChild(_ script: String) async throws -> EmbeddedBrowserTab {
            let previous = Set(browser.workspaceBrowserTabs.map(\.id))
            _ = try await opener.evaluateJavaScript(script + ";true")
            for _ in 0..<150 {
                if let child = browser.workspaceBrowserTabs.first(where: { !previous.contains($0.id) }) { return child }
                try await Task.sleep(for: .milliseconds(20))
            }
            throw CocoaError(.coderValueNotFound)
        }
        func pin(_ tab: EmbeddedBrowserTab) async throws {
            let row = "document.querySelector('[data-drag-id=\"\(tab.workspaceID)\"]')"
            try await check(ui, "!!\(row)?.querySelector('.workspace-pin')")
            _ = try await ui.evaluateJavaScript("\(row).querySelector('.workspace-pin').click();true")
            try await check(ui, "\(row)?.dataset.pinned === 'true'")
        }
        try await check(opener, "!!document.getElementById('link')")
        let direct = try XCTUnwrap(browser.humanTab(id: openerID))
        try await pin(direct)
        let link = try await openChild("document.getElementById('link').click()")
        try await pin(link)
        let script = try await openChild("const child = window.open('about:blank'); child.location.assign('/model/final#section')")
        try await pin(script)
        // Pin before a blank child has a destination. Only its first eligible committed URL is saved.
        let pending = try await openChild("window.open('about:blank')")
        try await pin(pending)
        XCTAssertNil(browser.restorablePage(for: pending, pinned: true))
        let pendingView = try XCTUnwrap(browser.webView(for: pending.id))
        _ = try await pendingView.evaluateJavaScript("location.assign('\(root.appendingPathComponent("human/final"))');true")
        try await check(pendingView, "document.title === 'Popup pin fixture'")
        XCTAssertEqual(browser.restorablePage(for: pending, pinned: true)?.url, root.appendingPathComponent("human/final"))
        let linkView = try XCTUnwrap(browser.webView(for: link.id))
        _ = try await linkView.evaluateJavaScript("history.pushState({}, '', '/callback?code=private&state=fixture');true")
        let login = try await openChild("window.open('/model/final#access_token=temporary')")
        let loginView = try XCTUnwrap(browser.webView(for: login.id))
        try await check(loginView, "document.title === 'Popup pin fixture'")
        _ = try await loginView.evaluateJavaScript("location.replace('/human/final');true")
        try await check(loginView, "location.pathname === '/human/final' && document.title === 'Popup pin fixture'")
        let loginRow = "document.querySelector('[data-drag-id=\"\(login.workspaceID)\"]')"
        try await check(ui, "\(loginRow)?.querySelector('.workspace-pin')?.title === 'Pin tab for this session'")
        try await pin(login)
        XCTAssertNil(browser.restorablePage(for: login, pinned: true))
        let scriptView = try XCTUnwrap(browser.webView(for: script.id))
        try await check(scriptView, "location.hash === '#section' && document.title === 'Popup pin fixture'")
        XCTAssertEqual(browser.restorablePage(for: script, pinned: true)?.url?.fragment, "section")
        let pins = [direct, link, script, pending].map { WorkspaceTabID.browser($0.workspaceID) }
        state.selectWorkspaceTab(pins[1])
        XCTAssertEqual(Array(state.workspaceTabs.pinnedTabs), pins + [.browser(login.workspaceID)])
        _ = await state.shutdownRuntime()

        let nextBrowser = try makePersistentBrowserTestSession(profileID: profile, defaults: prefs)
        defer { nextBrowser.shutdown() }
        let next = AppState(tasks: [], preferences: prefs, browserSession: nextBrowser, workspaceLayout: .mixedTabs)
        XCTAssertEqual(next.openWorkspaceTabs, pins)
        XCTAssertEqual(Array(next.workspaceTabs.pinnedTabs), pins)
        XCTAssertEqual(next.selectedWorkspaceTab, pins[1])
        let restored = Dictionary(uniqueKeysWithValues: nextBrowser.restorablePages.map { ($0.id, $0.url) })
        XCTAssertEqual(restored[link.workspaceID], root.appendingPathComponent("human/final"))
        XCTAssertEqual(restored[script.workspaceID], URL(string: "model/final#section", relativeTo: root)?.absoluteURL)
        XCTAssertNil(restored.index(forKey: login.workspaceID))
        XCTAssertFalse(nextBrowser.workspaceBrowserTabs.contains(where: \.isPopup))
    }

    @MainActor
    func testMixedSidebarFaviconSwitchingReorderAndHistory() async throws {
        let html = """
        <title>Cedar rail</title>
        <link rel="icon" href="/images/train.svg">
        <input id="reservation">
        """
        let site = try InitialRequestHTTPFixture(finalStatus: 200, finalHTML: html, iconPath: "/images/train.svg",
                                                iconDelay: .milliseconds(1000))
        let origin = try await site.start()
        defer { site.stop() }
        let prefs = isolatedTestPreferences()
        let session = EmbeddedBrowserSession(persistent: false, defaults: prefs)
        defer { session.shutdown() }
        let task = AgentTask(title: "Trip agent", summary: "", status: .draft, workspace: "", model: "local")
        let history = (0..<1717).map {
            SavedChatSummary(id: "saved-\($0)", title: "Saved chat \($0)", workspace: "/fixture", updatedAt: Double($0))
        }
        let runtime = TabLauncherRuntime(history: WorkspaceHistory(tasks: [task], savedChats: history))
        let state = AppState(tasks: [task], runtime: runtime, preferences: prefs,
                             browserSession: session, workspaceLayout: .mixedTabsWithSidePane)
        state.startRuntimeIfNeeded()
        let hosting = NSHostingView(rootView: WebWorkspaceView(state: state))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1110, height: 720),
            styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = hosting
        window.orderBack(nil)
        defer { window.close() }
        await settleLayout(hosting)
        let chat = try XCTUnwrap(nativeViews(in: hosting).compactMap { $0 as? WKWebView }.first {
            $0.configuration.urlSchemeHandler(forURLScheme: WebUIResourceLocator.scheme) != nil
        })
        func requireDOM(_ script: String, line: UInt = #line) async throws {
            let ok = await waitForScriptBool(on: chat, script: script)
            XCTAssertTrue(ok, script, line: line)
            if !ok { throw CocoaError(.coderInvalidValue) }
        }
        try await requireDOM("!!document.querySelector('.composer-shell textarea') && document.querySelectorAll('.task-row').length === 1")
        let newTabPlus = """
        (() => { const icon = document.querySelector('button[aria-label="New tab"] svg.lucide-plus[aria-hidden="true"]');
          return icon?.getBoundingClientRect().width === 16; })()
        """
        try await requireDOM(newTabPlus)
        _ = try await chat.evaluateJavaScript("""
        const draft = document.querySelector('.composer-shell textarea'); draft.value='Return ticket';
        draft.dispatchEvent(new Event('input', { bubbles:true }));
        document.querySelector('button[aria-label="New tab"]').click(); true
        """)
        let field = try await commandEditor("workspace-tab-launcher", in: hosting, window: window)
        field.doCommand(by: #selector(NSResponder.insertNewline(_:)))
        try await requireDOM("!!document.querySelector('[data-browser-primary=native]') && innerWidth < 300 && getComputedStyle(document.querySelector('.workspace')).display === 'none'")
        let ref = try XCTUnwrap(state.primaryBrowserID)
        let id = try XCTUnwrap(session.selectedTabID)
        XCTAssertNotEqual(id, ref)
        let page = try XCTUnwrap(session.webView(for: id))
        try session.navigate(tabID: id, to: origin.appendingPathComponent("human/final"))
        try await requireDOM("""
        (() => {
          const spinner = document.querySelector('[data-tab-kind=browser] .site-favicon-spinner');
          return spinner && spinner.closest('button').textContent.includes('Cedar rail')
            && spinner.offsetWidth === 16
            && getComputedStyle(spinner).maskImage.includes('/icons/favicon-loading.svg')
            && getComputedStyle(spinner).animationName === (matchMedia('(prefers-reduced-motion: reduce)').matches ? 'none' : 'favicon-spin');
        })()
        """)
        try await requireDOM("""
        (() => { const row = document.querySelector('.workspace-tab-row [data-tab-kind=browser]');
          const icon = row?.querySelector('img'); return row?.getAttribute('aria-current') === 'page' &&
            row.textContent.includes('Cedar rail') && icon?.complete && icon.naturalWidth === 32; })()
        """)
        let data = try XCTUnwrap(session.humanTab(id: id)?.favicon)
        let bitmap = try XCTUnwrap(NSBitmapImageRep(data: data))
        XCTAssertEqual(bitmap.pixelsWide, 32)
        XCTAssertGreaterThan(bitmap.colorAt(x: 16, y: 16)?.usingColorSpace(.sRGB)?.redComponent ?? 0, 0.95)
        _ = try await page.evaluateJavaScript("document.querySelector('input').value='B12'; history.pushState({}, '', '#seat'); true")
        _ = try await chat.evaluateJavaScript("document.querySelector('[data-tab-kind=agent]').click(); true")
        try await requireDOM("!document.querySelector('[data-browser-primary]') && document.querySelector('.composer-shell textarea')?.value === 'Return ticket' && innerWidth > 600")
        _ = try await chat.evaluateJavaScript("document.querySelector('[data-tab-kind=browser]').click(); true")
        try await requireDOM("!!document.querySelector('[data-browser-primary=native]')")
        let preserved = try await page.evaluateJavaScript("document.querySelector('input').value === 'B12' && location.hash === '#seat'") as? Bool
        XCTAssertEqual(preserved, true)
        XCTAssertTrue(session.webView(for: id) === page)
        state.toggleWorkspaceBrowser()
        XCTAssertNil(state.primaryBrowserID)
        XCTAssertTrue(state.shouldPresentBrowserPane)
        try await requireDOM("getComputedStyle(document.querySelector('.workspace')).display !== 'none' && innerWidth >= 600")
        state.selectWorkspaceTab(.browser(ref))
        try await requireDOM("!!document.querySelector('[data-browser-primary=native] .site-favicon') && innerWidth === 230")
        let lights = try trafficLightFrames(in: window)
        let railWidth: CGFloat = 44
        let expandedCenters = try await sidebarIconCenters(in: chat)
        let toggle = "#task-sidebar-toggle"
        try await requireDOM("!!document.querySelector('\(toggle)[aria-expanded=true] .lucide-panel-left-close')")
        _ = try await chat.evaluateJavaScript("document.querySelector('\(toggle)').click(); true")
        try await requireDOM("!!document.querySelector('.agent-rail .site-favicon') && innerWidth === \(railWidth)")
        try await requireDOM("!!document.querySelector('\(toggle)[aria-expanded=false] .lucide-panel-left-open')")
        try await requireDOM(newTabPlus)
        try await requireDOM("!document.querySelector('.workspace-close')")
        func hover(_ entered: Bool, expectedWidth: CGFloat) throws {
            let area = try XCTUnwrap(chat.trackingAreas.first { $0.owner is SidebarRail })
            XCTAssertEqual(area.rect.width, expectedWidth)
            XCTAssertEqual(area.rect.height, chat.bounds.height)
            let owner = try XCTUnwrap(area.owner as? SidebarRail)
            let event = try XCTUnwrap(NSEvent.enterExitEvent(with: entered ? .mouseEntered : .mouseExited, location: .zero,
                modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber, context: nil,
                eventNumber: 0, trackingNumber: 0, userData: nil))
            if entered { owner.mouseEntered(with: event) } else { owner.mouseExited(with: event) }
        }
        try await requireDOM("!!document.querySelector('.sidebar-search-icon') && !document.querySelector('#task-search')")
        try hover(true, expectedWidth: railWidth)
        try await requireDOM("innerWidth === 230 && !!document.querySelector('.workspace-close')")
        let peekedCenters = try await sidebarIconCenters(in: chat)
        XCTAssertEqual(peekedCenters, expandedCenters)
        try await requireDOM("!!document.querySelector('\(toggle)[aria-expanded=false] .lucide-panel-left-open')")
        XCTAssertTrue(prefs.bool(forKey: "taskSidebarCollapsed"))
        try await requireDOM("""
            (() => {
              const row = document.querySelector('.workspace-tab-row:has(.workspace-close)');
              const rowRect = row.getBoundingClientRect();
              const close = row.querySelector('.workspace-close');
              const pin = row.querySelector('.workspace-pin');
              const title = row.querySelector('.task-row-title');
              const rules = Array.from(document.styleSheets).flatMap(sheet => Array.from(sheet.cssRules));
              const hoverPad = part => {
                const rule = rules.find(r => r.selectorText?.includes(part) && r.selectorText.includes(':hover'));
                return rule ? parseFloat(rule.style.paddingInlineEnd) : 0;
              };
              return getComputedStyle(close).opacity === '0'
                && getComputedStyle(title).textOverflow === 'clip'
                && getComputedStyle(title).maskImage.includes('linear-gradient')
                && rowRect.right - hoverPad(':has(.workspace-close)') <= close.getBoundingClientRect().left
                && (!pin || rowRect.right - hoverPad(':has(.workspace-pin)') <= pin.getBoundingClientRect().left)
                && getComputedStyle(document.querySelector('.new-task-button')).borderTopWidth === '0px';
            })()
            """)
        try await requireDOM("!!document.querySelector('.sidebar-search-row #task-search')")
        try hover(false, expectedWidth: 230)
        try await requireDOM("innerWidth === \(railWidth) && !document.querySelector('.workspace-close')")
        XCTAssertTrue(state.isTaskSidebarCollapsed)
        for _ in 0..<3 {
            try hover(true, expectedWidth: railWidth)
            try await requireDOM("""
                innerWidth === 230 && document.querySelectorAll('.task-row').length === 2
                  && document.querySelectorAll('.workspace-tab-row').length < 80
                """)
            try hover(false, expectedWidth: 230)
            try await requireDOM("innerWidth === \(railWidth) && document.querySelectorAll('.agent-rail .task-row').length === 2")
        }
        let fieldPreserved = try await page.evaluateJavaScript("document.querySelector('input').value === 'B12' && location.hash === '#seat'") as? Bool
        XCTAssertEqual(fieldPreserved, true)
        XCTAssertTrue(session.webView(for: id) === page)
        let collapsedCenters = try await sidebarIconCenters(in: chat)
        XCTAssertEqual(collapsedCenters, expandedCenters)
        for (name, point) in collapsedCenters {
            XCTAssertEqual(point[0], railWidth / 2, accuracy: 0.5, name)
        }
        XCTAssertLessThan(chat.bounds.width, lights.green.maxX)
        try await requireDOM("!document.querySelector('.agent-rail .agent-status-icon') && !!document.querySelector('.agent-rail [aria-label=\"Trip agent\"]')")
        let center = try XCTUnwrap(collapsedCenters["Cedar rail"])
        let crop = WKSnapshotConfiguration()
        crop.rect = NSRect(x: center[0] - 10, y: center[1] - 10, width: 20, height: 20)
        let icon = try await chat.takeSnapshot(configuration: crop)
        let pixels = try XCTUnwrap(NSBitmapImageRep(data: XCTUnwrap(icon.tiffRepresentation)))
        let shades = (0..<pixels.pixelsHigh).flatMap { y in
            (0..<pixels.pixelsWide).compactMap { x in pixels.colorAt(x: x, y: y)?.usingColorSpace(.deviceGray)?.whiteComponent }
        }
        XCTAssertGreaterThan(try XCTUnwrap(shades.max()) - XCTUnwrap(shades.min()), 0.2, "The browser tab icon must stay painted in the compact rail")
        _ = try await chat.evaluateJavaScript("document.querySelector('\(toggle)').click(); true")
        try await requireDOM("!document.querySelector('.agent-rail') && innerWidth === 230")
        try await requireDOM("!!document.querySelector('\(toggle)[aria-expanded=true] .lucide-panel-left-close')")
        let reopenedCenters = try await sidebarIconCenters(in: chat)
        XCTAssertEqual(reopenedCenters, expandedCenters)
        state.isTaskSidebarCollapsed = true
        try await requireDOM("!!document.querySelector('.agent-rail')")
        _ = try await chat.evaluateJavaScript("document.dispatchEvent(new KeyboardEvent('keydown', {key:'k', metaKey:true, bubbles:true})); true")
        try await requireDOM("innerWidth === 230")
        try await requireDOM("document.activeElement?.id === 'task-search'")
        _ = try await chat.evaluateJavaScript("""
            const input = document.activeElement; input.value = 'Trip agent';
            input.dispatchEvent(new Event('input', {bubbles:true})); true
            """)
        try await requireDOM("document.querySelectorAll('[data-tab-kind]').length === 1")
        state.isTaskSidebarCollapsed = true
        try await requireDOM("innerWidth === \(railWidth) && document.querySelectorAll('.agent-rail .task-row').length === 1 && !!document.querySelector('.agent-rail [aria-label=\"Trip agent\"]')")
        _ = try await chat.evaluateJavaScript("document.dispatchEvent(new KeyboardEvent('keydown', {key:'k', metaKey:true, bubbles:true})); true")
        try await requireDOM("innerWidth === 230")
        try await requireDOM("document.activeElement?.id === 'task-search' && document.activeElement.value === 'Trip agent'")
        _ = try await chat.evaluateJavaScript("document.querySelector('.clear-search').click(); true")
        try await requireDOM("!!document.querySelector('.site-favicon') && innerWidth === 230")
        _ = try await chat.evaluateJavaScript("document.querySelector('[data-tab-kind=browser]').dispatchEvent(new KeyboardEvent('keydown', {key:'ArrowDown',altKey:true,bubbles:true})); true")
        try await requireDOM("document.querySelector('[data-tab-kind]')?.dataset.tabKind === 'agent'")
        state.closeWorkspaceTab(.agent(task.id))
        XCTAssertEqual(state.primaryBrowserID, ref)
        XCTAssertEqual(state.tasks.first?.id, task.id)
        try await requireDOM("!document.querySelector('[data-tab-kind=agent]')")
        _ = try await chat.evaluateJavaScript("const search = document.querySelector('#task-search'); search.value = 'Trip agent'; search.dispatchEvent(new Event('input', {bubbles:true})); true")
        try await requireDOM("!!document.querySelector('nav[aria-label=\"Tabs\"] :not([draggable=true]).workspace-tab-row [data-tab-kind=agent]')")
        _ = try await chat.evaluateJavaScript("document.querySelector('[data-tab-kind=agent]').click(); true")
        try await requireDOM("!!document.querySelector('nav[aria-label=\"Tabs\"] [draggable=true] [data-tab-kind=agent]') && !document.querySelector('[data-browser-primary]')")
        try await requireDOM("document.querySelector('.composer-shell textarea')?.value === 'Return ticket'")
        let tool = try session.createToolTab(url: origin.appendingPathComponent("model/final"))
        XCTAssertEqual(WebUISnapshot(state: state).workspaceBrowsers.map(\.id), [ref.uuidString])
        session.closeTab(tool)
        state.closeWorkspaceTab(.browser(ref))
        XCTAssertNil(session.webView(for: id))
        XCTAssertEqual(state.openWorkspaceTabs, [.agent(task.id)])
        state.closeWorkspaceTab(.agent(task.id))
        let restored = AppState(tasks: [task], preferences: prefs, browserSession: EmbeddedBrowserSession(persistent: false))
        XCTAssertTrue(restored.openWorkspaceTabs.isEmpty)
        XCTAssertEqual(restored.tasks.map(\.id), [task.id])

        try await requireDOM("!!document.querySelector('nav[aria-label=\"Tabs\"] :not([draggable=true]).workspace-tab-row [data-tab-kind=agent]:not([aria-current])')")
        _ = try await chat.evaluateJavaScript("document.dispatchEvent(new KeyboardEvent('keydown', {key:'k', metaKey:true, bubbles:true})); true")
        await settleLayout(hosting)
        try await requireDOM("document.activeElement?.id === 'task-search'")
        _ = try await chat.evaluateJavaScript("""
            const filter = document.activeElement; filter.value = 'An unmatched title';
            filter.dispatchEvent(new Event('input', {bubbles:true})); true
            """)
        try await requireDOM("!document.querySelector('[data-tab-kind]')")
        let taskCount = state.tasks.count
        let compose = try composeButton(in: chat)
        let composeRect = compose.convert(compose.bounds, to: nil)
        try await clickInWindow(at: NSPoint(x: composeRect.midX, y: composeRect.midY), window: window)
        try await requireDOM("document.activeElement?.id === 'task-prompt' && !document.querySelector('[data-tab-kind=agent][aria-current=page]')")
        try await requireDOM("document.querySelector('#task-search')?.value === ''")
        XCTAssertEqual(state.tasks.count, taskCount)
        let newAgent = try XCTUnwrap(state.selectedTaskID)
        XCTAssertNotEqual(newAgent, task.id)
        XCTAssertTrue(state.openWorkspaceTabs.isEmpty)
        XCTAssertTrue(session.workspaceBrowserTabs.isEmpty)
        _ = await state.shutdownRuntime()
    }

    @MainActor
    func testOpenAgentOrderRestoresIndependentlyOfBrowserSessionsAndHistory() throws {
        let prefs = isolatedTestPreferences()
        let session = EmbeddedBrowserSession(persistent: false)
        defer { session.shutdown() }
        let tasks = ["First", "Second", "Archived"].map { AgentTask(title: $0, summary: "", status: .draft, workspace: "", model: "local") }
        let state = AppState(tasks: tasks, preferences: prefs, browserSession: session)
        state.selectTask(tasks[1].id)
        state.newWorkspaceBrowserTab()
        state.workspaceTabs.move(.agent(tasks[0].id), to: .agent(tasks[1].id))
        let expected = [WorkspaceTabID.agent(tasks[0].id), .agent(tasks[1].id)]
        XCTAssertEqual(state.openWorkspaceTabs.filter { $0.kind == .agent }, expected)
        let restoredSession = EmbeddedBrowserSession(persistent: false)
        defer { restoredSession.shutdown() }
        let restored = AppState(tasks: [], preferences: prefs, browserSession: restoredSession)
        restored.replaceTasks(with: tasks)
        XCTAssertEqual(restored.openWorkspaceTabs, expected)
        XCTAssertEqual(restored.selectedTaskID, tasks[1].id)
        XCTAssertTrue(restored.tasks.contains { $0.id == tasks[2].id })
    }

    @MainActor
    func testMixedWorkspaceReopensPagesAndBindsChatToRestoredThread() async throws {
        let site = try InitialRequestHTTPFixture(finalStatus: 200, finalHTML: "<title>Workspace fixture</title>")
        let address = try await site.start().appendingPathComponent("human/final")
        defer { site.stop() }
        let prefs = isolatedTestPreferences(), profile = UUID()
        let session = EmbeddedBrowserSession(profileID: profile, defaults: prefs)
        let task = AgentTask(title: "Review", summary: "", status: .completed, workspace: "", model: "test")
        let state = AppState(tasks: [task], preferences: prefs, browserSession: session, workspaceLayout: .mixedTabsWithSidePane)
        let thread = UUID().uuidString.lowercased()
        state.apply(.taskThreadBound(taskID: task.id, threadID: thread))
        let id = try session.createTab(url: address, requestsMobileSite: true)
        let page = try XCTUnwrap(session.humanTab(id: id))
        let view = try XCTUnwrap(session.webView(for: id))
        let loaded = await waitForScriptBool(on: view, script: "document.title === 'Workspace fixture'")
        XCTAssertTrue(loaded)
        _ = try await view.evaluateJavaScript("location.hash = 'seat'; true")
        let deadline = ContinuousClock.now + .seconds(5)
        while session.restorablePages.first?.url?.fragment != "seat", .now < deadline {
            try await Task.sleep(for: .milliseconds(25))
        }
        XCTAssertEqual(session.restorablePages.first?.url?.fragment, "seat")
        let blankID = try session.createTab()
        let blank = try XCTUnwrap(session.humanTab(id: blankID)?.workspaceID)
        state.selectWorkspaceTab(.browser(blank))
        state.createTask()
        let draft = try XCTUnwrap(state.selectedTaskID)
        state.workspaceTabs.move(.agent(task.id), to: .browser(blank))
        state.selectWorkspaceTab(.browser(page.workspaceID))
        state.toggleWorkspaceBrowser()
        state.selectTask(task.id)
        // Private runtime pages and explicitly closed human tabs are absent from the saved order.
        _ = try session.createModelTab(url: URL(string: "about:blank")!)
        _ = try session.createToolTab(url: URL(string: "about:blank")!)
        let closed = try session.createTab(select: false)
        session.closeTab(closed)
        let expectedOrder = state.openWorkspaceTabs.map { $0 == .agent(task.id) ? .agent(thread) : $0 }
        _ = await state.shutdownRuntime()

        let newSession = EmbeddedBrowserSession(profileID: profile, defaults: prefs)
        defer { newSession.shutdown() }
        let restored = AppState(tasks: [], preferences: prefs, browserSession: newSession, workspaceLayout: .mixedTabsWithSidePane)
        // Simulate browser callbacks while the app server is still reading history.
        let reopened = try XCTUnwrap(newSession.workspaceBrowserTabs.first { $0.workspaceID == page.workspaceID })
        newSession.selectTab(reopened.id)
        let history = AgentTask(id: thread, runtimeThreadID: thread, title: task.title, summary: "",
                                status: .completed, workspace: "", model: task.model)
        restored.replaceTasks(with: [history] + restored.tasks)
        XCTAssertEqual(restored.openWorkspaceTabs, expectedOrder)
        XCTAssertEqual(restored.selectedTaskID, thread)
        XCTAssertTrue(restored.tasks.contains { $0.id == draft && $0.status == .draft })
        XCTAssertNil(restored.primaryBrowserID)
        XCTAssertTrue(restored.shouldPresentBrowserPane)
        XCTAssertEqual(newSession.selectedTabID, reopened.id)
        XCTAssertNotEqual(reopened.id, id)
        XCTAssertFalse(reopened.isWebInspectorEnabled)
        XCTAssertTrue(reopened.requestsMobileSite)
        XCTAssertEqual(newSession.tabs.count, 2)
        let restoredView = try XCTUnwrap(newSession.webView(for: reopened.id))
        let restoredPageLoaded = await waitForScriptBool(on: restoredView, script: "document.title === 'Workspace fixture' && location.hash === '#seat'")
        XCTAssertTrue(restoredPageLoaded)
        restored.selectWorkspaceTab(.browser(blank))
        let next = EmbeddedBrowserSession(profileID: profile, defaults: prefs)
        defer { next.shutdown() }
        let nextState = AppState(tasks: [history], preferences: prefs, browserSession: next, workspaceLayout: .mixedTabsWithSidePane)
        XCTAssertEqual(nextState.primaryBrowserID, blank)
        XCTAssertEqual(nextState.openWorkspaceTabs, expectedOrder)

        // A saved primary page from the mixed layout reopens beside the same chat.
        let split = EmbeddedBrowserSession(profileID: profile, defaults: prefs)
        defer { split.shutdown() }
        let separate = AppState(tasks: [history], preferences: prefs, browserSession: split)
        XCTAssertNil(separate.primaryBrowserID)
        XCTAssertTrue(separate.shouldPresentBrowserPane)
        XCTAssertEqual(split.humanTab(id: try XCTUnwrap(split.selectedTabID))?.workspaceID, blank)
        XCTAssertEqual(separate.openWorkspaceTabs, expectedOrder.filter { $0.kind == .agent })
        XCTAssertEqual(separate.selectedTaskID, nextState.selectedTaskID)
        XCTAssertEqual(separate.workspaceTabs.order, expectedOrder)
        XCTAssertEqual(split.restorablePages.map(\.id), next.restorablePages.map(\.id))

    }

    @MainActor
    func testMixedWorkspaceReopensAsAgentLibraryAndIndependentBrowserStrip() throws {
        let prefs = isolatedTestPreferences(), profile = UUID()
        let agent = AgentTask(id: "agent", title: "Agent", summary: "", status: .completed, workspace: "", model: "test")
        let oldSession = EmbeddedBrowserSession(profileID: profile, defaults: prefs)
        let mixed = AppState(tasks: [agent], preferences: prefs, browserSession: oldSession, workspaceLayout: .mixedTabs)
        let first = try XCTUnwrap(oldSession.humanTab(id: oldSession.createTab())?.workspaceID)
        let second = try XCTUnwrap(oldSession.humanTab(id: oldSession.createTab())?.workspaceID)
        mixed.setWorkspaceTabPinned(.browser(first), pinned: true)
        mixed.selectWorkspaceTab(.browser(second))
        let original = mixed.workspaceTabs.order
        mixed.saveWorkspace()
        oldSession.shutdown()

        let session = EmbeddedBrowserSession(profileID: profile, defaults: prefs)
        let state = AppState(tasks: [agent], preferences: prefs, browserSession: session)
        XCTAssertEqual(state.workspaceTabs.order, original)
        XCTAssertEqual(state.openWorkspaceTabs, [.agent(agent.id)])
        XCTAssertEqual(state.windowBrowserTabs.map(\.workspaceID), [first, second])
        XCTAssertTrue(state.isBrowserPresented)
        XCTAssertNil(state.primaryBrowserID)
        XCTAssertEqual(state.selectedTaskID, agent.id)
        XCTAssertEqual(state.commandTab(inBrowserPane: true), .browser(second))
        state.toggleWorkspaceBrowser()
        XCTAssertFalse(state.isBrowserPresented)
        XCTAssertEqual(state.windowBrowserTabs.count, 2)
        state.saveWorkspace()
        session.shutdown()

        let next = EmbeddedBrowserSession(profileID: profile, defaults: prefs)
        defer { next.shutdown() }
        let reopened = AppState(tasks: [agent], preferences: prefs, browserSession: next)
        XCTAssertFalse(reopened.isBrowserPresented)
        XCTAssertEqual(reopened.workspaceTabs.order, original)
        reopened.toggleWorkspaceBrowser()
        XCTAssertEqual(reopened.workspaceTabs.selectedPage, second)
        XCTAssertEqual(reopened.selectedTaskID, agent.id)
        reopened.closeWorkspaceTab(.browser(first))
        reopened.reopenClosedTab()
        XCTAssertEqual(reopened.commandTabs(inBrowserPane: true), [.browser(first), .browser(second)])
        XCTAssertEqual(Array(reopened.workspaceTabs.pinnedTabs), [.browser(first)])
        XCTAssertEqual(reopened.workspaceTabs.selectedPage, first)
    }

    @MainActor
    func testAgentPaneKeepsBrowserTabsInTheirOwningWindow() throws {
        let session = EmbeddedBrowserSession(persistent: false)
        defer { session.shutdown() }
        let state = AppState(tasks: [], preferences: isolatedTestPreferences(), browserSession: session)
        let main = state.workspaceWindows.primary, other = state.workspaceWindows.createTemporary()
        let page = try XCTUnwrap(session.humanTab(id: session.createTab())?.workspaceID)
        try state.workspaceWindows.withWindow(other) {
            state.presentNewAgent()
            XCTAssertTrue(state.windowBrowserTabs.isEmpty)
            let second = try session.createTab()
            state.selectWorkspaceTab(.browser(try XCTUnwrap(session.humanTab(id: second)?.workspaceID)))
            XCTAssertTrue(other.showsNewAgent)
            XCTAssertTrue(state.isBrowserPresented)
            XCTAssertEqual(state.windowBrowserTabs.count, 1)
        }
        XCTAssertFalse(main.browserSidePaneOpen)
        XCTAssertEqual(state.commandTabs(inBrowserPane: true), [.browser(page)])
        XCTAssertTrue(state.transferTabs([.browser(page)], from: main, to: other))
        XCTAssertTrue(state.windowBrowserTabs.isEmpty)
        XCTAssertEqual(state.workspaceWindows.withWindow(other) { state.windowBrowserTabs.count }, 2)
    }

    @MainActor
    func testLegacyOrderMigratesAndClosedTabsStayClosed() throws {
        let prefs = isolatedTestPreferences()
        let tasks = ["alpha", "beta"].map {
            AgentTask(id: $0, title: $0, summary: "", status: .completed, workspace: "", model: "test")
        }
        prefs.set(["beta", "missing", "alpha", "beta"], forKey: "Computa.Workspace.OpenAgents.v1")
        prefs.set(Data([0xff]), forKey: "Computa.Workspace.OpenTabs.v2")
        let first = AppState(tasks: tasks, preferences: prefs)
        XCTAssertEqual(first.selectedTaskID, "beta")
        XCTAssertEqual(first.openWorkspaceTabs, [.agent("beta"), .agent("alpha")])
        first.closeWorkspaceTab(.agent("beta"))
        first.closeWorkspaceTab(.agent("alpha"))
        let next = AppState(tasks: tasks, preferences: prefs)
        XCTAssertTrue(next.openWorkspaceTabs.isEmpty)
        XCTAssertNil(next.selectedTaskID)
    }

    @MainActor
    func testRestoreRespectsProfileAndNeverLoadsCredentialRoutesOrPrivilegedSchemes() throws {
        let prefs = isolatedTestPreferences(), profile = UUID(), blank = UUID()
        let pages = ["file:///tmp/private", "https://user:secret@example.com", "https://example.com/#access_token=secret",
                     "https://example.com/?code=grant&state=test"].map {
            SavedWorkspace.Page(id: UUID(), url: URL(string: $0)!, mobile: false)
        }
        let record = SavedWorkspace(order: pages.map { .browser($0.id) } + [.browser(blank)], selectedAgent: nil,
            drafts: [:], browserProfile: profile, pages: pages + [.init(id: blank, url: nil, mobile: true)],
            selectedPage: blank, browserIsPrimary: true, showsBrowserPane: false)
        let other = EmbeddedBrowserSession(profileID: UUID(), defaults: prefs)
        defer { other.shutdown() }
        other.restoreWorkspacePages(record)
        XCTAssertTrue(other.tabs.isEmpty)
        let session = EmbeddedBrowserSession(profileID: profile, defaults: prefs)
        defer { session.shutdown() }
        session.restoreWorkspacePages(record)
        XCTAssertEqual(session.tabs.count, pages.count + 1)
        XCTAssertTrue(session.restorablePages.allSatisfy { $0.url == nil })
        XCTAssertEqual(session.restorablePages.last?.id, blank)
    }

    @MainActor
    func testDefaultFaviconAndClearingOnNavigationToSiteWithoutOne() async throws {
        let session = EmbeddedBrowserSession(persistent: false)
        defer { session.shutdown() }
        session.enableWorkspaceFavicons()
        let withIcon = try InitialRequestHTTPFixture(finalStatus: 200, finalHTML: "<title>First</title>", iconPath: "/favicon.ico")
        // Allow same-origin images, but return a 404 for /favicon.ico.
        let withoutIcon = try InitialRequestHTTPFixture(finalStatus: 200, finalHTML: "<title>Second</title>",
                                                       iconPath: "/unused.svg")
        defer { withIcon.stop(); withoutIcon.stop() }
        let first = try await withIcon.start(), second = try await withoutIcon.start()
        let id = try session.createTab(url: first.appendingPathComponent("human/final"))
        let tab = try XCTUnwrap(session.humanTab(id: id))
        let deadline = ContinuousClock.now + .seconds(6)
        while tab.favicon == nil, .now < deadline { try await Task.sleep(for: .milliseconds(25)) }
        XCTAssertNotNil(tab.favicon)
        XCTAssertTrue(withIcon.requests.contains { $0.path == "/favicon.ico" })
        try session.navigate(tabID: id, to: second.appendingPathComponent("human/final"))
        let page = try XCTUnwrap(session.webView(for: id))
        let loaded = await waitForScriptBool(on: page, script: "document.title === 'Second' && document.readyState === 'complete'")
        XCTAssertTrue(loaded)
        let noIconDeadline = ContinuousClock.now + .seconds(5)
        while .now < noIconDeadline,
              tab.isFaviconLoading || !withoutIcon.requests.contains(where: { $0.path == "/favicon.ico" }) {
            try await Task.sleep(for: .milliseconds(25))
        }
        XCTAssertTrue(withoutIcon.requests.contains { $0.path == "/favicon.ico" })
        XCTAssertFalse(tab.isFaviconLoading)
        XCTAssertNil(tab.favicon)
    }

    @MainActor
    func testBrowserFaviconCacheValidationDeduplicationAndEviction() throws {
        let storage = try PersistentBrowserTestStorage(testCase: self)
        let dir = storage.root.appendingPathComponent("unit-cache", isDirectory: true)
        let cache = BrowserFaviconCache(directory: dir, maxEntries: 2)
        let validPNG = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 0x01, 0x02, 0x03])
        let secondPNG = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 0x04, 0x05, 0x06])
        let thirdPNG = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 0x07, 0x08, 0x09])

        // Origin key normalizes scheme/host/default port, deduplicates paths, isolates custom ports, and rejects unsafe URLs.
        XCTAssertEqual(
            BrowserFaviconCache.originKey(for: URL(string: "HTTPS://Example.COM:443/a/b?x=1#frag")!),
            BrowserFaviconCache.originKey(for: URL(string: "https://example.com/other")!)
        )
        XCTAssertNotEqual(
            BrowserFaviconCache.originKey(for: URL(string: "http://127.0.0.1:8080/a")!),
            BrowserFaviconCache.originKey(for: URL(string: "http://127.0.0.1:8081/a")!)
        )
        XCTAssertNil(BrowserFaviconCache.originKey(for: URL(string: "file:///tmp/icon.png")!))
        XCTAssertNil(BrowserFaviconCache.originKey(for: URL(string: "about:blank")!))
        XCTAssertNil(BrowserFaviconCache.originKey(for: URL(string: "https://user:pass@example.com/")!))
        XCTAssertNil(BrowserFaviconCache.originKey(for: URL(string: "https://example.com/?code=grant&state=ok")!))

        // Rejects non-PNG and oversized payloads.
        let originA = URL(string: "https://alpha.example/page")!
        cache.store(Data("not-a-png".utf8), for: originA)
        cache.store(validPNG + Data(repeating: 0, count: BrowserFaviconCache.maxIconBytes), for: originA)
        XCTAssertNil(cache.load(for: originA))

        // Stores valid PNG, reloads across instances, and prunes oldest entries past maxEntries.
        let originB = URL(string: "https://beta.example/page")!
        let originC = URL(string: "https://gamma.example/page")!
        cache.store(validPNG, for: originA)
        let keyA = try XCTUnwrap(BrowserFaviconCache.originKey(for: originA))
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 1_000)],
                                              ofItemAtPath: dir.appendingPathComponent(keyA + ".png").path)
        cache.store(secondPNG, for: originB)
        let keyB = try XCTUnwrap(BrowserFaviconCache.originKey(for: originB))
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 2_000)],
                                              ofItemAtPath: dir.appendingPathComponent(keyB + ".png").path)
        cache.store(thirdPNG, for: originC)

        let reopened = BrowserFaviconCache(directory: dir, maxEntries: 2)
        XCTAssertNil(reopened.load(for: originA), "Oldest entry should be evicted once maxEntries is exceeded")
        XCTAssertEqual(reopened.load(for: URL(string: "https://beta.example/another-path")!), secondPNG)
        XCTAssertEqual(reopened.load(for: originC), thirdPNG)

        reopened.remove(for: originB)
        XCTAssertNil(BrowserFaviconCache(directory: dir, maxEntries: 2).load(for: originB))
    }

    @MainActor
    func testRestoredDormantTabsHydrateCachedFaviconsAndTitlesWithoutWaking() async throws {
        let storage = try PersistentBrowserTestStorage(testCase: self)
        let prefs = isolatedTestPreferences()
        let profile = UUID()
        let firstSite = try InitialRequestHTTPFixture(finalStatus: 200, finalHTML: "<title>Cedar rail</title>", iconPath: "/favicon.ico")
        let secondSite = try InitialRequestHTTPFixture(finalStatus: 200, finalHTML: "<title>Harbor notes</title>", iconPath: "/favicon.ico")
        let noIconSite = try InitialRequestHTTPFixture(finalStatus: 200, finalHTML: "<title>Plain text</title>", iconPath: "/unused.svg")
        defer { firstSite.stop(); secondSite.stop(); noIconSite.stop() }
        let firstURL = try await firstSite.start().appendingPathComponent("human/final")
        let secondURL = try await secondSite.start().appendingPathComponent("human/final")
        let noIconURL = try await noIconSite.start().appendingPathComponent("human/final")

        let session = storage.session(profileID: profile, defaults: prefs)
        session.enableWorkspaceFavicons()
        let state = AppState(tasks: [], preferences: prefs, browserSession: session)
        let firstID = try session.createTab(url: firstURL)
        let firstTab = try XCTUnwrap(session.humanTab(id: firstID))
        let secondID = try session.createTab(url: secondURL)
        let secondTab = try XCTUnwrap(session.humanTab(id: secondID))
        state.selectWorkspaceTab(.browser(secondTab.workspaceID))

        let loadDeadline = ContinuousClock.now + .seconds(8)
        while (firstTab.favicon == nil || secondTab.favicon == nil || firstTab.title != "Cedar rail" || secondTab.title != "Harbor notes"),
              .now < loadDeadline {
            try await Task.sleep(for: .milliseconds(25))
        }
        let cachedFirstIcon = try XCTUnwrap(firstTab.favicon)
        let cachedSecondIcon = try XCTUnwrap(secondTab.favicon)
        XCTAssertEqual(firstTab.title, "Cedar rail")
        XCTAssertEqual(secondTab.title, "Harbor notes")
        state.saveWorkspace()
        session.shutdown()

        // SavedWorkspace in UserDefaults persists short titles, never raw PNG favicon bytes.
        let savedData = try XCTUnwrap(prefs.data(forKey: "Computa.Workspace.OpenTabs.v2"))
        let savedWorkspace = try JSONDecoder().decode(SavedWorkspace.self, from: savedData)
        XCTAssertEqual(savedWorkspace.pages.first { $0.id == firstTab.workspaceID }?.title, "Cedar rail")
        XCTAssertEqual(savedWorkspace.pages.first { $0.id == secondTab.workspaceID }?.title, "Harbor notes")
        XCTAssertFalse(String(decoding: savedData, as: UTF8.self).contains(cachedFirstIcon.base64EncodedString()))

        let requestsBeforeRelaunch = firstSite.requests.count

        // Relaunch with the same profile: Tab 2 is selected/woken, while Tab 1 remains dormant
        // yet immediately displays its cached favicon and saved title with zero network requests.
        let relaunched = storage.session(profileID: profile, defaults: prefs)
        defer { relaunched.shutdown() }
        let relaunchedState = AppState(tasks: [], preferences: prefs, browserSession: relaunched)
        let dormant = try XCTUnwrap(relaunched.workspaceBrowserTabs.first { $0.workspaceID == firstTab.workspaceID })
        let active = try XCTUnwrap(relaunched.workspaceBrowserTabs.first { $0.workspaceID == secondTab.workspaceID })
        XCTAssertEqual(relaunched.selectedTabID, active.id)
        XCTAssertNil(relaunched.webView(for: dormant.id), "Unselected restored tab should remain dormant until clicked")
        XCTAssertEqual(firstSite.requests.count, requestsBeforeRelaunch, "Dormant tab must not trigger startup network requests")
        XCTAssertEqual(dormant.title, "Cedar rail")
        XCTAssertEqual(dormant.favicon, cachedFirstIcon, "Dormant restored tab should immediately hydrate its cached favicon")
        XCTAssertFalse(dormant.isFaviconLoading)
        XCTAssertEqual(relaunched.restorablePages.first { $0.id == dormant.workspaceID }?.title, "Cedar rail")
        _ = relaunchedState

        // Profile isolation: another profile sharing the same cache root cannot read profile 1's cached favicons.
        let otherProfileCache = BrowserFaviconCache(directory: storage.faviconCache.appendingPathComponent(UUID().uuidString.lowercased(), isDirectory: true))
        XCTAssertNil(otherProfileCache.load(for: firstURL))
        XCTAssertEqual(BrowserFaviconCache(directory: storage.faviconCache.appendingPathComponent(profile.uuidString.lowercased(), isDirectory: true)).load(for: secondURL), cachedSecondIcon)

        // Stale eviction: visiting an origin that no longer serves a favicon clears its cached PNG.
        let profileCache = BrowserFaviconCache(directory: storage.faviconCache.appendingPathComponent(profile.uuidString.lowercased(), isDirectory: true))
        profileCache.store(cachedFirstIcon, for: noIconURL)
        XCTAssertNotNil(profileCache.load(for: noIconURL))
        relaunched.enableWorkspaceFavicons()
        let noIconID = try relaunched.createTab(url: noIconURL)
        let noIconTab = try XCTUnwrap(relaunched.humanTab(id: noIconID))
        let noIconView = try XCTUnwrap(relaunched.webView(for: noIconID))
        let loadedNoIcon = await waitForScriptBool(on: noIconView, script: "document.title === 'Plain text' && document.readyState === 'complete'")
        XCTAssertTrue(loadedNoIcon)
        let evictDeadline = ContinuousClock.now + .seconds(5)
        while .now < evictDeadline, noIconTab.isFaviconLoading || !noIconSite.requests.contains(where: { $0.path == "/favicon.ico" }) {
            try await Task.sleep(for: .milliseconds(25))
        }
        XCTAssertNil(noIconTab.favicon)
        XCTAssertNil(BrowserFaviconCache(directory: profileCache.directory).load(for: noIconURL), "Missing favicon on live visit should evict stale cached icon")

        // Non-persistent sessions never write favicons to disk.
        let privateDir = storage.root.appendingPathComponent("private-favicons", isDirectory: true)
        let privateSession = EmbeddedBrowserSession(persistent: false, faviconCacheDirectory: privateDir)
        defer { privateSession.shutdown() }
        privateSession.enableWorkspaceFavicons()
        let privateID = try privateSession.createTab(url: firstURL)
        let privateTab = try XCTUnwrap(privateSession.humanTab(id: privateID))
        let privateDeadline = ContinuousClock.now + .seconds(6)
        while privateTab.favicon == nil, .now < privateDeadline { try await Task.sleep(for: .milliseconds(25)) }
        XCTAssertNotNil(privateTab.favicon)
        XCTAssertFalse(FileManager.default.fileExists(atPath: privateDir.path), "Non-persistent sessions must not write favicons to disk")
    }

    @MainActor
    func testHumanBrowserVisitsRecordFrecencyAndDriveSidePaneAutocompleteAndInlineAutofill() async throws {
        let storage = try PersistentBrowserTestStorage(testCase: self)
        let prefs = isolatedTestPreferences()
        let profile = UUID()
        let site = try InitialRequestHTTPFixture(finalStatus: 200, finalHTML: "<title>Kolmogor Docs</title>", iconPath: "/favicon.ico")
        let otherSite = try InitialRequestHTTPFixture(finalStatus: 200, finalHTML: "<title>Other Fixture</title>", iconPath: "/favicon.ico")
        defer { site.stop(); otherSite.stop() }
        let docsURL = try await site.start().appendingPathComponent("human/final")
        let otherURL = try await otherSite.start().appendingPathComponent("human/final")

        let session = storage.session(profileID: profile, defaults: prefs)
        defer { session.shutdown() }
        session.enableWorkspaceFavicons()

        // Navigate a human tab via the address bar and wait for load + favicon + background history write.
        let tabID = try session.createTab(url: nil)
        try session.navigate(tabID: tabID, to: docsURL, fromAddressBar: true)
        let web = try XCTUnwrap(session.webView(for: tabID))
        let loaded = await waitForScriptBool(on: web, script: "document.title === 'Kolmogor Docs' && document.readyState === 'complete'")
        XCTAssertTrue(loaded)
        let tab = try XCTUnwrap(session.humanTab(id: tabID))
        let faviconDeadline = ContinuousClock.now + .seconds(5)
        while tab.favicon == nil, .now < faviconDeadline { try await Task.sleep(for: .milliseconds(25)) }

        // Model/tool tabs must NOT pollute browsing history.
        let modelID = try session.createModelTab(url: otherURL)
        let modelWeb = try XCTUnwrap(session.webView(for: modelID))
        let modelLoaded = await waitForScriptBool(on: modelWeb, script: "document.title === 'Other Fixture'")
        XCTAssertTrue(modelLoaded)
        await session.flushHistoryWrites()

        let library = try XCTUnwrap(session.historyLibrary)
        let recorded = try library.matches("Kolmogor Docs")
        XCTAssertEqual(recorded.first?.url, docsURL)
        XCTAssertEqual(recorded.first?.title, "Kolmogor Docs")
        XCTAssertTrue(try library.matches("Other Fixture").isEmpty, "Model-owned tabs must not record into browsing history")
        XCTAssertEqual(try library.topSites(limit: 4).first?.url, docsURL)

        // Mount EmbeddedBrowserPane on a fresh blank tab and verify side-pane inline autofill + keyboard selection.
        let blankID = try session.createTab(url: nil)
        session.selectTab(blankID)
        let hosting = NSHostingView(rootView: EmbeddedBrowserPane(session: session, onCloseTab: { _ in }, onClose: {})
            .environment(\.colorScheme, .light))
        hosting.frame = NSRect(x: 0, y: 0, width: 520, height: 560)
        let window = NSWindow(contentRect: hosting.frame, styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = hosting
        window.makeKeyAndOrderFront(nil)
        defer { window.close() }
        await settleLayout(hosting)

        let field = try XCTUnwrap(nativeViews(in: hosting).compactMap { $0 as? NSTextField }
            .first { $0.isEditable && $0.identifier?.rawValue == "browser-address" })
        let fieldFrame = field.convert(field.bounds, to: nil)
        try await clickInWindow(at: NSPoint(x: fieldFrame.midX, y: fieldFrame.midY), window: window, throughApplication: true)
        let editor = try XCTUnwrap(window.firstResponder as? NSTextView)

        // Type "127.0" and verify inline autofill proposes "127.0.0.1:<port>" with the suffix selected.
        editor.insertText("127.0", replacementRange: editor.selectedRange())
        let expectedHostPort = "127.0.0.1:\(try XCTUnwrap(docsURL.port))"
        let fillDeadline = ContinuousClock.now + .seconds(3)
        while editor.string != expectedHostPort, .now < fillDeadline {
            try await Task.sleep(for: .milliseconds(25))
            hosting.layoutSubtreeIfNeeded()
        }
        XCTAssertEqual(editor.string, expectedHostPort, "Address bar should inline-autofill top frecency host:port")
        XCTAssertEqual(editor.selectedRange(), NSRange(location: 5, length: expectedHostPort.utf16.count - 5))

        // Backspace deletes only the selected autofill suffix and stays suppressed rather than fighting the user.
        editor.doCommand(by: #selector(NSResponder.deleteBackward(_:)))
        try await Task.sleep(for: .milliseconds(200))
        hosting.layoutSubtreeIfNeeded()
        XCTAssertEqual(editor.string, "127.0", "Backspace should leave typed prefix without re-autofilling")

        // Arrow down selects the dropdown suggestion and Return navigates the blank tab directly to docsURL.
        editor.doCommand(by: #selector(NSResponder.moveDown(_:)))
        await settleLayout(hosting)
        editor.doCommand(by: #selector(NSResponder.insertNewline(_:)))
        let blankWeb = try XCTUnwrap(session.webView(for: blankID))
        let navigated = await waitForScriptBool(on: blankWeb, script: "document.title === 'Kolmogor Docs'")
        XCTAssertTrue(navigated)
        XCTAssertEqual(blankWeb.url, docsURL)
    }

    @MainActor
    func testBrowserTabRailPinInTitlebarOffscreen() async throws {
        let prefs = isolatedTestPreferences()
        let session = EmbeddedBrowserSession(persistent: false, defaults: prefs)
        defer { session.shutdown() }
        let state = AppState(tasks: [], preferences: prefs, browserSession: session)
        let id = try session.createTab()
        state.isBrowserPresented = true
        state.usesVerticalBrowserTabs = false
        let hosting = NSHostingView(rootView: WebWorkspaceView(state: state))
        let window = NSWindow(contentRect: .init(x: 0, y: 0, width: 1280, height: 720),
                              styleMask: [.titled, .resizable, .fullSizeContentView], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = hosting
        defer { window.close() }
        await settleLayout(hosting)
        let accessory = try XCTUnwrap(window.titlebarAccessoryViewControllers.first { $0.layoutAttribute == .right }?.view)
        func buttons() -> [NSButton] {
            nativeViews(in: accessory).compactMap { $0 as? NSButton }.sorted {
                $0.convert($0.bounds, to: accessory).midX < $1.convert($1.bounds, to: accessory).midX
            }
        }
        XCTAssertEqual(buttons().count, 2)
        let compactWidth = accessory.frame.width
        state.usesVerticalBrowserTabs = true
        await settleLayout(hosting)
        XCTAssertGreaterThan(accessory.frame.width, compactWidth)
        let controls = buttons()
        guard controls.count == 3 else { return XCTFail("Expected expand, rail pin, and globe in the title bar") }
        for pinned in [true, false] {
            controls[1].performClick(nil)
            await settleLayout(hosting)
            try await Task.sleep(for: .milliseconds(220))
            XCTAssertEqual(state.keepsVerticalBrowserTabsExpanded, pinned)
            let row = try XCTUnwrap(nativeViews(in: hosting).compactMap { $0 as? BrowserTabAnchorView }.first { $0.vertical })
            XCTAssertEqual(row.bounds.width, pinned ? BrowserChromeMetrics.tabWidth : BrowserChromeMetrics.verticalTabHeight, accuracy: 2)
            XCTAssertTrue(state.isBrowserPresented)
            XCTAssertFalse(state.workspaceTabs.isBrowserExpanded)
            XCTAssertEqual(session.selectedTabID, id)
        }
        controls[0].performClick(nil)
        await settleLayout(hosting)
        XCTAssertTrue(state.workspaceTabs.isBrowserExpanded)
        XCTAssertEqual(buttons().count, 3)
        controls[2].performClick(nil)
        await settleLayout(hosting)
        XCTAssertFalse(state.isBrowserPresented)
        XCTAssertEqual(buttons().count, 2)
        XCTAssertEqual(accessory.frame.width, compactWidth)
    }

    @MainActor
    func testTitlebarSharesBrowserTabsAndSidebarAcrossPaneChanges() async throws {
        let session = EmbeddedBrowserSession(persistent: false)
        defer { session.shutdown() }
        let task = AgentTask(title: "Review the layout", summary: "", status: .draft, workspace: "/tmp/Fixture", model: "local")
        let state = AppState(tasks: [task], preferences: isolatedTestPreferences(), browserSession: session)
        let hosting = NSHostingView(rootView: WebWorkspaceView(state: state))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1100, height: 740),
                              styleMask: [.titled, .closable, .resizable, .fullSizeContentView],
                              backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = hosting
        defer { window.close() }

        let first = try session.createTab()
        let second = try session.createTab()
        let close = try XCTUnwrap(window.standardWindowButton(.closeButton))
        let frameView = try XCTUnwrap(hosting.superview)
        window.orderBack(nil)
        state.isBrowserPresented = false
        await settleLayout(hosting)
        let toggle = try XCTUnwrap(window.titlebarAccessoryViewControllers.first { $0.layoutAttribute == .right }?.view)
        // Expand sits first in the trailing accessory; the globe is the second button.
        let toggleCenter = toggle.convert(NSPoint(x: toggle.bounds.width * 0.70, y: toggle.bounds.midY), to: nil)
        for expected in [true, false] {
            try await clickInWindow(at: toggleCenter, window: window)
            XCTAssertEqual(state.isBrowserPresented, expected)
        }
        for (width, presented) in [(1100, false), (980, true), (1280, true), (1280, false)] {
            window.setContentSize(NSSize(width: width, height: 740))
            state.isBrowserPresented = presented
            state.appearance = width == 980 ? .dark : .light
            await settleLayout(hosting)
            XCTAssertEqual(window.titlebarAccessoryViewControllers.count, 2)
            let accessory = try XCTUnwrap(window.titlebarAccessoryViewControllers.first { $0.layoutAttribute == .right })
            let frame = accessory.view.convert(accessory.view.bounds, to: nil)
            let trafficLight = close.convert(close.bounds, to: nil)
            XCTAssertEqual(accessory.layoutAttribute, .right)
            XCTAssertEqual(frame.midY, trafficLight.midY, accuracy: 3)
            XCTAssertEqual(frame.maxX, window.frame.width, accuracy: 12)

            let chat = try XCTUnwrap(nativeViews(in: hosting).compactMap { $0 as? WKWebView }
                .first { $0.configuration.urlSchemeHandler(forURLScheme: WebUIResourceLocator.scheme) != nil })
            XCTAssertEqual(chat.convert(chat.bounds, to: nil).maxY, window.frame.height, accuracy: 1)
            let sidebarBehindLights = await waitForScriptBool(on: chat, script: """
                (() => {
                    const sidebar = document.querySelector('.sidebar');
                    const strip = sidebar?.querySelector('.window-drag-strip');
                    const list = sidebar?.querySelector('.task-list');
                    return !!sidebar?.closest('[data-native-sidebar-controls=true]') && !!strip && !!list
                        && !sidebar.querySelector('.window-drag-strip button, .primary-nav')
                        && sidebar.querySelector('#task-search').getBoundingClientRect().top >= strip.getBoundingClientRect().bottom
                        && getComputedStyle(strip).borderBottomWidth === '1px'
                        && strip.getBoundingClientRect().bottom <= list.getBoundingClientRect().top
                        && !sidebar.querySelector('[aria-label="New tab"], [data-tab-kind=browser]')
                        && document.documentElement.dataset.appearance === '\(state.appearance.rawValue)'
                        && sidebar && document.elementFromPoint(120, 12)?.closest('.sidebar') === sidebar
                        && sidebar.getBoundingClientRect().top === 0;
                })()
                """)
            XCTAssertTrue(sidebarBehindLights)
            let leading = try XCTUnwrap(window.titlebarAccessoryViewControllers.first { $0.layoutAttribute == .left }?.view)
            let leadingEnd = leading.convert(leading.bounds, to: nil).maxX
            let expectedHeaderHeight = BrowserChromeMetrics.headerHeight(nativeInset: window.frame.height - window.contentLayoutRect.maxY)
            let titleAligned = await waitForScriptBool(on: chat, script: """
                (() => {
                    const title = document.querySelector('.toolbar-title-block strong');
                    const row = title?.closest('header')?.getBoundingClientRect();
                    const sidebarTab = document.querySelector('.task-row-title');
                    const sidebarRow = sidebarTab?.closest('.task-row')?.getBoundingClientRect();
                    const composer = document.querySelector('.composer-shell textarea');
                    if (!row || !sidebarTab || !sidebarRow || !composer || title.textContent !== 'Review the layout') return false;
                    const text = title.getBoundingClientRect();
                    return text.left >= \(leadingEnd)
                        && Math.abs(row.bottom - 1 - \(expectedHeaderHeight)) <= 1
                        && Math.abs((text.top + text.bottom) / 2 - \(expectedHeaderHeight / 2)) <= 2
                        && getComputedStyle(title).fontSize === '14.5px'
                        && getComputedStyle(sidebarTab).fontSize === '14.5px'
                        && getComputedStyle(composer).fontSize === '14.5px'
                        && Math.abs(sidebarRow.height - \(BrowserChromeMetrics.verticalTabHeight)) <= 0.5;
                })()
                """)
            XCTAssertTrue(titleAligned, "Match the browser tab row height and keep 14.5px workspace text")

            let blankX = try await chat.evaluateJavaScript("document.querySelector('.thread-title').getBoundingClientRect().right + 12")
            let blankTitlebar = chat.convert(NSPoint(x: try XCTUnwrap(blankX as? CGFloat), y: 0), to: nil)
            let blankDragPoint = NSPoint(x: blankTitlebar.x, y: trafficLight.midY)
            let dragTarget = try XCTUnwrap(frameView.hitTest(frameView.convert(blankDragPoint, from: nil)))
            XCTAssertTrue(dragTarget.mouseDownCanMoveWindow)
            XCTAssertFalse(dragTarget === chat || dragTarget.isDescendant(of: chat))

            XCTAssertFalse(nativeViews(in: chat).contains { $0.identifier?.rawValue == "chat-new" },
                           "The titlebar should not duplicate the rail's New agent action")
            let leadingFrame = leading.convert(leading.bounds, to: nil)
            XCTAssertLessThan(leadingFrame.width, 60)
            XCTAssertEqual(leadingFrame.midY, trafficLight.midY, accuracy: 3)
            XCTAssertGreaterThanOrEqual(leadingFrame.minX, trafficLight.maxX)
            let count = state.tasks.count
            _ = try await chat.evaluateJavaScript("document.querySelector('.agent-rail-add').click(); true")
            await settleLayout(hosting)
            XCTAssertEqual(state.tasks.count, count)
            XCTAssertEqual(state.selectedTaskID, state.workspaceTabs.newAgentDraft?.task.id)
            XCTAssertNotEqual(state.selectedTaskID, task.id)
            state.selectTask(task.id)

            if width == 1100 {
                state.isTaskSidebarCollapsed = true
                await settleLayout(hosting)
                let collapsedTitleClears = await waitForScriptBool(on: chat, script: """
                    (() => {
                        const title = document.querySelector('.toolbar-title-block strong');
                        if (!title) return false;
                        return title.getBoundingClientRect().left >= \(leadingFrame.maxX);
                    })()
                    """)
                XCTAssertTrue(collapsedTitleClears, "Collapsed chat title should clear the sidebar toggle")
                state.isTaskSidebarCollapsed = false
                await settleLayout(hosting)
            }

            guard presented else { continue }
            let split = try XCTUnwrap(nativeViews(in: hosting).compactMap { $0 as? NSSplitView }.first)
            let pane = try XCTUnwrap(split.arrangedSubviews.last)
            if width == 1280 {
                split.setPosition(760, ofDividerAt: 0)
                await settleLayout(hosting)
                let movedLeading = leading.convert(leading.bounds, to: nil)
                XCTAssertEqual(movedLeading.minX, leadingFrame.minX, accuracy: 1)
                XCTAssertLessThan(movedLeading.maxX, pane.convert(pane.bounds, to: nil).minX)
            }
            let tabs = try XCTUnwrap(nativeViews(in: pane).compactMap { $0 as? NSScrollView }.first)
            let strip = tabs.convert(tabs.bounds, to: nil)
            XCTAssertEqual(strip.midY, trafficLight.midY, accuracy: 3)
            XCTAssertEqual(strip.minX, pane.convert(pane.bounds, to: nil).minX, accuracy: 10)
            XCTAssertLessThan(strip.maxX, frame.minX)
            let address = try XCTUnwrap(nativeViews(in: pane).compactMap { $0 as? NSTextField }
                .first { $0.placeholderString == "Search or enter a website address" })
            XCTAssertLessThanOrEqual(address.convert(address.bounds, to: nil).maxY, window.contentLayoutRect.maxY)

            if width == 980 {
                // The strip uses saved workspace order (oldest to newest). Hit the actual
                // buttons in the visible portion of this clipped scroll view.
                func clickTab(_ id: UUID, close: Bool = false) async throws {
                    let page = try XCTUnwrap(session.humanTab(id: id)?.workspaceID)
                    let anchor = try XCTUnwrap(nativeViews(in: pane).compactMap { $0 as? BrowserTabAnchorView }
                        .first { $0.tab == .browser(page) })
                    let rect = anchor.convert(anchor.bounds, to: nil)
                    let visible = rect.intersection(strip)
                    let selectX = min(max(rect.minX + 44, visible.minX + 12), rect.maxX - 44)
                    let point = NSPoint(x: close ? rect.maxX - 17 : selectX, y: rect.midY)
                    XCTAssertTrue(strip.contains(point))
                    try await clickInWindow(at: point, window: window)
                }
                try await clickTab(first)
                XCTAssertEqual(session.selectedTabID, first)
                try await clickInWindow(at: NSPoint(x: strip.maxX + 16, y: trafficLight.midY), window: window)
                XCTAssertEqual(session.humanTabs.count, 3)
                XCTAssertFalse([first, second].contains(try XCTUnwrap(session.selectedTabID)))
                try await clickTab(XCTUnwrap(session.selectedTabID), close: true)
                XCTAssertEqual(session.humanTabs.map(\.id), [first, second])

                let site = try InitialRequestHTTPFixture(finalStatus: 200, finalHTML: "<title>Address field fixture</title>")
                let origin = try await site.start()
                defer { site.stop() }
                address.selectText(nil)
                let editor = try XCTUnwrap(address.currentEditor() as? NSTextView)
                editor.insertText(origin.appendingPathComponent("human/final").absoluteString,
                                  replacementRange: NSRange(location: 0, length: (editor.string as NSString).length))
                editor.doCommand(by: #selector(NSResponder.insertNewline(_:)))
                let page = try XCTUnwrap(session.webView(for: try XCTUnwrap(session.selectedTabID)))
                let navigated = await waitForScriptBool(on: page, script: "document.title === 'Address field fixture'")
                XCTAssertTrue(navigated, "Return in the address pill should navigate the selected browser tab")
            }
        }
    }

    @MainActor
    func testAgentAddressKeepsSidebarRowsStillAndOpensGoogle() async throws {
        let prefs = isolatedTestPreferences()
        let session = EmbeddedBrowserSession(profileID: UUID(), defaults: prefs)
        let agent = AgentTask(title: "Keep this agent", summary: "", status: .draft, workspace: "", model: "local")
        let state = AppState(tasks: [agent], preferences: prefs, browserSession: session, workspaceLayout: .mixedTabs)
        state.browserAddressPlacement = .sidebar
        state.selectTask(agent.id)
        let host = NSHostingView(rootView: WebWorkspaceView(state: state))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1000, height: 700), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.orderBack(nil)
        defer { window.close(); session.shutdown() }
        await settleLayout(host)
        let sidebar = try XCTUnwrap(nativeViews(in: host).compactMap { $0 as? WKWebView }.first {
            $0.configuration.urlSchemeHandler(forURLScheme: WebUIResourceLocator.scheme) != nil
        })
        let button = "document.querySelector('button.sidebar-address')"
        let geometry = "Array.from(document.querySelectorAll('.sidebar-address,.sidebar-search-row,.new-task-button,.task-list'), el => el.getBoundingClientRect().top)"
        for compact in [false, true] {
            state.isTaskSidebarCollapsed = compact
            state.selectTask(agent.id)
            let ready = await waitForScriptBool(on: sidebar, script: """
                \(button)?.ariaLabel === 'Open Google in a new tab' && \(button).textContent.trim() === ''
                && Boolean(document.querySelector('.sidebar-search-icon')) === \(compact)
                """)
            XCTAssertTrue(ready)
            let before = try await sidebar.evaluateJavaScript(geometry)
            let tabCount = session.workspaceBrowserTabs.count
            _ = try await sidebar.evaluateJavaScript("\(button).click(); true")
            let opened = await waitForScriptBool(on: sidebar, script: "\(button)?.ariaLabel === 'Website address'")
            XCTAssertTrue(opened)
            let after = try await sidebar.evaluateJavaScript(geometry)
            XCTAssertEqual(try XCTUnwrap(before as? [Double]), try XCTUnwrap(after as? [Double]))
            XCTAssertEqual(session.workspaceBrowserTabs.count, tabCount + 1)
            XCTAssertTrue(state.openWorkspaceTabs.contains(.agent(agent.id)))
            XCTAssertEqual(session.restorablePages.first { $0.id == state.primaryBrowserID }?.url?.host, "www.google.com")
        }
    }

    @MainActor
    func testAddressPlacementSwitchesInSettingsAndTitleBarEditsInPlace() async throws {
        let site = try InitialRequestHTTPFixture(finalStatus: 200, finalHTML: "<title>Address placement</title>")
        let origin = try await site.start()
        let url = origin.appendingPathComponent("human/final")
        let destination = origin.appendingPathComponent("model/final")
        defer { site.stop() }
        let prefs = isolatedTestPreferences()
        let session = EmbeddedBrowserSession(persistent: false, defaults: prefs)
        defer { session.shutdown() }
        let id = try session.createTab(url: url)
        let page = try XCTUnwrap(session.webView(for: id))
        let state = AppState(tasks: [], preferences: prefs, browserSession: session, workspaceLayout: .mixedTabs)
        let tab = WorkspaceTabID.browser(try XCTUnwrap(session.humanTab(id: id)?.workspaceID))
        state.selectWorkspaceTab(tab)
        let host = NSHostingView(rootView: WebWorkspaceView(state: state))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1100, height: 730),
                              styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
                              backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.makeKeyAndOrderFront(nil)
        defer { window.close() }
        await settleLayout(host)
        let shell = try XCTUnwrap(nativeViews(in: host).compactMap { $0 as? WKWebView }.first {
            $0.configuration.urlSchemeHandler(forURLScheme: WebUIResourceLocator.scheme) != nil
        })
        let ready = await waitForScriptBool(on: page, script: "document.title === 'Address placement'")
        XCTAssertTrue(ready)
        XCTAssertEqual(state.browserAddressPlacement, .titleBar)
        let light = try XCTUnwrap(window.standardWindowButton(.closeButton))
        // Hit the centers of the three 22-point toolbar buttons (2-point gaps, 8-point leading inset).
        let lights = try trafficLightFrames(in: window)
        func historyPoint(_ index: Int) -> NSPoint {
            let leading = lights.green.maxX + lights.red.minX
            return NSPoint(x: leading + 19 + CGFloat(index) * 24, y: light.convert(light.bounds, to: nil).midY)
        }
        for (width, collapsed) in [(1100, false), (850, true)] {
            window.setContentSize(.init(width: width, height: 730))
            state.isTaskSidebarCollapsed = collapsed
            await settleLayout(host)
            let lightY = light.convert(light.bounds, to: nil).midY
            let pageFrame = page.convert(page.bounds, to: nil)
            XCTAssertEqual(pageFrame.maxY, window.contentLayoutRect.maxY, accuracy: 3)
            try await clickInWindow(at: .init(x: pageFrame.midX, y: lightY), window: window, throughApplication: true)
            let editor = try await commandEditor("browser-address", in: host, window: window)
            let field = try XCTUnwrap(editor.delegate as? NSTextField)
            let frame = field.convert(field.bounds, to: nil)
            XCTAssertEqual(frame.midY, lightY, accuracy: 3)
            XCTAssertGreaterThan(frame.minX, historyPoint(2).x)
            XCTAssertLessThanOrEqual(frame.maxX, pageFrame.maxX)
            XCTAssertEqual(editor.selectedRange(), NSRange(location: 0, length: url.absoluteString.utf16.count))
            editor.doCommand(by: #selector(NSResponder.cancelOperation(_:)))
            await settleLayout(host)
        }
        BrowserAddressPalette.request(in: window)
        let editor = try await commandEditor("browser-address", in: host, window: window)
        editor.insertText(destination.absoluteString, replacementRange: editor.selectedRange())
        editor.doCommand(by: #selector(NSResponder.insertNewline(_:)))
        let navigated = await waitForScriptBool(on: page, script: "location.pathname === '/model/final' && document.title === 'Address placement'")
        XCTAssertTrue(navigated)
        // Another window can own the global session selection while this window shows its own page.
        let otherWindow = state.workspaceWindows.createTemporary()
        let otherPageID = state.workspaceWindows.withWindow(otherWindow) { state.newWorkspaceBrowserTab(url: url) }
        XCTAssertNotNil(otherPageID)
        XCTAssertNotEqual(session.selectedTabID, id)
        XCTAssertEqual(state.selectedWorkspaceTab, tab)
        try await clickInWindow(at: historyPoint(0), window: window, throughApplication: true)
        let wentBack = await waitForScriptBool(on: page, script: "location.pathname === '/human/final'")
        XCTAssertTrue(wentBack)
        try await clickInWindow(at: historyPoint(1), window: window, throughApplication: true)
        let wentForward = await waitForScriptBool(on: page, script: "location.pathname === '/model/final' && document.title === 'Address placement'")
        XCTAssertTrue(wentForward)
        _ = try await page.evaluateJavaScript("window.beforeReload = true")
        try await clickInWindow(at: historyPoint(2), window: window, throughApplication: true)
        let reloaded = await waitForScriptBool(on: page, script: "location.pathname === '/model/final' && document.title === 'Address placement' && !window.beforeReload")
        XCTAssertTrue(reloaded)
        func choose(_ value: String) async throws {
            state.presentSettings()
            let picker = "document.querySelector('select[aria-label=\"Address bar location\"]')"
            let shown = await waitForScriptBool(on: shell, script: "!!\(picker)")
            XCTAssertTrue(shown)
            _ = try await shell.evaluateJavaScript("\(picker).value = '\(value)'; \(picker).dispatchEvent(new Event('change', { bubbles: true })); true")
            let changed = await waitForScriptBool(on: shell, script: "\(picker).value === '\(value)'")
            XCTAssertTrue(changed)
            for _ in 0..<100 where state.browserAddressPlacement.rawValue != value { try await Task.sleep(for: .milliseconds(10)) }
            XCTAssertEqual(state.browserAddressPlacement.rawValue, value)
            _ = try await shell.evaluateJavaScript("document.querySelector('[aria-label=\"Close settings\"]').click(); true")
            await settleLayout(host)
        }
        try await choose("sidebar")
        let restored = AppState(tasks: [], preferences: prefs, browserSession: EmbeddedBrowserSession(persistent: false), workspaceLayout: .mixedTabs)
        XCTAssertEqual(restored.browserAddressPlacement, .sidebar)
        restored.browserSession.shutdown()
        let inSidebar = await waitForScriptBool(on: shell, script: "!!document.querySelector('button.sidebar-address')")
        XCTAssertTrue(inSidebar)
        XCTAssertEqual(page.convert(page.bounds, to: nil).maxY, window.frame.height, accuracy: 1)
        try await choose("titleBar")
        let removed = await waitForScriptBool(on: shell, script: "!document.querySelector('button.sidebar-address')")
        XCTAssertTrue(removed)
        XCTAssertEqual(state.selectedWorkspaceTab, tab)
        XCTAssertTrue(session.webView(for: id) === page)
    }

    @MainActor
    func testSidebarAddressOpensCenteredSelectsReplacesAndNavigates() async throws {
        let site = try InitialRequestHTTPFixture(finalStatus: 200, finalHTML: "<!doctype html><title>Address selection</title><button>Top control</button>")
        let url = try await site.start().appendingPathComponent("human/final")
        defer { site.stop() }
        let session = EmbeddedBrowserSession(persistent: false, defaults: isolatedTestPreferences())
        let tab = try session.createTab(url: url)
        let page = try XCTUnwrap(session.webView(for: tab))
        let state = AppState(tasks: [], preferences: isolatedTestPreferences(), browserSession: session, workspaceLayout: .mixedTabs)
        state.browserAddressPlacement = .sidebar
        state.selectWorkspaceTab(.browser(try XCTUnwrap(session.humanTab(id: tab)?.workspaceID)))
        let host = NSHostingView(rootView: WebWorkspaceView(state: state))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1100, height: 740),
                              styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.makeKeyAndOrderFront(nil)
        defer { window.close(); session.shutdown() }
        let loaded = await waitForScriptBool(on: page, script: "document.title === 'Address selection'")
        XCTAssertTrue(loaded)
        window.makeFirstResponder(page)
        await settleLayout(host)
        let sidebar = try XCTUnwrap(nativeViews(in: host).compactMap { $0 as? WKWebView }
            .first { $0.configuration.urlSchemeHandler(forURLScheme: WebUIResourceLocator.scheme) != nil })
        let toggle = "document.querySelector('#task-sidebar-toggle')"
        var expandedToggle: [Double]?
        let pill = "document.querySelector('button.sidebar-address')"
        func openAddress() async throws -> NSTextView {
            _ = try await sidebar.evaluateJavaScript("\(pill).click(); true")
            await settleLayout(host)
            let field = try XCTUnwrap(nativeViews(in: host).compactMap { $0 as? NSTextField }
                .first { $0.identifier?.rawValue == "browser-address" })
            XCTAssertEqual(field.convert(field.bounds, to: nil).midX, window.frame.width / 2, accuracy: 24)
            XCTAssertEqual(field.convert(field.bounds, to: nil).midY, window.frame.height * 2 / 3, accuracy: 2)
            return try XCTUnwrap(field.currentEditor() as? NSTextView)
        }
        func selectedURL(_ editor: NSTextView, _ expected: URL, line: UInt = #line) {
            XCTAssertEqual(editor.string, expected.absoluteString, line: line)
            XCTAssertEqual(editor.selectedRange(), NSRange(location: 0, length: expected.absoluteString.utf16.count), line: line)
        }
        for (width, height, collapsed) in [(1100, 740, false), (980, 640, true), (1280, 820, false)] {
            window.setContentSize(NSSize(width: width, height: height))
            if state.isTaskSidebarCollapsed != collapsed {
                _ = try await sidebar.evaluateJavaScript("\(toggle).click(); true")
            }
            await settleLayout(host)
            let expectedWidth = collapsed ? 44 : 230
            let inSidebar = await waitForScriptBool(on: sidebar, script: """
                (() => {
                    const field = \(pill), filter = document.querySelector('.sidebar-search-row');
                    if (!field || !filter || !field.closest('.sidebar')) return false;
                    const rect = field.getBoundingClientRect();
                    return innerWidth === \(expectedWidth) && rect.top >= document.querySelector('.window-drag-strip').getBoundingClientRect().bottom - 1
                        && rect.bottom <= filter.getBoundingClientRect().top && rect.right <= innerWidth;
                })()
                """)
            XCTAssertTrue(inSidebar)
            XCTAssertEqual(state.isTaskSidebarCollapsed, collapsed)
            XCTAssertTrue(window.titlebarAccessoryViewControllers.allSatisfy(\.isHidden))
            let navigationLayout = await waitForScriptBool(on: sidebar, script: """
                (() => {
                    const strip = document.querySelector('.window-drag-strip');
                    const row = document.querySelector('.sidebar-controls-row');
                    const button = \(toggle), nav = row?.querySelector('.sidebar-browser-navigation');
                    if (!row || button?.parentElement !== row || strip.querySelector('button')) return false;
                    const r = row.getBoundingClientRect(), t = button.getBoundingClientRect();
                    if (r.top < strip.getBoundingClientRect().bottom || r.bottom > \(pill).getBoundingClientRect().top
                        || t.left !== r.left || Math.abs(t.left + t.width / 2 - 22) > 0.5) return false;
                    if (\(collapsed)) return !nav && row.querySelectorAll('button').length === 1;
                    if (innerWidth - r.right > 8) return false;
                    if (!nav) return false;
                    const n = nav.getBoundingClientRect();
                    return n.left > t.right && n.right === r.right && Math.abs((n.top+n.bottom-t.top-t.bottom)/2) <= 1
                        && Array.from(nav.querySelectorAll('button'), b => b.ariaLabel).join(',') === 'Back,Forward,Reload';
                })()
                """)
            XCTAssertTrue(navigationLayout)
            let position = try await sidebar.evaluateJavaScript("(() => {const r = \(toggle).getBoundingClientRect(); return [r.x, r.y]})()")
            let origin = try XCTUnwrap(position as? [Double])
            if let expandedToggle { XCTAssertEqual(origin, expandedToggle) }
            else { expandedToggle = origin }
            let pageFrame = page.convert(page.bounds, to: nil)
            XCTAssertEqual(pageFrame.maxY, window.frame.height, accuracy: 1)
            XCTAssertEqual(pageFrame.minY, 0, accuracy: 1)
            let point = NSPoint(x: pageFrame.minX + 25, y: pageFrame.maxY - 15)
            let root = try XCTUnwrap(host.superview)
            let hit = root.hitTest(root.convert(point, from: nil))
            XCTAssertTrue(hit === page || hit?.isDescendant(of: page) == true)
            let pageFillsWindow = await waitForScriptBool(on: page, script: """
                Math.abs(innerHeight - \(pageFrame.height)) <= 1 && document.elementFromPoint(25, 15)?.tagName === 'BUTTON'
                """)
            XCTAssertTrue(pageFillsWindow, "The reclaimed header is part of the interactive website viewport")
            let editor = try await openAddress()
            selectedURL(editor, url)
            editor.doCommand(by: #selector(NSResponder.cancelOperation(_:)))
            await settleLayout(host)
            XCTAssertEqual(page.url, url)
        }
        let editor = try await openAddress()
        editor.moveRight(nil)
        XCTAssertEqual(editor.selectedRange().length, 0)
        BrowserAddressPalette.request(in: window) // The window-level ⌘L action.
        await settleLayout(host)
        selectedURL(editor, url)
        let key = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
            timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil,
            characters: "z", charactersIgnoringModifiers: "z", isARepeat: false, keyCode: 6))
        window.sendEvent(key)
        XCTAssertEqual(editor.string, "z")
        let destination = url.appendingPathComponent("next")
        editor.insertText(destination.absoluteString, replacementRange: NSRange(location: 0, length: 1))
        editor.doCommand(by: #selector(NSResponder.insertNewline(_:)))
        let navigated = await waitForScriptBool(on: page, script: "location.pathname.endsWith('/next')")
        XCTAssertTrue(navigated)

        let command = try await openAddress()
        command.insertText("back", replacementRange: command.selectedRange())
        await settleLayout(host)
        let field = try XCTUnwrap(nativeViews(in: host).compactMap { $0 as? NSTextField }
            .first { $0.identifier?.rawValue == "browser-address" })
        XCTAssertEqual(field.convert(field.bounds, to: nil).midY, window.frame.height * 2 / 3, accuracy: 2)
        command.doCommand(by: #selector(NSResponder.moveDown(_:)))
        await settleLayout(host)
        command.doCommand(by: #selector(NSResponder.insertNewline(_:)))
        let returned = await waitForScriptBool(on: page, script: "location.pathname.endsWith('/human/final')")
        XCTAssertTrue(returned, "Down and Return should execute the matching Back command")

        func clickNavigation(_ label: String) async throws {
            let control = "document.querySelector('.sidebar-browser-navigation button[aria-label=\"\(label)\"]:enabled')"
            let enabled = await waitForScriptBool(on: sidebar, script: "!!\(control)")
            XCTAssertTrue(enabled)
            _ = try await sidebar.evaluateJavaScript("\(control).click(); true")
        }
        try await clickNavigation("Forward")
        let wentForward = await waitForScriptBool(on: page, script: "location.pathname.endsWith('/next')")
        XCTAssertTrue(wentForward)
        try await clickNavigation("Back")
        let wentBack = await waitForScriptBool(on: page, script: "document.title === 'Address selection'")
        XCTAssertTrue(wentBack)
        _ = try await page.evaluateJavaScript("window.beforeReload = true")
        try await clickNavigation("Reload")
        let reloaded = await waitForScriptBool(on: page, script: "document.title === 'Address selection' && !window.beforeReload")
        XCTAssertTrue(reloaded)

        let other = try session.createTab(url: url.appendingPathComponent("alternate"))
        let otherPage = try XCTUnwrap(session.webView(for: other))
        let otherLoaded = await waitForScriptBool(on: otherPage, script: "location.pathname.endsWith('/alternate')")
        XCTAssertTrue(otherLoaded)
        let original = try XCTUnwrap(session.humanTab(id: tab))
        state.selectWorkspaceTab(.browser(original.workspaceID))
        await settleLayout(host)
        let switcher = try await openAddress()
        switcher.insertText("alternate", replacementRange: switcher.selectedRange())
        await settleLayout(host)
        switcher.doCommand(by: #selector(NSResponder.moveDown(_:)))
        await settleLayout(host)
        switcher.doCommand(by: #selector(NSResponder.insertNewline(_:)))
        XCTAssertEqual(session.selectedTabID, other)
        state.selectWorkspaceTab(.browser(original.workspaceID))
        await settleLayout(host)

        let search = try await openAddress()
        search.insertText("cedar rail times", replacementRange: search.selectedRange())
        search.doCommand(by: #selector(NSResponder.insertNewline(_:)))
        for _ in 0..<100 where page.url?.host != "www.google.com" { try await Task.sleep(for: .milliseconds(20)) }
        let request = try XCTUnwrap(page.url.flatMap { URLComponents(url: $0, resolvingAgainstBaseURL: false) })
        XCTAssertEqual(session.selectedTabID, tab)
        XCTAssertEqual(request.host, "www.google.com")
        XCTAssertEqual(request.queryItems?.first { $0.name == "q" }?.value, "cedar rail times")
    }

    @MainActor
    func testWorkspacePNGReaderRejectsLinksAndNonPNGContent() async throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? fm.removeItem(at: root) }
        let sub = root.appendingPathComponent("art")
        try fm.createDirectory(at: sub, withIntermediateDirectories: true)
        let png = sub.appendingPathComponent("fixture.png")
        try XCTUnwrap(Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR4nGNgYPj/HwADAgH/5ncLrgAAAABJRU5ErkJggg==")).write(to: png)
        try fm.createSymbolicLink(at: root.appendingPathComponent("link.png"), withDestinationURL: png)
        try fm.createSymbolicLink(at: root.appendingPathComponent("alias"), withDestinationURL: sub)
        try Data("<svg/>".utf8).write(to: root.appendingPathComponent("fake.png"))
        let valid = await WorkspacePNGReader.shared.read(directory: root.path, path: "./art/fixture.png")
        XCTAssertNotNil(valid)
        for path in ["link.png", "alias/fixture.png", "art/../art/fixture.png", png.path, "fake.png", ".hidden.png", "missing.png"] {
            let result = await WorkspacePNGReader.shared.read(directory: root.path, path: path)
            XCTAssertNil(result, path)
        }
    }

    @MainActor
    func testWorkspacePNGReplyDecodesInChat() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("daywake-sleep-concept.png")
        let expected: Int
        if let fixture = ProcessInfo.processInfo.environment["KOLMOGOR_TEST_CHAT_PNG"] {
            try FileManager.default.copyItem(atPath: fixture, toPath: file.path)
            expected = 800
        } else {
            try XCTUnwrap(Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR4nGNgYPj/HwADAgH/5ncLrgAAAABJRU5ErkJggg==")).write(to: file)
            expected = 1
        }
        let reply = "![Daywake Sleep redesign](daywake-sleep-concept.png)"
        let task = AgentTask(title: "Daywake", summary: "", status: .completed, workspace: dir.path, model: "fixture",
                             entries: [.init(kind: .assistant, title: "Assistant", body: reply)])
        let prefs = isolatedTestPreferences()
        let session = EmbeddedBrowserSession(persistent: false, defaults: prefs)
        defer { session.shutdown() }
        let state = AppState(tasks: [task], preferences: prefs, browserSession: session)
        state.selectTask(task.id)
        let host = NSHostingView(rootView: WebWorkspaceView(state: state))
        let window = NSWindow(contentRect: .init(x: 0, y: 0, width: 960, height: 700), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        defer { window.close() }
        await settleLayout(host)
        let web = try XCTUnwrap(nativeViews(in: host).compactMap { $0 as? WKWebView }.first {
            $0.configuration.urlSchemeHandler(forURLScheme: WebUIResourceLocator.scheme) != nil
        })
        let shown = await waitForScriptBool(on: web, script: "document.querySelector('.assistant-copy img[alt=\"Daywake Sleep redesign\"]')?.naturalWidth === \(expected)")
        let actual = try await web.evaluateJavaScript("document.querySelector('.assistant-copy')?.textContent || ''")
        XCTAssertTrue(shown, "Expected decoded PNG; transcript text: \(actual)")
        XCTAssertFalse(window.isVisible)
    }

    @MainActor
    func testWorkspaceImageReaderAndWebViewRenderJPEGAndArtifactDirectoryImages() async throws {
        let fm = FileManager.default
        let workspace = fm.temporaryDirectory.appendingPathComponent("My Workspace \(UUID().uuidString)")
        let artSubdir = workspace.appendingPathComponent("renders")
        let outside = fm.temporaryDirectory.appendingPathComponent("Outside-\(UUID().uuidString)")
        let testSessionID = UUID().uuidString.lowercased()
        let brainDir = fm.homeDirectoryForCurrentUser
            .appendingPathComponent(".gemini/antigravity-cli/brain/\(testSessionID)", isDirectory: true)
        try fm.createDirectory(at: artSubdir, withIntermediateDirectories: true)
        try fm.createDirectory(at: outside, withIntermediateDirectories: true)
        try fm.createDirectory(at: brainDir, withIntermediateDirectories: true)
        defer {
            try? fm.removeItem(at: workspace)
            try? fm.removeItem(at: outside)
            try? fm.removeItem(at: brainDir)
        }

        // Synthesize a valid 16x12 JPEG via ImageIO.
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let ctx = try XCTUnwrap(CGContext(
            data: nil, width: 16, height: 12, bitsPerComponent: 8, bytesPerRow: 16 * 4,
            space: colorSpace, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        ctx.setFillColor(red: 0.2, green: 0.5, blue: 0.9, alpha: 1.0)
        ctx.fill(CGRect(x: 0, y: 0, width: 16, height: 12))
        let cgImage = try XCTUnwrap(ctx.makeImage())
        let jpegOut = NSMutableData()
        let dest = try XCTUnwrap(CGImageDestinationCreateWithData(jpegOut, "public.jpeg" as CFString, 1, nil))
        CGImageDestinationAddImage(dest, cgImage, nil)
        XCTAssertTrue(CGImageDestinationFinalize(dest))
        let jpegBytes = jpegOut as Data

        let workspaceJPEG = artSubdir.appendingPathComponent("ui preview.jpg")
        let artifactJPEG = brainDir.appendingPathComponent("daywake_ios_ui_proposal.jpg")
        let outsideJPEG = outside.appendingPathComponent("secret.jpg")
        let fakeJPEG = artSubdir.appendingPathComponent("fake.jpg")
        try jpegBytes.write(to: workspaceJPEG)
        try jpegBytes.write(to: artifactJPEG)
        try jpegBytes.write(to: outsideJPEG)
        try Data("<svg/>".utf8).write(to: fakeJPEG)
        try fm.createSymbolicLink(at: artSubdir.appendingPathComponent("link.jpg"), withDestinationURL: outsideJPEG)

        // 1. Reader unit checks (relative, absolute, file:// with %20, artifact dir, and security blocks).
        XCTAssertTrue(WorkspacePNGReader.isTrustedArtifactDirectory(brainDir.path))
        XCTAssertFalse(WorkspacePNGReader.isTrustedArtifactDirectory(workspace.path))
        XCTAssertFalse(WorkspacePNGReader.isTrustedArtifactDirectory(brainDir.deletingLastPathComponent().path))
        XCTAssertFalse(WorkspacePNGReader.isTrustedArtifactDirectory(brainDir.path + "/../other"))

        let roots = [workspace.path, brainDir.path]
        let rel = await WorkspacePNGReader.shared.readPreview(roots: roots, path: "./renders/ui preview.jpg")
        XCTAssertEqual(rel?.mimeType, "image/jpeg")
        let absWS = await WorkspacePNGReader.shared.readPreview(roots: roots, path: workspaceJPEG.path)
        XCTAssertEqual(absWS?.mimeType, "image/jpeg")
        let fileURLPath = workspaceJPEG.absoluteString // file:///.../My%20Workspace/renders/ui%20preview.jpg
        let fromFileURL = await WorkspacePNGReader.shared.readPreview(roots: roots, path: fileURLPath)
        XCTAssertEqual(fromFileURL?.mimeType, "image/jpeg")
        let fromArtifact = await WorkspacePNGReader.shared.readPreview(roots: roots, path: artifactJPEG.path)
        XCTAssertEqual(fromArtifact?.mimeType, "image/jpeg")

        for blocked in [
            outsideJPEG.path,
            outsideJPEG.absoluteString,
            fakeJPEG.path,
            artSubdir.appendingPathComponent("link.jpg").path,
            workspace.path + "/../" + outside.lastPathComponent + "/secret.jpg",
            "file://evil.com" + workspaceJPEG.path,
            "https://example.com/pixel.jpg",
        ] {
            let result = await WorkspacePNGReader.shared.readPreview(roots: roots, path: blocked)
            XCTAssertNil(result, "Must reject \(blocked)")
        }

        // 2. End-to-end WKWebView rendering of an Antigravity artifact JPEG referenced by absolute path.
        let reply = "Proposal ready:\n\n![Daywake iOS UI Proposal](\(artifactJPEG.path))"
        var task = AgentTask(title: "Daywake", summary: "", status: .completed, workspace: workspace.path, model: "cli/antigravity/model/gemini-4-neon",
                             entries: [.init(kind: .assistant, title: "Assistant", body: reply)])
        task.artifactDirectory = brainDir.path
        let prefs = isolatedTestPreferences()
        let session = EmbeddedBrowserSession(persistent: false, defaults: prefs)
        defer { session.shutdown() }
        let state = AppState(tasks: [task], preferences: prefs, browserSession: session)
        state.selectTask(task.id)
        let host = NSHostingView(rootView: WebWorkspaceView(state: state))
        let window = NSWindow(contentRect: .init(x: 0, y: 0, width: 960, height: 700), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        defer { window.close() }
        await settleLayout(host)
        let web = try XCTUnwrap(nativeViews(in: host).compactMap { $0 as? WKWebView }.first {
            $0.configuration.urlSchemeHandler(forURLScheme: WebUIResourceLocator.scheme) != nil
        })
        let decoded = await waitForScriptBool(
            on: web,
            script: "document.querySelector('.assistant-copy img[alt=\"Daywake iOS UI Proposal\"]')?.naturalWidth === 16"
        )
        let fallbackText = try await web.evaluateJavaScript("document.querySelector('.assistant-copy')?.textContent || ''")
        XCTAssertTrue(decoded, "Expected decoded 16x12 JPEG from Antigravity artifact dir; transcript text: \(String(describing: fallbackText))")
    }

    @MainActor
    func testChatTranscriptSupportsNativeTextSelection() async throws {
        let prefs = isolatedTestPreferences()
        let session = EmbeddedBrowserSession(persistent: false, defaults: prefs)
        defer { session.shutdown() }
        let task = AgentTask(title: "Selection check", summary: "", status: .running, workspace: "", model: "fixture",
                             entries: [.init(kind: .user, title: "You", body: "User blue violet sample")])
        let state = AppState(tasks: [task], preferences: prefs, browserSession: session, workspaceLayout: .mixedTabs)
        let replyID = UUID().uuidString
        state.apply(.assistantMessageDelta(taskID: task.id, itemID: replyID, delta: "Reply blue violet sample"))
        let host = NSHostingView(rootView: WebWorkspaceView(state: state))
        let window = NSWindow(contentRect: .init(x: 200, y: 200, width: 1040, height: 700),
                              styleMask: [.titled, .closable, .resizable, .fullSizeContentView],
                              backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.orderBack(nil)
        defer { window.close() }
        state.selectTask(task.id)
        await settleLayout(host)
        let web = try XCTUnwrap(nativeViews(in: host).compactMap { $0 as? WKWebView }.first {
            $0.configuration.urlSchemeHandler(forURLScheme: WebUIResourceLocator.scheme) != nil
        })
        let ready = await waitForScriptBool(on: web, script: "!!document.querySelector('.assistant-copy p')")
        XCTAssertTrue(ready)
        func mouse(_ type: NSEvent.EventType, at point: NSPoint, count: Int = 1) throws {
            let event = try XCTUnwrap(NSEvent.mouseEvent(with: type, location: point, modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                context: nil, eventNumber: 0, clickCount: count, pressure: type == .leftMouseUp ? 0 : 1))
            // Target this chat's WebKit responder. XCTest can run without a foreground app or a key window.
            switch type {
            case .leftMouseDown: web.mouseDown(with: event)
            case .leftMouseDragged: web.mouseDragged(with: event)
            case .leftMouseUp: web.mouseUp(with: event)
            default: XCTFail("Unexpected mouse event")
            }
        }
        for selector in [".assistant-copy p", ".user-bubble"] {
            let positions = try await web.callAsyncJavaScript("""
                const block = document.querySelector(selector);
                const walker = document.createTreeWalker(block, NodeFilter.SHOW_TEXT);
                let node; while ((node = walker.nextNode()) && !node.data.includes('blue violet')) {}
                const start = node.data.indexOf('blue violet');
                const rect = (from, to) => {
                    const range = document.createRange();
                    range.setStart(node, start + from); range.setEnd(node, start + to);
                    return range.getBoundingClientRect();
                };
                const phrase = rect(0, 11), word = rect(5, 11);
                return [phrase.left + 0.25, phrase.right - 0.25, word.x + word.width / 2, phrase.y + phrase.height / 2];
                """, arguments: ["selector": selector], in: nil, contentWorld: .page)
            let coords = try XCTUnwrap(positions as? [CGFloat])
            let frame = web.convert(web.bounds, to: nil)
            func point(_ x: CGFloat) -> NSPoint { NSPoint(x: frame.minX + x, y: frame.maxY - coords[3]) }
            func check(_ expected: String) async {
                let selected = await waitForScriptBool(on: web, script: """
                    (() => {
                        const source = document.querySelector('\(selector)'), selection = getSelection();
                        return source.contains(selection.anchorNode) && source.contains(selection.focusNode)
                            && String(selection) === '\(expected)';
                    })()
                    """)
                XCTAssertTrue(selected, "Expected to select '\(expected)' in \(selector)")
            }
            try mouse(.leftMouseDown, at: point(coords[2]))
            try mouse(.leftMouseUp, at: point(coords[2]))
            try mouse(.leftMouseDown, at: point(coords[2]), count: 2)
            try mouse(.leftMouseUp, at: point(coords[2]), count: 2)
            await check("violet")
            try mouse(.leftMouseDown, at: point(coords[1]))
            try mouse(.leftMouseDragged, at: point(coords[1] - 7))
            try mouse(.leftMouseDragged, at: point(coords[0]))
            try mouse(.leftMouseUp, at: point(coords[0]))
            await check("blue violet")
            if selector == ".assistant-copy p" {
                state.apply(.assistantMessageDelta(taskID: task.id, itemID: replyID, delta: " with more words."))
                let appended = await waitForScriptBool(on: web, script: "document.querySelector('.assistant-copy p').textContent.endsWith('more words.')")
                XCTAssertTrue(appended)
                await check("blue violet")
                let backward = try await web.evaluateJavaScript("getSelection().anchorOffset > getSelection().focusOffset")
                XCTAssertEqual(backward as? Bool, true)
                state.apply(.timelineEntryAppended(taskID: task.id, entry: .init(id: replyID, kind: .assistant, title: "Assistant",
                    body: "A replacement with different words.")))
                let replaced = await waitForScriptBool(on: web, script: """
                    document.querySelector('.assistant-copy p').textContent === 'A replacement with different words.' && getSelection().isCollapsed
                    """)
                XCTAssertTrue(replaced, "A revised answer must not select unrelated text")
            }
        }
    }

    @MainActor
    func testDoubleClickAgentTitleAndTabSelectAllForInlineRename() async throws {
        let task = AgentTask(title: "Rename fixture", summary: "", status: .completed, workspace: "/tmp", model: "local")
        let other = AgentTask(title: "Second agent", summary: "", status: .completed, workspace: "/tmp", model: "local")
        let state = AppState(tasks: [task, other], preferences: isolatedTestPreferences(), browserSession: EmbeddedBrowserSession(persistent: false))
        state.selectTask(task.id)
        state.isTaskSidebarCollapsed = false
        let host = NSHostingView(rootView: WebWorkspaceView(state: state))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1100, height: 700),
                              styleMask: [.titled, .closable, .resizable, .fullSizeContentView], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        defer { window.close(); state.browserSession.shutdown() }
        _ = try state.renameAgent(id: task.id, name: "Original name", instructions: "Keep these instructions")
        await settleLayout(host)
        let web = try XCTUnwrap(nativeViews(in: host).compactMap { $0 as? WKWebView }.first {
            $0.configuration.urlSchemeHandler(forURLScheme: WebUIResourceLocator.scheme) != nil
        })
        func require(_ condition: String, line: UInt = #line) async throws {
            let ok = await waitForScriptBool(on: web, script: condition)
            XCTAssertTrue(ok, condition, line: line)
            if !ok { throw CocoaError(.coderInvalidValue) }
        }
        let title = "document.querySelector('.thread-title')"
        let row = "document.querySelector('[data-drag-id=\"\(task.id)\"] .task-row')"
        let rowName = "\(row)?.querySelector('.task-row-title')?.textContent"
        try await require("\(title)?.textContent.trim() === 'Original name' && !!\(row)")
        let center = try await web.evaluateJavaScript("(() => { const r = \(title).getBoundingClientRect(); return [r.x+r.width/2,r.y+r.height/2] })()")
        let xy = try XCTUnwrap(center as? [CGFloat])
        let local = NSPoint(x: xy[0], y: web.isFlipped ? xy[1] : web.bounds.maxY - xy[1])
        let frame = try XCTUnwrap(host.superview)
        // NSView.hitTest accepts a point in the receiver's superview coordinates.
        let hit = try XCTUnwrap(frame.hitTest(frame.convert(local, from: web)))
        XCTAssertTrue(hit === web || hit.isDescendant(of: web), "A physical title click must reach WebKit, not window dragging.")
        let blank = try XCTUnwrap(frame.hitTest(frame.convert(NSPoint(x: local.x + 120, y: local.y), from: web)))
        XCTAssertFalse(blank === web || blank.isDescendant(of: web))
        XCTAssertTrue(blank.mouseDownCanMoveWindow)
        func gesture(_ target: String, double: Bool) async throws {
            _ = try await web.evaluateJavaScript("\(target).dispatchEvent(new MouseEvent('click',{bubbles:true,detail:1})); true")
            if double {
                _ = try await web.evaluateJavaScript("\(target).dispatchEvent(new MouseEvent('click',{bubbles:true,detail:2})); \(target).dispatchEvent(new MouseEvent('dblclick',{bubbles:true,detail:2})); true")
            }
        }
        let field = "document.activeElement"
        func replace(_ old: String, with new: String, key: String) async throws {
            try await require("\(field).matches('.inline-agent-name') && \(field).value === '\(old)' && \(field).selectionStart === 0 && \(field).selectionEnd === \(field).value.length")
            _ = try await web.evaluateJavaScript("\(field).setRangeText('\(new)', \(field).selectionStart, \(field).selectionEnd, 'end'); \(field).dispatchEvent(new Event('input',{bubbles:true})); \(field).dispatchEvent(new KeyboardEvent('keydown',{key:'\(key)',bubbles:true})); true")
        }
        try await gesture(title, double: false)
        try await require("!document.querySelector('.inline-agent-name')")
        try await gesture(title, double: true)
        try await replace("Original name", with: "From header", key: "Enter")
        try await require("\(title)?.textContent.trim() === 'From header' && \(rowName) === 'From header'")
        try await gesture(row, double: true)
        try await replace("From header", with: "Discard this", key: "Escape")
        try await require("\(title)?.textContent.trim() === 'From header' && \(rowName) === 'From header'")
        state.isTaskSidebarCollapsed = true
        try await require("\(row)?.classList.contains('agent-rail-button')")
        try await gesture(row, double: true)
        try await replace("From header", with: "From tab", key: "Enter")
        try await require("\(title)?.textContent.trim() === 'From tab' && \(rowName) === 'From tab'")
        try await gesture(title, double: true)
        try await require("\(field).matches('.inline-agent-name')")
        _ = try await web.evaluateJavaScript("\(field).value = 'Save on blur'; true")
        // Neither incoming snapshots nor edits made elsewhere may clobber an active name edit.
        _ = try state.renameAgent(id: task.id, name: "From tab", instructions: "Updated instructions")
        state.appearance = .dark
        try await require("document.documentElement.dataset.appearance === 'dark' && \(field).value === 'Save on blur'")
        _ = try await web.evaluateJavaScript("\(field).blur(); true")
        try await require("\(title)?.textContent.trim() === 'Save on blur' && \(rowName) === 'Save on blur'")
        XCTAssertEqual(state.workspaceTabs.agent(for: task)?.instructions, "Updated instructions")
        let otherRow = "document.querySelector('[data-drag-id=\"\(other.id)\"] .task-row')"
        try await require("!!\(otherRow) && \(otherRow).getAttribute('aria-current') !== 'page'")
        try await gesture(otherRow, double: true)
        try await replace("Second agent", with: "Renamed second agent", key: "Enter")
        try await require("\(title)?.textContent.trim() === 'Renamed second agent' && \(rowName) === 'Save on blur'")
        XCTAssertEqual(state.workspaceTabs.agent(for: other)?.name, "Renamed second agent")
    }

    @MainActor
    func testAgentMenuStartsFreshAndOpensOriginalFromHistoryInWebKit() async throws {
        let threadID = UUID().uuidString.lowercased()
        let task = AgentTask(runtimeThreadID: threadID, title: "Earlier review", summary: "",
            status: .completed, workspace: "/tmp", model: LocalModelCatalog.defaultModelID,
            entries: [.init(kind: .assistant, title: "Kolmogor", body: "Original conversation marker")])
        let state = AppState(tasks: [task], preferences: isolatedTestPreferences())
        let host = NSHostingView(rootView: WebWorkspaceView(state: state))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1000, height: 680),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        defer { window.close(); state.browserSession.shutdown() }
        await settleLayout(host)
        let web = try XCTUnwrap(nativeViews(in: host).compactMap { $0 as? WKWebView }.first {
            $0.configuration.urlSchemeHandler(forURLScheme: WebUIResourceLocator.scheme) != nil
        })
        func require(_ expression: String) async throws {
            let matched = await waitForScriptBool(on: web, script: expression)
            XCTAssertTrue(matched, expression)
            if !matched { throw CocoaError(.coderInvalidValue) }
        }
        func choose(_ label: String) async throws {
            try await require("!!document.querySelector('[aria-label=\"Agent menu\"]')")
            _ = try await web.evaluateJavaScript("document.querySelector('[aria-label=\"Agent menu\"]').dispatchEvent(new KeyboardEvent('keydown', {key:'Enter', bubbles:true})); true")
            let item = "[...document.querySelectorAll('[role=menuitem]')].find(item => item.textContent.trim() === '\(label)')"
            try await require("!!(\(item))")
            _ = try await web.evaluateJavaScript("(\(item)).click(); true")
        }
        try await require("!!document.querySelector('#task-prompt')")
        _ = try await web.evaluateJavaScript("""
            const editor = document.querySelector('#task-prompt'); editor.value = 'Remember that my fixtures are blue.';
            editor.dispatchEvent(new Event('input', {bubbles:true})); true
            """)
        try await require("document.querySelector('.composer-action')?.getAttribute('aria-label') === 'Save memory'")
        _ = try await web.evaluateJavaScript("document.querySelector('.composer-action').click(); true")
        try await require("document.querySelector('#task-prompt')?.value === '' && document.querySelector('main.workspace')?.textContent.includes('Saved memory for this agent.')")
        XCTAssertEqual(state.tasks.first?.entries.count, 1, "Saving is local, not a conversational turn")
        try await choose("Agent settings")
        try await require("!!document.querySelector('dialog[open] input')")
        _ = try await web.evaluateJavaScript("""
            const nameField = document.querySelector('dialog input'); nameField.value = 'Release reviewer';
            nameField.dispatchEvent(new Event('input', {bubbles:true}));
            document.querySelector('dialog form').requestSubmit(); true
            """)
        try await require("document.querySelector('.toolbar-title-block strong')?.textContent === 'Release reviewer'")
        try await choose("Start fresh")
        try await require("!!document.querySelector('.empty-conversation') && !document.querySelector('main.workspace')?.textContent.includes('Original conversation marker')")
        XCTAssertNotEqual(state.selectedTaskID, task.id)
        try await choose("Memory")
        try await require("document.querySelector('dialog[open]')?.textContent.includes('my fixtures are blue.') === true")
        _ = try await web.evaluateJavaScript("document.querySelector('dialog[open]').close(); true")
        try await choose("History")
        try await require("!!document.querySelector('dialog[open] .agent-history-list button')")
        _ = try await web.evaluateJavaScript("document.querySelector('.agent-history-list button').click(); true")
        try await require("document.querySelector('main.workspace')?.textContent.includes('Original conversation marker') === true")
        XCTAssertEqual(state.selectedTaskID, task.id)
        try await choose("Memory")
        try await require("document.querySelector('dialog[open] li')?.textContent.includes('my fixtures are blue.') === true")
        _ = try await web.evaluateJavaScript("document.querySelector('dialog[open] li button').click(); true")
        try await require("!!document.querySelector('dialog[open]') && !document.querySelector('dialog[open] li')")
        XCTAssertEqual(state.agentMemory.snapshot(state.memoryOwner(task)?.id).agent, [])
    }

    @MainActor
    func testChatTitleAlignsWithWrappedReplyAtDifferentWindowWidths() async throws {
        let prefs = isolatedTestPreferences()
        let session = EmbeddedBrowserSession(persistent: false, defaults: prefs)
        defer { session.shutdown() }
        let task = AgentTask(title: String(repeating: "Long chat title ", count: 12), summary: "", status: .completed,
            workspace: "", model: "fixture", entries: [
                .init(kind: .assistant, title: "Kolmogor", body: String(repeating: "A wrapped line of text. ", count: 600))
            ])
        let state = AppState(tasks: [task], preferences: prefs, browserSession: session, workspaceLayout: .mixedTabs)
        let host = NSHostingView(rootView: WebWorkspaceView(state: state))
        let window = NSWindow(contentRect: .init(x: 0, y: 0, width: 1000, height: 700),
                              styleMask: [.borderless, .resizable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        defer { window.close() }
        state.selectTask(task.id)
        await settleLayout(host)
        let shell = try XCTUnwrap(nativeViews(in: host).compactMap { $0 as? WKWebView }.first {
            $0.configuration.urlSchemeHandler(forURLScheme: WebUIResourceLocator.scheme) != nil
        })
        let loaded = await waitForScriptBool(on: shell, script: "!!document.querySelector('.assistant-copy p')")
        XCTAssertTrue(loaded)
        for width in [1440, 1000, 700] {
            window.setContentSize(.init(width: width, height: 700))
            for collapsed in [false, true] {
                // A trailing border simulates the space a classic scrollbar consumes on hosts using overlay scrollbars.
                _ = try await shell.evaluateJavaScript("""
                    document.querySelector('.conversation-scroll').style.borderRight = '\(collapsed ? "16px solid transparent" : "none")'; true
                    """)
                state.isTaskSidebarCollapsed = collapsed
                await settleLayout(host)
                let ready = await waitForScriptBool(on: shell, script: """
                    innerWidth === \(width) && !!document.querySelector('[data-sidebar-collapsed]') === \(collapsed)
                    """)
                XCTAssertTrue(ready)
                let measurement = try await shell.evaluateJavaScript("""
                    (() => {
                        const scroll = document.querySelector('.conversation-scroll');
                        const title = document.querySelector('.toolbar-title-block strong');
                        const text = document.createRange();
                        text.selectNodeContents(document.querySelector('.assistant-copy p'));
                        const lines = text.getClientRects();
                        return { titleX: title.getBoundingClientRect().left, replyX: lines[0].left, lineCount: lines.length,
                            scrollbar: scroll.offsetWidth - scroll.clientWidth, overflow: scroll.scrollHeight - scroll.clientHeight,
                            titleOverflow: title.scrollWidth - title.clientWidth,
                            actionGap: document.querySelector('.toolbar-actions').getBoundingClientRect().left - title.getBoundingClientRect().right };
                    })()
                    """)
                let result = try XCTUnwrap(measurement as? [String: CGFloat])
                let layout = "width \(width), collapsed \(collapsed): \(result)"
                XCTAssertGreaterThan(try XCTUnwrap(result["lineCount"]), 1, layout)
                if collapsed { XCTAssertGreaterThanOrEqual(try XCTUnwrap(result["scrollbar"]), 16, layout) }
                XCTAssertGreaterThan(try XCTUnwrap(result["overflow"]), 0, layout)
                XCTAssertEqual(try XCTUnwrap(result["titleX"]), try XCTUnwrap(result["replyX"]), accuracy: 0.5, layout)
                XCTAssertGreaterThan(try XCTUnwrap(result["titleOverflow"]), 0, layout)
                XCTAssertGreaterThanOrEqual(try XCTUnwrap(result["actionGap"]), 0, layout)
            }
        }
    }

    @MainActor
    func testSidebarMovesThroughIntermediateWidthsInChatAndOnAWebpage() async throws {
        let prefs = isolatedTestPreferences()
        let session = EmbeddedBrowserSession(persistent: false, defaults: prefs)
        defer { session.shutdown() }
        let task = AgentTask(title: "Sidebar motion", summary: "", status: .completed, workspace: "", model: "fixture",
            entries: [.init(kind: .assistant, title: "Kolmogor", body: String(repeating: "A reply that wraps. ", count: 80))])
        let state = AppState(tasks: [task], preferences: prefs, browserSession: session, workspaceLayout: .mixedTabs)
        let host = NSHostingView(rootView: WebWorkspaceView(state: state))
        let window = NSWindow(contentRect: .init(x: 0, y: 0, width: 1080, height: 700),
                              styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
                              backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.orderFront(nil)
        defer { window.close() }
        await settleLayout(host)
        let shell = try XCTUnwrap(nativeViews(in: host).compactMap { $0 as? WKWebView }.first {
            $0.configuration.urlSchemeHandler(forURLScheme: WebUIResourceLocator.scheme) != nil
        })
        let rail: CGFloat = 44

        func toggle(from start: CGFloat, to end: CGFloat) async throws {
            let ready = await waitForScriptBool(on: shell, script:
                "Math.abs(document.querySelector('.sidebar')?.getBoundingClientRect().width - \(start)) < 1")
            XCTAssertTrue(ready, "Start at the settled width \(start)")
            _ = try await shell.evaluateJavaScript("""
                (() => {
                    const sidebar = document.querySelector('.sidebar');
                    window.sidebarSamples = [];
                    const sample = () => {
                        const search = sidebar.querySelector('.sidebar-search-row svg').getBoundingClientRect();
                        const title = document.querySelector('.toolbar-title-block').getBoundingClientRect();
                        const reply = document.querySelector('.assistant-copy p')?.getBoundingClientRect();
                        window.sidebarSamples.push([sidebar.getBoundingClientRect().width, search.left + search.width / 2,
                            title.left, title.top, reply?.left ?? -1]);
                    };
                    sample();
                    window.sidebarObserver = new ResizeObserver(sample);
                    window.sidebarObserver.observe(sidebar);
                    const shell = sidebar.closest('.app-shell');
                    window.sidebarTiming = [];
                    if (!shell.hasAttribute('data-browser-primary') && !matchMedia('(prefers-reduced-motion: reduce)').matches) {
                        // Seek the actual CSS transition so a missed display frame cannot change the measured curve.
                        if (document.hidden) document.documentElement.setAttribute('data-page-visible', '');
                        const changed = new MutationObserver(() => {
                            changed.disconnect();
                            const transition = sidebar.getAnimations().find(a => a.transitionProperty === 'flex-basis');
                            if (transition) {
                                transition.pause();
                                const duration = transition.effect.getTiming().duration;
                                window.sidebarTiming.push(duration);
                                for (const fraction of [0.25, 0.5, 0.75]) {
                                    transition.currentTime = duration * fraction;
                                    sample();
                                    window.sidebarTiming.push(sidebar.getBoundingClientRect().width);
                                }
                                transition.finish();
                            }
                            if (document.hidden) document.documentElement.removeAttribute('data-page-visible');
                        });
                        changed.observe(shell, { attributes: true, attributeFilter: ['data-sidebar-collapsed'] });
                    }
                    document.querySelector('#task-sidebar-toggle').click();
                    return true;
                })()
                """)
            let settled = await waitForScriptBool(on: shell, script:
                "Math.abs(document.querySelector('.sidebar').getBoundingClientRect().width - \(end)) < 1")
            XCTAssertTrue(settled, "Finish at \(end)")
            let trace = try await shell.evaluateJavaScript("window.sidebarObserver.disconnect(); window.sidebarSamples")
            let samples = try XCTUnwrap(trace as? [[CGFloat]])
            let widths = samples.map { $0[0] }
            let searchX = try XCTUnwrap(samples.first?[1])
            XCTAssertTrue(samples.allSatisfy { abs($0[1] - searchX) <= 1 }, "Search should stay on its icon column: \(samples)")
            if state.primaryBrowserID == nil, let first = samples.first {
                XCTAssertTrue(samples.allSatisfy { abs($0[2] - $0[4]) <= 0.5 && $0[3] == first[3] },
                              "The title should follow the first line of the reply throughout the transition: \(samples)")
            }
            let intermediate = widths.filter { $0 > min(start, end) + 1 && $0 < max(start, end) - 1 }
            if NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
                XCTAssertTrue(intermediate.isEmpty, "Reduce Motion should snap to the final width: \(widths)")
            } else {
                XCTAssertFalse(intermediate.isEmpty, "The divider should travel between \(start) and \(end): \(widths)")
                if state.primaryBrowserID == nil {
                    let trace = try await shell.evaluateJavaScript("window.sidebarTiming")
                    let timing = try XCTUnwrap(trace as? [Double])
                    let duration = try XCTUnwrap(timing.first)
                    XCTAssertEqual(duration, 140, accuracy: 0.01)
                    XCTAssertEqual(duration, SidebarRail.transitionDuration * 1000, accuracy: 0.01)
                    let webPercent = timing.dropFirst().map { Int((100 * ($0 - start) / (end - start)).rounded()) }
                    let nativePercent = [0.25, 0.5, 0.75].map { Int((100 * SidebarRail.transitionCurve.value(at: $0)).rounded()) }
                    XCTAssertEqual(webPercent, [7, 50, 93])
                    XCTAssertEqual(nativePercent, webPercent)
                }
            }
        }

        try await toggle(from: 216, to: rail)
        try await toggle(from: rail, to: 216)
        let id = try session.createTab()
        let tab = try XCTUnwrap(session.humanTab(id: id))
        let page = try XCTUnwrap(session.webView(for: id))
        page.loadHTMLString("<input id='draft' value='Keep this edit'>", baseURL: nil)
        state.selectWorkspaceTab(.browser(tab.workspaceID))
        // The DOM cannot see movement of the WebKit surface inside its native split item.
        if #available(macOS 14.4, *) {
            let ready = await waitForScriptBool(on: shell, script: "!!document.querySelector('[data-browser-primary=native] .sidebar-search-row svg')")
            XCTAssertTrue(ready)
            _ = try await shell.evaluateJavaScript("""
                const marker = document.createElement('style');
                marker.textContent = '.sidebar-search-row svg { background: rgb(255,0,255) !important; }';
                document.head.appendChild(marker); true
                """)
            let capture = try await SidebarIconCapture(window: window)
            try await capture.start()
            do {
                let baseline = try await capture.waitForIcon()
                try await toggle(from: SidebarRail.expandedWidth, to: rail)
                try await toggle(from: rail, to: SidebarRail.expandedWidth)
                try await capture.stop()
                let samples = capture.positions
                XCTAssertGreaterThan(samples.count, 2)
                XCTAssertTrue(samples.allSatisfy { $0.map { abs($0 - baseline) <= 1 } == true },
                              "Search moved or disappeared in window coordinates: \(samples)")
            } catch {
                try? await capture.stop()
                throw error
            }
        } else {
            try await toggle(from: SidebarRail.expandedWidth, to: rail)
            try await toggle(from: rail, to: SidebarRail.expandedWidth)
        }
        XCTAssertTrue(session.webView(for: id) === page)
        let draft = try await page.evaluateJavaScript("document.querySelector('#draft').value") as? String
        XCTAssertEqual(draft, "Keep this edit")
    }

    @MainActor
    func testBothSidebarWidthsPreserveAgentRowsAndAnimateOnlyWorkingAgents() async throws {
        let prefs = isolatedTestPreferences()
        let session = EmbeddedBrowserSession(persistent: false, defaults: prefs)
        defer { session.shutdown() }
        let thread = UUID().uuidString.lowercased()
        let tasks = [
            AgentTask(title: "Inbox", summary: "", status: .draft, workspace: "", model: "local"),
            AgentTask(title: "Research", summary: "", status: .running, workspace: "", model: "local"),
            AgentTask(runtimeThreadID: thread, title: "Review", summary: "", status: .running, workspace: "", model: "local"),
            AgentTask(title: "Earlier", summary: "", status: .completed, workspace: "", model: "local"),
            AgentTask(title: "Failed", summary: "", status: .failed, workspace: "", model: "local")
        ] + (1...20).map { AgentTask(title: "Archived \($0)", summary: "", status: .completed, workspace: "", model: "local") }
        let state = AppState(tasks: tasks, preferences: prefs, browserSession: session)
        for task in tasks.reversed() { state.workspaceTabs.open(.agent(task.id)) }
        let hosting = NSHostingView(rootView: WebWorkspaceView(state: state))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1080, height: 700),
                              styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
                              backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = hosting
        window.orderBack(nil)
        defer { window.close() }
        await settleLayout(hosting)
        let chat = try XCTUnwrap(nativeViews(in: hosting).compactMap { $0 as? WKWebView }
            .first { $0.configuration.urlSchemeHandler(forURLScheme: WebUIResourceLocator.scheme) != nil })
        let expanded = await waitForScriptBool(on: chat, script: """
            document.querySelectorAll('.task-row').length === 25
                && !document.querySelector('.agent-status-icon')
                && !document.querySelector('.task-row-elapsed')
                && !!document.querySelector('[aria-label="Archived 20"]') && !document.querySelector('.agent-rail')
                && document.querySelectorAll('[data-agent-status=working] .task-row-spinner').length === 2
                && !document.querySelector('.task-row:not([data-agent-status=working]) .task-row-spinner')
                && !document.querySelector('.task-row-status, .task-row-unread')
            """)
        XCTAssertTrue(expanded)
        let titleFits = await waitForScriptBool(on: chat, script: """
            (() => {
                const row = document.querySelector('[aria-label="Research — Working"]');
                if (!row) return false;
                const rowRect = row.getBoundingClientRect();
                const titleEl = row.querySelector('.task-row-title');
                const spinnerEl = row.querySelector('.task-row-spinner');
                if (!titleEl || !spinnerEl) return false;
                const title = titleEl.getBoundingClientRect();
                const spinner = spinnerEl.getBoundingClientRect();
                const titleStyle = getComputedStyle(titleEl);
                const spinnerStyle = getComputedStyle(spinnerEl);
                const inset = title.left - rowRect.left;
                const rightGap = rowRect.right - spinner.right;
                return Math.abs(inset - \(BrowserChromeMetrics.verticalTabHeight)) <= 0.5
                    && rightGap >= 0 && rightGap <= 10
                    && spinner.left - title.left > 100 && title.right <= spinner.left
                    && titleStyle.textOverflow === 'clip'
                    && titleStyle.maskImage.includes('linear-gradient')
                    && spinnerStyle.maskImage.includes('/icons/favicon-loading.svg')
                    && spinnerStyle.animationName === (matchMedia('(prefers-reduced-motion: reduce)').matches ? 'none' : 'favicon-spin');
            })()
            """)
        XCTAssertTrue(titleFits)
        let rowPitch = try await chat.evaluateJavaScript("""
            (() => {
                const [first, second] = document.querySelectorAll('[data-tab-kind]');
                return second.getBoundingClientRect().top - first.getBoundingClientRect().top;
            })()
            """)
        XCTAssertEqual(rowPitch as? Double, BrowserChromeMetrics.verticalTabHeight + BrowserChromeMetrics.tabSpacing)
        let expandedCenters = try await sidebarIconCenters(in: chat)
        let button = try XCTUnwrap(window.titlebarAccessoryViewControllers.first { $0.layoutAttribute == .left }?.view)
        let bounds = button.convert(button.bounds, to: nil)
        let zoom = try XCTUnwrap(window.standardWindowButton(.zoomButton))
        let light = zoom.convert(zoom.bounds, to: nil)
        XCTAssertGreaterThanOrEqual(bounds.minX, light.maxX)
        XCTAssertLessThan(bounds.minX - light.maxX, 24)
        XCTAssertEqual(bounds.midY, light.midY, accuracy: 3)
        let toggle = NSPoint(x: bounds.minX + 14, y: bounds.midY)
        try await clickInWindow(at: toggle, window: window)
        XCTAssertTrue(state.isTaskSidebarCollapsed)
        let compactEnd = button.convert(button.bounds, to: nil).maxX
        let working = await waitForScriptBool(on: chat, script: """
            (() => {
                const spinners = Array.from(document.querySelectorAll('.agent-rail [data-agent-status="working"] .task-row-spinner'));
                const expectedAnim = matchMedia('(prefers-reduced-motion: reduce)').matches ? 'none' : 'favicon-spin';
                return document.querySelectorAll('.agent-rail .task-row').length === 25
                    && !document.querySelector('.agent-rail .agent-status-icon')
                    && document.querySelectorAll('[data-agent-status="working"]').length === 2
                    && spinners.length === 2
                    && !document.querySelector('.task-row:not([data-agent-status=working]) .task-row-spinner')
                    && spinners.every(spinner => {
                        const badge = spinner.closest('.task-row-spinner-badge');
                        const avatar = spinner.closest('.task-row')?.querySelector('.agent-avatar');
                        if (!badge || !avatar) return false;
                        const rect = badge.getBoundingClientRect(), picture = avatar.getBoundingClientRect();
                        const x = rect.left + rect.width / 2, y = rect.top + rect.height / 2;
                        const backing = getComputedStyle(badge);
                        const style = getComputedStyle(spinner);
                        return x > picture.left + picture.width / 2 && rect.left < picture.right
                            && y > picture.top + picture.height / 2 && rect.top < picture.bottom
                            && backing.boxShadow.includes('1.5px') && backing.animationName === 'none'
                            && style.maskImage.includes('/icons/favicon-loading.svg')
                            && style.animationName === expectedAnim;
                    })
                    && document.querySelector('.sidebar').getBoundingClientRect().width === \(BrowserChromeMetrics.railWidth)
                    && document.querySelector('.toolbar-title-block').getBoundingClientRect().left >= \(compactEnd)
                    && !document.querySelector('#task-search');
            })()
            """)
        XCTAssertTrue(working)
        let collapsedCenters = try await sidebarIconCenters(in: chat)
        XCTAssertEqual(collapsedCenters, expandedCenters)
        let restored = AppState(tasks: [], preferences: prefs, browserSession: session)
        XCTAssertTrue(restored.isTaskSidebarCollapsed)

        _ = try await chat.evaluateJavaScript("document.querySelector('[aria-label=\"Research — Working\"]').click(); true")
        let selectedWorkingChat = await waitForScriptBool(on: chat, script: """
            document.querySelector('.toolbar-title-block strong')?.textContent === 'Research'
                && !!document.querySelector('.agent-rail [aria-current=page]')
            """)
        XCTAssertTrue(selectedWorkingChat)

        state.apply(.taskCompletionObserved(taskID: tasks[2].id, threadID: thread, turnID: UUID().uuidString.lowercased()))
        state.apply(.taskStatusChanged(taskID: tasks[2].id, status: .completed))
        let finished = await waitForScriptBool(on: chat, script: """
            (() => {
                const dot = document.querySelector('.agent-rail [data-agent-status=ready] .task-row-unread');
                const rect = dot?.getBoundingClientRect();
                return document.querySelectorAll('.agent-rail .task-row').length === 25
                    && document.querySelectorAll('[data-agent-status=working]').length === 1
                    && document.querySelectorAll('.agent-rail [data-agent-status=working] .task-row-spinner').length === 1
                    && !!rect && rect.right <= \(BrowserChromeMetrics.railWidth) && rect.left >= \(BrowserChromeMetrics.railWidth / 2)
                    && !document.querySelector('[data-agent-status=ready] .task-row-spinner');
            })()
            """)
        XCTAssertTrue(finished)
        XCTAssertTrue(state.hasUnreadCompletion(for: tasks[2].id))
        try await clickInWindow(at: toggle, window: window)
        let reopened = await waitForScriptBool(on: chat, script: """
            document.querySelectorAll('.task-row').length === 25 && !document.querySelector('.agent-status-icon')
                && !!document.querySelector('[aria-label="Review — Ready to read"] .task-row-unread')
            """)
        XCTAssertTrue(reopened)
        _ = try await chat.evaluateJavaScript("document.querySelector('.task-row-unread').closest('button').click(); true")
        let read = await waitForScriptBool(on: chat, script: """
            document.querySelector('.toolbar-title-block strong')?.textContent === 'Review' && !document.querySelector('.task-row-unread')
            """)
        XCTAssertTrue(read)
        XCTAssertFalse(state.hasUnreadCompletion(for: tasks[2].id))
        try await clickInWindow(at: toggle, window: window)
        let hasMagnifier = await waitForScriptBool(on: chat, script: "!!document.querySelector('.sidebar-search-icon')")
        XCTAssertTrue(hasMagnifier)
        _ = try await chat.evaluateJavaScript("document.querySelector('.sidebar-search-icon').click(); true")
        let searchFocused = await waitForScriptBool(on: chat, script: "document.activeElement?.id === 'task-search'")
        XCTAssertTrue(searchFocused)
        XCTAssertFalse(state.isTaskSidebarCollapsed)

        let scrollable = await waitForScriptBool(on: chat, script: """
            (() => { const list = document.querySelector('nav[aria-label="Agents"]');
                if (!list) return false;
                const offset = Math.min(150, list.scrollHeight - list.clientHeight);
                list.scrollTop = offset;
                return offset > 0 && list.scrollTop === offset;
            })()
            """)
        XCTAssertTrue(scrollable)
        if NSScroller.preferredScrollerStyle == .overlay {
            // A custom ::-webkit-scrollbar forces WebKit to reserve a permanent gutter.
            let overlays = try await chat.evaluateJavaScript("""
                (() => { const list = document.querySelector('.task-list');
                    return list.offsetWidth === list.clientWidth; })()
                """) as? Bool
            XCTAssertEqual(overlays, true)
        }
        let scrolledCenters = try await sidebarIconCenters(in: chat)
        try await clickInWindow(at: toggle, window: window)
        let historyCollapsed = await waitForScriptBool(on: chat, script: "!!document.querySelector('.agent-rail')")
        XCTAssertTrue(historyCollapsed)
        let collapsedHistoryCenters = try await sidebarIconCenters(in: chat)
        XCTAssertEqual(collapsedHistoryCenters, scrolledCenters)
        state.apply(.taskStatusChanged(taskID: tasks[1].id, status: .completed))
        let idle = await waitForScriptBool(on: chat, script: """
            !!document.querySelector('.agent-rail') && !document.querySelector('.agent-rail .agent-status-icon')
                && !document.querySelector('[data-agent-status=working]')
                && !document.querySelector('.agent-rail .task-row-spinner')
                && !!document.querySelector('[data-native-sidebar-controls=true]') && !!document.querySelector('.sidebar .agent-rail-add')
            """)
        XCTAssertTrue(idle)

        state.apply(.taskStatusChanged(taskID: tasks[1].id, status: .running))
        let workingAgain = await waitForScriptBool(on: chat, script: """
            document.querySelectorAll('[aria-label="Research — Working"] .task-row-spinner').length === 1
                && document.querySelectorAll('.agent-rail .task-row-spinner').length === 1
            """)
        XCTAssertTrue(workingAgain)
    }

    @MainActor
    func testCompactSidebarWidthAndIconCenterStayFixedWhenTrafficLightsMove() async throws {
        let session = EmbeddedBrowserSession(persistent: false)
        defer { session.shutdown() }
        let state = AppState(tasks: [], preferences: isolatedTestPreferences(), browserSession: session)
        state.isTaskSidebarCollapsed = true
        let host = NSHostingView(rootView: WebWorkspaceView(state: state))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1000, height: 700),
            styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.orderBack(nil)
        defer { window.close() }
        await settleLayout(host)
        let chat = try XCTUnwrap(nativeViews(in: host).compactMap { $0 as? WKWebView }.first {
            $0.configuration.urlSchemeHandler(forURLScheme: WebUIResourceLocator.scheme) != nil
        })
        func check() async throws {
            let lights = try trafficLightFrames(in: window)
            let aligned = await waitForScriptBool(on: chat, script: """
                (() => {
                  const rail = document.querySelector('.sidebar')?.getBoundingClientRect();
                  const icon = document.querySelector('.sidebar-search-icon svg')?.getBoundingClientRect();
                  return rail && icon && rail.right === \(BrowserChromeMetrics.railWidth) && rail.right < \(lights.green.maxX)
                    && Math.abs(icon.left + icon.width / 2 - \(BrowserChromeMetrics.railWidth / 2)) <= 0.5;
                })()
                """)
            XCTAssertTrue(aligned, "Search stays centered in the browser-sized compact rail.")
        }
        try await check()
        let original = try trafficLightFrames(in: window)
        // Native title-bar relayout must leave the sidebar layout alone.
        for (kind, offset) in [(NSWindow.ButtonType.closeButton, CGFloat(2)), (.miniaturizeButton, 9), (.zoomButton, 12)] {
            let button = try XCTUnwrap(window.standardWindowButton(kind))
            button.setFrameOrigin(NSPoint(x: button.frame.minX + offset, y: button.frame.minY))
        }
        let moved = try trafficLightFrames(in: window)
        XCTAssertEqual(moved.green.maxX - original.green.maxX, 12, accuracy: 0.5)
        XCTAssertEqual(moved.yellow.midX - original.yellow.midX, 9, accuracy: 0.5)
        try await check()
    }

    @MainActor
    private func trafficLightFrames(in window: NSWindow) throws -> (red: CGRect, yellow: CGRect, green: CGRect) {
        func rect(_ kind: NSWindow.ButtonType) throws -> CGRect {
            let button = try XCTUnwrap(window.standardWindowButton(kind))
            return button.convert(button.bounds, to: nil)
        }
        return try (rect(.closeButton), rect(.miniaturizeButton), rect(.zoomButton))
    }

    @MainActor
    private func sidebarIconCenters(in webView: WKWebView) async throws -> [String: [Double]] {
        let centers = try await webView.evaluateJavaScript("""
            (() => {
                const controls = document.querySelectorAll('.primary-nav button, [data-tab-kind="browser"], #task-sidebar-toggle, .sidebar-address');
                const icons = Array.from(controls, control => [control.id || control.getAttribute('aria-label'), control.firstElementChild]);
                icons.push(['Search', document.querySelector('.task-search > svg, .sidebar-search-icon > svg')]);
                return Object.fromEntries(icons.map(([label, icon]) => {
                    const rect = icon.getBoundingClientRect();
                    return [label, [rect.x + rect.width / 2, rect.y + rect.height / 2]];
                }));
            })()
            """)
        return try XCTUnwrap(centers as? [String: [Double]])
    }

    @MainActor
    private func composeButton(in webView: WKWebView) throws -> NSButton {
        try XCTUnwrap(nativeViews(in: webView).compactMap { $0 as? NSButton }
            .first { $0.identifier?.rawValue == "chat-new" })
    }

    @MainActor
    private func clickInWindow(at point: NSPoint, window: NSWindow, throughApplication: Bool = false) async throws {
        let events = try [NSEvent.EventType.leftMouseDown, .leftMouseUp].map { type in
            try XCTUnwrap(NSEvent.mouseEvent(with: type, location: point, modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                context: nil, eventNumber: 0, clickCount: 1, pressure: type == .leftMouseDown ? 1 : 0))
        }
        // A native control can consume mouseUp in a tracking loop during mouseDown.
        NSApp.postEvent(events[1], atStart: true)
        if throughApplication {
            // Install the down event as NSApp.currentEvent, as in a running Mac application.
            NSApp.postEvent(events[0], atStart: true)
            let down = try XCTUnwrap(NSApp.nextEvent(matching: .leftMouseDown, until: .distantPast, inMode: .default, dequeue: true))
            NSApp.sendEvent(down)
        } else {
            window.sendEvent(events[0])
        }
        if let queued = NSApp.nextEvent(matching: .leftMouseUp, until: .distantPast, inMode: .default, dequeue: false),
           queued.windowNumber == window.windowNumber {
            _ = NSApp.nextEvent(matching: .leftMouseUp, until: .distantPast, inMode: .default, dequeue: true)
            window.sendEvent(queued)
        }
        await settleLayout(try XCTUnwrap(window.contentView))
    }

    @MainActor
    func testDetachedBrowserAndAgentFitEqualWindowManagerTiles() async throws {
        let prefs = isolatedTestPreferences()
        let session = EmbeddedBrowserSession(persistent: false, defaults: prefs)
        defer { session.shutdown() }
        let task = AgentTask(title: "Tiling fixture", summary: "", status: .draft, workspace: "", model: "local")
        let state = AppState(tasks: [task], preferences: prefs, browserSession: session)
        let left = state.workspaceWindows.primary, right = state.workspaceWindows.createTemporary()
        let id = try session.createTab()
        let page = try XCTUnwrap(session.humanTab(id: id)), web = try XCTUnwrap(session.webView(for: id))
        state.selectTask(task.id)
        state.isBrowserPresented = true
        let windows = [left, right].map { tabs in
            let w = NSWindow(contentRect: .init(x: 0, y: 0, width: 1200, height: 760),
                             styleMask: [.titled, .resizable, .fullSizeContentView], backing: .buffered, defer: false)
            w.isReleasedWhenClosed = false
            w.contentView = NSHostingView(rootView: WebWorkspaceView(state: state, window: tabs))
            return w
        }
        defer { windows.forEach { $0.close() } }
        let hosts = try windows.map { try XCTUnwrap($0.contentView) }
        for host in hosts { await settleLayout(host) }
        XCTAssertTrue(state.transferTabs([.browser(page.workspaceID)], from: left, to: right))
        for host in hosts { await settleLayout(host) }
        for (desktop, gap): (CGFloat, CGFloat) in [(1440, 0), (1280, 12), (1024, 16)] {
            let width = (desktop - gap) / 2
            for (index, w) in windows.enumerated() {
                // Tilers must honor the advertised AppKit minimum. setFrame alone
                // can bypass it, so also verify that constraint independently.
                XCTAssertLessThanOrEqual(w.minSize.width, width)
                w.setFrame(.init(x: CGFloat(index) * (width + gap), y: 0, width: width, height: 700), display: false)
                await settleLayout(hosts[index])
                XCTAssertEqual(w.frame.width, width, accuracy: 1)
                XCTAssertEqual(hosts[index].bounds.width, width, accuracy: 1)
            }
            XCTAssertEqual(windows[1].frame.minX - windows[0].frame.maxX, gap, accuracy: 1)
            XCTAssertTrue(web.window === windows[1])
            XCTAssertGreaterThan(web.bounds.width, width / 2, "The detached page gets the tile, not an empty chat")
            let pageRect = web.convert(web.bounds, to: hosts[1])
            XCTAssertGreaterThanOrEqual(pageRect.minX, -1)
            XCTAssertLessThanOrEqual(pageRect.maxX, width + 1)
            let chat = try XCTUnwrap(nativeViews(in: hosts[0]).compactMap { $0 as? WKWebView }.first {
                $0.configuration.urlSchemeHandler(forURLScheme: WebUIResourceLocator.scheme) != nil
            })
            let fits = await waitForScriptBool(on: chat, script: """
                Math.abs(innerWidth - \(Int(width))) <= 1 &&
                document.querySelector('.app-shell')?.getBoundingClientRect().right <= innerWidth + 1 &&
                document.querySelector('.composer-action')?.getBoundingClientRect().right <= innerWidth + 1
                """)
            XCTAssertTrue(fits, "No clipped chat shell in a \(width)-point tile")
        }
        XCTAssertEqual(left.presentedTaskID, task.id)
        XCTAssertEqual(right.selectedPage, page.workspaceID)
        XCTAssertTrue(session.webView(for: id) === web)
    }

    @MainActor
    func testCommandTPreservesExpandedAndSplitLayoutsInOriginatingWindow() async throws {
        let prefs = isolatedTestPreferences()
        let session = EmbeddedBrowserSession(persistent: false, defaults: prefs)
        defer { session.shutdown() }
        let state = AppState(tasks: [], preferences: prefs, browserSession: session)
        let primary = state.workspaceWindows.primary
        let other = state.workspaceWindows.createTemporary()
        let draft = state.workspaceWindows.withWindow(other) { state.presentNewAgent() }
        let host = NSHostingView(rootView: WebWorkspaceView(state: state, window: other))
        let w = NSWindow(contentRect: .init(x: 0, y: 0, width: 1100, height: 760),
                         styleMask: [.titled, .resizable, .fullSizeContentView], backing: .buffered, defer: false)
        w.isReleasedWhenClosed = false
        w.contentView = host
        defer { w.close() }
        await settleLayout(host)
        state.focusWorkspace(other)
        state.windowHosting.open(.browser, from: nil) { _ in XCTFail("Do not open another scene") }
        await settleLayout(host)
        XCTAssertTrue(primary.order.isEmpty)
        XCTAssertEqual(other.visibleOrder.count, 1)
        XCTAssertEqual(other.presentedTaskID, draft.id)
        XCTAssertFalse(other.isBrowserExpanded)
        XCTAssertFalse(other.showsPrimaryBrowser)
        XCTAssertTrue(other.browserSidePaneOpen)
        let split = try XCTUnwrap(nativeViews(in: host).compactMap { $0 as? NSSplitView }.first)
        XCTAssertEqual(split.arrangedSubviews.count, 2)
        guard split.arrangedSubviews.count == 2 else { return }
        XCTAssertEqual(split.arrangedSubviews[0].frame.width, split.arrangedSubviews[1].frame.width, accuracy: 2)
        let oldPage = other.selectedPage
        split.setPosition(630, ofDividerAt: 0)
        await settleLayout(host)
        let adjusted = split.arrangedSubviews[0].frame.width
        let key = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [.command],
            timestamp: 0, windowNumber: w.windowNumber, context: nil,
            characters: "t", charactersIgnoringModifiers: "t", isARepeat: false, keyCode: 17))
        XCTAssertTrue(state.windowHosting.handleReservedBrowserShortcut(key))
        await settleLayout(host)
        XCTAssertEqual(other.visibleOrder.count, 2)
        XCTAssertNotEqual(other.selectedPage, oldPage)
        XCTAssertEqual(split.arrangedSubviews[0].frame.width, adjusted, accuracy: 2)
        XCTAssertEqual(other.presentedTaskID, draft.id)

        w.setContentSize(.init(width: 720, height: 760))
        state.windowHosting.open(.browser, from: w) { _ in XCTFail("Keep the narrow window") }
        await settleLayout(host)
        let selected = try XCTUnwrap(session.workspaceBrowserTabs.first { $0.workspaceID == other.selectedPage })
        let page = try XCTUnwrap(session.webView(for: selected.id))
        for _ in 0..<20 where page.window !== w { await settleLayout(host) }
        let chat = try XCTUnwrap(nativeViews(in: host).compactMap { $0 as? WKWebView }.first {
            $0.configuration.urlSchemeHandler(forURLScheme: WebUIResourceLocator.scheme) != nil
        })
        for _ in 0..<10 where chat.bounds.width > SidebarRailGeometry.agents.width + 1 { await settleLayout(host) }
        let a = chat.convert(chat.bounds, to: host), b = page.convert(page.bounds, to: host)
        XCTAssertTrue(chat.window === w)
        XCTAssertTrue(page.window === w, "The outgoing split item must not steal the newly selected page")
        XCTAssertTrue(other.isBrowserExpanded)
        XCTAssertFalse(primary.isBrowserExpanded)
        XCTAssertNil(other.expandedBrowserRailCollapsed)
        XCTAssertNil(other.requestedBalancedSplit)
        XCTAssertEqual(a.width, SidebarRailGeometry.agents.width, accuracy: 1)
        XCTAssertGreaterThan(b.height, host.bounds.height * 0.85)
        XCTAssertLessThanOrEqual(a.maxX, b.minX + 1)
        XCTAssertEqual(other.presentedTaskID, draft.id)
        XCTAssertEqual(other.visibleOrder.count, 3)
        w.setContentSize(.init(width: 1100, height: 760))
        await settleLayout(host)
        XCTAssertFalse(other.isBrowserExpanded)
        state.workspaceWindows.withWindow(other) { state.toggleBrowserExpansion() }
        await settleLayout(host)
        for width in [720, 1100] {
            w.setContentSize(.init(width: width, height: 760))
            await settleLayout(host)
            let previous = other.selectedPage, count = other.visibleOrder.count
            let rail = other.expandedBrowserRailCollapsed
            XCTAssertNotNil(rail)
            if width == 720 { XCTAssertTrue(state.windowHosting.handleReservedBrowserShortcut(key)) }
            else { state.windowHosting.open(.browser, from: w) { _ in XCTFail("Keep the expanded window") } }
            await settleLayout(host)
            XCTAssertEqual(other.expandedBrowserRailCollapsed, rail)
            XCTAssertNil(other.requestedBalancedSplit)
            XCTAssertEqual(other.visibleOrder.count, count + 1)
            XCTAssertNotEqual(other.selectedPage, previous)
            XCTAssertEqual(other.presentedTaskID, draft.id)
            let selected = try XCTUnwrap(session.workspaceBrowserTabs.first { $0.workspaceID == other.selectedPage })
            let web = try XCTUnwrap(session.webView(for: selected.id))
            XCTAssertIdentical(web.window, w)
            XCTAssertGreaterThan(web.bounds.width, CGFloat(width) * 0.65)
            XCTAssertGreaterThan(web.bounds.height, 500)
        }
        XCTAssertTrue(primary.order.isEmpty)
    }

    @MainActor
    func testSharedPanesReflowWithoutReplacingDraftOrBrowserOnResize() async throws {
        let prefs = isolatedTestPreferences()
        let session = EmbeddedBrowserSession(persistent: false, defaults: prefs)
        defer { session.shutdown() }
        let state = AppState(tasks: [], preferences: prefs, browserSession: session)
        let id = try session.createTab()
        let page = try XCTUnwrap(session.webView(for: id))
        let draft = state.presentNewAgent()
        state.isBrowserPresented = true
        let host = NSHostingView(rootView: WebWorkspaceView(state: state))
        let w = NSWindow(contentRect: .init(x: 0, y: 0, width: 1280, height: 760),
                         styleMask: [.titled, .resizable, .fullSizeContentView], backing: .buffered, defer: false)
        w.isReleasedWhenClosed = false
        w.contentView = host
        defer { w.close() }
        await settleLayout(host)
        let chat = try XCTUnwrap(nativeViews(in: host).compactMap { $0 as? WKWebView }.first {
            $0.configuration.urlSchemeHandler(forURLScheme: WebUIResourceLocator.scheme) != nil
        })
        let ready = await waitForScriptBool(on: chat, script: """
            (() => { const t = document.querySelector('#task-prompt'); if (!t) return false;
            t.value = 'unsent tiling fixture'; t.dispatchEvent(new Event('input', {bubbles:true})); return true })()
            """)
        XCTAssertTrue(ready)
        let fullHeight = page.bounds.height
        XCTAssertGreaterThan(fullHeight, host.bounds.height * 0.85)
        for width in [960, 656, 480, 961, 1280] {
            w.setContentSize(.init(width: CGFloat(width), height: 760))
            await settleLayout(host)
            if width < 961 {
                for _ in 0..<10 where chat.bounds.width > SidebarRailGeometry.agents.width + 1 { await settleLayout(host) }
            }
            let a = chat.convert(chat.bounds, to: host), b = page.convert(page.bounds, to: host)
            XCTAssertTrue(chat.window === w && page.window === w)
            XCTAssertTrue(session.webView(for: id) === page)
            XCTAssertEqual(b.height, fullHeight, accuracy: 1, "The browser should keep its height at width \(width)")
            XCTAssertLessThanOrEqual(a.maxX, b.minX + 1)
            XCTAssertTrue(state.workspaceTabs.browserSidePaneOpen)
            XCTAssertNil(state.workspaceTabs.expandedBrowserRailCollapsed, "Tiling must not persist an explicit expansion")
            if width < 961 {
                XCTAssertTrue(state.workspaceTabs.isBrowserExpanded)
                XCTAssertEqual(a.width, SidebarRailGeometry.agents.width, accuracy: 1)
                XCTAssertGreaterThan(b.width, CGFloat(width) * 0.8)
            } else {
                XCTAssertFalse(state.workspaceTabs.isBrowserExpanded)
                XCTAssertGreaterThan(a.width, 450)
                XCTAssertGreaterThan(b.width, 350)
            }
            XCTAssertEqual(state.workspaceTabs.presentedTaskID, draft.id)
            let kept = await waitForScriptBool(on: chat, script: "document.querySelector('#task-prompt')?.value === 'unsent tiling fixture'")
            XCTAssertTrue(kept)
        }
    }

    @MainActor
    func testBrowserViewportFollowsSplitPane() async throws {
        let session = EmbeddedBrowserSession(persistent: false)
        defer { session.shutdown() }
        let state = AppState(tasks: [], preferences: isolatedTestPreferences(), browserSession: session)
        let id = try session.createTab()
        let web = try XCTUnwrap(session.webView(for: id))
        web.loadHTMLString("""
            <!doctype html><meta name="viewport" content="width=device-width,initial-scale=1">
            <style>
                body { margin: 0 }
                button { position: fixed; right: 0; bottom: 0 }
                @media (max-width: 480px) { nav { display: none } }
            </style>
            <nav>Desktop navigation</nav><button>Continue</button>
            """, baseURL: nil)
        let hosting = NSHostingView(rootView: WebWorkspaceView(state: state))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1024, height: 740),
                              styleMask: [.borderless, .resizable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = hosting
        defer { window.close() }
        await settleLayout(hosting)
        state.isBrowserPresented = true
        await settleLayout(hosting)
        let split = try XCTUnwrap(nativeViews(in: hosting).compactMap { $0 as? NSSplitView }.first)
        let pane = try XCTUnwrap(split.arrangedSubviews.last)
        XCTAssertGreaterThanOrEqual(pane.bounds.width, 400, "Opening the pane should use the space available beside the chat")
        window.setContentSize(NSSize(width: 1440, height: 800))
        await settleLayout(hosting)
        for width: CGFloat in [360, 520, 730, 360] {
            split.setPosition(split.bounds.width - width - split.dividerThickness, ofDividerAt: 0)
            await settleLayout(hosting)
            XCTAssertEqual(pane.bounds.width, width, accuracy: 1)
            XCTAssertEqual(web.bounds.width, pane.bounds.width, accuracy: 1)
            XCTAssertEqual(web.visibleRect, web.bounds, "WebKit should only see the page area below the browser toolbar")
            let fits = await waitForScriptBool(on: web, script: """
                (() => {
                    const edge = document.querySelector('button')?.getBoundingClientRect();
                    return innerWidth === \(Int(width)) && visualViewport.width === innerWidth
                        && innerHeight === \(Int(web.bounds.height)) && edge?.right === innerWidth && edge.bottom === innerHeight
                        && document.elementFromPoint(innerWidth - 2, innerHeight - 2)?.tagName === 'BUTTON'
                        && (getComputedStyle(document.querySelector('nav')).display === 'none') === (innerWidth <= 480);
                })()
                """)
            XCTAssertTrue(fits, "The page should reflow with its controls inside the \(width)-point pane")
        }
    }

    @MainActor
    func testExplicitDesktopFitTracksNativePaneNotChangingPageContents() async throws {
        let session = EmbeddedBrowserSession(persistent: false)
        defer { session.shutdown() }
        let id = try session.createTab()
        let web = try XCTUnwrap(session.webView(for: id))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 423, height: 600),
                              styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let pane = try XCTUnwrap(window.contentView)
        try session.presentTab(id, in: pane)
        web.loadHTMLString("""
            <!doctype html><style>
            body { margin: 0 } .desktop { min-width: 780px }
            header { display: flex; justify-content: space-between }
            section { width: 100%; overflow: auto } article { width: 1400px }
            </style><body class="desktop"><header><b>Inbox</b><button>Compose</button></header>
            <section><article>Horizontally scrollable content</article></section>
            """, baseURL: nil)
        let rightEdgeWorks = """
            (() => {
                const button = document.querySelector('button');
                if (!button) return false;
                const r = button.getBoundingClientRect();
                return Math.abs(r.right - innerWidth) < 2
                    && document.elementFromPoint(r.x + r.width/2, r.y + r.height/2) === button;
            })()
            """
        let natural = await waitForScriptBool(on: web, script: "document.readyState === 'complete' && document.body.classList.contains('desktop') && innerWidth === 423")
        XCTAssertTrue(natural)
        XCTAssertEqual(web.pageZoom, 1)
        session.fitPageToPane(tabID: id)
        for width: CGFloat in [423, 360, 860, 520] {
            window.setContentSize(NSSize(width: width, height: 600))
            let fits = await waitForScriptBool(on: web, script: """
                Math.abs(innerWidth - \(Int(max(width, 780)))) <= 1 && \(rightEdgeWorks)
                """)
            XCTAssertTrue(fits, "Desktop controls should fit and receive pointer input at \(width) points")
        }

        _ = try await web.evaluateJavaScript("document.body.classList.remove('desktop')")
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertEqual(web.pageZoom, 520.0 / 780, accuracy: 0.002, "The fitted width is a snapshot, not a DOM subscription")
        _ = try await web.evaluateJavaScript("document.body.classList.add('desktop')")
        let refitted = await waitForScriptBool(on: web, script: "Math.abs(innerWidth - 780) <= 1 && \(rightEdgeWorks)")
        XCTAssertTrue(refitted)

        let renderWindow = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1024, height: 768),
                                    styleMask: .borderless, backing: .buffered, defer: false)
        renderWindow.isReleasedWhenClosed = false
        defer { renderWindow.close() }
        session.installModelRenderHost(try XCTUnwrap(renderWindow.contentView))
        let lease = try session.acquireToolRendering(tabID: id)
        let originalScale = await waitForScriptBool(on: web, script:
            "innerWidth === 1024 && getComputedStyle(document.documentElement).zoom === '1'")
        XCTAssertTrue(originalScale, "A background task should get its ordinary viewport and coordinates")
        session.releaseToolRendering(tabID: id, lease: lease)
        let presentedAgain = await waitForScriptBool(on: web, script: "Math.abs(innerWidth - 780) <= 1 && \(rightEdgeWorks)")
        XCTAssertTrue(presentedAgain)

        web.loadHTMLString("<!doctype html><style>body{margin:0}main{width:100vw}</style><main>Responsive</main>", baseURL: nil)
        let nextPageFits = await waitForScriptBool(on: web, script:
            "document.querySelector('main') && innerWidth === 520 && document.documentElement.scrollWidth === 520")
        XCTAssertTrue(nextPageFits, "The next page should choose its own layout at normal size")

        web.loadHTMLString("<!doctype html><style>html{zoom:.9}</style><p>New document</p>", baseURL: nil)
        let newPage = await waitForScriptBool(on: web, script:
            "innerWidth === 520 && document.querySelector('p') && Math.abs(parseFloat(getComputedStyle(document.documentElement).zoom) - .9) < .01")
        XCTAssertTrue(newPage, "Navigation should preserve the new document's own zoom")
    }

    @MainActor
    func testManualPageZoomOverridesExplicitFitAndFollowsOnlyItsTab() async throws {
        let session = EmbeddedBrowserSession(persistent: false)
        defer { session.shutdown() }
        let id = try session.createTab()
        let web = try XCTUnwrap(session.webView(for: id))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 480, height: 600),
                              styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let pane = try XCTUnwrap(window.contentView)
        try session.presentTab(id, in: pane)
        web.loadHTMLString("<!doctype html><style>body{margin:0;min-width:800px}</style><main>Wide page</main>", baseURL: nil)
        let ready = await waitForScriptBool(on: web, script: "document.readyState === 'complete' && !!document.querySelector('main')")
        XCTAssertTrue(ready)
        session.fitPageToPane(tabID: id)
        let fitted = await waitForScriptBool(on: web, script: "document.querySelector('main') && Math.abs(innerWidth - 800) <= 1")
        XCTAssertTrue(fitted)
        session.changePageZoom(.zoomIn, tabID: id)
        XCTAssertEqual(web.pageZoom, 0.67, accuracy: 0.001, "Start at the currently displayed scale")
        session.changePageZoom(.actualSize, tabID: id)
        window.setContentSize(NSSize(width: 560, height: 600))
        let actualSize = await waitForScriptBool(on: web, script: "innerWidth === 560 && document.body.scrollWidth >= 800")
        XCTAssertTrue(actualSize, "100% must survive a narrow pane and a fresh layout")
        session.changePageZoom(.zoomOut, tabID: id)
        XCTAssertEqual(web.pageZoom, 0.9, accuracy: 0.001)
        session.changePageZoom(.zoomIn, tabID: id)
        session.changePageZoom(.zoomIn, tabID: id)
        session.changePageZoom(.zoomIn, tabID: id)
        XCTAssertEqual(web.pageZoom, 1.25, accuracy: 0.001)

        let otherID = try session.createTab(requestsMobileSite: true)
        let other = try XCTUnwrap(session.webView(for: otherID))
        session.detachPresentedTab(id, from: pane)
        try session.presentTab(otherID, in: pane)
        XCTAssertEqual(other.pageZoom, 1)
        session.changePageZoom(.zoomOut, tabID: otherID)
        XCTAssertEqual(other.pageZoom, 0.9, accuracy: 0.001)
        session.detachPresentedTab(otherID, from: pane)
        try session.presentTab(id, in: pane)
        XCTAssertEqual(web.pageZoom, 1.25, accuracy: 0.001)
        web.loadHTMLString("<!doctype html><style>body{min-width:1000px}</style><p>New document</p>", baseURL: nil)
        let navigated = await waitForScriptBool(on: web, script: "document.querySelector('p') && innerWidth === 448")
        XCTAssertTrue(navigated, "Navigation must keep the tab's manual zoom")

        let renderWindow = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1024, height: 768),
                                    styleMask: .borderless, backing: .buffered, defer: false)
        renderWindow.isReleasedWhenClosed = false
        defer { renderWindow.close() }
        session.installModelRenderHost(try XCTUnwrap(renderWindow.contentView))
        let lease = try session.acquireToolRendering(tabID: id)
        XCTAssertEqual(web.pageZoom, 1, "An agent borrows the ordinary unscaled viewport")
        session.changePageZoom(.zoomOut, tabID: id)
        XCTAssertEqual(web.pageZoom, 1)
        session.releaseToolRendering(tabID: id, lease: lease)
        XCTAssertEqual(web.pageZoom, 1.25, accuracy: 0.001)
    }

    func testPageZoomBoundsAndReset() {
        var scale: CGFloat = 1
        for _ in 0..<30 { scale = BrowserPageZoomCommand.zoomIn.scale(from: scale) }
        XCTAssertEqual(scale, 5)
        for _ in 0..<30 { scale = BrowserPageZoomCommand.zoomOut.scale(from: scale) }
        XCTAssertEqual(scale, 0.25)
        XCTAssertEqual(BrowserPageZoomCommand.actualSize.scale(from: scale), 1)
    }

    @MainActor
    func testFittedInboxUsesFullHeightAndCanScrollToItsLastRow() async throws {
        let session = EmbeddedBrowserSession(persistent: false)
        defer { session.shutdown() }
        let id = try session.createTab()
        let web = try XCTUnwrap(session.webView(for: id))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 423, height: 527),
                              styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        try session.presentTab(id, in: XCTUnwrap(window.contentView))
        web.loadHTMLString("""
            <!doctype html><style>
            html,body { margin:0; overflow:hidden } body { min-width:780px }
            main { display:flex; flex-direction:column } section { flex:1; overflow:auto }
            article { height:3000px } footer { height:32px }
            #css-viewport { position:absolute; top:0; width:1px; height:100dvh; visibility:hidden }
            </style><div id="css-viewport"></div><main><section><article></article><button>Last row</button></section><footer>Footer</footer></main>
            <script>
            const sizeInbox = () => document.querySelector('main').style.height = innerHeight + 'px';
            addEventListener('resize', sizeInbox); sizeInbox();
            </script>
            """, baseURL: nil)
        let ready = await waitForScriptBool(on: web, script: "document.readyState === 'complete' && !!document.querySelector('footer')")
        XCTAssertTrue(ready)
        session.fitPageToPane(tabID: id)
        for (width, height) in [(423, 527), (423, 700), (360, 527), (850, 600)] {
            window.setContentSize(NSSize(width: width, height: height))
            let scale = min(1, Double(width) / 780)
            let reachesBottom = await waitForScriptBool(on: web, script: """
                (() => {
                    const section = document.querySelector('section'), footer = document.querySelector('footer');
                    if (!section || !footer) return false;
                    section.scrollTop = section.scrollHeight;
                    const row = document.querySelector('button'), r = row.getBoundingClientRect();
                    const cssHeight = document.querySelector('#css-viewport').getBoundingClientRect().height;
                    return Math.abs(innerHeight * \(scale) - \(height)) <= 1
                        && Math.abs(cssHeight * \(scale) - \(height)) <= 1
                        && Math.abs(footer.getBoundingClientRect().bottom * \(scale) - \(height)) <= 1
                        && document.elementFromPoint(20, innerHeight - 2) === footer && section.scrollTop > 0
                        && document.elementFromPoint(r.x + r.width/2, r.y + r.height/2) === row;
                })()
                """)
            XCTAssertTrue(reachesBottom, "Last row and footer should be reachable in a \(width) × \(height) pane")
        }
    }

    @MainActor
    func testSettingsOpensNativeAccessModeChooserAndYieldsToApproval() async throws {
        let prefs = isolatedTestPreferences()
        let session = EmbeddedBrowserSession(persistent: false, defaults: prefs)
        defer { session.shutdown() }
        let state = AppState(tasks: [], preferences: prefs, browserSession: session)
        let hosting = NSHostingView(rootView: WebWorkspaceView(state: state))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1024, height: 740),
                              styleMask: [.titled, .resizable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = hosting
        window.orderBack(nil)
        defer { window.close() }
        await settleLayout(hosting)
        let web = try XCTUnwrap(nativeViews(in: hosting).compactMap { $0 as? WKWebView }.first)
        let row = "document.querySelector('button[aria-label^=\"Change access mode:\"]')"
        let bridge = "window.webkit.messageHandlers.localCodex"
        let ready = await waitForScriptBool(on: web, script: "Boolean(document.querySelector('#root button'))")
        XCTAssertTrue(ready)
        _ = try await web.evaluateJavaScript("\(bridge).postMessage({action:'showAccessModeSettings'}); true")
        await settleLayout(hosting)
        XCTAssertNil(window.attachedSheet)

        XCTAssertTrue(state.presentSettings())
        let rowReady = await waitForScriptBool(on: web, script: "\(row)?.textContent === 'Ask every time'")
        XCTAssertTrue(rowReady)
        _ = try await web.evaluateJavaScript("""
            \(bridge).postMessage({action:'setAccessMode',value:'fullAccess'});
            \(bridge).postMessage({action:'showAccessModeSettings',value:'fullAccess'}); true
            """)
        await settleLayout(hosting)
        XCTAssertNil(window.attachedSheet)
        XCTAssertEqual(state.accessMode, .askEveryTime)

        _ = try await web.evaluateJavaScript("\(row).click()")
        let deadline = ContinuousClock.now + .seconds(4)
        while window.attachedSheet == nil, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertNotNil(window.attachedSheet)
        XCTAssertEqual(state.accessMode, .askEveryTime, "Opening the chooser must not change access")

        let request = ActionApprovalRequest(id: "settings-test", taskID: nil, kind: .command,
                                            title: "Fixture", summary: "Fixture", details: "")
        state.apply(.approvalRequested(request))
        let dismissed = ContinuousClock.now + .seconds(4)
        while window.attachedSheet != nil, ContinuousClock.now < dismissed {
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertNil(window.attachedSheet)
        XCTAssertNil(state.presentedSheet)
        XCTAssertEqual(state.presentedApproval, request)
    }

    @MainActor
    func testInstalledCLIPickerLoadsSignedInModelsOnOpen() async throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["COMPUTA_LIVE_CODEX_CLI"] == "1",
                          "Requires the installed signed-in Codex CLI.")
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ComputaCLIPicker-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        var config = CodexAppServerRuntime.Configuration.localQwen
        config.codexHomePath = root.path
        config.workspacePath = root.appendingPathComponent("Workspace").path
        let runtime = SelectableCodexRuntime(configuration: config)
        let prefs = isolatedTestPreferences()
        let session = EmbeddedBrowserSession(persistent: false, defaults: prefs)
        let state = AppState(tasks: [], runtime: runtime, preferences: prefs, browserSession: session)
        let hosting = NSHostingView(rootView: WebWorkspaceView(state: state))
        hosting.frame = NSRect(x: 0, y: 0, width: 1280, height: 820)
        let window = NSWindow(contentRect: hosting.frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = hosting
        defer { window.close(); session.shutdown() }
        hosting.layoutSubtreeIfNeeded()
        state.startRuntimeIfNeeded()
        do {
            let deadline = ContinuousClock.now + .seconds(30)
            while ContinuousClock.now < deadline {
                if case .connected = state.connectionState { break }
                try await Task.sleep(for: .milliseconds(50))
            }
            state.createTask()
            let web = try XCTUnwrap(nativeViews(in: hosting).compactMap { $0 as? WKWebView }.first)
            let trigger = "document.querySelector('.model-selector-trigger:not([disabled])')"
            let ready = await waitForScriptBool(on: web, script: "Boolean(" + trigger + ")")
            XCTAssertTrue(ready)
            _ = try await web.evaluateJavaScript(trigger + ".dispatchEvent(new KeyboardEvent('keydown', {key:'Enter', bubbles:true}))")
            let provider = "document.querySelector('.model-provider-option[data-provider=codex]')"
            let listed = await waitForScriptBool(on: web, script: "Boolean(" + provider + ")")
            XCTAssertTrue(listed)
            _ = try await web.evaluateJavaScript(provider + ".click()")
            let radios = "document.querySelectorAll('.model-selector-submenu [role=menuitemradio]')"
            let loaded = await waitForScriptBool(on: web, script: radios + ".length > 0")
            XCTAssertTrue(loaded, state.installedCLIError ?? "Opening the provider should load its catalog")
            let labels = try await web.evaluateJavaScript("Array.from(" + radios + ", item => item.textContent.trim())") as? [String]
            XCTAssertEqual(labels, state.installedCLIOptions.map { String($0.label.dropFirst("Codex CLI / ".count)) })
            let liveModel = ProcessInfo.processInfo.environment["COMPUTA_LIVE_CODEX_CLI_MODEL"]
            let options = state.installedCLIOptions
            let index: Int
            if let liveModel {
                index = try XCTUnwrap(options.firstIndex { InstalledCodexCLI.slug($0.id) == liveModel }, "Requested model missing from picker")
            } else {
                index = try XCTUnwrap(options.indices.last)
            }
            let expected = options[index]
            print("Kolmogor picker models: " + (labels ?? []).joined(separator: ", "))
            _ = try await web.evaluateJavaScript("Array.from(" + radios + ")[\(index)].click()")
            let closed = await waitForScriptBool(on: web, script: "!document.querySelector('.model-selector-content')")
            XCTAssertTrue(closed)
            XCTAssertEqual(state.selectedTask?.model, expected.id)
            if liveModel != nil {
                _ = try await web.evaluateJavaScript("""
                    (() => {
                        const field = document.querySelector('textarea[aria-label="Task prompt"]');
                        Object.getOwnPropertyDescriptor(HTMLTextAreaElement.prototype, 'value').set.call(field, 'hi');
                        field.dispatchEvent(new Event('input', {bubbles: true}));
                    })()
                    """)
                let send = #"document.querySelector('button[aria-label="Send prompt"]:not(:disabled)')"#
                let enabled = await waitForScriptBool(on: web, script: "Boolean(" + send + ")")
                XCTAssertTrue(enabled)
                _ = try await web.evaluateJavaScript(send + ".click()")
                let deadline = ContinuousClock.now + .seconds(90)
                while state.selectedTask?.status != .completed, ContinuousClock.now < deadline {
                    if state.selectedTask?.status == .failed { break }
                    try await Task.sleep(for: .milliseconds(100))
                }
                let task = try XCTUnwrap(state.selectedTask)
                XCTAssertEqual(task.status, .completed, task.entries.last?.body ?? "")
                XCTAssertEqual(task.model, expected.id)
                let reply = try XCTUnwrap(task.entries.last { $0.kind == .assistant && !$0.body.isEmpty })
                let rendered = await waitForScriptBool(on: web, script: "Boolean(document.querySelector('.assistant-message')?.innerText.trim())")
                XCTAssertTrue(rendered)
                print("Kolmogor live UI: \(expected.label) | user=hi | reply=\(reply.body)")
            }
        } catch { _ = await state.shutdownRuntime(); throw error }
        _ = await state.shutdownRuntime()
    }

    @MainActor
    func testColdCLIPickerForBoundCodexChatWhenAnotherAgentRuns() async throws {
        for provider in [ProviderCLI.claude, .antigravity] {
            try await exerciseCLISwitch(provider, otherRunning: true, installed: false)
        }
    }

    @MainActor
    func testColdCLIPickerForBoundCodexChatWhenIdle() async throws {
        for provider in [ProviderCLI.claude, .antigravity] {
            try await exerciseCLISwitch(provider, otherRunning: false, installed: false)
        }
    }

    @MainActor
    func testInstalledCLIPickerSwitchFromBoundCodexChat() async throws {
        let provider = ProcessInfo.processInfo.environment["KOLMOGOR_TEST_CLI_SWITCH"].flatMap(ProviderCLI.init(rawValue:))
        guard let target = provider else { throw XCTSkip("Opt-in: requires a local CLI account.") }
        try await exerciseCLISwitch(target, otherRunning: true, installed: true)
    }

    @MainActor
    func testInstalledSignedOutCLIPickerPreservesCurrentCodexChat() async throws {
        let provider = ProcessInfo.processInfo.environment["KOLMOGOR_TEST_SIGNED_OUT_CLI"].flatMap(ProviderCLI.init(rawValue:))
        guard let target = provider else { throw XCTSkip("Opt-in: requires a signed-out local CLI.") }
        try await exerciseCLISwitch(target, otherRunning: false, installed: true, expectSignedOut: true)
    }

    @MainActor
    private func exerciseCLISwitch(_ provider: ProviderCLI, otherRunning: Bool, installed: Bool, expectSignedOut: Bool = false) async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let codex = "cli/codex/model/fixture"
        let model = provider.route + "/model/fixture"
        var config = CodexAppServerRuntime.Configuration.localQwen
        config.codexHomePath = directory.path
        let recorder = SwitchRecordingRuntime(providerModels: [provider: [
            LocalModelOption(id: model, label: provider.name + " / Fixture", detail: "", highMemory: false,
                             thinkingEfforts: ["low","high"], defaultThinkingEffort: "low")
        ]])
        let runtime: any AgentRuntimeClient = installed ? SelectableCodexRuntime(configuration: config) : recorder
        let workspace = directory.appendingPathComponent("workspace", isDirectory: true)
        try FileManager.default.createDirectory(at: workspace, withIntermediateDirectories: true)
        let marker = "SWITCH-" + UUID().uuidString.prefix(8)
        let chat = AgentTask(runtimeThreadID: UUID().uuidString.lowercased(), title: "Disposable Codex chat",
                             summary: "", status: .completed, workspace: workspace.path, model: codex,
                             entries: [.init(kind: .user, title: "You", body: "Previous fixture turn: " + marker)])
        let other = AgentTask(title: "Other agent", summary: "", status: .running, workspace: directory.path, model: codex)
        let prefs = isolatedTestPreferences()
        let session = EmbeddedBrowserSession(persistent: false, defaults: prefs)
        defer { session.shutdown() }
        let state = AppState(tasks: otherRunning ? [chat, other] : [chat], runtime: runtime, preferences: prefs,
                             browserSession: session, modelSwitchTranscriptStore: .init(directory: directory.appendingPathComponent("switch")))
        state.selectTask(chat.id)
        let hosting = NSHostingView(rootView: WebWorkspaceView(state: state))
        let window = NSWindow(contentRect: .init(x: 0,y: 0,width: 1200,height: 800),
                              styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = hosting
        defer { window.close() }
        await settleLayout(hosting)
        let web = try XCTUnwrap(nativeViews(in: hosting).compactMap { $0 as? WKWebView }.first {
            $0.configuration.urlSchemeHandler(forURLScheme: WebUIResourceLocator.scheme) != nil
        })
        func require(_ expression: String) async throws {
            let found = await waitForScriptBool(on: web, script: "Boolean(" + expression + ")")
            _ = try XCTUnwrap(found ? true : nil, "\(provider.name): \(expression)")
        }
        do {
            let trigger = "document.querySelector('.model-picker:not([disabled])')"
            try await require(trigger)
            _ = try await web.evaluateJavaScript(trigger + ".dispatchEvent(new KeyboardEvent('keydown',{key:'Enter',bubbles:true}))")
            let group = "Array.from(document.querySelectorAll('.model-provider-option')).find(el=>el.textContent.trim()==='\(provider.name)')"
            try await require(group)
            _ = try await web.evaluateJavaScript(group + ".click()")
            let deadline = ContinuousClock.now + .seconds(installed ? 65 : 3)
            while ContinuousClock.now < deadline,
                  let status = state.providerCLISetups.first(where: { $0.route == provider.route }),
                  !status.connected, status.detail == nil {
                try await Task.sleep(for: .milliseconds(50))
            }
            let status = try XCTUnwrap(state.providerCLISetups.first(where: { $0.route == provider.route }))
            if expectSignedOut {
                XCTAssertFalse(status.connected)
                XCTAssertEqual(status.checkStatus, .signInRequired)
                try await require("Array.from(document.querySelectorAll('.model-selector-submenu [role=menuitem]:not([aria-disabled=true])')).some(el=>el.textContent.trim()==='Sign in with \(provider.name)…')")
                XCTAssertFalse(state.modelOptions.contains { $0.id.hasPrefix(provider.route + "/model/") && $0.available != false })
                XCTAssertEqual(state.selectedTask?.model, codex)
                XCTAssertEqual(state.selectedTask?.entries, chat.entries)
                _ = await runtime.shutdown()
                return
            }
            _ = try XCTUnwrap(status.connected ? true : nil, "\(provider.name) catalog not loaded: \(status.detail ?? "check did not complete")")
            let choices = state.modelOptions.filter { $0.id.hasPrefix(provider.route + "/model/") }
            let choice = try XCTUnwrap(choices.first)
            let label = String(choice.label.split(separator: " / ").last ?? "")
            let labelJSON = String(decoding: try JSONEncoder().encode(label), as: UTF8.self)
            let row = "Array.from(document.querySelectorAll('.model-selector-submenu [role^=menuitem]')).find(el=>el.textContent.trim()===\(labelJSON))"
            try await require(row)
            _ = try await web.evaluateJavaScript(row + ".click()")
            if let effort = choice.thinkingEfforts?.last {
                let literal = String(decoding: try JSONEncoder().encode(effort), as: UTF8.self)
                let item = "Array.from(document.querySelectorAll('.model-selector-submenu [role=menuitemradio]')).find(el=>el.textContent.trim().toLowerCase()===\(literal).replace('xhigh','extra high').replaceAll('_',' '))"
                try await require(item)
                _ = try await web.evaluateJavaScript(item + ".click()")
            }
            try await require("!document.querySelector('.model-selector-content')")
            XCTAssertEqual(state.selectedTask?.model, choice.id)
            XCTAssertEqual(state.selectedTask?.thinkingEffort, choice.thinkingEfforts?.last)
            XCTAssertEqual(state.selectedTask?.runtimeThreadID, chat.runtimeThreadID, "A picker change alone must not start another session")
            XCTAssertEqual(state.selectedTask?.entries, chat.entries)
            XCTAssertTrue(state.needsCrossProviderHandoff(for: try XCTUnwrap(state.selectedTask)))
            if otherRunning {
                XCTAssertFalse(state.canRefreshWebsiteModels)
                XCTAssertFalse(state.setTaskModel(choice.id, taskID: other.id))
            }
            if !installed {
                let accepted = await state.submit(prompt: "Continue fixture", toTaskID: chat.id)
                XCTAssertTrue(accepted)
                let submission = await recorder.lastSubmission()
                XCTAssertEqual(submission?.modelID, choice.id)
                XCTAssertTrue(submission?.prompt.contains(marker) == true)
            } else if ProcessInfo.processInfo.environment["KOLMOGOR_TEST_CLI_SWITCH_REPLY"] == "1" {
                // Opt in separately to spending a live provider turn. Only a generated
                // marker and a disposable transcript/workspace are sent.
                let events = runtime.events()
                let listener = Task { @MainActor in
                    for await event in events { state.apply(event) }
                }
                defer { listener.cancel() }
                let accepted = await state.submit(prompt: "Reply with exactly the SWITCH- marker from my previous message. Do not use tools.",
                                                  toTaskID: chat.id)
                _ = try XCTUnwrap(accepted ? true : nil, state.selectedTask?.entries.last?.body ?? "Not accepted")
                let deadline = ContinuousClock.now + .seconds(90)
                while [.running, .waiting].contains(state.selectedTask?.status), ContinuousClock.now < deadline {
                    guard state.pendingApprovals.isEmpty else { throw AgentCLIError.protocolError("Unexpected approval in no-tool test") }
                    try await Task.sleep(for: .milliseconds(50))
                }
                let finished = try XCTUnwrap(state.selectedTask)
                XCTAssertEqual(finished.id, chat.id)
                XCTAssertEqual(finished.model, choice.id)
                XCTAssertEqual(finished.status, .completed, finished.entries.last?.body ?? "No reply")
                XCTAssertEqual(finished.entries.last(where: { $0.kind == .assistant })?.body.trimmingCharacters(in: .whitespacesAndNewlines), marker)
            }
            XCTAssertFalse(window.isVisible)
        } catch { _ = await runtime.shutdown(); throw error }
        _ = await runtime.shutdown()
    }

    /// Use the shipping WebKit UI and native bridge with empty preferences and
    /// an ephemeral browser. Only provider authentication/discovery is simulated.
    @MainActor
    func testFirstLaunchProviderPickerConnectsAndSelectsOnlyAccountModels() async throws {
        let prefs = isolatedTestPreferences()
        let session = EmbeddedBrowserSession(persistent: false, defaults: prefs)
        defer { session.shutdown() }
        @MainActor final class Account {
            var signedIn = false
            var kimiSignedIn = false
        }
        let account = Account()
        let choice = syntheticWebsiteChoice(provider: "chatgpt", key: "new", label: "High")
        let state = AppState(tasks: [], preferences: prefs, browserSession: session, websiteModelDiscovery: { provider in
            if provider == "kimi", account.kimiSignedIn { return [syntheticKimiChoice] }
            guard account.signedIn, provider == "chatgpt" else { throw EmbeddedWebModelTransport.Failure.signInRequired }
            return [choice]
        }, websiteModeDiscovery: { _ in throw EmbeddedWebModelTransport.Failure.signInRequired })
        let hosting = NSHostingView(rootView: WebWorkspaceView(state: state))
        hosting.frame = NSRect(x: 0, y: 0, width: 1280, height: 820)
        let window = NSWindow(contentRect: hosting.frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = hosting
        defer { window.close() }
        hosting.layoutSubtreeIfNeeded()
        let web = try XCTUnwrap(nativeViews(in: hosting).compactMap { $0 as? WKWebView }.first)
        func requireDOM(_ expression: String, line: UInt = #line) async throws {
            let ready = await waitForScriptBool(on: web, script: expression)
            _ = try XCTUnwrap(ready ? true : nil, "Missing expected picker state: \(expression)", line: line)
        }
        func openMenu(_ provider: String) async throws {
            try await requireDOM("Boolean(document.querySelector('.model-selector-trigger:not([disabled])'))")
            _ = try await web.evaluateJavaScript("""
                document.querySelector('.model-selector-trigger').dispatchEvent(new KeyboardEvent('keydown', {key:'Enter', bubbles:true}))
                """)
            let expectedProviders = ["ChatGPT", "Gemini", "Claude", "Grok", "Kimi", "Qwen", "DeepSeek", "Codex CLI"]
                + ProviderCLI.allCases.map(\.name)
            try await requireDOM("document.querySelectorAll('.model-provider-option').length === \(expectedProviders.count)")
            let names = try await web.evaluateJavaScript("Array.from(document.querySelectorAll('.model-provider-name'), e => e.textContent)")
            XCTAssertEqual(names as? [String], expectedProviders)
            _ = try await web.evaluateJavaScript("document.querySelector('.model-provider-option[data-provider=\"\(provider)\"]').click()")
            try await requireDOM("Boolean(document.querySelector('.model-selector-submenu'))")
        }
        try await openMenu("chatgpt")
        let submenu = "document.querySelector('.model-selector-submenu')"
        try await requireDOM("\(submenu)?.querySelector('[role=menuitem]')?.textContent === 'Sign in to ChatGPT' && !\(submenu)?.querySelector('[role=menuitemradio]')")
        _ = try await web.evaluateJavaScript("\(submenu).querySelector('[role=menuitem]').click()")
        try await requireDOM("!document.querySelector('.model-selector-content')")
        let deadline = ContinuousClock.now + .seconds(5)
        while session.setupTab(for: .chatgpt) == nil, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(20)) }
        let tab = try XCTUnwrap(session.setupTab(for: .chatgpt))
        XCTAssertTrue(state.isBrowserPresented)
        XCTAssertNil(session.browserToolTab(id: tab.id))
        session.webView(for: tab.id)?.stopLoading()
        state.connectModelProvider(route: "browser/chatgpt")
        XCTAssertEqual(session.humanTabs.map(\.id), [tab.id])
        await state.loadSignedInModels(tabID: tab.id)
        guard case .signInRequired = state.websiteModelSetupStatus(for: "chatgpt") else { return XCTFail("Signed-out discovery offered models") }
        XCTAssertFalse(state.setDefaultModel(choice.modelID))

        account.signedIn = true
        state.isBrowserPresented = false
        try await openMenu("chatgpt")
        try await requireDOM("\(submenu)?.querySelector('[role=menuitem]:last-child')?.textContent === 'Check again'")
        _ = try await web.evaluateJavaScript("\(submenu).querySelector('[role=menuitem]:last-child').click()")
        try await requireDOM("\(submenu)?.querySelectorAll('[role=menuitemradio]').length === 1 && \(submenu)?.textContent.includes('High')")
        _ = try await web.evaluateJavaScript("\(submenu).querySelector('[role=menuitemradio]').click()")
        try await requireDOM("document.querySelector('.model-selector-trigger')?.textContent.includes('High')")
        XCTAssertEqual(state.websiteModelSetupStatus(for: "chatgpt"), .loaded(1))
        XCTAssertFalse(state.isBrowserPresented)
        XCTAssertEqual(session.humanTabs.map(\.id), [tab.id])
        XCTAssertEqual(state.defaultModel, choice.modelID)
        state.createTask()
        XCTAssertEqual(state.selectedTask?.model, choice.modelID)
        XCTAssertEqual(WebsiteModelCatalog.load(from: prefs), [choice])

        await state.refreshWebsiteModels(provider: "kimi")
        try await openMenu("kimi")
        let kimiAction = "\(submenu)?.querySelector('[role=menuitem]')"
        try await requireDOM("\(kimiAction)?.textContent === 'Sign in to Kimi'")
        _ = try await web.evaluateJavaScript("\(kimiAction).click()")
        try await requireDOM("!document.querySelector('.model-selector-content')")
        let kimiTab = try XCTUnwrap(session.setupTab(for: .kimi))
        session.webView(for: kimiTab.id)?.stopLoading()
        account.kimiSignedIn = true
        await state.loadSignedInModels(tabID: kimiTab.id)
        state.isBrowserPresented = false
        try await openMenu("kimi")
        try await requireDOM("\(submenu)?.querySelectorAll('[role=menuitemradio]').length === 1 && \(kimiAction)?.textContent === 'Manage Kimi sign-in'")
        _ = try await web.evaluateJavaScript("\(kimiAction).click()")
        try await requireDOM("!document.querySelector('.model-selector-content')")
        XCTAssertTrue(state.isBrowserPresented)
        XCTAssertEqual(session.selectedTabID, kimiTab.id)
        state.isBrowserPresented = false

        await state.refreshWebsiteModels(provider: "qwen")
        try await openMenu("qwen")
        try await requireDOM("\(submenu)?.querySelector('[role=menuitem]')?.textContent === 'Sign in to Qwen'")
    }

    /// Native task selection resets review to Last turn. Exercise the compiled
    /// Octane select as well as the native state, without desktop input.
    @MainActor
    func testReviewScopeSelectResetsWhenSwitchingTasks() async throws {
        let session = EmbeddedBrowserSession(persistent: false)
        defer { session.shutdown() }
        let tasks = ["review-first", "review-second"].map { id in
            AgentTask(id: id, title: id, summary: "", status: .draft,
                      workspace: "", model: "local")
        }
        let state = AppState(tasks: tasks, preferences: isolatedTestPreferences(), browserSession: session)
        state.isReviewPresented = true
        await state.refreshReview(taskID: tasks[0].id)
        let hosting = NSHostingView(rootView: WebWorkspaceView(state: state))
        hosting.frame = NSRect(x: 0, y: 0, width: 1080, height: 820)
        let window = NSWindow(contentRect: hosting.frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = hosting
        defer { window.close() }
        hosting.layoutSubtreeIfNeeded()
        let chat = try XCTUnwrap(nativeViews(in: hosting).compactMap { $0 as? WKWebView }.first)
        let selector = "document.querySelector('select[aria-label=\"Changes scope\"]')"
        let ready = await waitForScriptBool(on: chat, script: "\(selector)?.value === 'lastTurn'")
        XCTAssertTrue(ready)

        for scope in [FileReviewScope.unstaged, .staged, .branch, .commit] {
            // Match the user path: a native select edits its DOM value before
            // the asynchronous WebKit bridge delivers the scope to AppState.
            _ = try await chat.evaluateJavaScript("""
                (() => {
                    const select = \(selector);
                    select.value = '\(scope.rawValue)';
                    select.dispatchEvent(new Event('input', { bubbles: true }));
                    select.dispatchEvent(new Event('change', { bubbles: true }));
                })()
                """)
            let deadline = ContinuousClock.now + .seconds(5)
            while state.review?.scope != scope, ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(20))
            }
            XCTAssertEqual(state.review?.scope, scope, "The real web bridge must receive the selection")
            let selected = await waitForScriptBool(on: chat, script: "\(selector)?.value === '\(scope.rawValue)'")
            XCTAssertTrue(selected, "The select must reflect the native scope")
            state.selectTask(tasks[1].id)
            let reset = await waitForScriptBool(on: chat, script: "\(selector)?.value === 'lastTurn' && document.querySelector('.review-scope-note')?.textContent.includes('Recorded edits') === true")
            XCTAssertEqual(state.review?.scope, .lastTurn)
            XCTAssertTrue(reset, "Switching from \(scope.rawValue) must reset both the select and its explanation")
            // Native accessibility selection can deliver the select's commit
            // event without a separate input event. That must still reach the
            // current task, rather than leave DOM and native scope divergent.
            _ = try await chat.evaluateJavaScript("""
                (() => {
                    const select = \(selector);
                    select.value = '\(scope.rawValue)';
                    select.dispatchEvent(new Event('change', { bubbles: true }));
                })()
                """)
            let secondDeadline = ContinuousClock.now + .seconds(5)
            while state.review?.scope != scope, ContinuousClock.now < secondDeadline {
                try await Task.sleep(for: .milliseconds(20))
            }
            XCTAssertEqual(state.review?.scope, scope, "The selection after switching must target the current task")
            state.selectTask(tasks[0].id)
            let restored = await waitForScriptBool(on: chat, script: "\(selector)?.value === 'lastTurn'")
            XCTAssertTrue(restored)
        }
        XCTAssertFalse(window.isVisible)
        XCTAssertFalse(window.isKeyWindow)
    }

    @MainActor
    func testSettingsFooterReservesOnlySidebarSpaceAtEachWidth() async throws {
        let session = EmbeddedBrowserSession(persistent: false)
        defer { session.shutdown() }
        let state = AppState(tasks: [AgentTask(title: "Layout", summary: "", status: .draft, workspace: "", model: "local")],
                             preferences: isolatedTestPreferences(), browserSession: session)
        let hosting = NSHostingView(rootView: WebWorkspaceView(state: state))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1280, height: 720),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = hosting
        defer { window.close() }
        hosting.layoutSubtreeIfNeeded()
        let chat = try XCTUnwrap(nativeViews(in: hosting).compactMap { $0 as? WKWebView }.first)
        for width in [1280, 900, 640] {
            window.setContentSize(NSSize(width: width, height: 720))
            hosting.layoutSubtreeIfNeeded()
            let fits = await waitForScriptBool(on: chat, script: """
                (() => {
                    const sidebar = document.querySelector('.sidebar')?.getBoundingClientRect();
                    const list = document.querySelector('.task-list')?.getBoundingClientRect();
                    const composer = document.querySelector('.composer-zone')?.getBoundingClientRect();
                    const add = document.querySelector('.agent-rail-add')?.getBoundingClientRect();
                    return innerWidth === \(width) && innerHeight === 720 && Math.abs(sidebar?.width - \(BrowserChromeMetrics.expandedRailWidth)) < 0.5
                        && add?.top >= list?.bottom && add?.bottom <= sidebar.bottom - 34 && composer?.bottom === innerHeight
                        && !!document.elementFromPoint(sidebar.right + 3, innerHeight - 2)?.closest('.workspace');
                })()
                """)
            XCTAssertTrue(fits, "The Settings footer should end at the sidebar edge at window width \(width)")
        }
    }

    /// Render both shipping rails without ordering a window or borrowing the real user's workspace.
    @MainActor
    func testAgentAndBrowserRailVisualParityOffscreen() async throws {
        let prefs = isolatedTestPreferences()
        let session = EmbeddedBrowserSession(persistent: false, defaults: prefs)
        defer { session.shutdown() }
        let tasks = ["Notes", "Research", "Design"].map { AgentTask(title: $0, summary: "", status: .completed, workspace: "", model: "local") }
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let avatars = AgentAvatarStore(directory: directory)
        let state = AppState(tasks: tasks, preferences: prefs, browserSession: session, agentAvatarStore: avatars)
        for task in tasks { state.workspaceTabs.open(.agent(task.id)) }
        let site = try InitialRequestHTTPFixture(finalStatus: 200, finalHTML: "<title>Reference</title>", iconPath: "/favicon.ico")
        defer { site.stop() }
        session.enableWorkspaceFavicons()
        let url = try await site.start()
        let id = try session.createTab(url: url.appendingPathComponent("human/final"))
        let page = try XCTUnwrap(session.humanTab(id: id))
        let deadline = ContinuousClock.now + .seconds(6)
        while page.favicon == nil, .now < deadline { try await Task.sleep(for: .milliseconds(25)) }
        // Use exactly the same normalized PNG on both surfaces so the colored
        // ink in the captures is directly comparable, independent of import.
        let icon = try XCTUnwrap(page.favicon)
        let filename = UUID().uuidString.lowercased() + ".png"
        try icon.write(to: directory.appendingPathComponent(filename))
        _ = try state.setAgentAvatar(id: tasks[2].id, filename: filename)
        state.selectTask(tasks[2].id)
        state.usesVerticalBrowserTabs = true
        state.isBrowserPresented = true
        state.appearance = .light
        let host = NSHostingView(rootView: WebWorkspaceView(state: state))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1280, height: 650),
                              styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
                              backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        defer { window.close() }
        await settleLayout(host)
        let chat = try XCTUnwrap(nativeViews(in: host).compactMap { $0 as? WKWebView }.first {
            $0.configuration.urlSchemeHandler(forURLScheme: WebUIResourceLocator.scheme) != nil
        })
        let ready = await waitForScriptBool(on: chat, script: "document.querySelector('.task-row.selected img')?.naturalWidth > 0")
        XCTAssertTrue(ready)
        let toggle = try XCTUnwrap(window.titlebarAccessoryViewControllers.compactMap {
            $0.view as? NSHostingView<SidebarTitlebarToggle>
        }.first)
        let zoom = try XCTUnwrap(window.standardWindowButton(.zoomButton))
        XCTAssertGreaterThanOrEqual(toggle.convert(toggle.bounds, to: nil).minX, zoom.convert(zoom.bounds, to: nil).maxX)
        let geometry = """
          (() => {
            const q = s => document.querySelector(s), rect = s => q(s).getBoundingClientRect();
            const row = rect('.task-row.selected'), icon = rect('.task-row.selected .agent-avatar'),
              plus = q('.sidebar [aria-label="New agent"]')?.getBoundingClientRect(),
              list = [...document.querySelectorAll('.task-row')].at(-1).getBoundingClientRect();
            return [rect('.sidebar').width, row.width, row.height, icon.x, icon.y, icon.width, icon.height,
              parseFloat(getComputedStyle(q('.task-row.selected')).borderRadius), plus ? plus.y - list.bottom : -100,
              rect('.task-row .agent-avatar-default svg').width];
          })()
          """
        var reference: [Double]?
        for (mode, compact) in [("light", false), ("light", true), ("dark", false), ("dark", true)] {
            state.appearance = mode == "dark" ? .dark : .light
            window.appearance = NSAppearance(named: mode == "dark" ? .darkAqua : .aqua)
            state.keepsVerticalBrowserTabsExpanded = !compact
            state.isTaskSidebarCollapsed = compact
            await settleLayout(host)
            try await Task.sleep(for: .milliseconds(220))
            let metrics = try await chat.evaluateJavaScript(geometry)
            let v = try XCTUnwrap(metrics as? [Double])
            let paint = try await chat.evaluateJavaScript("""
                (() => { const row = document.querySelector('.task-row.selected'), s = getComputedStyle(row);
                  return [document.documentElement.dataset.appearance, s.backgroundColor, s.color,
                    s.getPropertyValue('--surface-selected').trim()]; })()
                """)
            let colors = try XCTUnwrap(paint as? [String])
            XCTAssertEqual(colors[0], mode)
            XCTAssertEqual(colors[1], mode == "dark" ? "rgb(48, 48, 53)" : "rgb(234, 234, 237)", colors.description)
            XCTAssertEqual(colors[2], mode == "dark" ? "rgb(244, 244, 245)" : "rgb(24, 24, 27)", colors.description)
            print("RAIL_GEOMETRY compact=\(compact) \(v)")
            let anchor = try XCTUnwrap(nativeViews(in: host).compactMap { $0 as? BrowserTabAnchorView }.first { $0.vertical })
            let tab = anchor.convert(anchor.bounds, to: nil)
            XCTAssertEqual(v[0], compact ? BrowserChromeMetrics.railWidth : BrowserChromeMetrics.expandedRailWidth, accuracy: 0.6)
            XCTAssertEqual(v[1], tab.width, accuracy: 0.6)
            XCTAssertEqual(v[2], tab.height, accuracy: 0.6)
            XCTAssertEqual(v[5], 14 * BrowserChromeMetrics.tabScale, accuracy: 0.02)
            XCTAssertEqual(v[6], v[5], accuracy: 0.01)
            XCTAssertEqual(v[7], 7 * BrowserChromeMetrics.tabScale, accuracy: 0.02)
            XCTAssertEqual(v[8], BrowserChromeMetrics.tabSpacing, accuracy: 0.5, "Plus follows the last chat")
            XCTAssertEqual(v[9], v[5], accuracy: 0.02, "The default glyph fills the same icon box as a custom picture")
            if let reference {
                XCTAssertEqual(v[3], reference[3], "Avatar's leading pixel must not move")
                XCTAssertEqual(v[4], reference[4], "Avatar's top pixel must not move")
            }
            if let output = ProcessInfo.processInfo.environment["KOLMOGOR_RAIL_CAPTURE"] {
                let prefix = output + "-" + mode + (compact ? "-compact" : "-expanded")
                try await writeWebSnapshot(chat, path: prefix + "-chat.png")
                try writeWorkspacePNG(host, path: prefix + "-shell.png")
                // The agent toggle lives in AppKit's titlebar, outside the workspace content.
                let frameView = try XCTUnwrap(window.contentView?.superview)
                try writeWorkspacePNG(frameView, path: prefix + "-window.png")
            }
            reference = v
        }
        let track = try XCTUnwrap(chat.trackingAreas.compactMap { $0.owner as? SidebarRail }.first)
        track.onHover(true)
        let peek = await waitForScriptBool(on: chat, script: "!!document.querySelector('[data-sidebar-peeked] .task-row-title')")
        XCTAssertTrue(peek)
        let peekMetrics = try await chat.evaluateJavaScript(geometry)
        let peeked = try XCTUnwrap(peekMetrics as? [Double])
        XCTAssertEqual(Array(peeked[3...6]), Array(try XCTUnwrap(reference)[3...6]))
        track.onHover(false)
        // On overflow the plus stays reachable above Settings as the chats scroll independently.
        state.tasks.append(contentsOf: (1...95).map { AgentTask(title: "Saved \($0)", summary: "", status: .completed, workspace: "", model: "local") })
        let sticky = await waitForScriptBool(on: chat, script: """
          (() => {
            const list = document.querySelector('.task-list'), add = document.querySelector('.sidebar [aria-label="New agent"]');
            if (!add || !list || list.scrollHeight < list.clientHeight * 2) return false;
            const y = add.getBoundingClientRect().y; list.scrollTop = list.scrollHeight;
            return list.scrollTop > 0 && y === add.getBoundingClientRect().y && y + add.offsetHeight <= innerHeight - 34;
          })()
          """)
        XCTAssertTrue(sticky)
        _ = try await chat.evaluateJavaScript("document.querySelector('.sidebar [aria-label=\"New agent\"]')?.click(); true")
        await settleLayout(host)
        XCTAssertNotNil(state.workspaceTabs.newAgentDraft)
    }

    @MainActor
    func testAgentRailHoverExpandsAsOverlayWithoutResizingChat() async throws {
        let prefs = isolatedTestPreferences()
        let session = EmbeddedBrowserSession(persistent: false, defaults: prefs)
        defer { session.shutdown() }
        let task = AgentTask(title: "Hover overlay verification", summary: "", status: .completed, workspace: "", model: "fixture",
            entries: [.init(kind: .assistant, title: "Kolmogor", body: String(repeating: "Chat content should stay stationary during hover peek. ", count: 40))])
        let state = AppState(tasks: [task], preferences: prefs, browserSession: session)
        state.selectTask(task.id)
        state.usesVerticalBrowserTabs = true
        state.isBrowserPresented = true
        let pageID = try session.createTab()
        let browser = try XCTUnwrap(session.webView(for: pageID))
        state.isTaskSidebarCollapsed = true
        let host = NSHostingView(rootView: WebWorkspaceView(state: state))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1280, height: 700),
                              styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
                              backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        defer { window.close() }
        await settleLayout(host)
        let chat = try XCTUnwrap(nativeViews(in: host).compactMap { $0 as? WKWebView }.first {
            $0.configuration.urlSchemeHandler(forURLScheme: WebUIResourceLocator.scheme) != nil
        })
        let ready = await waitForScriptBool(on: chat, script: """
            !!document.querySelector('.app-shell[data-sidebar-collapsed]')
              && !!document.querySelector('.assistant-copy p')
              && Math.abs(document.querySelector('.sidebar').getBoundingClientRect().width - \(SidebarRailGeometry.agents.width)) < 1
            """)
        XCTAssertTrue(ready)

        let measureScript = """
            (() => {
              const sidebar = document.querySelector('.sidebar').getBoundingClientRect();
              const workspace = document.querySelector('.workspace').getBoundingClientRect();
              const title = document.querySelector('.toolbar-title-block strong').getBoundingClientRect();
              const avatar = document.querySelector('.task-row.selected .agent-avatar').getBoundingClientRect();
              const range = document.createRange();
              range.selectNodeContents(document.querySelector('.assistant-copy p'));
              const lines = range.getClientRects();
              const topHit = document.elementFromPoint(Math.min(sidebar.right - 8, 140), 120);
              return {
                sidebarWidth: sidebar.width,
                workspaceLeft: workspace.left,
                workspaceWidth: workspace.width,
                titleLeft: title.left,
                replyLeft: lines[0].left,
                replyWidth: lines[0].width,
                replyLines: lines.length,
                avatarX: avatar.x,
                avatarY: avatar.y,
                hitInSidebar: !!topHit?.closest('.sidebar') ? 1 : 0,
              };
            })()
            """
        let baselineRaw = try await chat.evaluateJavaScript(measureScript)
        let baseline = try XCTUnwrap(baselineRaw as? [String: CGFloat])
        let baselineBrowserWidth = browser.bounds.width

        // Verify mid-transition frames as well as settled state keep .workspace fixed.
        let rail = try XCTUnwrap(chat.trackingAreas.compactMap { $0.owner as? SidebarRail }.first)
        _ = try await chat.evaluateJavaScript("""
            (() => {
              const shell = document.querySelector('.app-shell');
              const sidebar = document.querySelector('.sidebar');
              window.peekSamples = [];
              if (!matchMedia('(prefers-reduced-motion: reduce)').matches) {
                if (document.hidden) document.documentElement.setAttribute('data-page-visible', '');
                const obs = new MutationObserver(() => {
                  if (!shell.hasAttribute('data-sidebar-peeked')) return;
                  obs.disconnect();
                  const anims = sidebar.getAnimations().filter(a =>
                    a.transitionProperty === 'flex-basis'
                    || a.transitionProperty === 'margin-inline-end'
                    || a.transitionProperty === 'margin-right');
                  for (const a of anims) a.pause();
                  const duration = anims[0]?.effect?.getTiming()?.duration ?? 0;
                  for (const f of [0.25, 0.5, 0.75]) {
                    for (const a of anims) a.currentTime = duration * f;
                    const ws = document.querySelector('.workspace').getBoundingClientRect();
                    window.peekSamples.push([sidebar.getBoundingClientRect().width, ws.left, ws.width, anims.length]);
                  }
                  for (const a of anims) a.finish();
                  if (document.hidden) document.documentElement.removeAttribute('data-page-visible');
                });
                obs.observe(shell, { attributes: true, attributeFilter: ['data-sidebar-peeked'] });
              }
              return true;
            })()
            """)
        rail.onHover(true)
        let peeked = await waitForScriptBool(on: chat, script: """
            !!document.querySelector('.app-shell[data-sidebar-peeked]')
              && Math.abs(document.querySelector('.sidebar').getBoundingClientRect().width - \(SidebarRailGeometry.agents.expandedWidth)) < 1
            """)
        XCTAssertTrue(peeked)
        let duringPeekRaw = try await chat.evaluateJavaScript(measureScript)
        let duringPeek = try XCTUnwrap(duringPeekRaw as? [String: CGFloat])
        XCTAssertEqual(duringPeek["sidebarWidth"]!, SidebarRailGeometry.agents.expandedWidth, accuracy: 1)
        XCTAssertEqual(duringPeek["workspaceLeft"]!, baseline["workspaceLeft"]!, accuracy: 0.5, "Chat pane must not shift when hovering left rail")
        XCTAssertEqual(duringPeek["workspaceWidth"]!, baseline["workspaceWidth"]!, accuracy: 0.5, "Chat pane must not resize when hovering left rail")
        XCTAssertEqual(duringPeek["titleLeft"]!, baseline["titleLeft"]!, accuracy: 0.5, "Toolbar title must not shift when hovering left rail")
        XCTAssertEqual(duringPeek["replyLeft"]!, baseline["replyLeft"]!, accuracy: 0.5, "Reply text must not shift when hovering left rail")
        XCTAssertEqual(duringPeek["replyWidth"]!, baseline["replyWidth"]!, accuracy: 0.5, "Reply width must not reflow when hovering left rail")
        XCTAssertEqual(duringPeek["replyLines"]!, baseline["replyLines"]!, accuracy: 0.1, "Reply line count must not change when hovering left rail")
        XCTAssertEqual(duringPeek["avatarX"]!, baseline["avatarX"]!, accuracy: 0.5, "Agent avatar X must stay stationary")
        XCTAssertEqual(duringPeek["avatarY"]!, baseline["avatarY"]!, accuracy: 0.5, "Agent avatar Y must stay stationary")
        XCTAssertEqual(duringPeek["hitInSidebar"]!, 1, "Hover-expanded agent rail must overlay and receive hits above the chat pane")
        XCTAssertEqual(browser.bounds.width, baselineBrowserWidth, accuracy: 1, "Side browser must not resize on agent rail hover")

        if !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            let samplesRaw = try await chat.evaluateJavaScript("window.peekSamples")
            let samples = try XCTUnwrap(samplesRaw as? [[CGFloat]])
            XCTAssertEqual(samples.count, 3)
            for sample in samples {
                XCTAssertEqual(sample[3], 2, "Both flex-basis and margin-inline-end transitions should animate together: \(samples)")
                XCTAssertGreaterThan(sample[0], SidebarRailGeometry.agents.width + 1)
                XCTAssertLessThan(sample[0], SidebarRailGeometry.agents.expandedWidth - 1)
                XCTAssertEqual(sample[1], baseline["workspaceLeft"]!, accuracy: 0.5, "Chat pane shifted mid-transition: \(samples)")
                XCTAssertEqual(sample[2], baseline["workspaceWidth"]!, accuracy: 0.5, "Chat pane resized mid-transition: \(samples)")
            }
        }

        // Unhovering collapses back to the compact rail without moving the chat pane.
        rail.onHover(false)
        let collapsedAgain = await waitForScriptBool(on: chat, script: """
            !!document.querySelector('.app-shell[data-sidebar-collapsed]')
              && Math.abs(document.querySelector('.sidebar').getBoundingClientRect().width - \(SidebarRailGeometry.agents.width)) < 1
            """)
        XCTAssertTrue(collapsedAgain)
        let afterLeaveRaw = try await chat.evaluateJavaScript(measureScript)
        let afterLeave = try XCTUnwrap(afterLeaveRaw as? [String: CGFloat])
        XCTAssertEqual(afterLeave["workspaceLeft"]!, baseline["workspaceLeft"]!, accuracy: 0.5)
        XCTAssertEqual(afterLeave["workspaceWidth"]!, baseline["workspaceWidth"]!, accuracy: 0.5)

        // Pinning expanded DOES resize the chat pane to reserve the pinned rail width.
        state.isTaskSidebarCollapsed = false
        let pinned = await waitForScriptBool(on: chat, script: """
            !document.querySelector('.app-shell[data-sidebar-collapsed]')
              && !document.querySelector('.app-shell[data-sidebar-peeked]')
              && Math.abs(document.querySelector('.sidebar').getBoundingClientRect().width - \(SidebarRailGeometry.agents.expandedWidth)) < 1
            """)
        XCTAssertTrue(pinned)
        let afterPinRaw = try await chat.evaluateJavaScript(measureScript)
        let afterPin = try XCTUnwrap(afterPinRaw as? [String: CGFloat])
        let delta = SidebarRailGeometry.agents.expandedWidth - SidebarRailGeometry.agents.width
        XCTAssertEqual(afterPin["workspaceLeft"]!, baseline["workspaceLeft"]! + delta, accuracy: 1)
        XCTAssertEqual(afterPin["workspaceWidth"]!, baseline["workspaceWidth"]! - delta, accuracy: 1)
    }

    @MainActor
    func testAgentRailHoverExpandsAsOverlayWithoutResizingExpandedBrowser() async throws {
        let prefs = isolatedTestPreferences()
        let session = EmbeddedBrowserSession(persistent: false, defaults: prefs)
        defer { session.shutdown() }
        let state = AppState(tasks: [AgentTask(title: "Alpha", summary: "", status: .completed, workspace: "", model: "local")],
                             preferences: prefs, browserSession: session)
        state.usesVerticalBrowserTabs = true
        let pageID = try session.createTab()
        let browser = try XCTUnwrap(session.webView(for: pageID))
        browser.loadHTMLString("""
            <!doctype html><meta charset="utf-8">
            <style>html,body{margin:0;width:100%;height:100%;background:#ff00aa}</style>
            <script>window.__resizes=0;window.addEventListener('resize',()=>{window.__resizes++;});</script>
            <div>Expanded page</div>
            """, baseURL: nil)
        let host = NSHostingView(rootView: WebWorkspaceView(state: state))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1220, height: 720),
                              styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
                              backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        defer { window.close() }
        await settleLayout(host)
        let chat = try XCTUnwrap(nativeViews(in: host).compactMap { $0 as? WKWebView }.first {
            $0.configuration.urlSchemeHandler(forURLScheme: WebUIResourceLocator.scheme) != nil
        })
        func waitForChatWidth(_ width: CGFloat, line: UInt = #line) async {
            for _ in 0..<60 {
                host.layoutSubtreeIfNeeded()
                if abs(chat.bounds.width - width) <= 1 { return }
                try? await Task.sleep(for: .milliseconds(20))
            }
            XCTAssertEqual(chat.bounds.width, width, accuracy: 1, line: line)
        }

        state.toggleBrowserExpansion()
        await waitForChatWidth(SidebarRailGeometry.agents.width)
        let pageReady = await waitForScriptBool(on: browser, script: "document.body?.textContent?.includes('Expanded page')")
        XCTAssertTrue(pageReady)
        await settleLayout(host)
        try await Task.sleep(for: .milliseconds(100))

        let container = try XCTUnwrap(nativeViews(in: host).compactMap { $0 as? EmbeddedBrowserPageContainer }.first)
        let rightRailAnchor = try XCTUnwrap(nativeViews(in: host).compactMap { $0 as? BrowserTabAnchorView }.first { $0.vertical })
        let baselineBrowserWidth = browser.bounds.width
        let baselineInnerWidthRaw = try await browser.evaluateJavaScript("window.__resizes = 0; window.innerWidth")
        let baselineInnerWidth = try XCTUnwrap(baselineInnerWidthRaw as? CGFloat)
        let baselineRightRailX = rightRailAnchor.convert(rightRailAnchor.bounds, to: nil).minX

        let rail = try XCTUnwrap(chat.trackingAreas.compactMap { $0.owner as? SidebarRail }.first)
        rail.onHover(true)
        await waitForChatWidth(SidebarRailGeometry.agents.expandedWidth)
        try await Task.sleep(for: .milliseconds(80))
        host.layoutSubtreeIfNeeded()

        let expectedOverflow = SidebarRailGeometry.agents.expandedWidth - SidebarRailGeometry.agents.width
        XCTAssertEqual(browser.bounds.width, baselineBrowserWidth, accuracy: 1, "Browser WKWebView must not resize on agent rail hover")
        XCTAssertEqual(browser.frame.origin.x, -expectedOverflow, accuracy: 1.5, "Browser WKWebView should remain anchored behind the hovered rail")
        XCTAssertTrue(container.clipsToBounds, "Browser page container must clip overflow behind the hovered rail")
        XCTAssertGreaterThanOrEqual(container.convert(container.bounds, to: host).minX, chat.convert(chat.bounds, to: host).maxX - 1,
                                    "Browser page container must not overlap the hovered agent rail")
        let peekInnerWidthRaw = try await browser.evaluateJavaScript("window.innerWidth")
        let peekInnerWidth = try XCTUnwrap(peekInnerWidthRaw as? CGFloat)
        XCTAssertEqual(peekInnerWidth, baselineInnerWidth, accuracy: 1, "Webpage window.innerWidth must not change on agent rail hover")
        let peekResizeCountRaw = try await browser.evaluateJavaScript("window.__resizes")
        let peekResizeCount = try XCTUnwrap(peekResizeCountRaw as? Int)
        XCTAssertEqual(peekResizeCount, 0, "Expanded browser must not fire resize events during left-rail hover enter")
        XCTAssertEqual(rightRailAnchor.convert(rightRailAnchor.bounds, to: nil).minX, baselineRightRailX, accuracy: 1,
                       "Right-side browser rail must stay fixed when hovering left agent rail")

        rail.onHover(false)
        await waitForChatWidth(SidebarRailGeometry.agents.width)
        try await Task.sleep(for: .milliseconds(80))
        host.layoutSubtreeIfNeeded()
        XCTAssertEqual(browser.bounds.width, baselineBrowserWidth, accuracy: 1)
        XCTAssertEqual(browser.frame.origin.x, 0, accuracy: 1)
        let afterLeaveInnerWidthRaw = try await browser.evaluateJavaScript("window.innerWidth")
        let afterLeaveInnerWidth = try XCTUnwrap(afterLeaveInnerWidthRaw as? CGFloat)
        XCTAssertEqual(afterLeaveInnerWidth, baselineInnerWidth, accuracy: 1)
        let afterLeaveResizeCountRaw = try await browser.evaluateJavaScript("window.__resizes")
        let afterLeaveResizeCount = try XCTUnwrap(afterLeaveResizeCountRaw as? Int)
        XCTAssertEqual(afterLeaveResizeCount, 0, "Expanded browser must not fire resize events during left-rail hover leave")

        // Pinning expanded DOES resize the browser to reserve the pinned left rail width.
        state.isTaskSidebarCollapsed = false
        await waitForChatWidth(SidebarRailGeometry.agents.expandedWidth)
        try await Task.sleep(for: .milliseconds(80))
        host.layoutSubtreeIfNeeded()
        XCTAssertEqual(browser.frame.origin.x, 0, accuracy: 1)
        XCTAssertEqual(browser.bounds.width, baselineBrowserWidth - expectedOverflow, accuracy: 1.5)
    }

    /// Mounts the real shell offscreen, with synthetic chat data and an in-memory
    /// browser document. No runtime, account, external URL, or desktop input.
    @MainActor
    func testFullWorkspaceLayoutAndApprovalOverlayRenderOffscreen() async throws {
        let session = EmbeddedBrowserSession(persistent: false)
        defer { session.shutdown() }
        let state = AppState(tasks: [AgentTask(title: "Browser workspace preview",
            summary: "Isolated rendering fixture", status: .draft, workspace: "", model: "local")],
            preferences: isolatedTestPreferences(), browserSession: session)
        let tabID = try session.createTab()
        let browser = try XCTUnwrap(session.webView(for: tabID))
        browser.loadHTMLString("""
            <!doctype html><meta charset="utf-8"><title>Local browser fixture</title>
            <style>body{font:16px -apple-system;margin:48px;color:#262626;background:#fff}
            p{color:#606060;line-height:1.6}button{padding:8px 12px}</style>
            <main><h1>Browser workspace</h1><p>This page is local test content.</p>
            <button>Fixture control</button><p>No account or network connection is used.</p></main>
            """, baseURL: nil)
        state.isBrowserPresented = true
        let hosting = NSHostingView(rootView: WebWorkspaceView(state: state).environment(\.colorScheme, .light))
        hosting.frame = NSRect(x: 0, y: 0, width: 1280, height: 820)
        let window = NSWindow(contentRect: hosting.frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.appearance = NSAppearance(named: .aqua)
        window.contentView = hosting
        defer { window.close() }
        hosting.layoutSubtreeIfNeeded()
        let chat = try XCTUnwrap(nativeViews(in: hosting).compactMap { $0 as? WKWebView }
            .first { $0 !== browser })
        let chatReady = await waitForScriptBool(on: chat, script: "Boolean(document.querySelector('.task-toolbar'))")
        let browserReady = await waitForScriptBool(on: browser, script: "document.title === 'Local browser fixture'")
        XCTAssertTrue(chatReady, "Bundled Octane UI should render in the real shell")
        let toolbarButtons = try await chat.evaluateJavaScript("""
            Array.from(document.querySelectorAll('.task-toolbar button'), button =>
                button.getAttribute('aria-label') || button.textContent.trim())
            """) as? [String]
        let buttons = try XCTUnwrap(toolbarButtons)
        XCTAssertFalse(buttons.contains("New agent"), "The titlebar does not duplicate the rail button")
        let plus = await waitForScriptBool(on: chat, script: "!!document.querySelector('.task-list + .agent-rail-add')")
        XCTAssertTrue(plus)
        XCTAssertFalse(buttons.contains("Toggle browser"), "The window title bar owns the browser toggle")
        XCTAssertFalse(buttons.contains("Toggle inspector"))
        XCTAssertFalse(buttons.contains("Toggle changes"))
        XCTAssertTrue(browserReady, "The browser fixture is entirely in memory")
        hosting.layoutSubtreeIfNeeded()

        let chatFrame = chat.convert(chat.bounds, to: hosting)
        let browserFrame = browser.convert(browser.bounds, to: hosting)
        XCTAssertGreaterThanOrEqual(chatFrame.width, 599)
        XCTAssertGreaterThanOrEqual(browserFrame.width, 450, "The initial right pane should be close to half, not pinned to its minimum")
        XCTAssertGreaterThanOrEqual(browserFrame.minX, chatFrame.maxX - 1)
        XCTAssertGreaterThan(browserFrame.midX, hosting.bounds.midX)
        XCTAssertLessThanOrEqual(browserFrame.maxX, hosting.bounds.maxX + 1)
        XCTAssertGreaterThan(browserFrame.height, 600)
        XCTAssertEqual(chatFrame.height, hosting.bounds.height, accuracy: 1)
        let browserBottom = hosting.isFlipped ? browserFrame.maxY : browserFrame.minY
        let windowBottom = hosting.isFlipped ? hosting.bounds.maxY : hosting.bounds.minY
        XCTAssertEqual(browserBottom, windowBottom, accuracy: 1)
        XCTAssertFalse(window.isVisible)
        XCTAssertFalse(window.isKeyWindow)
        let pageContainer = try XCTUnwrap(browser.superview)
        let pagePoint = browser.convert(NSPoint(x: browser.bounds.midX, y: browser.bounds.midY),
                                        to: pageContainer.superview)
        let unblockedHit = try XCTUnwrap(pageContainer.hitTest(pagePoint))
        XCTAssertTrue(unblockedHit === browser || unblockedHit.isDescendant(of: browser),
                      "Negative control: page input must reach WebKit before the approval shield")

        let environment = ProcessInfo.processInfo.environment
        let outputPath = environment["COMPUTA_BROWSER_WORKSPACE_RENDER_PATH"]
            ?? environment["TEST_RUNNER_COMPUTA_BROWSER_WORKSPACE_RENDER_PATH"]
        if let outputPath {
            let base = URL(fileURLWithPath: outputPath).deletingPathExtension()
            // NSView.cacheDisplay cannot paint WebKit's compositor-backed
            // content offscreen. Export each real web surface separately.
            try await writeWebSnapshot(chat, path: base.path + "-chat.png")
            try await writeWebSnapshot(browser, path: base.path + "-page.png")
            try writeWorkspacePNG(hosting, path: outputPath)
        }

        state.pendingApprovals = [.init(id: "offscreen-browser-gate", taskID: nil, kind: .computerUse,
            title: "Allow this fixture action?", summary: "Only this isolated preview is being tested.",
            details: "No browser input or desktop action will be dispatched.")]
        let chatInert = await waitForScriptBool(on: chat, script: "document.querySelector('.app-panels')?.inert === true")
        XCTAssertTrue(chatInert, "The privileged chat document must also become inert")
        hosting.layoutSubtreeIfNeeded()
        try await Task.sleep(for: .milliseconds(50))
        hosting.layoutSubtreeIfNeeded()
        // Hidden windows do not publish SwiftUI's virtual AX button tree on
        // this OS. Verify the actual page hit-test boundary instead of guessing
        // button enablement from an unavailable tree or a cached image.
        if let outputPath {
            let base = URL(fileURLWithPath: outputPath).deletingPathExtension()
            try writeWorkspacePNG(hosting, path: base.path + "-approval.png")
        }
        XCTAssertEqual(state.presentedApproval?.id, "offscreen-browser-gate")
        let blockedHit = try XCTUnwrap(pageContainer.hitTest(pagePoint))
        XCTAssertTrue(blockedHit === pageContainer,
                      "The native page container must intercept input while an approval is pending")

        // Hit-testing is read-only; never click or perform an accessibility action.
        // The visual scrim covers even the far edge outside the centered card.
        let browserOutsideCard = NSPoint(x: browserFrame.maxX - 24, y: browserFrame.midY)
        if let hit = hosting.hitTest(hosting.convert(browserOutsideCard, to: hosting.superview)) {
            XCTAssertFalse(hit === browser || hit.isDescendant(of: browser),
                           "The approval overlay must prevent hits from reaching the browser")
        }
        if let responder = window.firstResponder as? NSView {
            XCTAssertFalse(responder === browser || responder.isDescendant(of: browser))
        }
        XCTAssertEqual(session.tabs.map(\.id), [tabID])
        XCTAssertEqual(session.selectedTabID, tabID)
        XCTAssertFalse(window.isVisible)
        XCTAssertFalse(window.isKeyWindow)
    }

    @MainActor
    func testPaneRendersOffscreenWithoutActivatingWindowOrNavigating() async throws {
        let session = EmbeddedBrowserSession(persistent: false)
        defer { session.shutdown() }
        let first = try session.createTab()
        let selected = try session.createTab()
        let hosting = NSHostingView(rootView: EmbeddedBrowserPane(session: session, onCloseTab: { _ in }, onClose: {})
            .environment(\.colorScheme, .light))
        hosting.frame = NSRect(x: 0, y: 0, width: 520, height: 560)
        let window = NSWindow(contentRect: hosting.frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = hosting
        defer { window.close() }
        hosting.layoutSubtreeIfNeeded()
        try await Task.sleep(for: .milliseconds(50))
        hosting.layoutSubtreeIfNeeded()
        let bitmap = try XCTUnwrap(hosting.bitmapImageRepForCachingDisplay(in: hosting.bounds))
        hosting.cacheDisplay(in: hosting.bounds, to: bitmap)
        let png = try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
        XCTAssertGreaterThan(png.count, 3_000)
        XCTAssertFalse(window.isVisible)
        XCTAssertFalse(window.isKeyWindow)
        XCTAssertEqual(session.tabs.map(\.id), [first, selected])
        XCTAssertEqual(session.selectedTabID, selected)
        XCTAssertNil(session.webView(for: selected)?.url)

        let environment = ProcessInfo.processInfo.environment
        if let path = environment["COMPUTA_BROWSER_PANE_RENDER_PATH"]
            ?? environment["TEST_RUNNER_COMPUTA_BROWSER_PANE_RENDER_PATH"] {
            XCTAssertTrue(path.hasPrefix("/"))
            XCTAssertEqual(URL(fileURLWithPath: path).pathExtension.lowercased(), "png")
            guard path.hasPrefix("/"), URL(fileURLWithPath: path).pathExtension.lowercased() == "png" else { return }
            try png.write(to: URL(fileURLWithPath: path), options: .withoutOverwriting)
        }
    }

    /// Exercise the real split shell with both ownership classes present.
    /// The private page is rendered normally, behind the opaque workspace,
    /// while only the human page is mounted in the Browser pane.
    @MainActor
    func testPrivateModelStaysBehindRealWorkspaceAcrossHumanPanePresentation() async throws {
        let session = EmbeddedBrowserSession(persistent: false)
        defer { session.shutdown() }
        let state = AppState(tasks: [AgentTask(title: "Background model fixture",
            summary: "Isolated browser ownership rendering", status: .draft, workspace: "", model: "local")],
            preferences: isolatedTestPreferences(), browserSession: session)
        let humanID = try session.createTab()
        let human = try XCTUnwrap(session.webView(for: humanID))
        human.loadHTMLString("""
            <!doctype html><title>Human browser fixture</title>
            <style>html,body{margin:0;min-height:100%;background:#fff}</style>
            <main id="human-page">Only the human page belongs in Browser.</main>
            """, baseURL: nil)
        let modelID = try session.createModelTab(url: XCTUnwrap(URL(string: "about:blank")))
        let model = try XCTUnwrap(session.webView(for: modelID))
        let privateLabel = "PRIVATE_MODEL_FIXTURE_MUST_NOT_BE_A_BROWSER_TAB"
        model.loadHTMLString("""
            <!doctype html><title>\(privateLabel)</title>
            <style>html,body{margin:0;min-height:100%;background:#ff00ff}</style>
            <input id="model-editor"><main>Private model rendering fixture</main>
            """, baseURL: URL(string: "https://chatgpt.com/"))
        state.isBrowserPresented = true
        let hosting = NSHostingView(rootView: WebWorkspaceView(state: state).environment(\.colorScheme, .light))
        hosting.frame = NSRect(x: 0, y: 0, width: 1280, height: 820)
        let window = NSWindow(contentRect: hosting.frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.appearance = NSAppearance(named: .aqua)
        window.contentView = hosting
        defer { window.close() }
        let keyWindow = NSApplication.shared.keyWindow
        await settleLayout(hosting)
        let humanReady = await waitForScriptBool(on: human, script: "Boolean(document.getElementById('human-page'))")
        let modelReady = await waitForScriptBool(on: model, script: "document.title === '\(privateLabel)'")
        XCTAssertTrue(humanReady)
        XCTAssertTrue(modelReady)
        await settleLayout(hosting)
        let backing = try XCTUnwrap(model.superview as? EmbeddedModelRenderContainer)
        let humanContainer = try XCTUnwrap(human.superview)
        XCTAssertFalse(humanContainer === backing)
        XCTAssertTrue(human.isDescendant(of: hosting), "The actual selected human view is presented by the real Browser pane")
        XCTAssertTrue(model.isDescendant(of: hosting), "The private model remains a live rendered WebKit view in the existing window")
        XCTAssertFalse(model.isDescendant(of: humanContainer))
        XCTAssertTrue(model.window === window)
        XCTAssertFalse(model.isHiddenOrHasHiddenAncestor)
        XCTAssertEqual(model.frame.size, NSSize(width: 1_024, height: 768))
        XCTAssertEqual(session.humanTabs.map(\.id), [humanID])
        XCTAssertFalse(session.humanTabs.contains { $0.title == privateLabel }, "The Browser tab-strip data has no inference label")
        XCTAssertEqual(backing.accessibilityChildren()?.count ?? 0, 0,
                       "The native render host must not expose private model content through accessibility")
        XCTAssertNil(backing.hitTest(NSPoint(x: 20, y: 20)))
        XCTAssertEqual(session.selectedTabID, humanID)
        XCTAssertFalse(window.isVisible)
        XCTAssertFalse(window.isKeyWindow)
        XCTAssertTrue(NSApplication.shared.keyWindow === keyWindow)

        // cacheDisplay cannot include WebKit compositor layers in an unordered
        // window. Sample the native shell's backing opacity, and export actual
        // WebKit surfaces separately when a visual receipt is requested.
        let bitmap = try XCTUnwrap(hosting.bitmapImageRepForCachingDisplay(in: hosting.bounds))
        hosting.cacheDisplay(in: hosting.bounds, to: bitmap)
        for fraction in [0.1, 0.5, 0.9] {
            let x = min(bitmap.pixelsWide - 1, Int(Double(bitmap.pixelsWide) * fraction))
            let y = min(bitmap.pixelsHigh - 1, Int(Double(bitmap.pixelsHigh) * 0.5))
            let color = try XCTUnwrap(bitmap.colorAt(x: x, y: y)?.usingColorSpace(.deviceRGB))
            XCTAssertGreaterThanOrEqual(color.alphaComponent, 0.99, "Opaque shell coverage prevents the underlying model surface from showing through")
        }
        let environment = ProcessInfo.processInfo.environment
        if let path = environment["COMPUTA_BACKGROUND_MODEL_RENDER_PATH"]
            ?? environment["TEST_RUNNER_COMPUTA_BACKGROUND_MODEL_RENDER_PATH"] {
            let base = URL(fileURLWithPath: path).deletingPathExtension()
            try writeWorkspacePNG(hosting, path: path)
            try await writeWebSnapshot(human, path: base.path + "-human.png")
            try await writeWebSnapshot(model, path: base.path + "-private-model.png")
        }

        let addressField = try XCTUnwrap(nativeViews(in: hosting).compactMap { $0 as? NSTextField }
            .first { $0.isEditable && ($0.placeholderString == "Search or enter a website address"
                || $0.accessibilityIdentifier() == "browser-address") },
            "Use the real Browser address control's shared field editor")
        addressField.selectText(nil)
        let input = try XCTUnwrap(window.firstResponder as? NSTextView)
        XCTAssertTrue(input.isFieldEditor)
        XCTAssertTrue(addressField.currentEditor() === input)
        let unsentAddress = "UNSENT browser address sentinel"
        input.insertText(unsentAddress, replacementRange: NSRange(location: 0, length: input.string.utf16.count))
        let unsentSelection = NSRange(location: 7, length: 7)
        input.setSelectedRange(unsentSelection)
        XCTAssertEqual(input.string, unsentAddress)
        await Task.yield()
        session.captureModelNativeFocus(tabID: modelID)
        let modelFocused = await waitForScriptBool(on: model, script: "document.getElementById('model-editor').focus(); document.activeElement === document.getElementById('model-editor')")
        XCTAssertTrue(modelFocused)
        session.restoreModelNativeFocus(tabID: modelID)
        await Task.yield()
        let activeAddressEditor = try XCTUnwrap(window.firstResponder as? NSTextView)
        XCTAssertTrue(activeAddressEditor.isFieldEditor)
        XCTAssertTrue(addressField.currentEditor() === activeAddressEditor)
        XCTAssertEqual(activeAddressEditor.string, unsentAddress)
        XCTAssertEqual(activeAddressEditor.selectedRange(), unsentSelection)

        state.isBrowserPresented = false
        await settleLayout(hosting)
        XCTAssertEqual(session.selectedTabID, humanID)
        XCTAssertTrue(model.superview === backing)
        XCTAssertTrue(model.window === window)
        XCTAssertFalse(model.isHiddenOrHasHiddenAncestor)
        state.isBrowserPresented = true
        await settleLayout(hosting)
        XCTAssertTrue(human.isDescendant(of: hosting))
        XCTAssertFalse(model.isDescendant(of: try XCTUnwrap(human.superview)))
        XCTAssertTrue(model.superview === backing)
        XCTAssertEqual(session.selectedTabID, humanID)
        // Human hide/show is allowed to end editing; inference alone above is
        // the regression boundary that must preserve unsent text and focus.

        session.closeTab(humanID)
        await settleLayout(hosting)
        XCTAssertTrue(session.humanTabs.isEmpty)
        XCTAssertNil(session.selectedTabID)
        XCTAssertEqual(session.tabs.map(\.id), [modelID])
        XCTAssertTrue(model.superview === backing, "An empty human pane cannot adopt a retained inference view")
        XCTAssertNil(human.superview)
        XCTAssertFalse(window.isVisible)
        XCTAssertFalse(window.isKeyWindow)
        XCTAssertTrue(NSApplication.shared.keyWindow === keyWindow)
    }

    @MainActor
    func testOpeningAndHidingPaneDoesNotCreateOrDestroyTabs() throws {
        let session = EmbeddedBrowserSession(persistent: false)
        defer { session.shutdown() }
        let state = AppState(tasks: [], preferences: isolatedTestPreferences(), browserSession: session)
        XCTAssertFalse(state.isBrowserPresented)
        XCTAssertTrue(session.tabs.isEmpty)

        state.isBrowserPresented = true
        XCTAssertTrue(state.shouldPresentBrowserPane)
        XCTAssertTrue(session.tabs.isEmpty, "Showing UI must not start browsing implicitly")
        let first = try session.createTab()
        let second = try session.createTab()
        let firstView = try XCTUnwrap(session.webView(for: first))
        state.isBrowserPresented = false
        XCTAssertFalse(state.shouldPresentBrowserPane)
        XCTAssertEqual(session.tabs.map(\.id), [first, second])
        XCTAssertEqual(session.selectedTabID, second)
        state.isBrowserPresented = true
        XCTAssertTrue(session.webView(for: first) === firstView)
        XCTAssertNil(firstView.url, "Blank tabs must not make a network request")
    }

    @MainActor
    func testSettingsTemporarilyHidesPaneButPreservesSelectionAndPreference() throws {
        let session = EmbeddedBrowserSession(persistent: false)
        defer { session.shutdown() }
        let state = AppState(tasks: [], preferences: isolatedTestPreferences(), browserSession: session)
        let tabID = try session.createTab()
        state.isBrowserPresented = true
        state.presentedSheet = .settings
        XCTAssertFalse(state.shouldPresentBrowserPane)
        XCTAssertTrue(state.isBrowserPresented)
        XCTAssertEqual(session.selectedTabID, tabID)

        state.presentedSheet = nil
        XCTAssertTrue(state.shouldPresentBrowserPane)
        XCTAssertEqual(session.selectedTabID, tabID)
    }

    @MainActor
    func testApprovalBlocksWholeSurfaceWithoutClearingBrowserState() throws {
        let session = EmbeddedBrowserSession(persistent: false)
        defer { session.shutdown() }
        let state = AppState(tasks: [], preferences: isolatedTestPreferences(), browserSession: session)
        _ = try session.createTab()
        state.isBrowserPresented = true
        state.presentedSheet = .settings
        state.pendingApprovals = [.init(id: "gate", taskID: nil, kind: .computerUse,
            title: "Approve", summary: "Test", details: "")]
        XCTAssertTrue(state.approvalGateBlocksInteraction)
        XCTAssertNil(state.presentedSheet)
        XCTAssertTrue(state.shouldPresentBrowserPane)
        XCTAssertEqual(session.tabs.count, 1)
        XCTAssertEqual(WebUISnapshot(state: state).pendingApprovalCount, 1)
    }

    @MainActor
    func testSnapshotCarriesDisplayHandleWithoutNativeTabIDOrBrowserContents() throws {
        let session = EmbeddedBrowserSession(persistent: false)
        defer { session.shutdown() }
        let state = AppState(tasks: [], preferences: isolatedTestPreferences(), browserSession: session, workspaceLayout: .mixedTabs)
        let tabID = try session.createTab()
        let tab = try XCTUnwrap(session.humanTab(id: tabID))
        state.selectWorkspaceTab(.browser(tab.workspaceID))
        let snapshot = WebUISnapshot(state: state)
        XCTAssertEqual(snapshot.primaryBrowserID, tab.workspaceID.uuidString)
        XCTAssertFalse(snapshot.isBrowserPresented)
        let encoded = try JSONEncoder().encode(snapshot)
        let body = try XCTUnwrap(String(data: encoded, encoding: .utf8))
        XCTAssertEqual(snapshot.workspaceBrowsers.map(\.id), [try XCTUnwrap(session.humanTab(id: tabID)).workspaceID.uuidString])
        XCTAssertFalse(body.contains(tabID.uuidString))
        XCTAssertFalse(body.contains("browserSession"))
        XCTAssertEqual(try JSONDecoder().decode(WebUISnapshot.self, from: encoded), snapshot)
    }

    @MainActor
    func testSettingsChromeProfileImportAndOpenBookmarkFromNewTab() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root.appendingPathComponent("Profile 2"), withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let site = try InitialRequestHTTPFixture(finalStatus: 200, finalHTML: "<title>Imported article opened</title>")
        let address = try await site.start().appendingPathComponent("human/final")
        defer { site.stop() }
        let marks: [String: Any] = ["roots": ["bookmark_bar": ["type":"folder","children": [
            ["type": "url","name": "Migration Example","url": address.absoluteString]
        ]]]]
        try JSONSerialization.data(withJSONObject: marks).write(to: root.appendingPathComponent("Profile 2/Bookmarks"))
        let profile = UUID()
        let library = try XCTUnwrap(ChromeProfileLibrary(profile: profile))
        defer { try? FileManager.default.removeItem(at: library.database.deletingLastPathComponent()) }
        let session = EmbeddedBrowserSession(profileID: profile, defaults: isolatedTestPreferences())
        defer { session.shutdown() }
        let state = AppState(tasks: [], preferences: isolatedTestPreferences(), browserSession: session, workspaceLayout: .mixedTabs)
        state.chromeImportSourceRoot = root
        state.presentedSheet = .settings
        let host = NSHostingView(rootView: WebWorkspaceView(state: state))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 960, height: 700), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.orderBack(nil)
        defer { window.close() }
        await settleLayout(host)
        let web = try XCTUnwrap(nativeViews(in: host).compactMap { $0 as? WKWebView }
            .first { $0.configuration.urlSchemeHandler(forURLScheme: WebUIResourceLocator.scheme) != nil })
        let button = "Array.from(document.querySelectorAll('button')).find(el => el.textContent.trim() === 'Import from Chrome…')"
        let ready = await waitForScriptBool(on: web, script: "Boolean(" + button + ")")
        XCTAssertTrue(ready)
        _ = try await web.evaluateJavaScript(button + ".click(); true")
        for _ in 0..<100 where window.attachedSheet == nil { try await Task.sleep(for: .milliseconds(30)) }
        let panel = try XCTUnwrap(window.attachedSheet as? NSPanel)
        XCTAssertTrue(state.importingChromeProfile)
        XCTAssertEqual(panel.title, "Import from Chrome")
        window.endSheet(panel, returnCode: .cancel)
        for _ in 0..<100 where state.importingChromeProfile { try await Task.sleep(for: .milliseconds(30)) }
        XCTAssertFalse(state.importingChromeProfile)
        XCTAssertNil(state.chromeProfileImportStatus)
        let canImportAgain = await waitForScriptBool(on: web, script: button + "?.disabled === false")
        XCTAssertTrue(canImportAgain)
        _ = try await web.evaluateJavaScript(button + ".click(); true")
        for _ in 0..<100 where window.attachedSheet == nil { try await Task.sleep(for: .milliseconds(30)) }
        let importSheet = try XCTUnwrap(window.attachedSheet)
        let confirm = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
            windowNumber: importSheet.windowNumber, context: nil, characters: "\r", charactersIgnoringModifiers: "\r", isARepeat: false, keyCode: 36))
        importSheet.sendEvent(confirm)
        for _ in 0..<100 where state.importingChromeProfile { try await Task.sleep(for: .milliseconds(30)) }
        // The default selection also reads saved passwords directly; this fixture profile has none, so no Keychain prompt appears.
        XCTAssertEqual(state.chromeProfileImportStatus,
                       "Imported or updated 0 history entries and 1 bookmark. No saved passwords were found in this Chrome profile.")
        guard window.attachedSheet == nil else { window.endSheet(importSheet); return }
        state.presentedSheet = nil
        await settleLayout(host)
        WorkspaceTabLauncher.request(in: window)
        let editor = try await commandEditor("workspace-tab-launcher", in: host, window: window)
        editor.insertText("Migration Example", replacementRange: editor.selectedRange())
        // The launcher debounces native disk lookup before presenting imported places.
        try await Task.sleep(for: .milliseconds(350))
        editor.doCommand(by: #selector(NSResponder.moveDown(_:)))
        editor.doCommand(by: #selector(NSResponder.moveDown(_:)))
        editor.doCommand(by: #selector(NSResponder.insertNewline(_:)))
        let browser = try XCTUnwrap(session.webView(for: XCTUnwrap(session.selectedTabID)))
        let opened = await waitForScriptBool(on: browser, script: "document.title === 'Imported article opened'")
        XCTAssertTrue(opened)
        XCTAssertEqual(session.restorablePages.first?.url, address)

        try session.navigate(tabID: XCTUnwrap(session.selectedTabID), to: URL(string: "about:blank")!)
        let blank = await waitForScriptBool(on: browser, script: "location.href === 'about:blank'")
        XCTAssertTrue(blank)
        BrowserAddressPalette.request(in: window)
        await settleLayout(host)
        let field = try XCTUnwrap(nativeViews(in: host).compactMap { $0 as? NSTextField }
            .first { $0.identifier?.rawValue == "browser-address" })
        let addressEditor = try XCTUnwrap(field.currentEditor() as? NSTextView)
        addressEditor.insertText("Migration Example", replacementRange: addressEditor.selectedRange())
        try await Task.sleep(for: .milliseconds(350))
        addressEditor.doCommand(by: #selector(NSResponder.moveDown(_:)))
        addressEditor.doCommand(by: #selector(NSResponder.insertNewline(_:)))
        let reopened = await waitForScriptBool(on: browser, script: "document.title === 'Imported article opened'")
        XCTAssertTrue(reopened)
        XCTAssertEqual(session.workspaceBrowserTabs.count, 1)

    }

    @MainActor
    func testTabAndShiftTabTraverseWebPageBeforeAddressBar() async throws {
        let prefs = isolatedTestPreferences()
        let session = EmbeddedBrowserSession(persistent: false, defaults: prefs)
        defer { session.shutdown() }
        let tab = try session.createTab()
        let page = try XCTUnwrap(session.webView(for: tab))
        let host = NSHostingView(rootView: EmbeddedBrowserPane(session: session, onCloseTab: { _ in }, onClose: {}))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 656, height: 821),
                              styleMask: [.titled, .resizable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        defer { window.close() }
        page.loadHTMLString("""
            <!doctype html>
            <input id="start">
            <a id="link" href="#content">Read</a>
            <button disabled>Skip disabled</button>
            <button id="skip" tabindex="-1">Skip opt-out</button>
            <button id="action">Next</button>
            <input id="end">
            """, baseURL: URL(string: "https://example.test/"))
        let loaded = await waitForScriptBool(on: page, script: "!!document.getElementById('end')")
        XCTAssertTrue(loaded)
        await settleLayout(host)
        XCTAssertTrue(window.makeFirstResponder(page))
        try await page.evaluateJavaScript("document.getElementById('start').focus()")
        let address = try XCTUnwrap(nativeViews(in: host).compactMap { $0 as? NSTextField }.first {
            $0.identifier?.rawValue == "browser-address"
        })
        func pressTab(backwards: Bool = false) throws {
            let chars = backwards ? "\u{19}" : "\t"
            for type: NSEvent.EventType in [.keyDown, .keyUp] {
                let event = try XCTUnwrap(NSEvent.keyEvent(with: type, location: .zero,
                    modifierFlags: backwards ? [.shift] : [], timestamp: ProcessInfo.processInfo.systemUptime,
                    windowNumber: window.windowNumber, context: nil, characters: chars,
                    charactersIgnoringModifiers: chars, isARepeat: false, keyCode: 48))
                window.sendEvent(event)
            }
        }

        func assertFocus(_ id: String, line: UInt = #line) async {
            let focused = await waitForScriptBool(on: page, script: "document.activeElement.id === '\(id)'")
            XCTAssertTrue(focused, "Expected page focus on \(id)", line: line)
            XCTAssertNil(address.currentEditor(), line: line)
        }

        // Two quick presses previously skipped both the link and button and selected the URL.
        try pressTab()
        try pressTab()
        await assertFocus("action")
        try pressTab()
        await assertFocus("end")
        try pressTab(backwards: true)
        await assertFocus("action")
        try pressTab(backwards: true)
        await assertFocus("link")
        try pressTab(backwards: true)
        await assertFocus("start")
        try pressTab()
        await assertFocus("link")
    }

    @MainActor
    func testSidePaneBrowserAddressSelectsAllOnClickAndStartsTyping() async throws {
        let session = EmbeddedBrowserSession(persistent: false)
        defer { session.shutdown() }
        // Measure the address after the page commits and its site button has appeared.
        let site = try InitialRequestHTTPFixture(finalStatus: 200, finalHTML: "<title>Address selection</title>")
        defer { site.stop() }
        let base = try await site.start()
        let url = try XCTUnwrap(URL(string: "human/final#kolmogor-browser-address-bar-select-all-test", relativeTo: base)?.absoluteURL)
        let tabID = try session.createTab(url: url)
        let web = try XCTUnwrap(session.webView(for: tabID))
        let loaded = await waitForScriptBool(on: web, script: "document.title === 'Address selection' && document.readyState === 'complete'")
        XCTAssertTrue(loaded)
        XCTAssertNotNil(session.siteDocument(tabID: tabID))
        let hosting = NSHostingView(rootView: EmbeddedBrowserPane(session: session, onCloseTab: { _ in }, onClose: {})
            .environment(\.colorScheme, .light))
        hosting.frame = NSRect(x: 0, y: 0, width: 480, height: 520)
        let window = NSWindow(contentRect: hosting.frame, styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = hosting
        window.makeKeyAndOrderFront(nil)
        defer { window.close() }
        await settleLayout(hosting)

        let field = try XCTUnwrap(nativeViews(in: hosting).compactMap { $0 as? NSTextField }
            .first { $0.isEditable && ($0.placeholderString == "Search or enter a website address"
                || $0.accessibilityIdentifier() == "browser-address") })
        let unfocusedFrame = field.convert(field.bounds, to: nil)
        let expectedRange = NSRange(location: 0, length: url.absoluteString.utf16.count)

        let targets: [(String, NSPoint)] = [
            ("left-edge", NSPoint(x: unfocusedFrame.minX + 8, y: unfocusedFrame.midY)),
            ("middle", NSPoint(x: unfocusedFrame.midX, y: unfocusedFrame.midY)),
            ("far-right", NSPoint(x: unfocusedFrame.maxX - 8, y: unfocusedFrame.midY)),
            ("capsule-top-padding", NSPoint(x: unfocusedFrame.midX, y: unfocusedFrame.maxY + 5)),
        ]
        for (name, point) in targets {
            window.makeFirstResponder(web)
            await settleLayout(hosting)
            try await clickInWindow(at: point, window: window, throughApplication: true)
            let editor = try XCTUnwrap(window.firstResponder as? NSTextView, "Expected field editor for \(name)")
            XCTAssertTrue(editor.isFieldEditor, "Expected field editor for \(name)")
            XCTAssertTrue(field.currentEditor() === editor, "Expected address field to own editor for \(name)")
            XCTAssertEqual(field.convert(field.bounds, to: nil), unfocusedFrame, "Address field must not shift on focus for \(name)")
            XCTAssertEqual(editor.string, url.absoluteString, "Unexpected address text for \(name)")
            XCTAssertEqual(editor.selectedRange(), expectedRange, "Expected full URL selected on first click for \(name)")
        }

        // A second click while already focused places the caret instead of re-selecting all.
        // Deliver directly to the field editor because NSTextView.acceptsFirstMouse is false in an inactive test app.
        let focusedEditor = try XCTUnwrap(window.firstResponder as? NSTextView)
        let secondPoint = NSPoint(x: unfocusedFrame.minX + 36, y: unfocusedFrame.midY)
        let secondDown = try XCTUnwrap(NSEvent.mouseEvent(with: .leftMouseDown, location: secondPoint, modifierFlags: [],
            timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
            context: nil, eventNumber: 1, clickCount: 1, pressure: 1))
        let secondUp = try XCTUnwrap(NSEvent.mouseEvent(with: .leftMouseUp, location: secondPoint, modifierFlags: [],
            timestamp: ProcessInfo.processInfo.systemUptime + 0.01, windowNumber: window.windowNumber,
            context: nil, eventNumber: 2, clickCount: 1, pressure: 0))
        NSApp.postEvent(secondUp, atStart: true)
        focusedEditor.mouseDown(with: secondDown)
        await settleLayout(hosting)
        XCTAssertEqual(focusedEditor.selectedRange().length, 0)

        // Unfocus, click once, then type: typing replaces the entire URL.
        window.makeFirstResponder(web)
        await settleLayout(hosting)
        try await clickInWindow(at: NSPoint(x: unfocusedFrame.maxX - 8, y: unfocusedFrame.midY), window: window, throughApplication: true)
        let replaceEditor = try XCTUnwrap(window.firstResponder as? NSTextView)
        XCTAssertEqual(replaceEditor.selectedRange(), expectedRange)
        let key = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
            timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil,
            characters: "g", charactersIgnoringModifiers: "g", isARepeat: false, keyCode: 5))
        window.sendEvent(key)
        XCTAssertEqual(replaceEditor.string, "g")
    }

    @MainActor
    func testTallerTitlebarAndVerticalBrowserTabRailLayoutAndPersistence() async throws {
        let prefs = isolatedTestPreferences()
        let session = EmbeddedBrowserSession(persistent: false, defaults: prefs)
        defer { session.shutdown() }
        let firstURL = try XCTUnwrap(URL(string: "https://example.com/one"))
        let secondURL = try XCTUnwrap(URL(string: "https://example.com/two"))
        let firstTab = try session.createTab(url: firstURL)
        let secondTab = try session.createTab(url: secondURL)
        let firstWorkspaceID = try XCTUnwrap(session.humanTab(id: firstTab)?.workspaceID)
        let secondWorkspaceID = try XCTUnwrap(session.humanTab(id: secondTab)?.workspaceID)
        let state = AppState(tasks: [], preferences: prefs, browserSession: session)
        state.toggleWorkspaceBrowser()
        XCTAssertFalse(state.usesVerticalBrowserTabs)

        let hosting = NSHostingView(rootView: WebWorkspaceView(state: state))
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 1_200, height: 740),
            styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
            backing: .buffered, defer: false
        )
        window.isReleasedWhenClosed = false
        window.contentView = hosting
        window.makeKeyAndOrderFront(nil)
        defer { window.close() }
        await settleLayout(hosting)

        // Native .unifiedCompact toolbar raises the titlebar container above 32pt and centers the traffic lights,
        // while the top menubar scales up +10% (44pt) and the right-side vertical tab rail stays at 34pt / 42pt.
        XCTAssertNotNil(window.toolbar)
        XCTAssertEqual(window.toolbarStyle, .unifiedCompact)
        let titlebarHeight = window.frame.height - window.contentLayoutRect.maxY
        XCTAssertGreaterThan(titlebarHeight, 36)
        let scaledHeaderHeight = BrowserChromeMetrics.headerHeight(nativeInset: titlebarHeight)
        XCTAssertEqual(scaledHeaderHeight, BrowserChromeMetrics.rowHeight, accuracy: 2)
        XCTAssertEqual(BrowserChromeMetrics.rowHeight, 44)
        XCTAssertEqual(BrowserChromeMetrics.verticalTabHeight, 34)
        XCTAssertEqual(BrowserChromeMetrics.railWidth, 42)
        let close = try XCTUnwrap(window.standardWindowButton(.closeButton))
        let trafficLight = close.convert(close.bounds, to: nil)
        XCTAssertEqual(window.frame.height - trafficLight.midY, titlebarHeight / 2, accuracy: 2)

        let split = try XCTUnwrap(nativeViews(in: hosting).compactMap { $0 as? NSSplitView }.first)
        let pane = try XCTUnwrap(split.arrangedSubviews.last)
        let horizontalAnchors = nativeViews(in: pane).compactMap { $0 as? BrowserTabAnchorView }
        XCTAssertEqual(horizontalAnchors.count, 2)
        XCTAssertTrue(horizontalAnchors.allSatisfy { !$0.vertical })
        let horizontalFrames = horizontalAnchors.map { $0.convert($0.bounds, to: nil) }
        XCTAssertEqual(horizontalFrames[0].height, BrowserChromeMetrics.addressHeight, accuracy: 1)
        XCTAssertEqual(horizontalFrames[0].midY, trafficLight.midY, accuracy: 3)

        // Switch to vertical browser tabs: preference persists, address bar moves into the titlebar row,
        // and tabs stack vertically in the trailing (right) rail at their original 34pt size.
        state.usesVerticalBrowserTabs = true
        let restoredSession = EmbeddedBrowserSession(persistent: false, defaults: prefs)
        defer { restoredSession.shutdown() }
        let restored = AppState(tasks: [], preferences: prefs, browserSession: restoredSession)
        XCTAssertTrue(restored.usesVerticalBrowserTabs)
        await settleLayout(hosting)

        let paneRect = pane.convert(pane.bounds, to: nil)
        let verticalAnchors = nativeViews(in: pane).compactMap { $0 as? BrowserTabAnchorView }
        XCTAssertEqual(verticalAnchors.count, 2)
        XCTAssertTrue(verticalAnchors.allSatisfy(\.vertical))
        let firstAnchor = try XCTUnwrap(verticalAnchors.first { $0.tab == .browser(firstWorkspaceID) })
        let secondAnchor = try XCTUnwrap(verticalAnchors.first { $0.tab == .browser(secondWorkspaceID) })
        let firstRect = firstAnchor.convert(firstAnchor.bounds, to: nil)
        let secondRect = secondAnchor.convert(secondAnchor.bounds, to: nil)
        XCTAssertEqual(firstRect.width, BrowserChromeMetrics.verticalTabHeight, accuracy: 1)
        XCTAssertEqual(firstRect.height, BrowserChromeMetrics.verticalTabHeight, accuracy: 1)
        XCTAssertEqual(secondRect.width, BrowserChromeMetrics.verticalTabHeight, accuracy: 1)
        XCTAssertEqual(secondRect.height, BrowserChromeMetrics.verticalTabHeight, accuracy: 1)
        XCTAssertEqual(paneRect.maxX - firstRect.maxX, BrowserChromeMetrics.railInset, accuracy: 2, "Vertical tabs should align inside the right rail")
        // Newer browser tabs spawn below earlier tabs in the vertical rail (AppKit Y grows upward).
        XCTAssertEqual(state.windowBrowserTabs.map(\.workspaceID), [firstWorkspaceID, secondWorkspaceID])
        XCTAssertGreaterThan(firstRect.minY, secondRect.maxY - 1, "Newer vertical tabs should spawn below earlier tabs")
        XCTAssertEqual(firstRect.minX, secondRect.minX, accuracy: 1)
        XCTAssertLessThanOrEqual(firstRect.maxY, window.frame.height - scaledHeaderHeight + 1)

        // The vertical rail scroll container spans all the way to the bottom of the window while tabs + "+" fit.
        let railScroll = try XCTUnwrap(nativeViews(in: pane).compactMap { $0 as? NSScrollView }.first)
        let railScrollRect = railScroll.convert(railScroll.bounds, to: nil)
        XCTAssertEqual(railScrollRect.minY, 0, accuracy: 1)
        XCTAssertGreaterThan(railScrollRect.height, window.frame.height - scaledHeaderHeight - 8)
        let inlineDoc = try XCTUnwrap(railScroll.documentView)
        XCTAssertEqual(
            inlineDoc.frame.height,
            BrowserChromeMetrics.verticalRailInlineHeight(tabCount: 2, showsNewTabButton: true),
            accuracy: 2,
            "With 2 tabs, the + button should sit inline inside the vertical rail scroll view"
        )

        // Clicking the inline "+" directly below the newest tab spawns a 3rd tab at the bottom of the list.
        let inlinePlusPoint = NSPoint(
            x: secondRect.midX,
            y: secondRect.minY - BrowserChromeMetrics.tabSpacing - BrowserChromeMetrics.verticalTabHeight / 2
        )
        XCTAssertGreaterThan(inlinePlusPoint.y, 100, "New-tab button should follow the last tab inline until the list fills the rail")
        try await clickInWindow(at: inlinePlusPoint, window: window, throughApplication: true)
        await settleLayout(hosting)
        XCTAssertEqual(state.windowBrowserTabs.count, 3, "Clicking inline + in the vertical rail should spawn a new tab")
        let thirdWorkspaceID = try XCTUnwrap(state.windowBrowserTabs.last?.workspaceID)
        XCTAssertNotEqual(thirdWorkspaceID, firstWorkspaceID)
        XCTAssertNotEqual(thirdWorkspaceID, secondWorkspaceID)
        let thirdAnchors = nativeViews(in: pane).compactMap { $0 as? BrowserTabAnchorView }
        let thirdAnchor = try XCTUnwrap(thirdAnchors.first { $0.tab == .browser(thirdWorkspaceID) })
        let thirdRect = thirdAnchor.convert(thirdAnchor.bounds, to: nil)
        XCTAssertGreaterThan(secondRect.minY, thirdRect.maxY - 1, "Tab spawned from + should appear below the previous last tab")
        XCTAssertEqual(
            inlineDoc.frame.height,
            BrowserChromeMetrics.verticalRailInlineHeight(tabCount: 3, showsNewTabButton: true),
            accuracy: 2
        )

        // Regression check: the vertical rail must not render a stray horizontal grey divider halfway down.
        let paneBitmap = try XCTUnwrap(pane.bitmapImageRepForCachingDisplay(in: pane.bounds))
        pane.cacheDisplay(in: pane.bounds, to: paneBitmap)
        let scaleX = CGFloat(paneBitmap.pixelsWide) / pane.bounds.width
        let scaleY = CGFloat(paneBitmap.pixelsHigh) / pane.bounds.height
        let railMidPixelX = Int(round((pane.bounds.width - BrowserChromeMetrics.railWidth / 2) * scaleX))
        let bgSampleY = Int(round((pane.bounds.height - 20) * scaleY))
        let railBg = try XCTUnwrap(paneBitmap.colorAt(x: railMidPixelX, y: bgSampleY)?.usingColorSpace(.deviceRGB))
        let midBandStart = Int(round((pane.bounds.height / 2 - 40) * scaleY))
        let midBandEnd = Int(round((pane.bounds.height / 2 + 40) * scaleY))
        for py in midBandStart...midBandEnd {
            let sample = try XCTUnwrap(paneBitmap.colorAt(x: railMidPixelX, y: py)?.usingColorSpace(.deviceRGB))
            XCTAssertEqual(sample.redComponent, railBg.redComponent, accuracy: 0.02, "Unexpected horizontal divider pixel in vertical rail at y=\(py)")
            XCTAssertEqual(sample.greenComponent, railBg.greenComponent, accuracy: 0.02, "Unexpected horizontal divider pixel in vertical rail at y=\(py)")
            XCTAssertEqual(sample.blueComponent, railBg.blueComponent, accuracy: 0.02, "Unexpected horizontal divider pixel in vertical rail at y=\(py)")
        }

        // Tab selection and hover fills match AI chat sidebar tokens (--surface-selected / --surface-hover) in both modes.
        let lightSelected = try XCTUnwrap(NSColor(BrowserChromeMetrics.tabFill(selected: true, hovered: false, colorScheme: .light)).usingColorSpace(.sRGB))
        let lightSelectedHover = try XCTUnwrap(NSColor(BrowserChromeMetrics.tabFill(selected: true, hovered: true, colorScheme: .light)).usingColorSpace(.sRGB))
        let lightHover = try XCTUnwrap(NSColor(BrowserChromeMetrics.tabFill(selected: false, hovered: true, colorScheme: .light)).usingColorSpace(.sRGB))
        let darkSelected = try XCTUnwrap(NSColor(BrowserChromeMetrics.tabFill(selected: true, hovered: false, colorScheme: .dark)).usingColorSpace(.sRGB))
        let darkHover = try XCTUnwrap(NSColor(BrowserChromeMetrics.tabFill(selected: false, hovered: true, colorScheme: .dark)).usingColorSpace(.sRGB))
        let idleFill = try XCTUnwrap(NSColor(BrowserChromeMetrics.tabFill(selected: false, hovered: false, colorScheme: .light)).usingColorSpace(.sRGB))
        XCTAssertEqual(lightSelected.redComponent, 0xea / 255.0, accuracy: 0.005)
        XCTAssertEqual(lightSelected.greenComponent, 0xea / 255.0, accuracy: 0.005)
        XCTAssertEqual(lightSelected.blueComponent, 0xed / 255.0, accuracy: 0.005)
        XCTAssertEqual(lightSelectedHover.redComponent, lightSelected.redComponent, accuracy: 0.001)
        XCTAssertEqual(lightHover.redComponent, 0xf0 / 255.0, accuracy: 0.005)
        XCTAssertEqual(lightHover.greenComponent, 0xf0 / 255.0, accuracy: 0.005)
        XCTAssertEqual(lightHover.blueComponent, 0xf1 / 255.0, accuracy: 0.005)
        XCTAssertEqual(darkSelected.redComponent, 0x30 / 255.0, accuracy: 0.005)
        XCTAssertEqual(darkSelected.greenComponent, 0x30 / 255.0, accuracy: 0.005)
        XCTAssertEqual(darkSelected.blueComponent, 0x35 / 255.0, accuracy: 0.005)
        XCTAssertEqual(darkHover.redComponent, 0x29 / 255.0, accuracy: 0.005)
        XCTAssertEqual(darkHover.greenComponent, 0x29 / 255.0, accuracy: 0.005)
        XCTAssertEqual(darkHover.blueComponent, 0x2d / 255.0, accuracy: 0.005)
        XCTAssertEqual(idleFill.alphaComponent, 0, accuracy: 0.001)

        // Close button ("x") shows only on the selected tab or on hover (never in compact icon-only mode).
        XCTAssertTrue(BrowserChromeMetrics.showsTabCloseButton(compact: false, selected: true, hovered: false))
        XCTAssertTrue(BrowserChromeMetrics.showsTabCloseButton(compact: false, selected: true, hovered: true))
        XCTAssertTrue(BrowserChromeMetrics.showsTabCloseButton(compact: false, selected: false, hovered: true))
        XCTAssertFalse(BrowserChromeMetrics.showsTabCloseButton(compact: false, selected: false, hovered: false))
        XCTAssertFalse(BrowserChromeMetrics.showsTabCloseButton(compact: true, selected: true, hovered: false))
        XCTAssertFalse(BrowserChromeMetrics.showsTabCloseButton(compact: true, selected: true, hovered: true))
        XCTAssertFalse(BrowserChromeMetrics.showsTabCloseButton(compact: true, selected: false, hovered: true))
        XCTAssertFalse(BrowserChromeMetrics.showsTabCloseButton(compact: true, selected: false, hovered: false))

        // Rendered pixel check: selected tab (third) uses the highlighted grey fill, unselected tab (first) has no outline or fill.
        let isDarkPane = pane.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        let expectedSelected = isDarkPane ? darkSelected : lightSelected
        let firstInPane = firstAnchor.convert(firstAnchor.bounds, to: pane)
        let thirdInPane = thirdAnchor.convert(thirdAnchor.bounds, to: pane)
        let selectedSampleX = Int(round(thirdInPane.midX * scaleX))
        let selectedSampleY = Int(round((pane.bounds.height - (thirdInPane.maxY - 3)) * scaleY))
        let selectedPixel = try XCTUnwrap(paneBitmap.colorAt(x: selectedSampleX, y: selectedSampleY)?.usingColorSpace(.sRGB))
        XCTAssertEqual(selectedPixel.redComponent, expectedSelected.redComponent, accuracy: 0.03)
        XCTAssertEqual(selectedPixel.greenComponent, expectedSelected.greenComponent, accuracy: 0.03)
        XCTAssertEqual(selectedPixel.blueComponent, expectedSelected.blueComponent, accuracy: 0.03)

        let railBgSRGB = try XCTUnwrap(paneBitmap.colorAt(x: railMidPixelX, y: bgSampleY)?.usingColorSpace(.sRGB))
        let unselectedSampleX = Int(round(firstInPane.midX * scaleX))
        for offsetFromTop: CGFloat in [0.5, 3.0] {
            let py = Int(round((pane.bounds.height - (firstInPane.maxY - offsetFromTop)) * scaleY))
            let px = try XCTUnwrap(paneBitmap.colorAt(x: unselectedSampleX, y: py)?.usingColorSpace(.sRGB))
            XCTAssertEqual(px.redComponent, railBgSRGB.redComponent, accuracy: 0.02, "Unselected tab should have no outline or background fill")
            XCTAssertEqual(px.greenComponent, railBgSRGB.greenComponent, accuracy: 0.02, "Unselected tab should have no outline or background fill")
            XCTAssertEqual(px.blueComponent, railBgSRGB.blueComponent, accuracy: 0.02, "Unselected tab should have no outline or background fill")
        }

        // Verify exact sticky threshold math.
        XCTAssertFalse(BrowserChromeMetrics.verticalRailPinsNewTab(tabCount: 2, showsNewTabButton: true, availableHeight: 700))
        XCTAssertTrue(BrowserChromeMetrics.verticalRailPinsNewTab(tabCount: 20, showsNewTabButton: true, availableHeight: 700))
        XCTAssertFalse(BrowserChromeMetrics.verticalRailPinsNewTab(tabCount: 20, showsNewTabButton: false, availableHeight: 700))

        // Midpoint hit-testing follows axis orientation.
        let sample = BrowserTabAnchorView(frame: NSRect(x: 0, y: 0, width: 100, height: 40))
        sample.vertical = false
        XCTAssertFalse(sample.isAfterMidpoint(CGPoint(x: 49, y: 39)))
        XCTAssertTrue(sample.isAfterMidpoint(CGPoint(x: 50, y: 1)))
        sample.vertical = true
        XCTAssertFalse(sample.isAfterMidpoint(CGPoint(x: 99, y: 19)))
        XCTAssertTrue(sample.isAfterMidpoint(CGPoint(x: 1, y: 20)))

        // Address field moves into the 40pt titlebar row and still supports click-to-select-all.
        session.selectTab(secondTab)
        await settleLayout(hosting)
        let address = try XCTUnwrap(nativeViews(in: pane).compactMap { $0 as? NSTextField }
            .first { $0.identifier?.rawValue == "browser-address" })
        XCTAssertEqual(BrowserChromeMetrics.textSize, 14.5)
        XCTAssertEqual(try XCTUnwrap(address.font?.pointSize), BrowserChromeMetrics.textSize, accuracy: 0.1)
        let addressRect = address.convert(address.bounds, to: nil)
        XCTAssertEqual(addressRect.midY, trafficLight.midY, accuracy: 3)
        try await clickInWindow(at: NSPoint(x: addressRect.midX, y: addressRect.midY), window: window, throughApplication: true)
        let editor = try XCTUnwrap(window.firstResponder as? NSTextView)
        XCTAssertEqual(editor.string, secondURL.absoluteString)
        XCTAssertEqual(editor.selectedRange(), NSRange(location: 0, length: secondURL.absoluteString.utf16.count))

        // Spawn enough tabs to overflow the rail: "+" becomes sticky at the bottom and tabs scroll above it.
        for index in 4...22 {
            _ = try session.createTab(url: URL(string: "https://example.com/tab-\(index)"))
        }
        await settleLayout(hosting)
        let overflowScroll = try XCTUnwrap(nativeViews(in: pane).compactMap { $0 as? NSScrollView }.first)
        let overflowScrollRect = overflowScroll.convert(overflowScroll.bounds, to: nil)
        let expectedFooterHeight = BrowserChromeMetrics.verticalTabHeight + 2 * BrowserChromeMetrics.railInset + 1
        XCTAssertEqual(overflowScrollRect.minY, expectedFooterHeight, accuracy: 2, "Scrolling tabs should sit above the sticky + footer")
        let overflowDoc = try XCTUnwrap(overflowScroll.documentView)
        XCTAssertEqual(
            overflowDoc.frame.height,
            BrowserChromeMetrics.verticalRailInlineHeight(tabCount: 22, showsNewTabButton: false),
            accuracy: 2,
            "Once overflowing, + moves out of the scroll view into the sticky footer"
        )

        // Clicking the sticky "+" at the bottom of the rail still spawns a new tab at the end of the list.
        let stickyPlusPoint = NSPoint(
            x: secondRect.midX,
            y: BrowserChromeMetrics.railInset + BrowserChromeMetrics.verticalTabHeight / 2
        )
        try await clickInWindow(at: stickyPlusPoint, window: window, throughApplication: true)
        await settleLayout(hosting)
        XCTAssertEqual(state.windowBrowserTabs.count, 23, "Clicking the sticky + footer should spawn a new tab")
        XCTAssertEqual(
            overflowDoc.frame.height,
            BrowserChromeMetrics.verticalRailInlineHeight(tabCount: 23, showsNewTabButton: false),
            accuracy: 2
        )

        // The pin preference (edited in Settings) reserves the right rail's expanded width.
        XCTAssertFalse(state.keepsVerticalBrowserTabsExpanded)
        let selectedWebView = try XCTUnwrap(session.webView(for: try XCTUnwrap(session.selectedTabID)))
        let collapsedWebRect = selectedWebView.convert(selectedWebView.bounds, to: nil)
        XCTAssertEqual(collapsedWebRect.minX, paneRect.minX, accuracy: 2, "Web content should start at the browser pane's leading edge")
        XCTAssertEqual(paneRect.maxX - collapsedWebRect.maxX, BrowserChromeMetrics.railWidth, accuracy: 2, "Collapsed vertical tab rail should reserve space on the right")

        state.keepsVerticalBrowserTabsExpanded = true
        try await Task.sleep(for: .milliseconds(220))
        await settleLayout(hosting)
        XCTAssertTrue(state.keepsVerticalBrowserTabsExpanded)
        let restoredExpandedSession = EmbeddedBrowserSession(persistent: false, defaults: prefs)
        defer { restoredExpandedSession.shutdown() }
        let restoredExpanded = AppState(tasks: [], preferences: prefs, browserSession: restoredExpandedSession)
        XCTAssertTrue(restoredExpanded.keepsVerticalBrowserTabsExpanded)
        let expandedTabAnchor = try XCTUnwrap(nativeViews(in: pane).compactMap { $0 as? BrowserTabAnchorView }.first)
        let expandedTabRect = expandedTabAnchor.convert(expandedTabAnchor.bounds, to: nil)
        XCTAssertEqual(expandedTabRect.width, BrowserChromeMetrics.tabWidth, accuracy: 2, "Expanded rail should show full-width tabs")
        XCTAssertEqual(paneRect.maxX - expandedTabRect.maxX, BrowserChromeMetrics.railInset, accuracy: 2, "Expanded vertical tab rail should remain anchored to the right edge")

        // Rendered pixel check on expanded vertical tabs: only the selected tab renders the trailing "x" close button at rest.
        let expandedAnchors = nativeViews(in: pane).compactMap { $0 as? BrowserTabAnchorView }
        let selectedWorkspaceID = try XCTUnwrap(session.humanTab(id: try XCTUnwrap(session.selectedTabID))?.workspaceID)
        let selectedExpandedAnchor = try XCTUnwrap(expandedAnchors.first { $0.tab == .browser(selectedWorkspaceID) })
        let unselectedExpandedAnchor = try XCTUnwrap(expandedAnchors.first { $0.tab != .browser(selectedWorkspaceID) })
        let expandedBitmap = try XCTUnwrap(pane.bitmapImageRepForCachingDisplay(in: pane.bounds))
        pane.cacheDisplay(in: pane.bounds, to: expandedBitmap)
        func hasCloseGlyphPixels(in anchor: BrowserTabAnchorView, background: NSColor) throws -> Bool {
            let rect = anchor.convert(anchor.bounds, to: pane)
            let sx = CGFloat(expandedBitmap.pixelsWide) / pane.bounds.width
            let sy = CGFloat(expandedBitmap.pixelsHigh) / pane.bounds.height
            let xStart = Int(round((rect.maxX - 30) * sx))
            let xEnd = Int(round((rect.maxX - 8) * sx))
            let yStart = Int(round((pane.bounds.height - (rect.maxY - 6)) * sy))
            let yEnd = Int(round((pane.bounds.height - (rect.minY + 6)) * sy))
            for py in min(yStart, yEnd)...max(yStart, yEnd) {
                for px in min(xStart, xEnd)...max(xStart, xEnd) {
                    if let c = expandedBitmap.colorAt(x: px, y: py)?.usingColorSpace(.sRGB) {
                        let diff = abs(c.redComponent - background.redComponent)
                            + abs(c.greenComponent - background.greenComponent)
                            + abs(c.blueComponent - background.blueComponent)
                        if diff > 0.15 { return true }
                    }
                }
            }
            return false
        }
        XCTAssertTrue(try hasCloseGlyphPixels(in: selectedExpandedAnchor, background: expectedSelected),
                      "Selected tab should render its trailing x close button")
        XCTAssertFalse(try hasCloseGlyphPixels(in: unselectedExpandedAnchor, background: railBgSRGB),
                       "Unselected non-hovered tab should hide its trailing x close button")

        let expandedWebRect = selectedWebView.convert(selectedWebView.bounds, to: nil)
        XCTAssertEqual(expandedWebRect.minX, paneRect.minX, accuracy: 2)
        XCTAssertEqual(paneRect.maxX - expandedWebRect.maxX, BrowserChromeMetrics.expandedRailWidth, accuracy: 2, "Web content should make room on the right beside the fixed expanded tab bar")

        state.keepsVerticalBrowserTabsExpanded = false
        try await Task.sleep(for: .milliseconds(220))
        await settleLayout(hosting)
        XCTAssertFalse(state.keepsVerticalBrowserTabsExpanded)
        let recollapsedTabRect = expandedTabAnchor.convert(expandedTabAnchor.bounds, to: nil)
        XCTAssertEqual(recollapsedTabRect.width, BrowserChromeMetrics.verticalTabHeight, accuracy: 2)
        let recollapsedWebRect = selectedWebView.convert(selectedWebView.bounds, to: nil)
        XCTAssertEqual(recollapsedWebRect.minX, paneRect.minX, accuracy: 2)
        XCTAssertEqual(paneRect.maxX - recollapsedWebRect.maxX, BrowserChromeMetrics.railWidth, accuracy: 2)
    }

    @MainActor
    func testSidePaneAddressUsesAnchoredBarWithMultiKeystrokeInlineAutocompleteTabAndDirectEnter() async throws {
        let profile = UUID()
        let library = try XCTUnwrap(ChromeProfileLibrary(profile: profile))
        defer { try? FileManager.default.removeItem(at: library.database.deletingLastPathComponent()) }
        let now = Date()
        let monkeyURL = try XCTUnwrap(URL(string: "https://monkeytype.com/"))
        let repoURL = try XCTUnwrap(URL(string: "https://github.com/ahmed-ela/kolmogor"))
        try library.recordVisit(url: monkeyURL, title: "Monkeytype", typed: true, at: now)
        try library.recordVisit(url: repoURL, title: "Kolmogor", typed: true, at: now.addingTimeInterval(-60))

        let prefs = isolatedTestPreferences()
        let session = EmbeddedBrowserSession(profileID: profile, defaults: prefs)
        defer { session.shutdown() }
        let state = AppState(tasks: [], preferences: prefs, browserSession: session)
        let host = NSHostingView(rootView: WebWorkspaceView(state: state))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1120, height: 740),
                              styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
                              backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.makeKeyAndOrderFront(nil)
        defer { window.close() }
        await settleLayout(host)

        // Cmd+T opens the browser pane and focuses the browser's own top URL bar (NOT a centered modal).
        state.windowHosting.open(.browser, from: window) { _ in XCTFail("Browser tab belongs in the current window") }
        let editor = try await commandEditor("browser-address", in: host, window: window)
        let field = try XCTUnwrap(editor.delegate as? NSTextField)
        let fieldRect = field.convert(field.bounds, to: nil)
        XCTAssertGreaterThan(fieldRect.midY, window.frame.height - 120,
                             "New browser tab URL editor should stay anchored in the browser bar, not centered in the window")
        let tabID = try XCTUnwrap(session.selectedTabID)
        let page = try XCTUnwrap(session.webView(for: tabID))
        XCTAssertFalse(page.acceptsFirstResponder, "Loading new-tab page must not steal focus from the inline URL bar")

        func waitForCompletion(_ expected: String, typedLength: Int) async -> Bool {
            for _ in 0..<80 {
                if editor.string == expected && editor.selectedRange() == NSRange(location: typedLength, length: expected.utf16.count - typedLength) {
                    return true
                }
                try? await Task.sleep(for: .milliseconds(15))
            }
            return false
        }

        // Typing 1st, 2nd, and 3rd characters continuously keeps blue-highlighted inline completion alive.
        editor.insertText("m", replacementRange: editor.selectedRange())
        let firstCompleted = await waitForCompletion("monkeytype.com", typedLength: 1)
        XCTAssertTrue(firstCompleted, "Expected 'm' to inline-complete 'monkeytype.com', got '\(editor.string)' sel=\(editor.selectedRange())")

        editor.insertText("o", replacementRange: editor.selectedRange())
        let secondCompleted = await waitForCompletion("monkeytype.com", typedLength: 2)
        XCTAssertTrue(secondCompleted, "Expected 2nd keystroke 'mo' to keep inline completion alive, got '\(editor.string)' sel=\(editor.selectedRange())")

        editor.insertText("n", replacementRange: editor.selectedRange())
        let thirdCompleted = await waitForCompletion("monkeytype.com", typedLength: 3)
        XCTAssertTrue(thirdCompleted, "Expected 3rd keystroke 'mon' to keep inline completion alive, got '\(editor.string)' sel=\(editor.selectedRange())")

        // Pressing Tab accepts the blue-highlighted suggestion, keeps focus in the URL bar, and places caret at end.
        editor.doCommand(by: #selector(NSResponder.insertTab(_:)))
        await settleLayout(host)
        XCTAssertTrue(window.firstResponder === editor, "Tab should accept inline completion without leaving the URL bar")
        XCTAssertEqual(editor.string, "monkeytype.com")
        XCTAssertEqual(editor.selectedRange(), NSRange(location: "monkeytype.com".utf16.count, length: 0))

        // Continuing to type after Tab and pressing Enter navigates to the extended URL.
        editor.insertText("/about", replacementRange: editor.selectedRange())
        editor.doCommand(by: #selector(NSResponder.insertNewline(_:)))
        await settleLayout(host)
        XCTAssertEqual(page.url?.absoluteString, "https://monkeytype.com/about")

        // Direct Enter on blue-highlighted prefill (without Down or Tab) navigates straight to the suggested site.
        BrowserAddressPalette.request(in: window)
        let editor2 = try await commandEditor("browser-address", in: host, window: window)
        editor2.insertText("git", replacementRange: editor2.selectedRange())
        var gitCompleted = false
        for _ in 0..<80 {
            if editor2.string == "github.com" && editor2.selectedRange() == NSRange(location: 3, length: 7) {
                gitCompleted = true; break
            }
            try? await Task.sleep(for: .milliseconds(15))
        }
        XCTAssertTrue(gitCompleted, "Expected 'git' to inline-complete 'github.com', got '\(editor2.string)' sel=\(editor2.selectedRange())")
        editor2.doCommand(by: #selector(NSResponder.insertNewline(_:)))
        await settleLayout(host)
        XCTAssertEqual(page.url?.host, "github.com")

        // Backspace clears the blue-highlighted suffix without re-inserting it, so Enter searches Google instead.
        BrowserAddressPalette.request(in: window)
        let editor3 = try await commandEditor("browser-address", in: host, window: window)
        editor3.insertText("mon", replacementRange: editor3.selectedRange())
        var monCompleted = false
        for _ in 0..<80 {
            if editor3.string == "monkeytype.com" && editor3.selectedRange() == NSRange(location: 3, length: 11) {
                monCompleted = true; break
            }
            try? await Task.sleep(for: .milliseconds(15))
        }
        XCTAssertTrue(monCompleted)
        editor3.doCommand(by: #selector(NSResponder.deleteBackward(_:)))
        try await Task.sleep(for: .milliseconds(80))
        XCTAssertEqual(editor3.string, "mon")
        XCTAssertEqual(editor3.selectedRange(), NSRange(location: 3, length: 0))
        editor3.doCommand(by: #selector(NSResponder.insertNewline(_:)))
        await settleLayout(host)
        XCTAssertEqual(page.url, try EmbeddedBrowserURLPolicy.searchURL(for: "mon"))
    }

    @MainActor
    func testInlineBrowserAddressBarKeepsFocusWhenAutofocusGoogleLikePageLoads() async throws {
        let autofocusSite = try InitialRequestHTTPFixture(
            finalStatus: 200,
            finalHTML: """
            <!doctype html>
            <html><body>
              <textarea id="q" autofocus></textarea>
              <script>
                document.getElementById('q').focus();
                setTimeout(() => document.getElementById('q').focus(), 40);
              </script>
            </body></html>
            """
        )
        let siteURL = try await autofocusSite.start().appendingPathComponent("human/final")
        defer { autofocusSite.stop() }

        let prefs = isolatedTestPreferences()
        let session = EmbeddedBrowserSession(persistent: false, defaults: prefs)
        defer { session.shutdown() }
        let state = AppState(tasks: [], preferences: prefs, browserSession: session)
        let host = NSHostingView(rootView: WebWorkspaceView(state: state))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1120, height: 740),
                              styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
                              backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.makeKeyAndOrderFront(nil)
        defer { window.close() }
        await settleLayout(host)

        // Open a new browser tab via Cmd+T -> focuses inline URL bar while page loads.
        state.windowHosting.open(.browser, from: window) { _ in XCTFail("Browser tab belongs in the current window") }
        let editor = try await commandEditor("browser-address", in: host, window: window)
        let field = try XCTUnwrap(editor.delegate as? NSTextField)
        let tabID = try XCTUnwrap(session.selectedTabID)
        let page = try XCTUnwrap(session.webView(for: tabID))

        // Navigate the background page to an autofocus page (mimicking google.com finishing its load).
        page.load(URLRequest(url: siteURL))
        let loaded = await waitForScriptBool(on: page, script: "document.readyState === 'complete' && document.getElementById('q') !== null")
        XCTAssertTrue(loaded)
        try await Task.sleep(for: .milliseconds(100))

        // First focus-steal attempt (like google.com's autofocus / JS .focus() calling makeFirstResponder(page)).
        XCTAssertFalse(page.acceptsFirstResponder)
        _ = window.makeFirstResponder(page)
        XCTAssertTrue(window.firstResponder === field.currentEditor(),
                      "Autofocus page must not steal focus from the inline URL bar on first attempt")
        let restoredEditor = try XCTUnwrap(field.currentEditor() as? NSTextView)

        // User types into the URL bar, then page tries to steal focus a second time (delayed JS .focus()).
        restoredEditor.insertText("openai.com", replacementRange: restoredEditor.selectedRange())
        let selection = NSRange(location: 3, length: 4)
        restoredEditor.setSelectedRange(selection)
        _ = window.makeFirstResponder(page)
        XCTAssertTrue(window.firstResponder === field.currentEditor(),
                      "Delayed JS focus() must not steal focus from the inline URL bar on second attempt")
        let secondEditor = try XCTUnwrap(field.currentEditor() as? NSTextView)
        XCTAssertEqual(secondEditor.string, "openai.com")
        XCTAssertEqual(secondEditor.selectedRange(), selection)
        XCTAssertFalse(page.acceptsFirstResponder)

        // Pressing Escape blurs the URL bar cleanly and restores normal webpage focusability.
        secondEditor.doCommand(by: #selector(NSResponder.cancelOperation(_:)))
        await settleLayout(host)
        XCTAssertTrue(page.acceptsFirstResponder)
        XCTAssertTrue(window.firstResponder === page || (window.firstResponder as? NSView)?.isDescendant(of: page) == true)

        // Re-focusing via Cmd+L must ALSO stay protected against a subsequent autofocus steal.
        state.windowHosting.focusBrowserAddress(in: window)
        let cmdLEditor = try await commandEditor("browser-address", in: host, window: window)
        XCTAssertTrue(cmdLEditor === field.currentEditor())
        XCTAssertFalse(page.acceptsFirstResponder)
        _ = window.makeFirstResponder(page)
        XCTAssertTrue(window.firstResponder === field.currentEditor(),
                      "Cmd+L focused URL bar must also stay protected from webpage focus steals")
    }

    @MainActor
    func testBrowserTabSearchShortcutAndVerticalRailSearchFilterArrowAndEnter() async throws {
        let prefs = isolatedTestPreferences()
        let session = EmbeddedBrowserSession(persistent: false, defaults: prefs)
        defer { session.shutdown() }
        let state = AppState(tasks: [], preferences: prefs, browserSession: session)
        state.usesVerticalBrowserTabs = true

        let pythonURL = try XCTUnwrap(URL(string: "https://docs.python.org/3/"))
        let githubRepoURL = try XCTUnwrap(URL(string: "https://github.com/ahmed-ela/kolmogor"))
        let monkeyURL = try XCTUnwrap(URL(string: "https://monkeytype.com/"))
        let githubIssuesURL = try XCTUnwrap(URL(string: "https://github.com/ahmed-ela/kolmogor/issues"))

        let pythonTab = try session.createTab(url: pythonURL)
        let githubRepoTab = try session.createTab(url: githubRepoURL)
        let monkeyTab = try session.createTab(url: monkeyURL)
        let githubIssuesTab = try session.createTab(url: githubIssuesURL)
        session.selectTab(monkeyTab)
        state.isBrowserPresented = true

        let host = NSHostingView(rootView: WebWorkspaceView(state: state))
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 1_200, height: 740),
            styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
            backing: .buffered, defer: false
        )
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.makeKeyAndOrderFront(nil)
        defer { window.close() }
        await settleLayout(host)

        // Verify matcher ranking: empty query preserves tab order, prefix/host match beats substring, multi-token works.
        let ordered = state.windowBrowserTabs
        XCTAssertEqual(BrowserTabSearchMatcher.filter(ordered, query: "").map(\.id), ordered.map(\.id))
        XCTAssertEqual(BrowserTabSearchMatcher.filter(ordered, query: "github").map(\.id), [githubRepoTab, githubIssuesTab])
        XCTAssertEqual(BrowserTabSearchMatcher.filter(ordered, query: "github issues").map(\.id), [githubIssuesTab])
        XCTAssertEqual(BrowserTabSearchMatcher.filter(ordered, query: "monkey").map(\.id), [monkeyTab])
        XCTAssertTrue(BrowserTabSearchMatcher.filter(ordered, query: "no-such-tab-xyz").isEmpty)

        // Search icon sits as the very first item at the top of the vertical tab rail (above the first tab).
        let split = try XCTUnwrap(nativeViews(in: host).compactMap { $0 as? NSSplitView }.first)
        let pane = try XCTUnwrap(split.arrangedSubviews.last)
        let firstWorkspaceID = try XCTUnwrap(session.humanTab(id: pythonTab)?.workspaceID)
        let firstTabAnchor = try XCTUnwrap(nativeViews(in: pane).compactMap { $0 as? BrowserTabAnchorView }
            .first { $0.tab == .browser(firstWorkspaceID) })
        let firstTabRect = firstTabAnchor.convert(firstTabAnchor.bounds, to: nil)
        let searchIconPoint = NSPoint(
            x: firstTabRect.midX,
            y: firstTabRect.maxY + BrowserChromeMetrics.tabSpacing + BrowserChromeMetrics.verticalTabHeight / 2
        )
        try await clickInWindow(at: searchIconPoint, window: window, throughApplication: true)
        let searchEditor = try await commandEditor("browser-tab-search", in: host, window: window)

        // Typing "github" and pressing Enter jumps directly to the first matching result.
        searchEditor.insertText("github", replacementRange: searchEditor.selectedRange())
        await settleLayout(host)
        searchEditor.doCommand(by: #selector(NSResponder.insertNewline(_:)))
        await settleLayout(host)
        XCTAssertEqual(session.selectedTabID, githubRepoTab)

        // Pressing Cmd+Shift+L autofocuses tab search; Down arrow moves to the second result and Enter selects it.
        let cmdShiftL = try XCTUnwrap(NSEvent.keyEvent(
            with: .keyDown,
            location: .zero,
            modifierFlags: [.command, .shift],
            timestamp: ProcessInfo.processInfo.systemUptime,
            windowNumber: window.windowNumber,
            context: nil,
            characters: "L",
            charactersIgnoringModifiers: "L",
            isARepeat: false,
            keyCode: 37
        ))
        XCTAssertTrue(state.windowHosting.handleReservedBrowserShortcut(cmdShiftL))
        let editor2 = try await commandEditor("browser-tab-search", in: host, window: window)
        editor2.insertText("github", replacementRange: editor2.selectedRange())
        await settleLayout(host)
        editor2.doCommand(by: #selector(NSResponder.moveDown(_:)))
        await settleLayout(host)
        editor2.doCommand(by: #selector(NSResponder.insertNewline(_:)))
        await settleLayout(host)
        XCTAssertEqual(session.selectedTabID, githubIssuesTab)

        // Escape cancels tab search without switching away from the current tab.
        XCTAssertTrue(state.windowHosting.handleReservedBrowserShortcut(cmdShiftL))
        let editor3 = try await commandEditor("browser-tab-search", in: host, window: window)
        editor3.insertText("monkey", replacementRange: editor3.selectedRange())
        await settleLayout(host)
        editor3.doCommand(by: #selector(NSResponder.cancelOperation(_:)))
        await settleLayout(host)
        XCTAssertEqual(session.selectedTabID, githubIssuesTab)

        // In horizontal tab mode with browser pane collapsed, Cmd+Shift+L reveals the browser pane,
        // focuses tab search, and Enter jumps to the first result.
        state.usesVerticalBrowserTabs = false
        state.isBrowserPresented = false
        await settleLayout(host)
        XCTAssertTrue(state.windowHosting.handleReservedBrowserShortcut(cmdShiftL))
        XCTAssertTrue(state.isBrowserPresented)
        let horizontalEditor = try await commandEditor("browser-tab-search", in: host, window: window)
        horizontalEditor.insertText("python", replacementRange: horizontalEditor.selectedRange())
        await settleLayout(host)
        horizontalEditor.doCommand(by: #selector(NSResponder.insertNewline(_:)))
        await settleLayout(host)
        XCTAssertEqual(session.selectedTabID, pythonTab)
        let pythonWeb = try XCTUnwrap(session.webView(for: pythonTab))
        XCTAssertTrue(window.firstResponder === pythonWeb || (window.firstResponder as? NSView)?.isDescendant(of: pythonWeb) == true,
                      "Selecting a tab from Browser Tab Search must focus its mounted webpage")
    }

    @MainActor
    func testSwitchingTabsFocusesSelectedPaneWithoutBreakingNewTabOrApprovalInvariants() async throws {
        let prefs = isolatedTestPreferences()
        let session = EmbeddedBrowserSession(persistent: false, defaults: prefs)
        defer { session.shutdown() }
        let agentA = AgentTask(title: "Agent A", summary: "", status: .completed, workspace: "/tmp", model: "local",
                               entries: [.init(kind: .assistant, title: "Agent", body: "Alpha")])
        let agentB = AgentTask(title: "Agent B", summary: "", status: .completed, workspace: "/tmp", model: "local",
                               entries: [.init(kind: .assistant, title: "Agent", body: "Beta")])
        let state = AppState(tasks: [agentA, agentB], preferences: prefs, browserSession: session)
        state.usesVerticalBrowserTabs = true
        let tab1 = try session.createTab(url: URL(string: "https://one.example/")!)
        let tab2 = try session.createTab(url: URL(string: "https://two.example/")!)
        session.selectTab(tab1)
        state.selectTask(agentB.id)
        state.selectTask(agentA.id)
        state.isBrowserPresented = true

        let host = NSHostingView(rootView: WebWorkspaceView(state: state))
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 1_200, height: 740),
            styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
            backing: .buffered, defer: false
        )
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.makeKeyAndOrderFront(nil)
        defer { window.close() }
        await settleLayout(host)

        let chat = try XCTUnwrap(nativeViews(in: host).compactMap { $0 as? WKWebView }.first {
            $0.configuration.urlSchemeHandler(forURLScheme: WebUIResourceLocator.scheme) != nil
        })
        let web1 = try XCTUnwrap(session.webView(for: tab1))
        let web2 = try XCTUnwrap(session.webView(for: tab2))

        func ownsFocus(_ view: NSView) -> Bool {
            guard let responder = window.firstResponder as? NSView else { return false }
            return responder === view || responder.isDescendant(of: view)
        }
        func keyEvent(_ chars: String, mods: NSEvent.ModifierFlags, keyCode: UInt16 = 0) throws -> NSEvent {
            try XCTUnwrap(NSEvent.keyEvent(
                with: .keyDown, location: .zero, modifierFlags: mods,
                timestamp: ProcessInfo.processInfo.systemUptime,
                windowNumber: window.windowNumber, context: nil,
                characters: chars, charactersIgnoringModifiers: chars,
                isARepeat: false, keyCode: keyCode
            ))
        }

        // 1. Keyboard browser tab switching preserves/invokes webpage focus instead of dropping responder to window.
        XCTAssertTrue(window.makeFirstResponder(web1))
        XCTAssertTrue(state.windowHosting.handleReservedBrowserShortcut(try keyEvent("2", mods: .command, keyCode: 19)))
        await settleLayout(host)
        XCTAssertEqual(session.selectedTabID, tab2)
        XCTAssertTrue(ownsFocus(web2), "Cmd+2 must focus the newly selected browser tab")

        XCTAssertTrue(state.windowHosting.handleReservedBrowserShortcut(try keyEvent("[", mods: [.command, .shift], keyCode: 33)))
        await settleLayout(host)
        XCTAssertEqual(session.selectedTabID, tab1)
        XCTAssertTrue(ownsFocus(web1), "Cmd+Shift+[ must focus the previous browser tab")

        XCTAssertTrue(state.windowHosting.handleReservedBrowserShortcut(try keyEvent("]", mods: [.command, .shift], keyCode: 30)))
        await settleLayout(host)
        XCTAssertEqual(session.selectedTabID, tab2)
        XCTAssertTrue(ownsFocus(web2), "Cmd+Shift+] must focus the next browser tab")

        // 2. Switching from Chat to a browser tab (including already-selected tab or collapsed browser pane) focuses the page.
        XCTAssertTrue(window.makeFirstResponder(chat))
        XCTAssertTrue(state.windowHosting.handleReservedBrowserShortcut(try keyEvent("2", mods: .command, keyCode: 19)))
        await settleLayout(host)
        XCTAssertTrue(ownsFocus(web2), "Cmd+2 from Chat on already-selected tab 2 must focus tab 2")

        XCTAssertTrue(window.makeFirstResponder(chat))
        state.isBrowserPresented = false
        await settleLayout(host)
        XCTAssertTrue(state.windowHosting.handleReservedBrowserShortcut(try keyEvent("1", mods: .command, keyCode: 18)))
        await settleLayout(host)
        XCTAssertTrue(state.isBrowserPresented)
        XCTAssertEqual(session.selectedTabID, tab1)
        XCTAssertTrue(ownsFocus(web1), "Cmd+1 revealing a collapsed browser pane must focus tab 1 on mount")

        // 3. Explicit click/select on a tab in the tab bar focuses that tab's webpage.
        XCTAssertTrue(window.makeFirstResponder(chat))
        session.selectTab(tab2, focusPage: true)
        await settleLayout(host)
        XCTAssertEqual(session.selectedTabID, tab2)
        XCTAssertTrue(ownsFocus(web2), "Clicking a browser tab must focus its webpage")

        // 4. Closing a focused browser tab with Cmd+W transfers focus to the adjacent tab, and Cmd+Shift+T focuses the reopened tab.
        XCTAssertTrue(state.windowHosting.handleReservedBrowserShortcut(try keyEvent("w", mods: .command, keyCode: 13)))
        await settleLayout(host)
        XCTAssertEqual(session.selectedTabID, tab1)
        XCTAssertTrue(ownsFocus(web1), "Closing a focused browser tab must focus the remaining adjacent tab")

        XCTAssertTrue(state.windowHosting.handleReservedBrowserShortcut(try keyEvent("t", mods: [.command, .shift], keyCode: 17)))
        await settleLayout(host)
        let reopenedID = try XCTUnwrap(session.selectedTabID)
        XCTAssertNotEqual(reopenedID, tab1)
        let reopenedWeb = try XCTUnwrap(session.webView(for: reopenedID))
        XCTAssertTrue(ownsFocus(reopenedWeb), "Reopening a closed browser tab must focus it")

        // 5. Switching agent tabs via Control+Shift+] moves focus from the browser pane to the chat pane.
        XCTAssertTrue(state.windowHosting.handleReservedBrowserShortcut(try keyEvent("]", mods: [.control, .shift], keyCode: 30)))
        await settleLayout(host)
        XCTAssertEqual(state.selectedTaskID, agentB.id)
        XCTAssertTrue(ownsFocus(chat), "Control+Shift+] from the browser pane must focus the agent conversation pane")

        // 6. Opening a new tab via Cmd+T while a webpage is focused must still focus the URL bar (never steal focus to the blank page).
        XCTAssertTrue(window.makeFirstResponder(reopenedWeb))
        state.windowHosting.open(.browser, from: window) { _ in XCTFail("Browser tab belongs in the current window") }
        let addressEditor = try await commandEditor("browser-address", in: host, window: window)
        XCTAssertTrue(window.firstResponder === addressEditor, "Cmd+T from a focused tab must keep focus in the URL bar")
        let newTabID = try XCTUnwrap(session.selectedTabID)
        let newWeb = try XCTUnwrap(session.webView(for: newTabID))
        XCTAssertFalse(newWeb.acceptsFirstResponder)
    }

    @MainActor
    func testBrowserTabSearchShowsCloseButtonAndClosesTabsInVerticalAndHorizontalModes() async throws {
        // Search results keep showing the close button on highlighted, active, or hovered rows.
        XCTAssertTrue(BrowserChromeMetrics.showsTabSearchCloseButton(highlighted: true, selected: false, hovered: false))
        XCTAssertTrue(BrowserChromeMetrics.showsTabSearchCloseButton(highlighted: false, selected: true, hovered: false))
        XCTAssertTrue(BrowserChromeMetrics.showsTabSearchCloseButton(highlighted: false, selected: false, hovered: true))
        XCTAssertFalse(BrowserChromeMetrics.showsTabSearchCloseButton(highlighted: false, selected: false, hovered: false))

        let prefs = isolatedTestPreferences()
        let session = EmbeddedBrowserSession(persistent: false, defaults: prefs)
        defer { session.shutdown() }
        let state = AppState(tasks: [], preferences: prefs, browserSession: session)
        state.usesVerticalBrowserTabs = true
        state.keepsVerticalBrowserTabsExpanded = false

        let pythonURL = try XCTUnwrap(URL(string: "https://docs.python.org/3/"))
        let githubRepoURL = try XCTUnwrap(URL(string: "https://github.com/openai/codex"))
        let monkeyURL = try XCTUnwrap(URL(string: "https://monkeytype.com/"))
        let githubIssuesURL = try XCTUnwrap(URL(string: "https://github.com/openai/codex/issues"))
        let pythonTab = try session.createTab(url: pythonURL)
        let githubRepoTab = try session.createTab(url: githubRepoURL)
        let monkeyTab = try session.createTab(url: monkeyURL)
        let githubIssuesTab = try session.createTab(url: githubIssuesURL)
        session.selectTab(monkeyTab)
        state.isBrowserPresented = true

        let host = NSHostingView(rootView: WebWorkspaceView(state: state))
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 1_200, height: 740),
            styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
            backing: .buffered, defer: false
        )
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.makeKeyAndOrderFront(nil)
        defer { window.close() }
        await settleLayout(host)

        func pressCmdShiftL() throws {
            let cmdShiftL = try XCTUnwrap(NSEvent.keyEvent(
                with: .keyDown,
                location: .zero,
                modifierFlags: [.command, .shift],
                timestamp: ProcessInfo.processInfo.systemUptime,
                windowNumber: window.windowNumber,
                context: nil,
                characters: "L",
                charactersIgnoringModifiers: "L",
                isARepeat: false,
                keyCode: 37
            ))
            XCTAssertTrue(state.windowHosting.handleReservedBrowserShortcut(cmdShiftL))
        }

        func clickSearchControl(_ identifier: String) async throws {
            var target: NSView?
            for _ in 0..<40 {
                host.layoutSubtreeIfNeeded()
                target = nativeViews(in: host).first {
                    $0.identifier?.rawValue == identifier && $0.bounds.width > 1 && $0.bounds.height > 1
                }
                if target != nil { break }
                try await Task.sleep(for: .milliseconds(20))
            }
            let view = try XCTUnwrap(target, "Expected search control \(identifier) to be rendered")
            let rect = view.convert(view.bounds, to: nil)
            try await clickInWindow(at: NSPoint(x: rect.midX, y: rect.midY), window: window, throughApplication: true)
            await settleLayout(host)
        }

        // 1. Vertical tab search: filter "github", click "x" on the first match, verify it closes
        // while keeping search active and focused so remaining matches stay actionable.
        try pressCmdShiftL()
        let verticalEditor = try await commandEditor("browser-tab-search", in: host, window: window)
        verticalEditor.insertText("github", replacementRange: verticalEditor.selectedRange())
        await settleLayout(host)

        try await clickSearchControl("browser-tab-search-close-0")
        XCTAssertFalse(session.workspaceBrowserTabs.contains { $0.id == githubRepoTab })
        XCTAssertTrue(session.workspaceBrowserTabs.contains { $0.id == githubIssuesTab })
        XCTAssertEqual(session.selectedTabID, monkeyTab)
        XCTAssertTrue(state.canReopenClosedTab)
        let stillFocusedVertical = try await commandEditor("browser-tab-search", in: host, window: window)
        XCTAssertEqual(stillFocusedVertical.string, "github")

        // Clicking the remaining matching row itself selects that tab and dismisses search.
        try await clickSearchControl("browser-tab-search-result-0")
        XCTAssertEqual(session.selectedTabID, githubIssuesTab)
        XCTAssertFalse(nativeViews(in: host).contains { $0.identifier?.rawValue == "browser-tab-search" })

        // 2. Closing the currently selected tab from vertical search keeps search active as long as other tabs remain.
        session.selectTab(monkeyTab)
        await settleLayout(host)
        try pressCmdShiftL()
        let verticalEditor2 = try await commandEditor("browser-tab-search", in: host, window: window)
        verticalEditor2.insertText("monkey", replacementRange: verticalEditor2.selectedRange())
        await settleLayout(host)

        try await clickSearchControl("browser-tab-search-close-0")
        XCTAssertFalse(session.workspaceBrowserTabs.contains { $0.id == monkeyTab })
        XCTAssertNotEqual(session.selectedTabID, monkeyTab)
        let stillFocusedAfterActiveClose = try await commandEditor("browser-tab-search", in: host, window: window)
        XCTAssertEqual(stillFocusedAfterActiveClose.string, "monkey")

        // Dismiss vertical search before testing horizontal mode.
        stillFocusedAfterActiveClose.doCommand(by: #selector(NSResponder.cancelOperation(_:)))
        await settleLayout(host)

        // 3. Horizontal tab search overlay: filter "github", click "x" to close the match while keeping search open.
        state.usesVerticalBrowserTabs = false
        await settleLayout(host)
        try pressCmdShiftL()
        let horizontalEditor = try await commandEditor("browser-tab-search", in: host, window: window)
        horizontalEditor.insertText("github", replacementRange: horizontalEditor.selectedRange())
        await settleLayout(host)

        try await clickSearchControl("browser-tab-search-close-0")
        XCTAssertFalse(session.workspaceBrowserTabs.contains { $0.id == githubIssuesTab })
        XCTAssertEqual(session.workspaceBrowserTabs.map(\.id), [pythonTab])
        let stillFocusedHorizontal = try await commandEditor("browser-tab-search", in: host, window: window)
        XCTAssertEqual(stillFocusedHorizontal.string, "github")

        // 4. Closing the very last remaining tab from search closes tab search cleanly.
        stillFocusedHorizontal.selectAll(nil)
        stillFocusedHorizontal.insertText("python", replacementRange: stillFocusedHorizontal.selectedRange())
        await settleLayout(host)
        try await clickSearchControl("browser-tab-search-close-0")
        XCTAssertTrue(session.workspaceBrowserTabs.isEmpty)
        XCTAssertFalse(nativeViews(in: host).contains { $0.identifier?.rawValue == "browser-tab-search" })
    }

    @MainActor
    func testBrowserTabTitleUsesTrailingFadeMaskWithoutEllipsis() async throws {
        XCTAssertEqual(BrowserChromeMetrics.tabTitleFadeWidth, 20)

        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 760, height: 420),
            styleMask: [.titled, .closable, .resizable],
            backing: .buffered,
            defer: false
        )
        window.appearance = NSAppearance(named: .aqua)
        window.isReleasedWhenClosed = false
        defer { window.close() }

        // 1. Direct FadingSingleLineText rendering: overflowing text must clip with a smooth
        // 20pt trailing alpha fade (no ellipsis), while fitting text stays crisp.
        let boxWidth: CGFloat = 140
        let boxHeight: CGFloat = 24
        let overflowingText = String(repeating: "M", count: 40)
        let fadingHost = NSHostingView(
            rootView: FadingSingleLineText(
                text: overflowingText,
                font: .system(size: BrowserChromeMetrics.textSize)
            )
            .foregroundStyle(Color.black)
            .frame(width: boxWidth, height: boxHeight)
            .background(Color.white)
            .environment(\.colorScheme, .light)
        )
        fadingHost.frame = NSRect(x: 0, y: 0, width: boxWidth, height: boxHeight)
        window.contentView = fadingHost
        window.layoutIfNeeded()
        await settleLayout(fadingHost)

        let fadeBitmap = try XCTUnwrap(fadingHost.bitmapImageRepForCachingDisplay(in: fadingHost.bounds))
        fadingHost.cacheDisplay(in: fadingHost.bounds, to: fadeBitmap)
        let sx = CGFloat(fadeBitmap.pixelsWide) / fadingHost.bounds.width

        func maxDarkness(
            in bitmap: NSBitmapImageRep,
            xRange: ClosedRange<CGFloat>,
            yFractionRange: ClosedRange<CGFloat> = 0.0...1.0
        ) -> CGFloat {
            let minX = max(0, Int(floor(xRange.lowerBound * sx)))
            let maxX = min(bitmap.pixelsWide - 1, Int(ceil(xRange.upperBound * sx)))
            let minY = max(0, Int(floor(CGFloat(bitmap.pixelsHigh) * yFractionRange.lowerBound)))
            let maxY = min(bitmap.pixelsHigh - 1, Int(ceil(CGFloat(bitmap.pixelsHigh) * yFractionRange.upperBound)))
            var peak: CGFloat = 0
            for py in minY...maxY {
                for px in minX...maxX {
                    if let c = bitmap.colorAt(x: px, y: py)?.usingColorSpace(.sRGB) {
                        let darkness = 1 - (c.redComponent + c.greenComponent + c.blueComponent) / 3
                        if darkness > peak { peak = darkness }
                    }
                }
            }
            return peak
        }

        let solidDarkness = maxDarkness(in: fadeBitmap, xRange: 30...90, yFractionRange: 0.25...0.50)
        let midFadeUpperDarkness = maxDarkness(in: fadeBitmap, xRange: 126...132, yFractionRange: 0.25...0.50)
        let midFadeAllDarkness = maxDarkness(in: fadeBitmap, xRange: 126...132)
        let trailingEdgeDarkness = maxDarkness(in: fadeBitmap, xRange: 138...139.5)

        XCTAssertGreaterThan(solidDarkness, 0.70, "Text in the opaque leading region should render at full contrast")
        XCTAssertGreaterThan(
            midFadeUpperDarkness,
            0.12,
            "Overflowing text should continue rendering full glyphs into the fade zone rather than replacing them with an ellipsis"
        )
        XCTAssertLessThan(
            midFadeAllDarkness,
            solidDarkness - 0.12,
            "Trailing 20pt fade zone should reduce ink opacity compared to the opaque region"
        )
        XCTAssertLessThan(
            trailingEdgeDarkness,
            0.22,
            "Far trailing edge should fade smoothly toward transparent"
        )

        // Fitting text (even extending into the last 20pt of the container) stays unmasked and crisp.
        let fittingHost = NSHostingView(
            rootView: FadingSingleLineText(
                text: "MMMMMMMMMM",
                font: .system(size: BrowserChromeMetrics.textSize)
            )
            .foregroundStyle(Color.black)
            .frame(width: boxWidth, height: boxHeight)
            .background(Color.white)
            .environment(\.colorScheme, .light)
        )
        fittingHost.frame = NSRect(x: 0, y: 0, width: boxWidth, height: boxHeight)
        window.contentView = fittingHost
        window.layoutIfNeeded()
        await settleLayout(fittingHost)

        let fittingBitmap = try XCTUnwrap(fittingHost.bitmapImageRepForCachingDisplay(in: fittingHost.bounds))
        fittingHost.cacheDisplay(in: fittingHost.bounds, to: fittingBitmap)
        let fittingEndDarkness = maxDarkness(in: fittingBitmap, xRange: 118...134, yFractionRange: 0.25...0.50)
        XCTAssertGreaterThan(
            fittingEndDarkness,
            0.70,
            "Text that fits inside the available width should remain crisp without fading"
        )

        // 2. End-to-end EmbeddedBrowserPane check in expanded vertical rail and horizontal tabs:
        // long tab titles keep exact tab dimensions and fade cleanly without bleeding past the tab.
        let prefs = isolatedTestPreferences()
        let session = EmbeddedBrowserSession(persistent: false, defaults: prefs)
        defer { session.shutdown() }
        let longHostURL = try XCTUnwrap(URL(string: "https://\(String(repeating: "m", count: 40)).example.com/"))
        let longTabID = try session.createTab(url: longHostURL)
        session.selectTab(longTabID)

        let state = AppState(tasks: [], preferences: prefs, browserSession: session)
        state.usesVerticalBrowserTabs = true
        state.keepsVerticalBrowserTabsExpanded = true
        state.isBrowserPresented = true

        let workspaceHost = NSHostingView(
            rootView: WebWorkspaceView(state: state)
                .environment(\.colorScheme, .light)
        )
        let workspaceWindow = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 1_200, height: 740),
            styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        workspaceWindow.appearance = NSAppearance(named: .aqua)
        workspaceWindow.isReleasedWhenClosed = false
        workspaceWindow.contentView = workspaceHost
        workspaceWindow.makeKeyAndOrderFront(nil)
        defer { workspaceWindow.close() }
        await settleLayout(workspaceHost)

        let split = try XCTUnwrap(nativeViews(in: workspaceHost).compactMap { $0 as? NSSplitView }.first)
        let pane = try XCTUnwrap(split.arrangedSubviews.last)
        let longWorkspaceID = try XCTUnwrap(session.humanTab(id: longTabID)?.workspaceID)
        let verticalAnchor = try XCTUnwrap(
            nativeViews(in: pane)
                .compactMap { $0 as? BrowserTabAnchorView }
                .first { $0.tab == .browser(longWorkspaceID) }
        )
        let verticalRect = verticalAnchor.convert(verticalAnchor.bounds, to: pane)
        XCTAssertEqual(verticalRect.width, BrowserChromeMetrics.tabWidth, accuracy: 2)
        XCTAssertEqual(verticalRect.height, BrowserChromeMetrics.verticalTabHeight, accuracy: 1)

        let verticalBitmap = try XCTUnwrap(pane.bitmapImageRepForCachingDisplay(in: pane.bounds))
        pane.cacheDisplay(in: pane.bounds, to: verticalBitmap)
        let vsx = CGFloat(verticalBitmap.pixelsWide) / pane.bounds.width
        let vsy = CGFloat(verticalBitmap.pixelsHigh) / pane.bounds.height
        let selectedBg = try XCTUnwrap(
            NSColor(BrowserChromeMetrics.tabSelectedFill(for: .light)).usingColorSpace(.sRGB)
        )

        func maxContrastAgainstSelectedTab(xRange: ClosedRange<CGFloat>, yInset: CGFloat = 8) -> CGFloat {
            let minX = max(0, Int(floor(xRange.lowerBound * vsx)))
            let maxX = min(verticalBitmap.pixelsWide - 1, Int(ceil(xRange.upperBound * vsx)))
            let topY = pane.bounds.height - (verticalRect.maxY - yInset)
            let bottomY = pane.bounds.height - (verticalRect.minY + yInset)
            let minY = max(0, Int(floor(min(topY, bottomY) * vsy)))
            let maxY = min(verticalBitmap.pixelsHigh - 1, Int(ceil(max(topY, bottomY) * vsy)))
            var peak: CGFloat = 0
            for py in minY...maxY {
                for px in minX...maxX {
                    if let c = verticalBitmap.colorAt(x: px, y: py)?.usingColorSpace(.sRGB) {
                        let dr = abs(c.redComponent - selectedBg.redComponent)
                        let dg = abs(c.greenComponent - selectedBg.greenComponent)
                        let db = abs(c.blueComponent - selectedBg.blueComponent)
                        let diff = (dr + dg + db) / 3
                        if diff > peak { peak = diff }
                    }
                }
            }
            return peak
        }

        // Selected vertical tab layout: 8*scale padding + 14*scale favicon + 6*scale spacing on left,
        // 4*scale spacing + 18*scale close button + 8*scale padding on right (~39.2pt from maxX).
        let scale = BrowserChromeMetrics.tabScale
        let titleStartX = verticalRect.minX + (8 + 14 + 6) * scale
        let titleEndX = verticalRect.maxX - (8 + 18 + 4) * scale
        let tabSolidContrast = maxContrastAgainstSelectedTab(xRange: (titleStartX + 10)...(titleEndX - 30))
        let tabTrailingContrast = maxContrastAgainstSelectedTab(xRange: (titleEndX - 2)...(titleEndX - 0.5))
        XCTAssertGreaterThan(tabSolidContrast, 0.45, "Vertical browser tab title should render crisp ink before the fade")
        XCTAssertLessThan(
            tabTrailingContrast,
            tabSolidContrast * 0.45,
            "Vertical browser tab title should fade out smoothly before the close button"
        )

        // Switching to horizontal tabs keeps exact horizontal tab dimensions.
        state.usesVerticalBrowserTabs = false
        await settleLayout(workspaceHost)

        let horizontalAnchor = try XCTUnwrap(
            nativeViews(in: pane)
                .compactMap { $0 as? BrowserTabAnchorView }
                .first { $0.tab == .browser(longWorkspaceID) }
        )
        let horizontalRect = horizontalAnchor.convert(horizontalAnchor.bounds, to: pane)
        XCTAssertEqual(horizontalRect.width, BrowserChromeMetrics.horizontalTabWidth, accuracy: 2)
        XCTAssertEqual(horizontalRect.height, BrowserChromeMetrics.addressHeight, accuracy: 1)
    }

    @MainActor
    private func nativeViews(in root: NSView) -> [NSView] {
        var pending = [root]
        var result: [NSView] = []
        while let view = pending.popLast(), result.count < 2_048 {
            result.append(view)
            pending.append(contentsOf: view.subviews)
        }
        return result
    }

    @MainActor
    private func settleLayout(_ hosting: NSView) async {
        for _ in 0..<4 {
            hosting.layoutSubtreeIfNeeded()
            try? await Task.sleep(for: .milliseconds(25))
        }
        hosting.layoutSubtreeIfNeeded()
    }

    @MainActor
    private func waitForScriptBool(on view: WKWebView, script: String) async -> Bool {
        for _ in 0..<100 {
            if (try? await view.evaluateJavaScript(script)) as? Bool == true { return true }
            try? await Task.sleep(for: .milliseconds(50))
        }
        return false
    }

    @MainActor
    private func writeWorkspacePNG(_ view: NSView, path: String) throws {
        guard path.hasPrefix("/"), URL(fileURLWithPath: path).pathExtension.lowercased() == "png" else {
            XCTFail("The optional workspace render path must be an absolute PNG path")
            return
        }
        let bitmap = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds))
        view.cacheDisplay(in: view.bounds, to: bitmap)
        let png = try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
        XCTAssertGreaterThan(png.count, 3_000)
        try png.write(to: URL(fileURLWithPath: path), options: .withoutOverwriting)
    }

    @MainActor
    private func writeWebSnapshot(_ view: WKWebView, path: String) async throws {
        guard path.hasPrefix("/"), URL(fileURLWithPath: path).pathExtension.lowercased() == "png" else {
            XCTFail("The optional web render path must be an absolute PNG path")
            return
        }
        let configuration = WKSnapshotConfiguration()
        configuration.rect = view.bounds
        configuration.afterScreenUpdates = true
        let image = try await view.takeSnapshot(configuration: configuration)
        let bitmap = try XCTUnwrap(NSBitmapImageRep(data: XCTUnwrap(image.tiffRepresentation)))
        let png = try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
        XCTAssertGreaterThan(png.count, 3_000)
        try png.write(to: URL(fileURLWithPath: path), options: .withoutOverwriting)
    }
}

private actor TabLauncherRuntime: AgentRuntimeClient {
    nonisolated let providerName = "Keyboard test"
    private(set) var submissions: [(id: String, prompt: String, modelID: String)] = []
    let history: WorkspaceHistory
    init(history: WorkspaceHistory = WorkspaceHistory(tasks: [])) { self.history = history }
    func loadTasks() async throws -> [AgentTask] { history.tasks }
    func loadWorkspaceHistory(including threadIDs: Set<String>, excluding deletedIDs: Set<String>) async throws -> WorkspaceHistory { history }
    nonisolated func events() -> AsyncStream<AgentRuntimeEvent> { AsyncStream { $0.finish() } }
    func submit(prompt: String, toTaskID taskID: String, modelID: String) async throws {
        submissions.append((taskID, prompt, modelID))
    }
    func interrupt(taskID: String) async throws {}
    func resolveApproval(requestID: String, approved: Bool) async throws {}
}
