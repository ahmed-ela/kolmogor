import WebKit

/// WKWebView.find selects the native result and scrolls to it, but that selection
/// is inactive while the AppKit find field is first responder. Paint a clone of
/// the selected range; never steal focus, rewrite page text, or run a second search.
@MainActor
final class EmbeddedBrowserFindHighlight {
    private static let world = WKContentWorld.world(name: "kolmogor.human-page-find")
    private static let handler = "kolmogorFindFrame"
    private static let signal = """
        document.addEventListener('selectionchange', () => {
            const port = window.webkit?.messageHandlers?.kolmogorFindFrame;
            if (port && !document.getSelection()?.isCollapsed) port.postMessage(1);
        });
        """
    static func prepare(_ controller: WKUserContentController) {
        // WebKit may share the content controller with an opener. Install once.
        guard !controller.userScripts.contains(where: { $0.source == signal }) else { return }
        controller.addUserScript(WKUserScript(source: signal, injectionTime: .atDocumentStart,
                                              forMainFrameOnly: false, in: world))
    }

    // The signal has no payload from the document. Its only purpose is to get
    // WebKit's actual frame (including cross-origin frames). There is no native
    // message receiver outside an open Find session or in the website's world.
    @MainActor
    private final class Router: NSObject, WKScriptMessageHandler {
        let sessions = NSMapTable<WKWebView, EmbeddedBrowserFindHighlight>.weakToWeakObjects()
        func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
            guard let web = message.webView else { return }
            sessions.object(forKey: web)?.selected(in: message.frameInfo)
        }
    }
    private static let routers = NSMapTable<WKUserContentController, Router>.weakToWeakObjects()
    private weak var web: WKWebView?
    private weak var container: NSView?
    private let pageURL: URL?
    private let key = "kolmogor-find-" + UUID().uuidString.lowercased()
    private var frame: WKFrameInfo?
    private var query: String?

    init(_ web: WKWebView) {
        self.web = web
        container = web.superview
        pageURL = web.url
        let controller = web.configuration.userContentController
        let router: Router
        if let existing = Self.routers.object(forKey: controller) { router = existing }
        else {
            router = Router()
            controller.add(router, contentWorld: Self.world, name: Self.handler)
            Self.routers.setObject(router, forKey: controller)
        }
        router.sessions.setObject(self, forKey: web)
    }

    func show(_ text: String?) {
        query = text
        render(text, in: frame)
    }

    private func selected(in newFrame: WKFrameInfo) {
        // Selectionchange and the find completion arrive independently. Remember
        // the frame even if the find reply hasn't arrived yet.
        if query != nil { render(nil, in: frame) }
        frame = newFrame.isMainFrame ? nil : newFrame
        if let query { render(query, in: frame) }
    }

    func dismiss() {
        show(nil)
        guard let web else { return }
        let controller = web.configuration.userContentController
        if let router = Self.routers.object(forKey: controller), router.sessions.object(forKey: web) === self {
            router.sessions.removeObject(forKey: web)
            if router.sessions.objectEnumerator()?.nextObject() == nil {
                controller.removeScriptMessageHandler(forName: Self.handler, contentWorld: Self.world)
                Self.routers.removeObject(forKey: controller)
            }
        }
        self.web = nil
        frame = nil
    }

    private func render(_ text: String?, in frame: WKFrameInfo?) {
        // A delayed selection signal is not permission to paint a tab which
        // navigated or moved out of its original human-facing pane.
        if text != nil, container == nil || web?.superview !== container || web?.url != pageURL { return }
        web?.callAsyncJavaScript(Self.paint, arguments: ["key": key, "text": text ?? ""],
                                 in: frame, in: Self.world, completionHandler: nil)
    }

    private static let paint = """
        const old = globalThis.findPaint;
        if (old && (old.key === key || text)) old.clear();
        if (!text) return;
        const selection = document.getSelection();
        if (!selection?.rangeCount || selection.isCollapsed) return;
        const range = selection.getRangeAt(0).cloneRange();
        const normalize = s => s.normalize('NFKC').replace(/\\s+/gu, ' ');
        if (normalize(range.toString()).localeCompare(normalize(text), undefined,
                { usage: 'search', sensitivity: 'base' }) !== 0) return;
        const root = range.commonAncestorContainer.getRootNode();
        if (!('adoptedStyleSheets' in root)) return;
        const sheet = new CSSStyleSheet();
        sheet.replaceSync('::highlight(' + key + '){background-color:#ffab36;color:#201700;text-decoration:underline}');
        root.adoptedStyleSheets = [...root.adoptedStyleSheets, sheet];
        const mark = new Highlight(range);
        mark.priority = 2147483647;
        CSS.highlights.set(key, mark);
        const clear = () => {
            CSS.highlights.delete(key);
            root.adoptedStyleSheets = root.adoptedStyleSheets.filter(s => s !== sheet);
            window.removeEventListener('pagehide', clear);
            delete globalThis.findPaint;
        };
        globalThis.findPaint = {key, clear};
        window.addEventListener('pagehide', clear, {once: true});
        """
}
