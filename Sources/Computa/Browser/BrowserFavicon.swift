import CryptoKit
import Foundation
import WebKit

/// The ordinary page loads its own icon with WebKit's network, profile and CORS rules.
/// Only a small, rasterized PNG crosses into Kolmogor's privileged interface.
enum BrowserFavicon {
    @MainActor
    static func read(in view: WKWebView) async -> Data? {
        let script = """
        const declared = [...document.querySelectorAll('link[rel~="icon" i], link[rel~="apple-touch-icon" i]')]
            .filter(link => !link.media || matchMedia(link.media).matches)
            .map(link => link.href);
        const candidates = declared.filter(href => /^(https?:|data:image\\/)/i.test(href));
        const fallback = new URL('/favicon.ico', location.href).href;
        const urls = [...new Set(candidates)].slice(0, 4);
        if (!declared.includes('data:,') && !urls.includes(fallback)) urls.push(fallback);
        for (const url of urls) {
            const image = new Image();
            image.crossOrigin = 'anonymous';
            const loaded = await new Promise(resolve => {
                const finish = value => {
                    clearTimeout(timer);
                    image.onload = image.onerror = null;
                    resolve(value);
                };
                const timer = setTimeout(() => finish(false), 1800);
                image.onload = () => finish(true);
                image.onerror = () => finish(false);
                image.src = url;
            });
            if (!loaded || !image.naturalWidth || !image.naturalHeight) continue;
            const canvas = document.createElement('canvas');
            canvas.width = canvas.height = 32;
            const scale = 32 / Math.max(image.naturalWidth, image.naturalHeight);
            const w = image.naturalWidth * scale, h = image.naturalHeight * scale;
            try {
                canvas.getContext('2d').drawImage(image, (32-w)/2, (32-h)/2, w, h);
                return canvas.toDataURL('image/png').split(',')[1];
            } catch {}
        }
        return null;
        """
        guard let encoded = try? await view.callAsyncJavaScript(script, arguments: [:], in: nil,
            contentWorld: .defaultClient) as? String, encoded.utf8.count <= 10_000 else { return nil }
        return Data(base64Encoded: encoded)
    }
}

/// Profile-scoped disk cache for rasterized 32×32 PNG favicons so dormant restored tabs
/// display their site icons immediately on relaunch without waking background WebViews.
@MainActor
final class BrowserFaviconCache {
    static let maxIconBytes = 16_384
    private static let pngSignature: [UInt8] = [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]

    let directory: URL
    let maxEntries: Int
    private var memory: [String: Data] = [:]

    init(directory: URL, maxEntries: Int = 256) {
        self.directory = directory
        self.maxEntries = max(1, maxEntries)
    }

    static func isValidPNG(_ data: Data) -> Bool {
        !data.isEmpty && data.count <= maxIconBytes && data.starts(with: pngSignature)
    }

    static func originKey(for url: URL) -> String? {
        guard let safe = EmbeddedBrowserURLPolicy.workspaceAddress(url),
              let parts = URLComponents(url: safe, resolvingAgainstBaseURL: false),
              let scheme = parts.scheme?.lowercased(), ["http", "https"].contains(scheme),
              let host = parts.host?.lowercased(), !host.isEmpty else { return nil }
        let defaultPort = (scheme == "http") ? 80 : 443
        let portSuffix = parts.port.flatMap { $0 == defaultPort ? nil : ":\($0)" } ?? ""
        let origin = "\(scheme)://\(host)\(portSuffix)"
        let digest = SHA256.hash(data: Data(origin.utf8))
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    func load(for url: URL) -> Data? {
        guard let key = Self.originKey(for: url) else { return nil }
        if let cached = memory[key] { return cached }
        let file = fileURL(forKey: key)
        guard let values = try? file.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey]),
              values.isRegularFile == true, values.isSymbolicLink != true,
              let size = values.fileSize, size > 0, size <= Self.maxIconBytes,
              let data = try? Data(contentsOf: file), Self.isValidPNG(data) else { return nil }
        memory[key] = data
        return data
    }

    func store(_ data: Data, for url: URL) {
        guard Self.isValidPNG(data), let key = Self.originKey(for: url) else { return }
        let file = fileURL(forKey: key)
        if memory[key] == data, FileManager.default.fileExists(atPath: file.path) { return }
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
            try data.write(to: file, options: .atomic)
            memory[key] = data
            pruneIfNeeded()
        } catch {
            // Caching is strictly best-effort and must never fail page navigation.
        }
    }

    func remove(for url: URL) {
        guard let key = Self.originKey(for: url) else { return }
        memory.removeValue(forKey: key)
        try? FileManager.default.removeItem(at: fileURL(forKey: key))
    }

    func clear() {
        memory.removeAll()
        try? FileManager.default.removeItem(at: directory)
    }

    private func fileURL(forKey key: String) -> URL {
        directory.appendingPathComponent(key + ".png", isDirectory: false)
    }

    private func pruneIfNeeded() {
        guard let urls = try? FileManager.default.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: [.contentModificationDateKey, .isRegularFileKey],
            options: .skipsHiddenFiles
        ) else { return }
        let icons = urls.filter { $0.pathExtension == "png" }
        guard icons.count > maxEntries else { return }
        let sorted = icons.sorted { lhs, rhs in
            let leftDate = (try? lhs.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            let rightDate = (try? rhs.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            return leftDate < rightDate
        }
        for file in sorted.prefix(icons.count - maxEntries) {
            let key = file.deletingPathExtension().lastPathComponent
            memory.removeValue(forKey: key)
            try? FileManager.default.removeItem(at: file)
        }
    }
}
