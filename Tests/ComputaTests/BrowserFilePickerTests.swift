import AppKit
import WebKit
import XCTest
@testable import Computa

@MainActor
final class BrowserFilePickerTests: XCTestCase {
    // No desktop focus, account, or actual user files. Only replace the final
    // NSOpenPanel selection. A real WebKit click must reach the shipping delegate.
    private final class Window: NSWindow {
        var active = true
        override var isVisible: Bool { true }
        override var isKeyWindow: Bool { active }
    }

    @MainActor
    private final class Page {
        let session = EmbeddedBrowserSession(persistent: false)
        let window = Window(contentRect: NSRect(x: 0, y: 0, width: 480, height: 320),
                            styleMask: .borderless, backing: .buffered, defer: false)
        let host = EmbeddedBrowserPageContainer()
        let tab: UUID
        let view: WKWebView
        var panels: [NSOpenPanel] = []
        var replies: [BrowserFilePicker.Reply] = []

        enum Kind { case normal, mobile, tool, signIn }

        init(_ kind: Kind = .normal) throws {
            window.isReleasedWhenClosed = false
            window.contentView = host
            switch kind {
            case .normal, .mobile: tab = try session.createTab(requestsMobileSite: kind == .mobile)
            case .tool:
                tab = try session.createToolTab(url: XCTUnwrap(URL(string: "about:blank")))
                session.selectTab(tab)
            case .signIn:
                tab = try session.openKimiModelSignInForTesting()
            }
            view = try XCTUnwrap(session.webView(for: tab))
            mount()
            session.presentFilePicker = { [weak self] panel, window, reply in
                guard let self else { reply(nil); return }
                XCTAssertTrue(window === self.window)
                self.panels.append(panel)
                self.replies.append(reply)
            }
        }

        func mount(blocked: Bool = false) {
            host.update(session: session, tabID: tab, webView: view,
                        interactionBlocked: blocked, suppressesAutoFocus: true)
        }

        func close() {
            session.shutdown()
            window.close()
        }

        func load(_ attributes: String = "", url: String = "https://files.example.org/private?value=secret") async throws {
            view.loadHTMLString("""
                <style>body,button {margin:0;width:100vw;height:100vh}</style>
                <button onclick="document.getElementById('pick').click()">Attach</button>
                <input hidden type="file" id="pick" \(attributes)>
                <script>
                window.result = 'pending';
                pick.oncancel = () => window.result = 'cancelled';
                pick.onchange = async () => {
                  const contents = await Promise.all([...pick.files].map(async file =>
                    (file.webkitRelativePath || file.name) + '=' + await file.text()));
                  window.result = contents.sort().join(',');
                };
                </script>
                """, baseURL: try XCTUnwrap(URL(string: url)))
            // Direct WebKit loads report provisional navigation asynchronously.
            // The browser tool readiness API intentionally excludes open sheets.
            let deadline = ContinuousClock.now + .seconds(5)
            while view.isLoading && ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(15)) }
            try await waitResult("pending")
        }

        func click(at location: NSPoint = NSPoint(x: 110, y: 150)) throws {
            for type: NSEvent.EventType in [.leftMouseDown, .leftMouseUp] {
                let event = try XCTUnwrap(NSEvent.mouseEvent(with: type, location: location,
                    modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                    context: nil, eventNumber: 0, clickCount: 1, pressure: type == .leftMouseDown ? 1 : 0))
                if type == .leftMouseDown { view.mouseDown(with: event) } else { view.mouseUp(with: event) }
            }
        }

        func request() async throws -> NSOpenPanel {
            let n = panels.count
            try click()
            let deadline = ContinuousClock.now + .seconds(3)
            while panels.count == n && ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(20))
            }
            return try XCTUnwrap(panels.indices.contains(n) ? panels[n] : nil, "Missing WebKit file panel")
        }

        func waitResult(_ expected: String) async throws {
            let deadline = ContinuousClock.now + .seconds(4)
            var result: String?
            repeat {
                result = try await view.evaluateJavaScript("window.result") as? String
                if result == expected { return }
                try await Task.sleep(for: .milliseconds(20))
            } while ContinuousClock.now < deadline
            XCTFail("Expected \(expected), got \(result ?? "missing")")
        }
    }

    private func folder() throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("Picker-\(UUID())", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        try Data("A".utf8).write(to: root.appendingPathComponent("one.txt"))
        try Data("B".utf8).write(to: root.appendingPathComponent("two.txt"))
        return root
    }

    func testWebKitAttachmentAndCancelThenRetry() async throws {
        let page = try Page()
        defer { page.close() }
        let root = try folder()
        defer { try? FileManager.default.removeItem(at: root) }
        try await page.load("accept='.txt'")
        let panel = try await page.request()
        XCTAssertTrue(panel.canChooseFiles)
        XCTAssertFalse(panel.canChooseDirectories)
        XCTAssertFalse(panel.allowsMultipleSelection)
        XCTAssertTrue(panel.message.contains("https://files.example.org"))
        XCTAssertFalse(panel.message.contains("secret"))
        XCTAssertNil(page.session.browserToolTab(id: page.tab))
        page.replies[0](nil)
        try await page.waitResult("cancelled")
        let file = root.appendingPathComponent("one.txt")
        _ = try await page.request()
        page.replies[0]([root.appendingPathComponent("two.txt")])
        page.replies[1]([file])
        try await page.waitResult("one.txt=A")
        XCTAssertNotNil(page.session.browserToolTab(id: page.tab))
        XCTAssertNil(page.session.errorMessage)
        try assertHumanBrowserScripts(page.view)
    }

    func testMultipleFilesOnAnotherOriginInMobileLayout() async throws {
        let page = try Page(.mobile)
        defer { page.close() }
        let root = try folder()
        defer { try? FileManager.default.removeItem(at: root) }
        try await page.load("multiple", url: "http://127.0.0.1:8016/upload")
        let panel = try await page.request()
        XCTAssertTrue(panel.allowsMultipleSelection)
        XCTAssertTrue(panel.message.contains("http://127.0.0.1:8016"))
        page.replies[0]([root.appendingPathComponent("one.txt"), root.appendingPathComponent("two.txt")])
        try await page.waitResult("one.txt=A,two.txt=B")
    }

    func testFolderPickerReturnsRelativePaths() async throws {
        let page = try Page()
        defer { page.close() }
        let root = try folder()
        defer { try? FileManager.default.removeItem(at: root) }
        try await page.load("webkitdirectory")
        let panel = try await page.request()
        XCTAssertTrue(panel.canChooseDirectories)
        XCTAssertFalse(panel.canChooseFiles)
        page.replies[0]([root])
        try await page.waitResult("\(root.lastPathComponent)/one.txt=A,\(root.lastPathComponent)/two.txt=B")
    }

    func testEmbeddedUploadUsesFrameOriginAndNativeFileInput() async throws {
        let uploader = try InitialRequestHTTPFixture(finalStatus: 200, finalHTML: """
            <!doctype html><form method="post" action="/receive" enctype="multipart/form-data">
              <input type=file name=attachment><br><button type=submit>Submit</button>
            </form>
            """)
        let base = try await uploader.start()
        defer { uploader.stop() }
        let page = try Page()
        defer { page.close() }
        let root = try folder()
        defer { try? FileManager.default.removeItem(at: root) }
        let url = base.appendingPathComponent("human/final")
        page.view.loadHTMLString("""
            <iframe style="position:fixed;inset:0;width:100%;height:100%;border:0"
             src="\(url)" onload="window.result='frame-ready'"></iframe>
            """, baseURL: URL(string: "http://127.0.0.1:8016/outer"))
        try await page.waitResult("frame-ready")
        let location = NSPoint(x: 42, y: page.view.bounds.height - 18)
        try page.click(at: location)
        let deadline = ContinuousClock.now + .seconds(4)
        while page.panels.isEmpty && ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(20)) }
        let panel = try XCTUnwrap(page.panels.first)
        XCTAssertEqual(panel.message, "Choose a file to share with http://127.0.0.1:\(try XCTUnwrap(base.port)).")
        page.replies[0]([root.appendingPathComponent("one.txt")])
        try page.click(at: NSPoint(x: 32, y: page.view.bounds.height - 40))
        let received = ContinuousClock.now + .seconds(4)
        while !uploader.requests.contains(where: { $0.method == "POST" }) && ContinuousClock.now < received {
            try await Task.sleep(for: .milliseconds(20))
        }
        let request = try XCTUnwrap(uploader.requests.first { $0.method == "POST" && $0.path == "/receive" })
        let body = String(decoding: request.body, as: UTF8.self)
        XCTAssertTrue(body.contains("filename=\"one.txt\""))
        XCTAssertTrue(body.contains("\r\n\r\nA\r\n"))
        XCTAssertFalse(body.contains(root.path))
        XCTAssertFalse(body.contains("two.txt"))
    }

    func testToolOwnedBorrowedModelAndSignInPagesCannotPickFiles() async throws {
        for kind in [Page.Kind.tool, .signIn] {
            let page = try Page(kind)
            defer { page.close() }
            try await page.load()
            try page.click()
            try await page.waitResult("cancelled")
            XCTAssertTrue(page.panels.isEmpty)
        }

        let page = try Page()
        let renderWindow = Window(contentRect: NSRect(x: 0, y: 0, width: 1024, height: 768),
                                  styleMask: .borderless, backing: .buffered, defer: false)
        renderWindow.isReleasedWhenClosed = false
        defer { page.close(); renderWindow.close() }
        let renderHost = EmbeddedModelRenderContainer(session: page.session)
        renderWindow.contentView = renderHost
        page.session.installModelRenderHost(renderHost)
        let model = try page.session.createUnloadedModelTabForTesting()
        XCTAssertThrowsError(try page.session.presentTab(model, in: page.host))
        try await page.load()
        let lease = try page.session.acquireToolRendering(tabID: page.tab)
        try page.click()
        try await page.waitResult("cancelled")
        XCTAssertTrue(page.panels.isEmpty)
        page.session.releaseToolRendering(tabID: page.tab, lease: lease)
        _ = try await page.request()
        XCTAssertThrowsError(try page.session.acquireToolRendering(tabID: page.tab))
        page.replies[0](nil)
    }

    func testDeclinesWhenInactiveBlockedHiddenOrMutatedByTools() async throws {
        let page = try Page()
        defer { page.close() }
        try await page.load()
        page.window.active = false
        try page.click()
        try await page.waitResult("cancelled")
        page.window.active = true
        try await page.load()
        page.mount(blocked: true)
        try page.click()
        try await page.waitResult("cancelled")
        page.mount()
        try await page.load()
        let other = try page.session.createTab()
        try page.click()
        try await page.waitResult("cancelled")
        page.session.selectTab(page.tab)
        page.session.closeTab(other)
        try await page.load()
        let generation = try XCTUnwrap(page.session.documentGeneration(for: page.tab))
        _ = try page.session.prepareToolMutation(tabID: page.tab, generation: generation)
        try page.click()
        try await page.waitResult("cancelled")
        XCTAssertTrue(page.panels.isEmpty)
        XCTAssertNil(page.session.errorMessage)
        try await page.load()
        _ = try await page.request()
        page.replies[0](nil)
        try await page.waitResult("cancelled")
    }

    func testTabSwitchNavigationAndDetachmentCancelPendingReplies() async throws {
        let page = try Page()
        defer { page.close() }
        let root = try folder()
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent("one.txt")
        try await page.load()
        _ = try await page.request()
        XCTAssertThrowsError(try page.session.prepareToolMutation(tabID: page.tab,
            generation: XCTUnwrap(page.session.documentGeneration(for: page.tab))))
        let other = try page.session.createTab()
        page.session.selectTab(page.tab)
        page.session.closeTab(other)
        page.replies[0]([file])
        try await page.waitResult("cancelled")
        _ = try await page.request()
        try await page.load(url: "https://another.example.org/")
        _ = try await page.request()
        page.replies[1]([file])
        XCTAssertNil(page.session.browserToolTab(id: page.tab))
        page.host.detach()
        page.replies[2]([file])
        try await page.waitResult("cancelled")
        page.mount()
        _ = try await page.request()
        page.session.closeTab(page.tab)
        page.replies[3]([file])
        XCTAssertNil(page.session.webView(for: page.tab))
    }

    func testStaleResultDuplicateRequestsAndCancellationResolveOnce() {
        let window = Window(contentRect: .zero, styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let picker = BrowserFilePicker()
        var selections: [[URL]?] = []
        var respond: BrowserFilePicker.Reply?
        let url = URL(fileURLWithPath: "/unused")
        func start(current: Bool = true) {
            picker.choose(in: window, origin: "https://example.org", multiple: false, directories: false,
                          present: { _, _, callback in respond = callback }, stillCurrent: { current },
                          reply: { selections.append($0) })
        }
        start()
        start()
        XCTAssertEqual(selections, [nil])
        picker.cancel()
        respond?([url])
        picker.cancel()
        XCTAssertEqual(selections, [nil, nil])
        start(current: false)
        respond?([url])
        start()
        respond?([url, url])
        start()
        respond?([URL(string: "https://example.org/")!])
        XCTAssertEqual(selections, [nil, nil, nil, nil, nil])
        start()
        respond?([url])
        respond?(nil)
        XCTAssertEqual(selections, [nil, nil, nil, nil, nil, [url]])
    }

    func testOriginOmitsDefaultPortsAndRejectsOpaqueOrigins() {
        XCTAssertEqual(BrowserFilePicker.origin(scheme: "https", host: "files.example", port: 443), "https://files.example")
        XCTAssertEqual(BrowserFilePicker.origin(scheme: "http", host: "files.example", port: 0), "http://files.example")
        XCTAssertNil(BrowserFilePicker.origin(scheme: "data", host: "files.example", port: 0))
        XCTAssertNil(BrowserFilePicker.origin(scheme: "https", host: "", port: 0))
        XCTAssertNil(BrowserFilePicker.origin(scheme: "https", host: "example.org", port: 65536))
    }
}
