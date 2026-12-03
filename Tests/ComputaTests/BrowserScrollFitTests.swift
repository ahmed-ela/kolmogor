import AppKit
import WebKit
import XCTest
@testable import Computa

final class BrowserScrollFitTests: XCTestCase {
    @MainActor func testResponsiveCanvasCannotDriveNativeZoomThroughItsOwnResizeEvents() async throws {
        let session = EmbeddedBrowserSession(persistent: false)
        defer { session.shutdown() }
        let tab = try session.createTab()
        let window = NSWindow(contentRect: .init(x: 0, y: 0, width: 500, height: 600),
                              styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        try session.presentTab(tab, in: XCTUnwrap(window.contentView))
        let web = try XCTUnwrap(session.webView(for: tab))
        web.loadHTMLString("""
            <!doctype html><style>body{margin:0}canvas{display:block}</style>
            <main>Reader</main><canvas></canvas><script>
            window.layoutCount=0;
            window.layoutCanvas=()=>{ layoutCount++; document.querySelector('canvas').style.width=(innerWidth+96)+'px' };
            addEventListener('resize',layoutCanvas);
            </script>
            """, baseURL: nil)
        for _ in 0..<150 {
            if (try? await web.evaluateJavaScript("typeof layoutCanvas === 'function' && document.readyState === 'complete'")) as? Bool == true { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        // One ordinary content change, no change to the native window and no human zoom command.
        _ = try await web.evaluateJavaScript("layoutCanvas(); true")
        var levels = [CGFloat]()
        for _ in 0..<50 {
            try await Task.sleep(for: .milliseconds(50))
            if levels.last != web.pageZoom { levels.append(web.pageZoom) }
        }
        let layouts = try await web.evaluateJavaScript("layoutCount")
        print("500pt pane, one canvas layout; observed zoom levels \(levels), page layout count \(layouts ?? 0)")
        XCTAssertEqual(levels, [1], "A page must not be able to turn its own layout into repeated browser zoom commands")
        XCTAssertEqual(web.bounds.width, 500, accuracy: 0.01)
        // Even an explicitly fitted document cannot use its resize handler
        // to negotiate a second, lower scale. Reinvoking Fit is idempotent.
        session.fitPageToPane(tabID: tab)
        let fitted = 500.0 / 596
        for _ in 0..<100 {
            if abs(web.pageZoom - fitted) < 0.002 { break }
            try await Task.sleep(for: .milliseconds(25))
        }
        XCTAssertEqual(web.pageZoom, fitted, accuracy: 0.002)
        session.fitPageToPane(tabID: tab)
        _ = try await web.evaluateJavaScript("document.querySelector('canvas').style.width='2200px'; true")
        try await Task.sleep(for: .milliseconds(250))
        XCTAssertEqual(web.pageZoom, fitted, accuracy: 0.002)
        window.setContentSize(.init(width: 450, height: 600))
        for _ in 0..<100 {
            if abs(web.pageZoom - 450.0/596) < 0.002 { break }
            try await Task.sleep(for: .milliseconds(25))
        }
        XCTAssertEqual(web.pageZoom, 450.0/596, accuracy: 0.002)
        XCTAssertFalse(window.isVisible)
    }

    @MainActor func testStaleFitCannotOverrideManualZoomOrLeakAcrossPresentationAndNavigation() async throws {
        let session = EmbeddedBrowserSession(persistent: false)
        defer { session.shutdown() }
        let tab = try session.createTab()
        let window = NSWindow(contentRect: .init(x: 0, y: 0, width: 500, height: 600),
                              styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let host = try XCTUnwrap(window.contentView)
        try session.presentTab(tab, in: host)
        let web = try XCTUnwrap(session.webView(for: tab))
        func ready(_ id: String) async throws {
            for _ in 0..<150 {
                if !web.isLoading, (try? await web.evaluateJavaScript("document.readyState==='complete' && document.body?.id==='\(id)'")) as? Bool == true { return }
                try await Task.sleep(for: .milliseconds(20))
            }
            XCTFail("Fixture \(id) did not load")
        }
        web.loadHTMLString("<!doctype html><body id=wide style='min-width:1000px;margin:0'>Wide</body>", baseURL: nil)
        try await ready("wide")
        session.changePageZoom(.zoomIn, tabID: tab)
        session.fitPageToPane(tabID: tab)
        session.changePageZoom(.zoomIn, tabID: tab)
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertEqual(web.pageZoom, 1.25, accuracy: 0.001, "A pending sample must lose to a newer manual command")
        session.fitPageToPane(tabID: tab)
        session.detachPresentedTab(tab, from: host)
        try session.presentTab(tab, in: host)
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertEqual(web.pageZoom, 1.25, accuracy: 0.001, "A stale completion cannot install Fit on a reattached view")
        session.fitPageToPane(tabID: tab)
        for _ in 0..<100 {
            if web.pageZoom == 0.5 { break }
            try await Task.sleep(for: .milliseconds(25))
        }
        XCTAssertEqual(web.pageZoom, 0.5, accuracy: 0.001, "Explicit Fit measures at 100%, not the manual magnification")
        web.loadHTMLString("<!doctype html><body id=next style='min-width:2000px'>Next</body>", baseURL: nil)
        try await ready("next")
        XCTAssertEqual(web.pageZoom, 1.25, accuracy: 0.001, "A new document inherits manual zoom, never the previous fit")
        XCTAssertFalse(window.isVisible)
    }

    @MainActor func testResponsiveFitDoesNotFreezeViewportWidthOrChangeAuthorCSSZoom() async throws {
        let session = EmbeddedBrowserSession(persistent: false)
        defer { session.shutdown() }
        let tab = try session.createTab()
        let window = NSWindow(contentRect: .init(x: 0, y: 0, width: 640, height: 540),
                              styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        try session.presentTab(tab, in: XCTUnwrap(window.contentView))
        let web = try XCTUnwrap(session.webView(for: tab))
        web.loadHTMLString("<!doctype html><body style='margin:0'><main style='width:100%'>Fluid</main></body>", baseURL: nil)
        for _ in 0..<150 {
            if !web.isLoading, (try? await web.evaluateJavaScript("!!document.querySelector('main')")) as? Bool == true { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        session.fitPageToPane(tabID: tab)
        try await Task.sleep(for: .milliseconds(200))
        for width in [320, 750, 410] {
            window.setContentSize(.init(width: width, height: 540))
            try await Task.sleep(for: .milliseconds(200))
            XCTAssertEqual(web.pageZoom, 1)
            let viewport = try await web.evaluateJavaScript("innerWidth")
            XCTAssertEqual(viewport as? Int, width)
        }
        session.changePageZoom(.zoomIn, tabID: tab)
        _ = try await web.evaluateJavaScript("document.documentElement.style.zoom='.8';true")
        session.fitPageToPane(tabID: tab)
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertEqual(web.pageZoom, 1.1, accuracy: 0.001, "Unsupported measurements restore the prior manual choice")
        let author = try await web.evaluateJavaScript("parseFloat(getComputedStyle(document.documentElement).zoom)")
        XCTAssertEqual(try XCTUnwrap(author as? Double), 0.8, accuracy: 0.001)
        XCTAssertFalse(window.isVisible)
    }

    // A real, offscreen WebKit document. No network, input injection,
    // signed-in account or frontmost window is needed.
    @MainActor func testVirtualEditorScrollDoesNotChangeViewportOrRemeasurePage() async throws {
        let window = NSWindow(contentRect: .init(x: 0, y: 0, width: 500, height: 600),
                              styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let host = try XCTUnwrap(window.contentView)
        let session = EmbeddedBrowserSession(persistent: false)
        defer { session.shutdown(); window.close() }
        let tab = try session.createTab()
        try session.presentTab(tab, in: host)
        let web = try XCTUnwrap(session.webView(for: tab))
        web.loadHTMLString("""
        <!doctype html><style>
        html,body { height:100%;margin:0;overflow:hidden }
        main { position:absolute;inset:0;overflow:auto }
        article { height:19000px;background:repeating-linear-gradient(white 0 98px, silver 99px 100px) }
        .marker { position:absolute;left:920px;width:30px;pointer-events:none }
        </style><main><article></article></main><script>
        const scroller=document.querySelector('main');
        scroller.onscroll=()=>{
          if(scroller.scrollTop>600 && !document.querySelector('.marker')) {
            const marker=document.createElement('aside'); marker.className='marker'; marker.textContent='1';
            document.body.append(marker);
          }
        };
        </script>
        """, baseURL: nil)
        for _ in 0..<200 {
            if (try? await web.evaluateJavaScript("!!document.querySelector('article')")) as? Bool == true { break }
            try await Task.sleep(for: .milliseconds(25))
        }
        try await Task.sleep(for: .milliseconds(1100))
        let before = web.pageZoom
        _ = try await web.evaluateJavaScript("scroller.scrollTop=1200; true")
        try await Task.sleep(for: .milliseconds(1800))
        let scrolled = try await web.evaluateJavaScript("[scroller.scrollTop,innerWidth, scroller.clientHeight,!!document.querySelector('.marker')]")
        print("editor viewport: initialZoom=\(before) scrolledZoom=\(web.pageZoom) [scrollTop, viewportWidth, visibleHeight, marker]=\(scrolled ?? "nil")")
        let values = try XCTUnwrap(scrolled as? [Any])
        XCTAssertEqual(values.count, 4); guard values.count == 4 else { return }
        XCTAssertEqual(values[3] as? Bool, true, "Scrolling must actually mount the annotation")
        XCTAssertEqual(before, 1, accuracy: 0.001)
        XCTAssertEqual(web.pageZoom, 1, accuracy: 0.001)
        XCTAssertEqual(values[0] as? Int, 1200)
        XCTAssertEqual(values[1] as? Int, 500)
        XCTAssertEqual(values[2] as? Int, 600)

        // A nested virtualizer mutating painted pages must not initiate another
        // width measurement across WebKit IPC. Instrument only the test's view.
        let world = WKContentWorld.world(name: "computa.browser.page-fit")
        _ = try await web.callAsyncJavaScript("""
          const desc=Object.getOwnPropertyDescriptor(Element.prototype,'scrollWidth');
          globalThis.widthReads=0;
          Object.defineProperty(Element.prototype,'scrollWidth',{...desc,get(){
            if(this===document.documentElement || this===document.body) globalThis.widthReads++;
            return desc.get.call(this);
          }});
          """, arguments: [:], in: nil, contentWorld: world)
        for y in [1700, 2400, 1100, 0] {
            _ = try await web.callAsyncJavaScript("""
              scroller.scrollTop=y;
              const page = document.querySelector('article');
              page.classList.toggle('active'); page.append(document.createElement('canvas'));
              return true;
              """, arguments: ["y":y], in: nil, contentWorld: .page)
            try await Task.sleep(for: .milliseconds(125))
            let position = try await web.evaluateJavaScript("scroller.scrollTop")
            XCTAssertEqual(position as? Int, y)
            XCTAssertEqual(web.pageZoom, 1, accuracy: 0.001)
        }
        let reads = try await web.callAsyncJavaScript("return globalThis.widthReads", arguments: [:], in: nil, contentWorld: world)
        XCTAssertEqual(reads as? Int, 0)
        // A same-document transition must not claim control of the native zoom.
        _ = try await web.evaluateJavaScript("""
          document.querySelector('.marker')?.remove();
          document.documentElement.style.overflow='visible';
          document.body.style.cssText='overflow:visible;min-width:800px'; true
          """)
        func settles(_ zoom: CGFloat) async throws -> Bool {
            for _ in 0..<120 {
                if abs(web.pageZoom - zoom)<0.003 { return true }
                try await Task.sleep(for: .milliseconds(30))
            }
            return false
        }
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertEqual(web.pageZoom, 1)
        session.fitPageToPane(tabID: tab)
        let articleFits = try await settles(0.625)
        XCTAssertTrue(articleFits, "Ordinary wide articles can still be fitted explicitly")
        _ = try await web.evaluateJavaScript("document.body.style.overflow='hidden'; true")
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertEqual(web.pageZoom, 0.625, accuracy: 0.001, "Page CSS does not override the user's choice")
        session.changePageZoom(.actualSize, tabID: tab)
        XCTAssertEqual(web.pageZoom, 1)
        XCTAssertFalse(window.isVisible)
    }
}
