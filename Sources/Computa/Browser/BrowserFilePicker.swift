import AppKit

/// One WebKit file input at a time, owned by the requesting tab. WebKit
/// supplies the user activation check and delivers the files to that input.
@MainActor
final class BrowserFilePicker {
    typealias Reply = @MainActor @Sendable ([URL]?) -> Void
    typealias Present = @MainActor (NSOpenPanel, NSWindow, @escaping Reply) -> Void

    private var pending: (panel: NSOpenPanel, reply: Reply)?
    var isPresenting: Bool { pending != nil }

    static func present(_ panel: NSOpenPanel, in window: NSWindow, reply: @escaping Reply) {
        panel.beginSheetModal(for: window) { result in
            reply(result == .OK ? panel.urls : nil)
        }
    }

    // Only show the requesting origin. Never use a page-supplied label, path
    // or query string, including when an upload widget lives in an iframe.
    static func origin(scheme: String, host: String, port: Int) -> String? {
        guard ["https", "http"].contains(scheme), !host.isEmpty, (0...65535).contains(port) else { return nil }
        var parts = URLComponents()
        parts.scheme = scheme
        parts.host = host
        if port != 0 && port != (scheme == "https" ? 443 : 80) { parts.port = port }
        guard let url = parts.url, EmbeddedBrowserURLPolicy.acceptsExternalWebURL(url) else { return nil }
        return url.absoluteString
    }

    func choose(in window: NSWindow, origin: String, multiple: Bool, directories: Bool,
                present: Present, stillCurrent: @escaping @MainActor () -> Bool, reply: @escaping Reply) {
        guard !isPresenting, window.isKeyWindow, window.attachedSheet == nil, window.sheetParent == nil else {
            reply(nil)
            return
        }
        let panel = NSOpenPanel()
        panel.canChooseFiles = !directories
        panel.canChooseDirectories = directories
        panel.allowsMultipleSelection = multiple
        panel.canCreateDirectories = false
        panel.prompt = directories ? "Upload Folder" : "Upload"
        panel.message = directories
            ? "All files in the selected \(multiple ? "folders" : "folder") will be shared with \(origin)."
            : "Choose \(multiple ? "files" : "a file") to share with \(origin)."
        pending = (panel, reply)
        present(panel, window) { [weak self, weak panel] urls in
            guard let self, let panel, self.pending?.panel === panel else { return }
            self.pending = nil
            guard let urls, !urls.isEmpty, multiple || urls.count == 1,
                  urls.allSatisfy(\.isFileURL), stillCurrent() else { reply(nil); return }
            reply(urls)
        }
    }

    func cancel() {
        guard let request = pending else { return }
        pending = nil
        request.panel.cancel(nil)
        request.reply(nil)
    }
}
