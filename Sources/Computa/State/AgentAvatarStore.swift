import AppKit
import Foundation
import WebKit

/// Stores normalized square PNG profile pictures for Kolmogor agents on disk.
/// Each custom avatar uses a unique `<UUID>.png` filename so updates bust WebKit
/// image caches automatically and can never traverse outside the avatar root.
struct AgentAvatarStore: Sendable {
    static let maxInputBytes = 10 * 1024 * 1024
    static let maxSVGBytes = 512 * 1024
    static let maxPixelDimension = 256
    static let webPathPrefix = "agent-avatar/"

    enum Failure: LocalizedError, Equatable {
        case fileNotFound(String)
        case tooLarge
        case invalidImage
        case invalidSVG

        var errorDescription: String? {
            switch self {
            case .fileNotFound(let path): "Image file not found: \(path)"
            case .tooLarge: "Avatar image exceeds the 10 MB size limit."
            case .invalidImage: "Could not decode avatar image. Provide a valid PNG, JPEG, WebP, GIF, TIFF, HEIC, or SVG image."
            case .invalidSVG: "Invalid SVG markup. Provide a valid <svg> document without scripts."
            }
        }
    }

    static let defaultDirectory: URL = {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support", isDirectory: true)
        return base.appendingPathComponent("Computa/AgentAvatars", isDirectory: true)
    }()

    static let shared = AgentAvatarStore(directory: defaultDirectory)

    let directory: URL

    init(directory: URL = defaultDirectory) {
        self.directory = directory.standardizedFileURL
    }

    static func isValidFilename(_ filename: String) -> Bool {
        guard filename.hasSuffix(".png"), !filename.contains("/"), !filename.contains("\\") else { return false }
        let stem = String(filename.dropLast(4))
        return UUID(uuidString: stem) != nil
    }

    static func webURL(forFilename filename: String) -> String? {
        guard isValidFilename(filename) else { return nil }
        return "\(WebUIResourceLocator.scheme)://\(WebUIResourceLocator.host)/\(webPathPrefix)\(filename)"
    }

    func fileURL(forFilename filename: String) -> URL? {
        guard Self.isValidFilename(filename) else { return nil }
        let candidate = directory.appendingPathComponent(filename).standardizedFileURL
        guard candidate.deletingLastPathComponent() == directory else { return nil }
        return candidate
    }

    func data(forFilename filename: String) -> Data? {
        guard let url = fileURL(forFilename: filename) else { return nil }
        return try? Data(contentsOf: url)
    }

    func delete(filename: String?) {
        guard let filename, let url = fileURL(forFilename: filename) else { return }
        try? FileManager.default.removeItem(at: url)
    }

    func saveRasterImage(data: Data) throws -> String {
        guard !data.isEmpty else { throw Failure.invalidImage }
        guard data.count <= Self.maxInputBytes else { throw Failure.tooLarge }
        guard let image = NSImage(data: data),
              let pngData = Self.normalizedSquarePNG(from: image) else {
            throw Failure.invalidImage
        }
        return try writePNG(pngData)
    }

    @MainActor
    func saveImage(fromFilePath rawPath: String) async throws -> String {
        let expanded = (rawPath.trimmingCharacters(in: .whitespacesAndNewlines) as NSString).expandingTildeInPath
        guard !expanded.isEmpty else { throw Failure.fileNotFound(rawPath) }
        let url = URL(fileURLWithPath: expanded).standardizedFileURL
        guard FileManager.default.isReadableFile(atPath: url.path) else {
            throw Failure.fileNotFound(rawPath)
        }
        let attrs = try? FileManager.default.attributesOfItem(atPath: url.path)
        if let size = attrs?[.size] as? NSNumber, size.intValue > Self.maxInputBytes {
            throw Failure.tooLarge
        }
        let data = try Data(contentsOf: url)
        guard data.count <= Self.maxInputBytes else { throw Failure.tooLarge }
        if url.pathExtension.lowercased() == "svg" || Self.looksLikeSVG(data) {
            guard let markup = String(data: data, encoding: .utf8) else { throw Failure.invalidSVG }
            return try await saveSVG(markup)
        }
        return try saveRasterImage(data: data)
    }

    @MainActor
    func saveImage(fromBase64 raw: String) async throws -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { throw Failure.invalidImage }
        let isSVGDataURL = trimmed.lowercased().hasPrefix("data:image/svg+xml")
        let payload: String
        if let comma = trimmed.firstIndex(of: ","), trimmed.lowercased().hasPrefix("data:") {
            payload = String(trimmed[trimmed.index(after: comma)...])
        } else {
            payload = trimmed
        }
        guard let decoded = Data(base64Encoded: payload, options: [.ignoreUnknownCharacters]), !decoded.isEmpty else {
            throw Failure.invalidImage
        }
        guard decoded.count <= Self.maxInputBytes else { throw Failure.tooLarge }
        if isSVGDataURL || Self.looksLikeSVG(decoded) {
            guard let markup = String(data: decoded, encoding: .utf8) else { throw Failure.invalidSVG }
            return try await saveSVG(markup)
        }
        return try saveRasterImage(data: decoded)
    }

    @MainActor
    func saveSVG(_ rawSVG: String) async throws -> String {
        let trimmed = rawSVG.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.utf8.count <= Self.maxSVGBytes else {
            throw trimmed.isEmpty ? Failure.invalidSVG : Failure.tooLarge
        }
        let lower = trimmed.lowercased()
        guard lower.contains("<svg"), lower.contains("</svg>") || lower.contains("/>"),
              !lower.contains("<script"), !lower.contains("javascript:"), !lower.contains("foreignobject") else {
            throw Failure.invalidSVG
        }
        let png = try await Self.renderSVGToPNG(trimmed, size: Self.maxPixelDimension)
        return try writePNG(png)
    }

    private func writePNG(_ pngData: Data) throws -> String {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let filename = "\(UUID().uuidString.lowercased()).png"
        guard let destination = fileURL(forFilename: filename) else { throw Failure.invalidImage }
        try pngData.write(to: destination, options: .atomic)
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: destination.path)
        return filename
    }

    private static func looksLikeSVG(_ data: Data) -> Bool {
        guard let prefix = String(data: data.prefix(256), encoding: .utf8)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased() else { return false }
        return prefix.hasPrefix("<svg") || (prefix.hasPrefix("<?xml") && prefix.contains("<svg"))
    }

    private static func normalizedSquarePNG(from image: NSImage) -> Data? {
        guard let cgImage = image.cgImage(forProposedRect: nil, context: nil, hints: nil),
              cgImage.width > 0, cgImage.height > 0 else { return nil }
        let side = min(cgImage.width, cgImage.height)
        let cropRect = CGRect(
            x: (cgImage.width - side) / 2,
            y: (cgImage.height - side) / 2,
            width: side,
            height: side
        )
        guard let cropped = cgImage.cropping(to: cropRect) else { return nil }
        let targetSide = min(side, maxPixelDimension)
        guard let rep = NSBitmapImageRep(
            bitmapDataPlanes: nil,
            pixelsWide: targetSide,
            pixelsHigh: targetSide,
            bitsPerSample: 8,
            samplesPerPixel: 4,
            hasAlpha: true,
            isPlanar: false,
            colorSpaceName: .deviceRGB,
            bytesPerRow: 0,
            bitsPerPixel: 0
        ) else { return nil }
        rep.size = NSSize(width: targetSide, height: targetSide)
        NSGraphicsContext.saveGraphicsState()
        defer { NSGraphicsContext.restoreGraphicsState() }
        guard let context = NSGraphicsContext(bitmapImageRep: rep) else { return nil }
        NSGraphicsContext.current = context
        context.imageInterpolation = .high
        context.cgContext.clear(CGRect(x: 0, y: 0, width: targetSide, height: targetSide))
        context.cgContext.draw(cropped, in: CGRect(x: 0, y: 0, width: targetSide, height: targetSide))
        return rep.representation(using: .png, properties: [:])
    }

    @MainActor
    private static func renderSVGToPNG(_ svg: String, size: Int) async throws -> Data {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        config.defaultWebpagePreferences.allowsContentJavaScript = false
        let webView = WKWebView(frame: NSRect(x: 0, y: 0, width: size, height: size), configuration: config)
        webView.setValue(false, forKey: "drawsBackground")
        let html = """
        <!doctype html>
        <html>
        <head>
        <meta charset="utf-8">
        <meta http-equiv="Content-Security-Policy" content="default-src 'none'; style-src 'unsafe-inline'; img-src data:;">
        <style>
          html, body { margin: 0; padding: 0; width: \(size)px; height: \(size)px; overflow: hidden; background: transparent; display: grid; place-items: center; }
          svg { width: 100%; height: 100%; display: block; }
        </style>
        </head>
        <body>\(svg)</body>
        </html>
        """
        let delegate = SVGRenderNavigationDelegate()
        webView.navigationDelegate = delegate
        defer { webView.navigationDelegate = nil }
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            delegate.onFinish = { result in continuation.resume(with: result) }
            webView.loadHTMLString(html, baseURL: nil)
        }
        let snapshotConfig = WKSnapshotConfiguration()
        snapshotConfig.rect = CGRect(x: 0, y: 0, width: size, height: size)
        snapshotConfig.snapshotWidth = NSNumber(value: size)
        let image = try await webView.takeSnapshot(configuration: snapshotConfig)
        guard let png = normalizedSquarePNG(from: image) else { throw Failure.invalidSVG }
        return png
    }

    @MainActor
    private final class SVGRenderNavigationDelegate: NSObject, WKNavigationDelegate {
        var onFinish: ((Result<Void, Error>) -> Void)?
        private func finish(_ result: Result<Void, Error>) {
            let callback = onFinish
            onFinish = nil
            callback?(result)
        }
        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            finish(.success(()))
        }
        func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
            finish(.failure(Failure.invalidSVG))
        }
        func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
            finish(.failure(Failure.invalidSVG))
        }
    }
}
