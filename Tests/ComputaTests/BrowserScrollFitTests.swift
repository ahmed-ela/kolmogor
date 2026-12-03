import AppKit
import WebKit
import XCTest
@testable import Computa

final class BrowserScrollFitTests: XCTestCase {
    // A real, offscreen WebKit document. No network, input injection,
    // signed-in account or frontmost window is needed.
    @MainActor func testVirtualEditorScrollDoesNotChangeViewportOrRemeasurePage() async throws {
        let window = NSWindow(contentRect: .init(x: 0, y: 0, width: 500, height: 600),
                              styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let host = try XCTUnwrap(window.contentView)
        let web = WKWebView(frame: host.bounds)
        host.addSubview(web)
        let fit = EmbeddedBrowserPageFit(view: web)
        defer { fit.stop(); window.close() }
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
        fit.observeDocument()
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
        // Same-document transitions: release the editor shell, fit an ordinary
        // wide article, then reenter an editor via body-propagated overflow alone.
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
        let articleFits = try await settles(0.625)
        XCTAssertTrue(articleFits, "Ordinary wide articles must still fit")
        _ = try await web.evaluateJavaScript("document.body.style.overflow='hidden'; true")
        let editorRestores = try await settles(1)
        XCTAssertTrue(editorRestores, "The body-clipped editor must return to native scale")
        XCTAssertFalse(window.isVisible)
    }
}
