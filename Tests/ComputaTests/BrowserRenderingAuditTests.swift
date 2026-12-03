import AppKit
import SwiftUI
import WebKit
import XCTest
@testable import Computa

/// Exercise the shipping presentation and fit code with real WebKit, without
/// ordering a window on screen or using a person's browsing session.
@MainActor final class BrowserRenderingAuditTests: XCTestCase {
    @MainActor private final class Fixture {
        let session = EmbeddedBrowserSession(persistent: false)
        let window = NSWindow(contentRect: .init(x: 0, y: 0, width: 500, height: 400),
                              styleMask: .borderless, backing: .buffered, defer: false)
        let tab: UUID
        let web: WKWebView
        let host: NSView
        init() throws {
            window.isReleasedWhenClosed = false
            tab = try session.createTab()
            web = try XCTUnwrap(session.webView(for: tab))
            host = try XCTUnwrap(window.contentView)
            try session.presentTab(tab, in: host)
        }
        func load(_ body: String) async throws {
            let marker = UUID().uuidString
            web.loadHTMLString("<!doctype html><meta name='fixture' content='\(marker)'>" + body,
                               baseURL: URL(string: "https://render.example.test/"))
            for _ in 0..<160 {
                if !web.isLoading, (try? await web.evaluateJavaScript(
                    "document.readyState==='complete' && document.querySelector('meta[name=fixture]')?.content==='\(marker)'"
                )) as? Bool == true { return }
                try await Task.sleep(for: .milliseconds(25))
            }
            throw NSError(domain: "Render fixture did not load", code: 1)
        }
        func close() {
            XCTAssertFalse(window.isVisible)
            session.shutdown()
            window.close()
        }
    }

    func testFitMeasuresReachableHorizontalLayoutNotClippedDecorations() async throws {
        let f = try Fixture()
        defer { f.close() }
        for (rule, boxWidth, margin, expected) in [
            ("html{overflow-x:hidden;overflow-y:auto}", 0, 0, 1.0),
            ("body{overflow-x:clip}", 0, 0, 1.0),
            ("html{overflow:hidden}", 760, 40, 840.0),
            ("html{overflow-x:auto;overflow-y:hidden}", 0, 0, 1400.0)
        ] {
            try await f.load("""
            <style>body{margin:0 \(margin)px;min-width:\(boxWidth)px;height:3000px}
            \(rule) aside{position:absolute;left:1300px;width:100px;height:10px}
            main{display:flex;justify-content:space-between}</style>
            <main><span>Article</span><button>Options</button></main><aside></aside>
            """)
            let raw = try await f.web.callAsyncJavaScript(EmbeddedBrowserPageFit.measureWidth,
                arguments: [:], in: nil, contentWorld: EmbeddedBrowserPageFit.world)
            let width = try XCTUnwrap(raw as? Double)
            print("Fit \(rule) body minimum \(boxWidth), margin \(margin): measured \(width), expected \(expected)")
            XCTAssertEqual(width, expected, accuracy: 1, rule)
            f.session.fitPageToPane(tabID: f.tab)
            // The WebContent process services this IPC after the fit request.
            _ = try await f.web.evaluateJavaScript("document.documentElement.offsetWidth")
            let scale = max(0.45, min(1, 500 / expected))
            for _ in 0..<40 {
                if abs(f.web.pageZoom - scale) < 0.002 { break }
                try await Task.sleep(for: .milliseconds(25))
            }
            XCTAssertEqual(f.web.pageZoom, scale, accuracy: 0.002, rule)
            if boxWidth > 0 {
                let reachable = try await f.web.evaluateJavaScript("""
                (() => { const b = document.querySelector('button'), r = b.getBoundingClientRect();
                    return document.elementFromPoint(r.right-1, r.top+r.height/2) === b; })()
                """)
                XCTAssertEqual(reachable as? Bool, true, "The rightmost control must be reachable without horizontal scrolling")
            }
            if rule.contains("overflow-y:auto") {
                let scrolled = try await f.web.evaluateJavaScript("scrollTo(0,350); window.scrollY")
                XCTAssertEqual(scrolled as? Int, 350, "Clipping decoration must not disable vertical scrolling")
            }
        }
    }

    func testPresentIsIdempotentAndPageStaysBelowNativeChromeOnReturn() throws {
        final class CountingHost: NSView {
            var webRemovals = 0
            override func willRemoveSubview(_ subview: NSView) {
                if subview is WKWebView { webRemovals += 1 }
                super.willRemoveSubview(subview)
            }
        }
        let f = try Fixture()
        defer { f.close() }
        let pane = CountingHost(frame: f.host.bounds)
        f.host.addSubview(pane)
        try f.session.presentTab(f.tab, in: pane)
        let chrome = NSView(frame: .init(x: 10, y: 10, width: 100, height: 50))
        pane.addSubview(chrome, positioned: .above, relativeTo: f.web)
        let sample = NSPoint(x: 40, y: 35)
        XCTAssertTrue(pane.hitTest(sample) === chrome)
        try f.session.presentTab(f.tab, in: pane)
        XCTAssertEqual(pane.webRemovals, 0, "An unchanged host must not detach the live page")
        XCTAssertTrue(pane.hitTest(sample) === chrome, "Re-presentation covered native chrome")
        let backing = NSView(frame: .init(x: -1024, y: 0, width: 1024, height: 768))
        f.host.addSubview(backing)
        f.session.installModelRenderHost(backing)
        let lease = try f.session.acquireToolRendering(tabID: f.tab)
        XCTAssertTrue(f.web.superview === backing)
        f.session.releaseToolRendering(tabID: f.tab, lease: lease)
        XCTAssertTrue(f.web.superview === pane)
        XCTAssertTrue(pane.hitTest(sample) === chrome, "Returning from background covered native chrome")
    }

    func testBorrowedHumanPaneExplainsMissingPageUntilFinalLeaseReturns() async throws {
        let f = try Fixture()
        defer { f.close() }
        try await f.load("<title>Test article</title><article>Keep this document</article>")
        let pane = NSHostingView(rootView: EmbeddedBrowserPane(session: f.session, onCloseTab: { _ in }, onClose: {}))
        pane.frame = f.host.bounds
        f.host.addSubview(pane)
        let backing = NSView(frame: .init(x: -1024, y: 0, width: 1024, height: 768))
        f.host.addSubview(backing)
        f.session.installModelRenderHost(backing)
        func refresh() async throws {
            pane.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(100))
            pane.layoutSubtreeIfNeeded()
        }
        func label(in v: NSView) -> NSTextField? {
            if let field = v as? NSTextField, field.identifier?.rawValue == "browser-borrowed-page-status",
               !field.isHiddenOrHasHiddenAncestor { return field }
            return v.subviews.lazy.compactMap { label(in: $0) }.first
        }
        try await refresh()
        XCTAssertTrue(f.web.isDescendant(of: pane))
        let generation = f.session.documentGeneration(for: f.tab)
        let first = try f.session.acquireToolRendering(tabID: f.tab)
        let second = try f.session.acquireToolRendering(tabID: f.tab)
        try await refresh()
        XCTAssertFalse(f.web.isDescendant(of: pane))
        XCTAssertTrue(f.web.superview === backing)
        func checkStatus() {
            guard let status = label(in: pane) else { return XCTFail("Human pane has neither a page nor a rendering status") }
            XCTAssertTrue(status.stringValue.contains("agent"))
            let rect = status.convert(status.bounds, to: pane)
            XCTAssertGreaterThan(rect.width, 0)
            XCTAssertTrue(pane.bounds.intersects(rect))
        }
        checkStatus()
        let other = try f.session.createTab()
        try await refresh()
        XCTAssertEqual(f.session.selectedTabID, other)
        XCTAssertNil(label(in: pane), "Borrow status belongs to one tab, not the window")
        f.session.selectTab(f.tab)
        try await refresh()
        checkStatus()
        f.session.releaseToolRendering(tabID: f.tab, lease: first)
        try await refresh()
        checkStatus()
        f.session.releaseToolRendering(tabID: f.tab, lease: second)
        try await refresh()
        XCTAssertNil(label(in: pane))
        XCTAssertTrue(f.web.isDescendant(of: pane))
        XCTAssertEqual(f.session.documentGeneration(for: f.tab), generation)
    }

    func testNestedEditorScrollPreservesStickyControlsAndOuterViewportAcrossResize() async throws {
        let f = try Fixture()
        defer { f.close() }
        try await f.load("""
        <style>*{margin:0}body{overflow:hidden}iframe{display:block;border:0;width:100vw;height:100vh}</style>
        <iframe srcdoc="<style>*{margin:0}main{height:100vh;overflow:auto}header{position:sticky;top:0;height:32px;background:white}article{height:3200px}footer{height:40px}</style><main><header>Toolbar</header><article>Pages</article><footer>End</footer></main>"></iframe>
        """)
        for width in [500, 360] {
            f.window.setContentSize(NSSize(width: width, height: 400))
            var reached = false
            for _ in 0..<100 {
                reached = (try await f.web.evaluateJavaScript("""
                (() => { const frame=document.querySelector('iframe'), child=frame.contentDocument;
                    const main=child.querySelector('main'); if(!main) return false;
                    main.scrollTop=main.scrollHeight;
                    return main.scrollTop>2000 && innerWidth===\(width) && scrollY===0 &&
                        child.documentElement.clientWidth===innerWidth && frame.contentWindow.scrollY===0 &&
                        child.elementFromPoint(10,10)?.tagName==='HEADER' &&
                        child.elementFromPoint(10,innerHeight-2)?.tagName==='FOOTER' &&
                        document.elementFromPoint(10,innerHeight-2)===frame; })()
                """)) as? Bool == true
                if reached { break }
                try await Task.sleep(for: .milliseconds(20))
            }
            XCTAssertTrue(reached, "Frame editor toolbar and end of document must be reachable at \(width)pt")
            XCTAssertEqual(f.web.pageZoom, 1)
        }
    }

    func testGridWithSVGAndCanvasPaintsCorrectPixelsAtBothPaneWidths() async throws {
        let f = try Fixture()
        defer { f.close() }
        let content = """
        <style>*{margin:0}main{display:grid;grid-template-columns:1fr 1fr}
        svg,canvas{display:block;width:100%;height:100vh}</style>
        <main><svg><rect width="100%" height="100%" fill="#ff0000"/></svg><canvas></canvas></main>
        <script>const c=document.querySelector('canvas'),ctx=c.getContext('2d');
        ctx.fillStyle='#0000ff';ctx.fillRect(0,0,c.width,c.height)</script>
        """
        try await f.load(content)
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        let controlWindow = NSWindow(contentRect: f.host.bounds, styleMask: .borderless,
                                     backing: .buffered, defer: false)
        controlWindow.isReleasedWhenClosed = false
        defer { controlWindow.close() }
        let control = WKWebView(frame: f.host.bounds, configuration: configuration)
        controlWindow.contentView = control
        control.loadHTMLString("<!doctype html>" + content, baseURL: nil)
        for _ in 0..<150 {
            if !control.isLoading, (try? await control.evaluateJavaScript(
                "document.readyState==='complete' && !!document.querySelector('canvas')"
            )) as? Bool == true { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        func snapshot(_ view: WKWebView, width: Int) async throws -> NSBitmapImageRep {
            var inner = 0
            for _ in 0..<100 {
                inner = (try await view.evaluateJavaScript("innerWidth") as? Int) ?? 0
                if inner == width { break }
                try await Task.sleep(for: .milliseconds(20))
            }
            XCTAssertEqual(inner, width)
            let image = try await view.takeSnapshot(configuration: nil)
            return try XCTUnwrap(NSBitmapImageRep(data: XCTUnwrap(image.tiffRepresentation)))
        }
        func sample(_ image: NSBitmapImageRep, _ fraction: Double) throws -> NSColor {
            try XCTUnwrap(image.colorAt(x: Int(Double(image.pixelsWide) * fraction),
                                        y: image.pixelsHigh / 2)?.usingColorSpace(.sRGB))
        }
        for width in [500, 340] {
            f.window.setContentSize(.init(width: width, height: 400))
            controlWindow.setContentSize(.init(width: width, height: 400))
            let page = try await snapshot(f.web, width: width)
            let reference = try await snapshot(control, width: width)
            for x in [0.20, 0.48, 0.52, 0.80] {
                let color = try sample(page, x), expected = try sample(reference, x)
                XCTAssertEqual(color.redComponent, expected.redComponent, accuracy: 0.02)
                XCTAssertEqual(color.greenComponent, expected.greenComponent, accuracy: 0.02)
                XCTAssertEqual(color.blueComponent, expected.blueComponent, accuracy: 0.02)
                // A blank, stale or scrambled control cannot validate the app.
                let primary = x < 0.5 ? expected.redComponent : expected.blueComponent
                let opposite = x < 0.5 ? expected.blueComponent : expected.redComponent
                XCTAssertGreaterThan(primary - max(opposite, expected.greenComponent), 0.65)
            }
        }
        XCTAssertFalse(controlWindow.isVisible)
    }
}
