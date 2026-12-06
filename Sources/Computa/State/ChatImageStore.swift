import AppKit
import CryptoKit
import Foundation
import ImageIO

/// Metadata for a raster image attached to a timeline entry (persisted in `ChatImageStore`).
struct TimelineImage: Identifiable, Hashable, Codable, Sendable {
    var id: String
    var filename: String
    var mimeType: String
    var remoteID: String?
    var originalName: String?

    init(
        id: String,
        filename: String,
        mimeType: String,
        remoteID: String? = nil,
        originalName: String? = nil
    ) {
        self.id = id
        self.filename = filename
        self.mimeType = mimeType
        self.remoteID = remoteID
        self.originalName = originalName
    }
}

/// Content-addressed local store for user-attached and synced chat images.
/// Each file is stored as `<deterministic-UUID>.<ext>` under `Computa/ChatImages`
/// and served to the desktop WebUI via `localcodex-app://ui/chat-image/<filename>`.
struct ChatImageStore: Sendable {
    static let webPathPrefix = "chat-image/"
    static let maxRemoteUploadBytes = 1024 * 1024
    static let maxRemoteUploadDimension = 1536

    enum Failure: LocalizedError, Equatable {
        case invalidImage
        case tooLarge
        case unsupportedType

        var errorDescription: String? {
            switch self {
            case .invalidImage: "Invalid or corrupted image data."
            case .tooLarge: "Image exceeds the maximum size limit."
            case .unsupportedType: "Unsupported image format. Use PNG, JPEG, WebP, or GIF."
            }
        }
    }

    static let defaultDirectory: URL = {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support", isDirectory: true)
        return base.appendingPathComponent("Computa/ChatImages", isDirectory: true)
    }()

    static let shared = ChatImageStore(directory: defaultDirectory)

    let directory: URL

    init(directory: URL = defaultDirectory) {
        self.directory = directory.standardizedFileURL
    }

    private static let extensionByMime: [String: String] = [
        "image/jpeg": "jpg",
        "image/png": "png",
        "image/webp": "webp",
        "image/gif": "gif",
    ]

    private static let mimeByExtension: [String: String] = [
        "jpg": "image/jpeg",
        "png": "image/png",
        "webp": "image/webp",
        "gif": "image/gif",
    ]

    static func isValidFilename(_ filename: String) -> Bool {
        guard !filename.contains("/"), !filename.contains("\\") else { return false }
        let parts = filename.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 2,
              mimeByExtension[String(parts[1]).lowercased()] != nil,
              UUID(uuidString: String(parts[0])) != nil else {
            return false
        }
        return true
    }

    static func mimeType(forFilename filename: String) -> String? {
        guard isValidFilename(filename),
              let ext = filename.split(separator: ".").last else { return nil }
        return mimeByExtension[String(ext).lowercased()]
    }

    static func webURL(forFilename filename: String) -> String? {
        guard isValidFilename(filename) else { return nil }
        return "\(WebUIResourceLocator.scheme)://\(WebUIResourceLocator.host)/\(webPathPrefix)\(filename)"
    }

    static func deterministicID(for data: Data) -> String {
        let digest = Array(SHA256.hash(data: data))
        var bytes = Array(digest.prefix(16))
        bytes[6] = (bytes[6] & 0x0f) | 0x50
        bytes[8] = (bytes[8] & 0x3f) | 0x80
        let uuid = uuid_t(
            bytes[0], bytes[1], bytes[2], bytes[3],
            bytes[4], bytes[5], bytes[6], bytes[7],
            bytes[8], bytes[9], bytes[10], bytes[11],
            bytes[12], bytes[13], bytes[14], bytes[15]
        )
        return UUID(uuid: uuid).uuidString.lowercased()
    }

    static func detectMimeType(for data: Data) -> String? {
        let bytes = [UInt8](data.prefix(12))
        if bytes.count >= 3, bytes[0] == 0xff, bytes[1] == 0xd8, bytes[2] == 0xff {
            return "image/jpeg"
        }
        if bytes.count >= 8, bytes[0] == 0x89, bytes[1] == 0x50, bytes[2] == 0x4e, bytes[3] == 0x47,
           bytes[4] == 0x0d, bytes[5] == 0x0a, bytes[6] == 0x1a, bytes[7] == 0x0a {
            return "image/png"
        }
        if bytes.count >= 6,
           let header = String(bytes: bytes.prefix(6), encoding: .ascii),
           header == "GIF87a" || header == "GIF89a" {
            return "image/gif"
        }
        if bytes.count >= 12,
           String(bytes: bytes[0..<4], encoding: .ascii) == "RIFF",
           String(bytes: bytes[8..<12], encoding: .ascii) == "WEBP" {
            return "image/webp"
        }
        return nil
    }

    func fileURL(forFilename filename: String) -> URL? {
        guard Self.isValidFilename(filename) else { return nil }
        let candidate = directory.appendingPathComponent(filename).standardizedFileURL
        guard candidate.deletingLastPathComponent() == directory else { return nil }
        return candidate
    }

    func data(forFilename filename: String) -> (data: Data, mimeType: String)? {
        guard let mime = Self.mimeType(forFilename: filename),
              let url = fileURL(forFilename: filename),
              let data = try? Data(contentsOf: url),
              !data.isEmpty,
              Self.detectMimeType(for: data) == mime else {
            return nil
        }
        return (data, mime)
    }

    func save(_ image: ChatInputImage, remoteID: String? = nil, originalName: String? = nil) throws -> TimelineImage {
        try save(data: image.data, mimeType: image.mimeType, remoteID: remoteID, originalName: originalName)
    }

    func save(data: Data, mimeType rawMime: String? = nil, remoteID: String? = nil, originalName: String? = nil) throws -> TimelineImage {
        guard !data.isEmpty else { throw Failure.invalidImage }
        guard data.count <= ChatInputImage.maximumBytes else { throw Failure.tooLarge }
        guard let detectedMime = Self.detectMimeType(for: data) else { throw Failure.unsupportedType }
        if let rawMime = rawMime?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
           !rawMime.isEmpty, rawMime != detectedMime {
            throw Failure.invalidImage
        }
        guard let ext = Self.extensionByMime[detectedMime],
              let source = CGImageSourceCreateWithData(data as CFData, nil),
              CGImageSourceGetStatus(source) == .statusComplete,
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? Int,
              let height = properties[kCGImagePropertyPixelHeight] as? Int,
              (1...16384).contains(width), (1...16384).contains(height),
              width * height <= 32_000_000 else {
            throw Failure.invalidImage
        }

        let id = Self.deterministicID(for: data)
        let filename = "\(id).\(ext)"
        guard let dest = fileURL(forFilename: filename) else { throw Failure.invalidImage }
        try FileManager.default.createDirectory(
            at: directory,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        if !FileManager.default.fileExists(atPath: dest.path) {
            try data.write(to: dest, options: .atomic)
            try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: dest.path)
        }
        let cleanName = originalName
            .map { URL(fileURLWithPath: $0).lastPathComponent.trimmingCharacters(in: .whitespacesAndNewlines) }
            .flatMap { $0.isEmpty ? nil : String($0.prefix(80)) }
        return TimelineImage(
            id: id,
            filename: filename,
            mimeType: detectedMime,
            remoteID: remoteID?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
            originalName: cleanName
        )
    }

    func saveFromLocalPath(_ rawPath: String) throws -> TimelineImage {
        let trimmed = rawPath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { throw Failure.invalidImage }
        let url = URL(fileURLWithPath: (trimmed as NSString).expandingTildeInPath).standardizedFileURL
        guard FileManager.default.isReadableFile(atPath: url.path) else { throw Failure.invalidImage }
        let attrs = try FileManager.default.attributesOfItem(atPath: url.path)
        if let size = attrs[.size] as? NSNumber, size.intValue > ChatInputImage.maximumBytes {
            throw Failure.tooLarge
        }
        let data = try Data(contentsOf: url)
        return try save(data: data, mimeType: nil, originalName: url.lastPathComponent)
    }

    struct UploadableImage: Sendable {
        let mimeType: String
        let data: Data
        let filename: String
        let width: Int?
        let height: Int?
    }

    /// Returns image bytes guaranteed to fit within `accounts.kolmogor.com`'s 1 MiB / 1536px upload limit.
    func prepareForRemoteUpload(_ image: TimelineImage) -> UploadableImage? {
        guard let loaded = data(forFilename: image.filename) else { return nil }
        return Self.prepareDataForRemoteUpload(
            data: loaded.data,
            mimeType: loaded.mimeType,
            filename: image.originalName ?? image.filename
        )
    }

    static func prepareDataForRemoteUpload(data: Data, mimeType: String, filename: String) -> UploadableImage? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let origW = props[kCGImagePropertyPixelWidth] as? Int,
              let origH = props[kCGImagePropertyPixelHeight] as? Int,
              origW > 0, origH > 0 else {
            return nil
        }

        if data.count <= maxRemoteUploadBytes, max(origW, origH) <= maxRemoteUploadDimension {
            return UploadableImage(mimeType: mimeType, data: data, filename: filename, width: origW, height: origH)
        }

        let maxDim = CGFloat(maxRemoteUploadDimension)
        let scale = min(1.0, maxDim / CGFloat(max(origW, origH)))
        let targetW = max(1, Int((CGFloat(origW) * scale).rounded()))
        let targetH = max(1, Int((CGFloat(origH) * scale).rounded()))

        let thumbOpts: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: max(targetW, targetH),
        ]
        guard let cgImage = CGImageSourceCreateThumbnailAtIndex(source, 0, thumbOpts as CFDictionary)
                ?? CGImageSourceCreateImageAtIndex(source, 0, nil) else {
            return nil
        }
        let rep = NSBitmapImageRep(cgImage: cgImage)
        let actualW = cgImage.width
        let actualH = cgImage.height

        // Try PNG first if original was PNG and it fits under 1 MiB.
        if mimeType == "image/png",
           let png = rep.representation(using: .png, properties: [:]),
           png.count <= maxRemoteUploadBytes {
            return UploadableImage(mimeType: "image/png", data: png, filename: filename, width: actualW, height: actualH)
        }

        // Otherwise compress progressively as JPEG until <= 1 MiB.
        for quality in [0.88, 0.78, 0.66, 0.52, 0.40] {
            if let jpeg = rep.representation(using: .jpeg, properties: [.compressionFactor: quality]),
               jpeg.count <= maxRemoteUploadBytes {
                let jpegName = filename.replacingOccurrences(of: #"\.[^.]+$"#, with: ".jpg", options: .regularExpression)
                return UploadableImage(mimeType: "image/jpeg", data: jpeg, filename: jpegName, width: actualW, height: actualH)
            }
        }
        return nil
    }
}
