import WebKit

enum BrowserPageZoomCommand {
    case zoomIn, zoomOut, actualSize

    private static let levels: [CGFloat] = [0.25, 0.33, 0.5, 0.67, 0.75, 0.8, 0.9, 1, 1.1, 1.25, 1.5, 1.75, 2, 2.5, 3, 4, 5]

    func scale(from current: CGFloat) -> CGFloat {
        switch self {
        case .zoomIn: Self.levels.first { $0 > current + 0.001 } ?? Self.levels[Self.levels.count - 1]
        case .zoomOut: Self.levels.last { $0 < current - 0.001 } ?? Self.levels[0]
        case .actualSize: 1
        }
    }
}

/// A human-initiated Fit to Pane samples the top-level document once at 100%.
/// The result is a width in CSS pixels, not a stream of layout notifications.
enum EmbeddedBrowserPageFit: Equatable {
    case manual
    case measuring(UUID)
    case fitted(documentWidth: CGFloat)

    mutating func cancelMeasurement() {
        if case .measuring = self { self = .manual }
    }

    @MainActor static let world = WKContentWorld.world(name: "computa.browser.page-fit")
    static let measureWidth = """
    const root = document.documentElement, body = document.body;
    if (document.contentType !== 'text/html' || !root || !body) return null;
    const html = getComputedStyle(root);
    if (parseFloat(html.zoom) !== 1) return null;
    const viewport = html.overflowX === 'visible' && html.overflowY === 'visible' ? getComputedStyle(body) : html;
    const clipped = v => v === 'hidden' || v === 'clip';
    // Editors and maps own scrollable/virtual surfaces. Offscreen annotations
    // aren't a document width. Only a wide outer box is relevant in that case.
    const extent = clipped(viewport.overflowX) && clipped(viewport.overflowY)
        ? Math.max(root.clientWidth, body.offsetWidth)
        : Math.max(root.clientWidth, root.scrollWidth, body.scrollWidth);
    // A responsive layout that already fits isn't a fixed-width document.
    // Never turn the present viewport itself into a minimum for future resizes.
    if (extent > root.clientWidth + 1) return extent;
    const minimum = el => {
        const width = getComputedStyle(el).minWidth;
        return width.endsWith('px') ? parseFloat(width) : 0;
    };
    return Math.max(1, minimum(root), minimum(body));
    """

    func scale(paneWidth: CGFloat, manual: CGFloat) -> CGFloat {
        switch self {
        case .manual: manual
        case .measuring: 1
        case .fitted(let documentWidth): min(1, max(0.45, paneWidth / documentWidth))
        }
    }
}
