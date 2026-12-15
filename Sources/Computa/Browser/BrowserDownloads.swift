import AppKit
import CoreServices
import Darwin
import Foundation
import Observation
import OSLog
import SwiftUI
import WebKit

/// Pure download security policy: filename sanitization, dangerous-file classification,
/// and executable magic-byte detection. Mirrors modern macOS browser download protections.
enum BrowserDownloadPolicy {
    static let maxFilenameUTF8Bytes = 200

    /// Dangerous extensions on macOS matching modern browser Safe Browsing / Gatekeeper
    /// download confirmation lists: apps, installers, disk images, bundles, scripts,
    /// configuration profiles, Finder internet/file locations, and executable containers.
    static let dangerousExtensions: Set<String> = [
        // macOS apps, installers, disk images, bundles, plugins, profiles
        "app", "dmg", "pkg", "mpkg", "iso", "cdr", "img", "udif",
        "sparseimage", "sparsebundle", "mobileconfig", "provisionprofile",
        "kext", "plugin", "prefpane", "qlgenerator", "saver", "mdimporter",
        "service", "workflow", "action", "osax", "xpc", "component",
        "bundle", "framework", "dylib", "so", "ipa", "xip",
        // Scripts, shells, runtimes, executables
        "command", "tool", "terminal", "sh", "bash", "zsh", "csh", "tcsh",
        "ksh", "fish", "scpt", "scptd", "applescript", "osa", "py", "pyw",
        "rb", "pl", "php", "jar", "jnlp", "class", "js", "jse", "mjs", "cjs",
        "vbe", "vbs", "wsf", "wsh", "ps1", "psm1", "bat", "cmd", "exe",
        "msi", "msp", "com", "scr", "hta", "pif", "reg", "lnk", "url",
        // Finder internet/file location & alias launchers
        "inetloc", "webloc", "fileloc", "ftploc", "mailloc", "afploc",
        "alias", "desklink",
        // Active web/browser extension containers
        "webarchive", "mhtml", "mht", "swf", "crx", "xpi", "safariextz",
    ]

    /// Safe fallback extensions inferred from MIME type ONLY when the suggested filename
    /// has no extension. Never infers a dangerous/executable extension.
    private static let safeMIMEExtensions: [String: String] = [
        "application/pdf": "pdf",
        "image/png": "png",
        "image/jpeg": "jpg",
        "image/webp": "webp",
        "image/gif": "gif",
        "image/svg+xml": "svg",
        "text/plain": "txt",
        "text/csv": "csv",
        "text/markdown": "md",
        "application/json": "json",
        "application/zip": "zip",
        "application/gzip": "gz",
        "application/vnd.openxmlformats-officedocument.wordprocessingml.document": "docx",
        "application/vnd.openxmlformats-officedocument.spreadsheetml.sheet": "xlsx",
        "application/vnd.openxmlformats-officedocument.presentationml.presentation": "pptx",
        "audio/mpeg": "mp3",
        "video/mp4": "mp4",
    ]

    enum WarningReason: Equatable, Sendable {
        case dangerousFile
        case insecureDownload
        case dangerousAndInsecure

        var summary: String {
            switch self {
            case .dangerousFile:
                "This file type can run code or install software."
            case .insecureDownload:
                "Insecure HTTP download from an HTTPS page."
            case .dangerousAndInsecure:
                "Insecure HTTP download of an executable or installer file."
            }
        }

        var isDangerousType: Bool {
            switch self {
            case .dangerousFile, .dangerousAndInsecure: true
            case .insecureDownload: false
            }
        }
    }

    /// Strips traversal segments, Unicode BiDi spoofing controls (including RTLO U+202E),
    /// control/zero-width scalars, hidden leading dots, and HFS/POSIX separators while
    /// preserving the real trailing extension within APFS's filename byte ceiling.
    static func sanitizeFilename(_ suggested: String?, mimeType: String? = nil) -> String {
        let raw = suggested ?? ""
        // Split across both POSIX '/' and Windows '\' so path traversal never survives.
        let lastSegment = raw
            .split(whereSeparator: { $0 == "/" || $0 == "\\" })
            .last
            .map(String.init) ?? ""

        var cleaned = ""
        cleaned.reserveCapacity(lastSegment.count)
        for scalar in lastSegment.unicodeScalars {
            let v = scalar.value
            // Convert ASCII tab/LF/CR to spaces so whitespace collapsing preserves word boundaries.
            if v == 0x09 || v == 0x0A || v == 0x0D {
                cleaned.append(" ")
                continue
            }
            // Reject ASCII C0/DEL and C1 control characters.
            if v <= 0x1F || (v >= 0x7F && v <= 0x9F) { continue }
            // Reject Unicode BiDi override/embedding/isolate spoofing controls (RTLO, LRO, etc.).
            if (v >= 0x202A && v <= 0x202E)
                || (v >= 0x2066 && v <= 0x2069)
                || v == 0x200E || v == 0x200F || v == 0x061C { continue }
            // Reject zero-width formatters and BOM.
            if (v >= 0x200B && v <= 0x200D) || v == 0xFEFF { continue }
            // Replace colon (Finder/HFS separator) and any stray slash.
            if scalar == ":" || scalar == "/" || scalar == "\\" {
                cleaned.append("-")
            } else {
                cleaned.unicodeScalars.append(scalar)
            }
        }

        // Collapse whitespace runs to a single ASCII space and trim outer spaces and trailing dots.
        cleaned = cleaned
            .components(separatedBy: .whitespacesAndNewlines)
            .filter { !$0.isEmpty }
            .joined(separator: " ")
        while cleaned.hasSuffix(".") || cleaned.hasSuffix(" ") {
            cleaned.removeLast()
        }
        // Never allow hidden dotfiles (.zshrc, .DS_Store, etc.) or relative segments (., ..).
        while cleaned.hasPrefix(".") || cleaned.hasPrefix(" ") {
            cleaned.removeFirst()
        }
        while cleaned.hasSuffix(".") || cleaned.hasSuffix(" ") {
            cleaned.removeLast()
        }

        if cleaned.isEmpty || cleaned == "." || cleaned == ".." {
            cleaned = "download"
        }

        let (stem, ext) = splitStemAndExtension(cleaned)
        let finalExt: String
        if !ext.isEmpty {
            finalExt = ext
        } else if let mime = mimeType?.split(separator: ";").first?
            .trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
            let inferred = safeMIMEExtensions[mime] {
            finalExt = inferred
        } else {
            finalExt = ""
        }

        return truncatePreservingExtension(stem: stem.isEmpty ? "download" : stem, ext: finalExt)
    }

    static func splitStemAndExtension(_ filename: String) -> (stem: String, ext: String) {
        guard let dot = filename.lastIndex(of: "."), dot != filename.startIndex else {
            return (filename, "")
        }
        let ext = String(filename[filename.index(after: dot)...])
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !ext.isEmpty, ext.utf8.count <= 24,
              ext.unicodeScalars.allSatisfy({ CharacterSet.alphanumerics.contains($0) || $0 == "+" || $0 == "_" || $0 == "-" }) else {
            return (filename, "")
        }
        let stem = String(filename[..<dot]).trimmingCharacters(in: CharacterSet(charactersIn: " ."))
        return (stem, ext)
    }

    private static func truncatePreservingExtension(stem: String, ext: String) -> String {
        let suffix = ext.isEmpty ? "" : "." + ext
        let maxStemBytes = max(16, maxFilenameUTF8Bytes - suffix.utf8.count)
        var truncatedStem = ""
        var bytes = 0
        for scalar in stem.unicodeScalars {
            let scalarBytes = String(scalar).utf8.count
            if bytes + scalarBytes > maxStemBytes { break }
            truncatedStem.unicodeScalars.append(scalar)
            bytes += scalarBytes
        }
        truncatedStem = truncatedStem.trimmingCharacters(in: CharacterSet(charactersIn: " ."))
        if truncatedStem.isEmpty { truncatedStem = "download" }
        return truncatedStem + suffix
    }

    static func isDangerousFilename(_ sanitizedFilename: String) -> Bool {
        let (_, ext) = splitStemAndExtension(sanitizedFilename)
        guard !ext.isEmpty else { return false }
        return dangerousExtensions.contains(ext.lowercased())
    }

    /// Inspects the first 4 bytes of a completed staged file to detect Mach-O, ELF, PE/MZ,
    /// or extensionless shebang (#!) executables even if the server omitted a dangerous extension.
    static func hasExecutableMagicBytes(at url: URL, sanitizedFilename: String) -> Bool {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return false }
        defer { try? handle.close() }
        guard let header = try? handle.read(upToCount: 4), header.count >= 2 else { return false }
        let bytes = [UInt8](header)
        if bytes.count >= 4 {
            let magic = (UInt32(bytes[0]) << 24) | (UInt32(bytes[1]) << 16) | (UInt32(bytes[2]) << 8) | UInt32(bytes[3])
            // Mach-O 32/64 & universal binaries (both endiannesses), ELF
            let executableMagics: Set<UInt32> = [
                0xFEEDFACE, 0xCEFAEDFE, 0xFEEDFACF, 0xCFFAEDFE,
                0xCAFEBABE, 0xBEBAFECA, 0xCAFEBABF, 0xBFBAFECA,
                0x7F454C46,
            ]
            if executableMagics.contains(magic) { return true }
        }
        // Windows PE/MZ header ("MZ")
        if bytes[0] == 0x4D && bytes[1] == 0x5A {
            return true
        }
        // Shebang ("#!") on an extensionless file (e.g. disguised script)
        let (_, ext) = splitStemAndExtension(sanitizedFilename)
        if ext.isEmpty && bytes[0] == 0x23 && bytes[1] == 0x21 {
            return true
        }
        return false
    }

    static func classifyWarning(
        filename: String,
        downloadURL: URL?,
        pageURL: URL?,
        stagedFileURL: URL? = nil
    ) -> WarningReason? {
        let dangerousName = isDangerousFilename(filename)
        let dangerousMagic = stagedFileURL.map { hasExecutableMagicBytes(at: $0, sanitizedFilename: filename) } ?? false
        let dangerous = dangerousName || dangerousMagic
        let mixedContent = EmbeddedBrowserURLPolicy.isMixedContentDownload(downloadURL, from: pageURL)
        let insecureDangerous = dangerous && EmbeddedBrowserURLPolicy.isCleartextNonLoopbackHTTP(downloadURL)
        let insecure = mixedContent || insecureDangerous
        switch (dangerous, insecure) {
        case (true, true): return .dangerousAndInsecure
        case (true, false): return .dangerousFile
        case (false, true): return .insecureDownload
        case (false, false): return nil
        }
    }

    static func originKey(for url: URL?) -> String? {
        guard let url, let scheme = url.scheme?.lowercased(), ["http", "https"].contains(scheme),
              let host = url.host?.lowercased(), !host.isEmpty else { return nil }
        if let port = url.port { return "\(scheme)://\(host):\(port)" }
        return "\(scheme)://\(host)"
    }

    static func displayHost(for downloadURL: URL?, pageURL: URL?) -> String {
        if let host = downloadURL?.host, !host.isEmpty { return host }
        if let host = pageURL?.host, !host.isEmpty { return host }
        return "this site"
    }
}

/// Applies macOS Gatekeeper quarantine metadata and performs atomic, symlink-safe
/// finalization from private staging into the user's Downloads directory.
enum BrowserDownloadFileSecurity {
    enum Failure: Error, LocalizedError, Equatable {
        case quarantineFailed
        case destinationUnavailable
        case collisionExhausted
        case copyFailed(Int32)

        var errorDescription: String? {
            switch self {
            case .quarantineFailed:
                "macOS Gatekeeper quarantine could not be applied. The downloaded file was discarded."
            case .destinationUnavailable:
                "The Downloads folder is unavailable or not writable."
            case .collisionExhausted:
                "Could not choose a unique filename in Downloads."
            case .copyFailed:
                "The downloaded file could not be saved to Downloads."
            }
        }
    }

    static func hasQuarantineAttribute(at url: URL) -> Bool {
        url.path.withCString { path in
            getxattr(path, "com.apple.quarantine", nil, 0, 0, XATTR_NOFOLLOW) > 0
        }
    }

    /// Strips execute bits, applies macOS web-download quarantine (fail-closed),
    /// and attaches best-effort Spotlight WhereFrom metadata.
    static func applyQuarantineAndMetadata(to fileURL: URL, downloadURL: URL?, pageURL: URL?) throws {
        // Never save downloaded files with POSIX execute bits set.
        _ = fileURL.path.withCString { chmod($0, 0o644) }

        var properties: [String: Any] = [
            kLSQuarantineAgentNameKey as String: "Kolmogor",
            kLSQuarantineAgentBundleIdentifierKey as String: Bundle.main.bundleIdentifier ?? "com.ahmedelamin.LocalCodex",
            kLSQuarantineTypeKey as String: kLSQuarantineTypeWebDownload as String,
            kLSQuarantineTimeStampKey as String: Date(),
        ]
        if let safeDownloadURL = EmbeddedBrowserURLPolicy.sanitizedMetadataURL(downloadURL) {
            properties[kLSQuarantineDataURLKey as String] = safeDownloadURL
        }
        if let safePageURL = EmbeddedBrowserURLPolicy.sanitizedMetadataURL(pageURL) {
            properties[kLSQuarantineOriginURLKey as String] = safePageURL
        }

        var values = URLResourceValues()
        values.quarantineProperties = properties
        var mutableURL = fileURL
        do {
            try mutableURL.setResourceValues(values)
        } catch {
            throw Failure.quarantineFailed
        }
        guard hasQuarantineAttribute(at: fileURL) else {
            throw Failure.quarantineFailed
        }

        // Best-effort Spotlight kMDItemWhereFroms (matching Safari/Chrome metadata).
        var whereFroms: [String] = []
        if let safeDownload = EmbeddedBrowserURLPolicy.sanitizedMetadataURL(downloadURL)?.absoluteString,
           safeDownload.utf8.count <= 4_096 {
            whereFroms.append(safeDownload)
        }
        if let safePage = EmbeddedBrowserURLPolicy.sanitizedMetadataURL(pageURL)?.absoluteString,
           safePage.utf8.count <= 4_096,
           !whereFroms.contains(safePage) {
            whereFroms.append(safePage)
        }
        if !whereFroms.isEmpty,
           let plist = try? PropertyListSerialization.data(fromPropertyList: whereFroms, format: .binary, options: 0) {
            _ = fileURL.path.withCString { path in
                plist.withUnsafeBytes { raw in
                    guard let base = raw.baseAddress else { return Int32(-1) }
                    return setxattr(path, "com.apple.metadata:kMDItemWhereFroms", base, plist.count, 0, XATTR_NOFOLLOW)
                }
            }
        }
    }

    /// Atomically publishes a staged file into `destinationDirectory` under a unique,
    /// collision-free filename without overwriting existing files or following symlinks.
    static func finalizeStagedFile(
        at stagedURL: URL,
        filename: String,
        into destinationDirectory: URL,
        downloadURL: URL?,
        pageURL: URL?,
        notifyDock: Bool = true
    ) throws -> URL {
        // Apply and verify quarantine while still isolated in private staging.
        try applyQuarantineAndMetadata(to: stagedURL, downloadURL: downloadURL, pageURL: pageURL)

        let fm = FileManager.default
        let resolvedDir = destinationDirectory.standardizedFileURL.resolvingSymlinksInPath()
        var isDir: ObjCBool = false
        if !fm.fileExists(atPath: resolvedDir.path, isDirectory: &isDir) {
            try fm.createDirectory(at: resolvedDir, withIntermediateDirectories: true)
            isDir = true
        }
        guard isDir.boolValue else { throw Failure.destinationUnavailable }

        let (stem, ext) = BrowserDownloadPolicy.splitStemAndExtension(filename)
        let suffix = ext.isEmpty ? "" : "." + ext

        func candidateName(index: Int) -> String {
            if index == 0 { return filename }
            if index <= 999 { return "\(stem) (\(index))\(suffix)" }
            return "\(stem)-\(UUID().uuidString.prefix(8))\(suffix)"
        }

        // Track an optional same-volume temporary copy if staging and Downloads are on different volumes.
        var sameVolumeTempURL: URL?
        defer {
            if let temp = sameVolumeTempURL {
                _ = temp.path.withCString { unlink($0) }
            }
        }

        var sourceURL = stagedURL
        for attempt in 0 ... 1_003 {
            let candidateURL = resolvedDir.appendingPathComponent(candidateName(index: attempt), isDirectory: false)
            // POSIX link() is atomic, fails with EEXIST for any existing file OR symlink,
            // never follows symlinks at the destination, and preserves all xattrs.
            let linkResult = sourceURL.path.withCString { src in
                candidateURL.path.withCString { dst in
                    link(src, dst)
                }
            }
            if linkResult == 0 {
                guard hasQuarantineAttribute(at: candidateURL) else {
                    _ = candidateURL.path.withCString { unlink($0) }
                    throw Failure.quarantineFailed
                }
                _ = stagedURL.path.withCString { unlink($0) }
                if notifyDock {
                    DistributedNotificationCenter.default().post(
                        name: NSNotification.Name("com.apple.DownloadFileFinished"),
                        object: candidateURL.path
                    )
                }
                return candidateURL
            }
            let err = errno
            if err == EEXIST { continue }
            if err == EXDEV && sameVolumeTempURL == nil {
                // Destination is on another volume: create a private same-volume temp file,
                // copy bytes, apply and verify quarantine, then retry atomic link().
                let tempURL = resolvedDir.appendingPathComponent(".kolmogor-download-\(UUID().uuidString).tmp", isDirectory: false)
                try copyToPrivateTempFile(from: stagedURL, to: tempURL)
                sameVolumeTempURL = tempURL
                try applyQuarantineAndMetadata(to: tempURL, downloadURL: downloadURL, pageURL: pageURL)
                sourceURL = tempURL
                // Retry the same candidate filename now that sourceURL is on the destination volume.
                let retryLink = sourceURL.path.withCString { src in
                    candidateURL.path.withCString { dst in
                        link(src, dst)
                    }
                }
                if retryLink == 0 {
                    guard hasQuarantineAttribute(at: candidateURL) else {
                        _ = candidateURL.path.withCString { unlink($0) }
                        throw Failure.quarantineFailed
                    }
                    _ = stagedURL.path.withCString { unlink($0) }
                    if notifyDock {
                        DistributedNotificationCenter.default().post(
                            name: NSNotification.Name("com.apple.DownloadFileFinished"),
                            object: candidateURL.path
                        )
                    }
                    return candidateURL
                }
                if errno == EEXIST { continue }
                throw Failure.copyFailed(errno)
            }
            throw Failure.copyFailed(err)
        }
        throw Failure.collisionExhausted
    }

    private static func copyToPrivateTempFile(from source: URL, to temp: URL) throws {
        let outFD = temp.path.withCString { path in
            open(path, O_CREAT | O_EXCL | O_NOFOLLOW | O_WRONLY, 0o600)
        }
        guard outFD >= 0 else { throw Failure.copyFailed(errno) }
        defer { close(outFD) }

        let inFD = source.path.withCString { path in
            open(path, O_RDONLY | O_NOFOLLOW)
        }
        guard inFD >= 0 else {
            let err = errno
            _ = temp.path.withCString { unlink($0) }
            throw Failure.copyFailed(err)
        }
        defer { close(inFD) }

        var buffer = [UInt8](repeating: 0, count: 65_536)
        while true {
            let bytesRead = buffer.withUnsafeMutableBytes { read(inFD, $0.baseAddress, $0.count) }
            if bytesRead == 0 { break }
            if bytesRead < 0 {
                if errno == EINTR { continue }
                let err = errno
                _ = temp.path.withCString { unlink($0) }
                throw Failure.copyFailed(err)
            }
            var written = 0
            while written < bytesRead {
                let n = buffer.withUnsafeBytes { ptr in
                    write(outFD, ptr.baseAddress!.advanced(by: written), bytesRead - written)
                }
                if n < 0 {
                    if errno == EINTR { continue }
                    let err = errno
                    _ = temp.path.withCString { unlink($0) }
                    throw Failure.copyFailed(err)
                }
                written += n
            }
        }
    }
}

@Observable
@MainActor
final class BrowserDownloadItem: Identifiable {
    enum State: Equatable {
        case downloading(receivedBytes: Int64, expectedBytes: Int64?)
        case awaitingConfirmation(BrowserDownloadPolicy.WarningReason)
        case completed(URL)
        case cancelled
        case discarded
        case failed(String)
    }

    let id: UUID
    let startedAt: Date
    var filename: String
    var sourceHost: String
    var downloadURL: URL?
    let pageURL: URL?
    var mimeType: String?
    var state: State
    var totalBytes: Int64?
    var wasDangerousType: Bool = false

    @ObservationIgnored var stagedFileURL: URL?
    @ObservationIgnored var stagingDirectoryURL: URL?

    init(
        id: UUID = UUID(),
        filename: String,
        sourceHost: String,
        downloadURL: URL?,
        pageURL: URL?,
        mimeType: String? = nil,
        state: State = .downloading(receivedBytes: 0, expectedBytes: nil),
        startedAt: Date = Date()
    ) {
        self.id = id
        self.filename = filename
        self.sourceHost = sourceHost
        self.downloadURL = downloadURL
        self.pageURL = pageURL
        self.mimeType = mimeType
        self.state = state
        self.startedAt = startedAt
    }

    var isActive: Bool {
        if case .downloading = state { return true }
        return false
    }

    var needsAttention: Bool {
        if case .awaitingConfirmation = state { return true }
        return false
    }

    var isTerminal: Bool {
        switch state {
        case .completed, .cancelled, .discarded, .failed: true
        case .downloading, .awaitingConfirmation: false
        }
    }

    var fractionCompleted: Double? {
        guard case .downloading(let received, let expected) = state,
              let expected, expected > 0 else { return nil }
        return min(1, max(0, Double(received) / Double(expected)))
    }
}

/// Owns active and recent human browser downloads for an `EmbeddedBrowserSession`.
/// Enforces per-origin multi-download throttling, redirect validation, private staging,
/// fail-closed macOS Gatekeeper quarantine, and dangerous/insecure confirmation gates.
@Observable
@MainActor
final class BrowserDownloadManager: NSObject, WKDownloadDelegate {
    struct MultiDownloadPrompt: Identifiable, Equatable {
        let id: String // normalized origin key
        let host: String
        var pendingCount: Int
    }

    private struct ActiveTransfer {
        let item: BrowserDownloadItem
        let cancel: @MainActor () -> Void
        let startedSecure: Bool
        let onTerminal: (@MainActor () -> Void)?
        var progressObservations: [NSKeyValueObservation] = []
    }

    private struct HeldTransfer {
        let host: String
        let decide: @MainActor (Bool) -> Void
    }

    static let maxConcurrentDownloads = 6
    static let maxRetainedItems = 50
    static let maxHeldDownloadsPerOrigin = 10
    static let burstWindowSeconds: TimeInterval = 10

    private static let log = Logger(subsystem: "com.ahmedelamin.LocalCodex", category: "BrowserDownloads")

    private(set) var items: [BrowserDownloadItem] = []
    private(set) var multiDownloadPrompts: [MultiDownloadPrompt] = []
    /// Incremented whenever the UI should surface the Downloads popover (new download or warning).
    private(set) var presentationNonce: Int = 0

    @ObservationIgnored private let destinationDirectoryProvider: () -> URL
    @ObservationIgnored private let stagingRootDirectory: URL
    @ObservationIgnored private let notifiesDockOnFinish: Bool
    @ObservationIgnored private var activeTransfers: [ObjectIdentifier: ActiveTransfer] = [:]
    @ObservationIgnored private var pendingMetadata: [ObjectIdentifier: (pageURL: URL?, startedSecure: Bool, onTerminal: (@MainActor () -> Void)?)] = [:]
    @ObservationIgnored private var heldTransfers: [String: [HeldTransfer]] = [:]
    @ObservationIgnored private var originLastDownloadAt: [String: Date] = [:]
    @ObservationIgnored private var allowedOrigins: Set<String> = []
    @ObservationIgnored private var blockedOrigins: Set<String> = []
    @ObservationIgnored private var isShutdown = false

    init(
        destinationDirectory: (() -> URL)? = nil,
        stagingRootDirectory: URL? = nil,
        notifyDock: Bool = true
    ) {
        self.destinationDirectoryProvider = destinationDirectory ?? {
            FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first
                ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Downloads", isDirectory: true)
        }
        let resolvedStaging: URL
        if let stagingRootDirectory {
            resolvedStaging = stagingRootDirectory
        } else {
            let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
                ?? FileManager.default.temporaryDirectory
            let bundleID = Bundle.main.bundleIdentifier ?? "com.ahmedelamin.LocalCodex"
            resolvedStaging = caches
                .appendingPathComponent(bundleID, isDirectory: true)
                .appendingPathComponent("DownloadsStaging", isDirectory: true)
        }
        self.stagingRootDirectory = resolvedStaging
        self.notifiesDockOnFinish = notifyDock
        super.init()
        cleanupOrphanedStagingDirectories()
    }

    var hasItems: Bool { !items.isEmpty || !multiDownloadPrompts.isEmpty }
    var hasActiveDownloads: Bool { items.contains(where: \.isActive) }
    var needsAttention: Bool { !multiDownloadPrompts.isEmpty || items.contains(where: \.needsAttention) }
    var activeCount: Int { activeTransfers.count }

    var overallProgress: Double? {
        let active = items.filter(\.isActive)
        guard !active.isEmpty else { return nil }
        var received: Int64 = 0
        var expected: Int64 = 0
        for item in active {
            guard case .downloading(let r, let e) = item.state, let e, e > 0 else { return nil }
            received += r
            expected += e
        }
        guard expected > 0 else { return nil }
        return min(1, max(0, Double(received) / Double(expected)))
    }

    /// Attaches this manager as delegate for an admitted human `WKDownload`.
    func attach(download: WKDownload, pageURL: URL?, onTerminal: (@MainActor () -> Void)? = nil) {
        guard !isShutdown else {
            download.cancel { _ in }
            onTerminal?()
            return
        }
        let key = ObjectIdentifier(download)
        let requestURL = download.originalRequest?.url
        let startedSecure = (requestURL?.scheme?.lowercased() == "https")
            || (pageURL?.scheme?.lowercased() == "https" && ["blob", "data"].contains(requestURL?.scheme?.lowercased() ?? ""))
        pendingMetadata[key] = (pageURL: pageURL, startedSecure: startedSecure, onTerminal: onTerminal)
        download.delegate = self
    }

    // MARK: - WKDownloadDelegate

    func download(
        _ download: WKDownload,
        decideDestinationUsing response: URLResponse,
        suggestedFilename: String,
        completionHandler: @escaping @MainActor @Sendable (URL?) -> Void
    ) {
        let key = ObjectIdentifier(download)
        let meta = pendingMetadata.removeValue(forKey: key) ?? (pageURL: nil, startedSecure: false, onTerminal: nil)
        guard !isShutdown else { completionHandler(nil); meta.onTerminal?(); return }

        let responseURL = response.url ?? download.originalRequest?.url
        let filename = BrowserDownloadPolicy.sanitizeFilename(suggestedFilename, mimeType: response.mimeType)
        admit(filename: filename, url: responseURL, pageURL: meta.pageURL) { [weak self] allowed in
            guard allowed, let self, let item = self.prepareItem(
                filename: filename, url: responseURL, pageURL: meta.pageURL, mimeType: response.mimeType,
                size: response.expectedContentLength
            ) else {
                completionHandler(nil)
                meta.onTerminal?()
                return
            }
            self.beginStagedDownload(download: download, item: item, startedSecure: meta.startedSecure,
                                     onTerminal: meta.onTerminal, completionHandler: completionHandler)
        }
    }

    /// The PDF viewer supplies its live document, including any edited form fields.
    func saveDisplayedPDF(_ data: Data?, suggestedFilename: String?, originatingURL: URL?, pageURL: URL) {
        guard !isShutdown else { return }
        let filename = BrowserDownloadPolicy.sanitizeFilename(suggestedFilename, mimeType: "application/pdf")
        guard let data, data.prefix(1024).range(of: Data("%PDF-".utf8)) != nil,
              filename.lowercased().hasSuffix(".pdf"), let originatingURL else {
            recordFailure(filename: filename, downloadURL: originatingURL, pageURL: pageURL,
                          message: "The PDF viewer could not provide a complete document.")
            return
        }
        admit(filename: filename, url: originatingURL, pageURL: pageURL) { [weak self] allowed in
            guard allowed, let self, let item = self.prepareItem(
                filename: filename, url: originatingURL, pageURL: pageURL,
                mimeType: "application/pdf", size: Int64(data.count)
            ), let stagedURL = item.stagedFileURL else { return }

            let key = ObjectIdentifier(item)
            let task = Task { [weak self] in
                do {
                    try await Self.writePDF(data, to: stagedURL)
                } catch {
                    guard let self, self.activeTransfers.removeValue(forKey: key) != nil else { return }
                    self.cleanupStaging(for: item)
                    item.state = .failed("The PDF could not be saved to temporary storage.")
                    self.presentationNonce &+= 1
                    return
                }
                self?.finishTransfer(key)
            }
            self.activeTransfers[key] = ActiveTransfer(
                item: item, cancel: { task.cancel() }, startedSecure: false, onTerminal: nil
            )
            self.insertItem(item)
            self.presentationNonce &+= 1
        }
    }

    @concurrent private static func writePDF(_ data: Data, to url: URL) async throws {
        try Task.checkCancellation()
        try data.write(to: url, options: .withoutOverwriting)
    }

    // Both toolbar saves and network transfers must pass the same origin policy before staging.
    private func admit(filename: String, url: URL?, pageURL: URL?, decide: @escaping @MainActor (Bool) -> Void) {
        if let url {
            do {
                try EmbeddedBrowserURLPolicy.validateDownload(url, from: pageURL)
            } catch {
                recordFailure(filename: filename, downloadURL: url, pageURL: pageURL, message: error.localizedDescription)
                decide(false)
                return
            }
        }

        let originKey = BrowserDownloadPolicy.originKey(for: pageURL) ?? BrowserDownloadPolicy.originKey(for: url)
        if let originKey {
            let host = BrowserDownloadPolicy.displayHost(for: url, pageURL: pageURL)
            if blockedOrigins.contains(originKey) {
                recordFailure(filename: filename, downloadURL: url, pageURL: pageURL,
                              message: "Automatic downloads from \(host) are blocked.")
                decide(false)
                return
            }
            if !allowedOrigins.contains(originKey), shouldThrottleOrigin(originKey, now: Date()) {
                guard (heldTransfers[originKey]?.count ?? 0) < Self.maxHeldDownloadsPerOrigin else {
                    decide(false)
                    return
                }
                heldTransfers[originKey, default: []].append(HeldTransfer(host: host, decide: decide))
                updateMultiDownloadPrompts()
                presentationNonce &+= 1
                return
            }
            originLastDownloadAt[originKey] = Date()
        }
        decide(true)
    }

    func download(
        _ download: WKDownload,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        decisionHandler: @escaping @MainActor @Sendable (WKDownload.RedirectPolicy) -> Void
    ) {
        guard !isShutdown, let newURL = request.url else {
            decisionHandler(.cancel)
            return
        }
        let key = ObjectIdentifier(download)
        let startedSecure = activeTransfers[key]?.startedSecure ?? pendingMetadata[key]?.startedSecure ?? false
        let pageURL = activeTransfers[key]?.item.pageURL ?? pendingMetadata[key]?.pageURL

        // Redirects during a download must stay on valid http/https without embedded credentials.
        guard (try? EmbeddedBrowserURLPolicy.validate(newURL)) != nil,
              ["http", "https"].contains(newURL.scheme?.lowercased() ?? "") else {
            failTransfer(for: key, message: "Download blocked: unsupported redirect destination.")
            decisionHandler(.cancel)
            return
        }
        // Block HTTPS -> non-loopback HTTP downgrade redirects.
        if (startedSecure || pageURL?.scheme?.lowercased() == "https"),
           EmbeddedBrowserURLPolicy.isCleartextNonLoopbackHTTP(newURL) {
            failTransfer(for: key, message: "Download blocked: insecure redirect from HTTPS to HTTP.")
            decisionHandler(.cancel)
            return
        }
        if let item = activeTransfers[key]?.item {
            item.downloadURL = newURL
            item.sourceHost = BrowserDownloadPolicy.displayHost(for: newURL, pageURL: item.pageURL)
        }
        decisionHandler(.allow)
    }

    func downloadDidFinish(_ download: WKDownload) {
        finishTransfer(ObjectIdentifier(download))
    }

    private func finishTransfer(_ key: ObjectIdentifier) {
        guard let transfer = activeTransfers.removeValue(forKey: key) else { return }
        transfer.progressObservations.forEach { $0.invalidate() }
        defer { transfer.onTerminal?() }
        let item = transfer.item
        guard !isShutdown, let stagedURL = item.stagedFileURL else {
            cleanupStaging(for: item)
            return
        }

        let fileSize = (try? FileManager.default.attributesOfItem(atPath: stagedURL.path)[.size] as? NSNumber)?.int64Value
        if let fileSize { item.totalBytes = fileSize }

        let warning = BrowserDownloadPolicy.classifyWarning(
            filename: item.filename,
            downloadURL: item.downloadURL,
            pageURL: item.pageURL,
            stagedFileURL: stagedURL
        )
        if let warning {
            item.wasDangerousType = warning.isDangerousType
            // Apply quarantine right away while held in private staging so the bytes are never unquarantined.
            do {
                try BrowserDownloadFileSecurity.applyQuarantineAndMetadata(
                    to: stagedURL,
                    downloadURL: item.downloadURL,
                    pageURL: item.pageURL
                )
            } catch {
                cleanupStaging(for: item)
                item.state = .failed(error.localizedDescription)
                return
            }
            item.state = .awaitingConfirmation(warning)
            presentationNonce &+= 1
            return
        }

        finalizeItem(item)
    }

    func download(_ download: WKDownload, didFailWithError error: any Error, resumeData: Data?) {
        let key = ObjectIdentifier(download)
        let pending = pendingMetadata.removeValue(forKey: key)
        guard let transfer = activeTransfers.removeValue(forKey: key) else {
            if let pending {
                let nsError = error as NSError
                if !(nsError.domain == NSURLErrorDomain && nsError.code == NSURLErrorCancelled) {
                    let url = download.originalRequest?.url
                    recordFailure(
                        filename: BrowserDownloadPolicy.sanitizeFilename(url?.lastPathComponent),
                        downloadURL: url,
                        pageURL: pending.pageURL,
                        message: error.localizedDescription
                    )
                }
                pending.onTerminal?()
            }
            return
        }
        transfer.progressObservations.forEach { $0.invalidate() }
        defer { transfer.onTerminal?() }
        let item = transfer.item
        cleanupStaging(for: item)
        if case .failed = item.state { return }
        if case .cancelled = item.state { return }
        let nsError = error as NSError
        if nsError.domain == NSURLErrorDomain && nsError.code == NSURLErrorCancelled {
            item.state = .cancelled
        } else {
            item.state = .failed(error.localizedDescription)
            presentationNonce &+= 1
        }
    }

    // MARK: - User Actions

    func cancelDownload(_ id: UUID) {
        guard let entry = activeTransfers.first(where: { $0.value.item.id == id }) else { return }
        let (key, transfer) = entry
        activeTransfers.removeValue(forKey: key)
        transfer.progressObservations.forEach { $0.invalidate() }
        transfer.item.state = .cancelled
        transfer.cancel()
        cleanupStaging(for: transfer.item)
        transfer.onTerminal?()
    }

    func keepDownload(_ id: UUID) {
        guard let item = items.first(where: { $0.id == id }),
              case .awaitingConfirmation = item.state else { return }
        finalizeItem(item)
    }

    func discardDownload(_ id: UUID) {
        guard let item = items.first(where: { $0.id == id }),
              case .awaitingConfirmation = item.state else { return }
        cleanupStaging(for: item)
        item.state = .discarded
    }

    func allowOriginDownloads(_ originKey: String) {
        blockedOrigins.remove(originKey)
        allowedOrigins.insert(originKey)
        let held = heldTransfers.removeValue(forKey: originKey) ?? []
        updateMultiDownloadPrompts()
        for entry in held { entry.decide(true) }
    }

    func blockOriginDownloads(_ originKey: String) {
        allowedOrigins.remove(originKey)
        blockedOrigins.insert(originKey)
        let held = heldTransfers.removeValue(forKey: originKey) ?? []
        updateMultiDownloadPrompts()
        for entry in held { entry.decide(false) }
    }

    func revealInFinder(_ id: UUID) {
        guard let item = items.first(where: { $0.id == id }),
              case .completed(let url) = item.state,
              FileManager.default.fileExists(atPath: url.path) else { return }
        NSWorkspace.shared.activateFileViewerSelecting([url])
    }

    func openDownload(_ id: UUID) {
        guard let item = items.first(where: { $0.id == id }),
              case .completed(let url) = item.state,
              FileManager.default.fileExists(atPath: url.path) else { return }
        // Never auto-launch executables/installers from the browser popover; reveal in Finder
        // so the user explicitly inspects and triggers Gatekeeper if desired.
        if item.wasDangerousType || BrowserDownloadPolicy.isDangerousFilename(item.filename) {
            NSWorkspace.shared.activateFileViewerSelecting([url])
            return
        }
        NSWorkspace.shared.open(url)
    }

    func removeItem(_ id: UUID) {
        guard let index = items.firstIndex(where: { $0.id == id }),
              items[index].isTerminal else { return }
        items.remove(at: index)
    }

    func clearFinished() {
        items.removeAll(where: \.isTerminal)
    }

    func shutdown() {
        guard !isShutdown else { return }
        isShutdown = true
        for (_, transfer) in activeTransfers {
            transfer.progressObservations.forEach { $0.invalidate() }
            transfer.cancel()
            cleanupStaging(for: transfer.item)
            if transfer.item.isActive { transfer.item.state = .cancelled }
        }
        activeTransfers.removeAll()
        pendingMetadata.removeAll()
        for (_, heldList) in heldTransfers {
            for entry in heldList { entry.decide(false) }
        }
        heldTransfers.removeAll()
        multiDownloadPrompts.removeAll()
        for item in items where item.stagedFileURL != nil || item.stagingDirectoryURL != nil {
            cleanupStaging(for: item)
            if case .awaitingConfirmation = item.state { item.state = .discarded }
        }
    }

    // MARK: - Internal Helpers

    private func shouldThrottleOrigin(_ originKey: String, now: Date) -> Bool {
        if activeTransfers.values.contains(where: {
            (BrowserDownloadPolicy.originKey(for: $0.item.pageURL)
                ?? BrowserDownloadPolicy.originKey(for: $0.item.downloadURL)) == originKey
        }) {
            return true
        }
        if let last = originLastDownloadAt[originKey], now.timeIntervalSince(last) < Self.burstWindowSeconds {
            return true
        }
        return false
    }

    private func prepareItem(filename: String, url: URL?, pageURL: URL?,
                             mimeType: String?, size: Int64) -> BrowserDownloadItem? {
        guard !isShutdown else { return nil }
        guard activeTransfers.count < Self.maxConcurrentDownloads else {
            recordFailure(
                filename: filename,
                downloadURL: url,
                pageURL: pageURL,
                message: "Too many downloads are already in progress."
            )
            return nil
        }

        let itemID = UUID()
        let stagingDir = stagingRootDirectory.appendingPathComponent(itemID.uuidString, isDirectory: true)
        do {
            try FileManager.default.createDirectory(
                at: stagingDir,
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700]
            )
        } catch {
            recordFailure(
                filename: filename,
                downloadURL: url,
                pageURL: pageURL,
                message: "Could not prepare temporary download storage."
            )
            return nil
        }

        // WKDownload requires a non-existent file inside an existing writable directory.
        let stagedFile = stagingDir.appendingPathComponent("payload.download", isDirectory: false)
        let expected = size > 0 ? size : nil
        let item = BrowserDownloadItem(
            id: itemID,
            filename: filename,
            sourceHost: BrowserDownloadPolicy.displayHost(for: url, pageURL: pageURL),
            downloadURL: url,
            pageURL: pageURL,
            mimeType: mimeType,
            state: .downloading(receivedBytes: 0, expectedBytes: expected)
        )
        item.totalBytes = expected
        item.stagedFileURL = stagedFile
        item.stagingDirectoryURL = stagingDir

        return item
    }

    private func beginStagedDownload(
        download: WKDownload, item: BrowserDownloadItem, startedSecure: Bool,
        onTerminal: (@MainActor () -> Void)?,
        completionHandler: @escaping @MainActor @Sendable (URL?) -> Void
    ) {
        let progress = download.progress
        let completedObs = progress.observe(\.completedUnitCount, options: [.new]) { [weak item] prog, _ in
            let completed = prog.completedUnitCount
            let total = prog.totalUnitCount > 0 ? prog.totalUnitCount : nil
            Task { @MainActor [weak item] in
                guard let item, case .downloading(_, let previousExpected) = item.state else { return }
                let resolvedExpected = total ?? previousExpected
                item.totalBytes = resolvedExpected ?? item.totalBytes
                item.state = .downloading(receivedBytes: completed, expectedBytes: resolvedExpected)
            }
        }
        let totalObs = progress.observe(\.totalUnitCount, options: [.new]) { [weak item] prog, _ in
            let completed = prog.completedUnitCount
            let total = prog.totalUnitCount > 0 ? prog.totalUnitCount : nil
            Task { @MainActor [weak item] in
                guard let item, case .downloading = item.state else { return }
                if let total { item.totalBytes = total }
                item.state = .downloading(receivedBytes: completed, expectedBytes: total)
            }
        }

        let key = ObjectIdentifier(download)
        activeTransfers[key] = ActiveTransfer(
            item: item,
            cancel: { download.cancel { _ in } },
            startedSecure: startedSecure,
            onTerminal: onTerminal,
            progressObservations: [completedObs, totalObs]
        )
        insertItem(item)
        presentationNonce &+= 1
        completionHandler(item.stagedFileURL)
    }

    private func finalizeItem(_ item: BrowserDownloadItem) {
        guard let stagedURL = item.stagedFileURL else {
            item.state = .failed("The staged download file is missing.")
            return
        }
        do {
            let finalURL = try BrowserDownloadFileSecurity.finalizeStagedFile(
                at: stagedURL,
                filename: item.filename,
                into: destinationDirectoryProvider(),
                downloadURL: item.downloadURL,
                pageURL: item.pageURL,
                notifyDock: notifiesDockOnFinish
            )
            item.filename = finalURL.lastPathComponent
            cleanupStaging(for: item)
            item.state = .completed(finalURL)
        } catch {
            Self.log.error("downloadFinalizeFailed error=\(error.localizedDescription, privacy: .public)")
            cleanupStaging(for: item)
            item.state = .failed(error.localizedDescription)
            presentationNonce &+= 1
        }
    }

    private func failTransfer(for key: ObjectIdentifier, message: String) {
        if let item = activeTransfers[key]?.item {
            item.state = .failed(message)
            cleanupStaging(for: item)
            presentationNonce &+= 1
        } else {
            let meta = pendingMetadata.removeValue(forKey: key)
            recordFailure(filename: "download", downloadURL: nil, pageURL: meta?.pageURL, message: message)
            meta?.onTerminal?()
        }
    }

    private func recordFailure(filename: String, downloadURL: URL?, pageURL: URL?, message: String) {
        let item = BrowserDownloadItem(
            filename: filename,
            sourceHost: BrowserDownloadPolicy.displayHost(for: downloadURL, pageURL: pageURL),
            downloadURL: downloadURL,
            pageURL: pageURL,
            state: .failed(message)
        )
        insertItem(item)
        presentationNonce &+= 1
    }

    private func insertItem(_ item: BrowserDownloadItem) {
        items.insert(item, at: 0)
        if items.count > Self.maxRetainedItems {
            // Trim oldest terminal entries first so active/pending items are never evicted.
            while items.count > Self.maxRetainedItems,
                  let idx = items.lastIndex(where: \.isTerminal) {
                items.remove(at: idx)
            }
        }
    }

    private func updateMultiDownloadPrompts() {
        multiDownloadPrompts = heldTransfers
            .compactMap { key, list in
                guard let first = list.first else { return nil }
                return MultiDownloadPrompt(id: key, host: first.host, pendingCount: list.count)
            }
            .sorted { $0.host < $1.host }
    }

    private func cleanupStaging(for item: BrowserDownloadItem) {
        if let file = item.stagedFileURL {
            _ = file.path.withCString { unlink($0) }
            item.stagedFileURL = nil
        }
        if let dir = item.stagingDirectoryURL {
            try? FileManager.default.removeItem(at: dir)
            item.stagingDirectoryURL = nil
        }
    }

    private func cleanupOrphanedStagingDirectories() {
        let fm = FileManager.default
        guard let children = try? fm.contentsOfDirectory(at: stagingRootDirectory, includingPropertiesForKeys: nil) else {
            return
        }
        for child in children {
            try? fm.removeItem(at: child)
        }
    }
}

// MARK: - Downloads Toolbar Button & Popover UI

@MainActor
struct BrowserDownloadsButton: View {
    let downloads: BrowserDownloadManager
    var isInteractionBlocked: Bool = false
    @State private var open = false
    @State private var lastPresentationNonce: Int

    init(downloads: BrowserDownloadManager, isInteractionBlocked: Bool = false) {
        self.downloads = downloads
        self.isInteractionBlocked = isInteractionBlocked
        _lastPresentationNonce = State(initialValue: downloads.presentationNonce)
    }

    var body: some View {
        if downloads.hasItems {
            Button {
                guard !isInteractionBlocked else { return }
                open.toggle()
            } label: {
                ZStack {
                    if let progress = downloads.overallProgress {
                        Circle()
                            .stroke(.secondary.opacity(0.25), lineWidth: 2)
                            .frame(width: 20, height: 20)
                        Circle()
                            .trim(from: 0, to: progress)
                            .stroke(Color.accentColor, style: StrokeStyle(lineWidth: 2, lineCap: .round))
                            .rotationEffect(.degrees(-90))
                            .frame(width: 20, height: 20)
                        Image(systemName: "arrow.down")
                            .font(.system(size: 10, weight: .bold))
                            .foregroundStyle(Color.accentColor)
                    } else if downloads.needsAttention {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .font(.system(size: 14, weight: .medium))
                            .foregroundStyle(.orange)
                    } else {
                        Image(systemName: downloads.hasActiveDownloads ? "arrow.down.circle.fill" : "arrow.down.circle")
                            .font(.system(size: 15, weight: .medium))
                            .foregroundStyle(downloads.hasActiveDownloads ? Color.accentColor : Color.secondary)
                    }
                }
                .frame(width: 26, height: 26)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(isInteractionBlocked)
            .help(downloads.needsAttention ? "Downloads — action required" : "Downloads")
            .accessibilityLabel(downloads.needsAttention ? "Downloads requiring attention" : "Downloads")
            .accessibilityIdentifier("browser-downloads-button")
            .popover(isPresented: $open, arrowEdge: .bottom) {
                BrowserDownloadsPopover(downloads: downloads)
            }
            .onChange(of: downloads.presentationNonce) { _, nonce in
                presentIfNeeded(nonce: nonce)
            }
            .onChange(of: isInteractionBlocked) { _, blocked in
                if blocked { open = false }
            }
            .onChange(of: downloads.hasItems) { _, hasItems in
                if !hasItems { open = false }
            }
            .onAppear {
                let nonce = downloads.presentationNonce
                guard nonce > lastPresentationNonce else { return }
                Task { @MainActor in
                    presentIfNeeded(nonce: nonce)
                }
            }
        }
    }

    private func presentIfNeeded(nonce: Int) {
        guard nonce > lastPresentationNonce else { return }
        lastPresentationNonce = nonce
        guard !isInteractionBlocked, NSApp.isActive else { return }
        if downloads.needsAttention || !open {
            open = true
        }
    }
}

@MainActor
private struct BrowserDownloadsPopover: View {
    let downloads: BrowserDownloadManager

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text("Downloads")
                    .font(.headline)
                Spacer()
                if downloads.items.contains(where: \.isTerminal) {
                    Button("Clear") { downloads.clearFinished() }
                        .buttonStyle(.plain)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .accessibilityIdentifier("browser-downloads-clear")
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)

            Divider()

            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    ForEach(downloads.multiDownloadPrompts) { prompt in
                        multiDownloadRow(prompt)
                        Divider()
                    }
                    ForEach(downloads.items) { item in
                        downloadRow(item)
                        if item.id != downloads.items.last?.id {
                            Divider()
                        }
                    }
                }
            }
            .frame(maxHeight: 340)
        }
        .frame(width: 340)
        .accessibilityIdentifier("browser-downloads-popover")
    }

    private func multiDownloadRow(_ prompt: BrowserDownloadManager.MultiDownloadPrompt) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .top, spacing: 8) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .foregroundStyle(.orange)
                    .font(.system(size: 14))
                    .padding(.top, 1)
                VStack(alignment: .leading, spacing: 2) {
                    Text("\(prompt.host) wants to download multiple files")
                        .font(.callout.weight(.medium))
                    Text("\(prompt.pendingCount) additional \(prompt.pendingCount == 1 ? "file" : "files") waiting")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            HStack(spacing: 8) {
                Spacer()
                Button("Block") { downloads.blockOriginDownloads(prompt.id) }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                Button("Allow") { downloads.allowOriginDownloads(prompt.id) }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
    }

    private func downloadRow(_ item: BrowserDownloadItem) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .center, spacing: 10) {
                rowIcon(for: item)
                VStack(alignment: .leading, spacing: 2) {
                    Text(item.filename)
                        .font(.callout.weight(.medium))
                        .lineLimit(1)
                        .truncationMode(.middle)
                    subtitle(for: item)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                }
                Spacer(minLength: 4)
                trailingControls(for: item)
            }

            switch item.state {
            case .downloading(_, let expected):
                if let fraction = item.fractionCompleted {
                    ProgressView(value: fraction)
                        .progressViewStyle(.linear)
                        .controlSize(.small)
                } else if expected == nil {
                    ProgressView()
                        .progressViewStyle(.linear)
                        .controlSize(.small)
                }
            case .awaitingConfirmation:
                HStack(spacing: 8) {
                    Spacer()
                    Button("Keep anyway") { downloads.keepDownload(item.id) }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .accessibilityIdentifier("browser-download-keep")
                    Button("Discard") { downloads.discardDownload(item.id) }
                        .buttonStyle(.borderedProminent)
                        .tint(.red)
                        .controlSize(.small)
                        .accessibilityIdentifier("browser-download-discard")
                }
            default:
                EmptyView()
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
    }

    @ViewBuilder
    private func rowIcon(for item: BrowserDownloadItem) -> some View {
        switch item.state {
        case .awaitingConfirmation:
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(.orange)
                .font(.system(size: 16))
                .frame(width: 22)
        case .failed:
            Image(systemName: "exclamationmark.circle.fill")
                .foregroundStyle(.red)
                .font(.system(size: 16))
                .frame(width: 22)
        case .completed(let url) where FileManager.default.fileExists(atPath: url.path):
            Image(nsImage: NSWorkspace.shared.icon(forFile: url.path))
                .resizable()
                .frame(width: 22, height: 22)
        default:
            Image(systemName: "doc")
                .foregroundStyle(.secondary)
                .font(.system(size: 16))
                .frame(width: 22)
        }
    }

    @ViewBuilder
    private func subtitle(for item: BrowserDownloadItem) -> some View {
        switch item.state {
        case .downloading(let received, let expected):
            let rec = ByteCountFormatter.string(fromByteCount: received, countStyle: .file)
            if let expected, expected > 0 {
                let exp = ByteCountFormatter.string(fromByteCount: expected, countStyle: .file)
                Text("\(rec) of \(exp) — \(item.sourceHost)")
            } else {
                Text("\(rec) — \(item.sourceHost)")
            }
        case .awaitingConfirmation(let reason):
            Text("\(reason.summary) From \(item.sourceHost).")
        case .completed(let url):
            let exists = FileManager.default.fileExists(atPath: url.path)
            if !exists {
                Text("File moved or deleted")
            } else if let total = item.totalBytes {
                Text("\(ByteCountFormatter.string(fromByteCount: total, countStyle: .file)) — \(item.sourceHost)")
            } else {
                Text("Saved to Downloads — \(item.sourceHost)")
            }
        case .cancelled:
            Text("Cancelled")
        case .discarded:
            Text("Discarded")
        case .failed(let message):
            Text(message)
        }
    }

    @ViewBuilder
    private func trailingControls(for item: BrowserDownloadItem) -> some View {
        switch item.state {
        case .downloading:
            Button { downloads.cancelDownload(item.id) } label: {
                Image(systemName: "xmark.circle.fill")
                    .foregroundStyle(.secondary)
            }
            .buttonStyle(.plain)
            .help("Cancel download")
            .accessibilityLabel("Cancel download \(item.filename)")
        case .completed(let url) where FileManager.default.fileExists(atPath: url.path):
            HStack(spacing: 6) {
                if !item.wasDangerousType && !BrowserDownloadPolicy.isDangerousFilename(item.filename) {
                    Button { downloads.openDownload(item.id) } label: {
                        Image(systemName: "arrow.up.right.square")
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                    .help("Open file")
                    .accessibilityLabel("Open \(item.filename)")
                }
                Button { downloads.revealInFinder(item.id) } label: {
                    Image(systemName: "magnifyingglass.circle")
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .help("Show in Finder")
                .accessibilityLabel("Show \(item.filename) in Finder")
            }
        case .cancelled, .discarded, .failed, .completed:
            Button { downloads.removeItem(item.id) } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(.tertiary)
            }
            .buttonStyle(.plain)
            .help("Remove from list")
            .accessibilityLabel("Remove \(item.filename)")
        case .awaitingConfirmation:
            EmptyView()
        }
    }
}
