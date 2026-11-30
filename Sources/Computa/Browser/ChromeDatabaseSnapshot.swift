import Darwin
import Foundation
import SQLite3

/// A private, temporary copy of one of Chrome's SQLite databases.
///
/// Chrome keeps an exclusive lock on its live databases while it runs, so reading them in place fails with
/// `SQLITE_BUSY`. Kolmogor copies the database and any rollback or WAL sidecar into a `0700` staging directory
/// using `O_NOFOLLOW` file descriptors, verifies the copy with untrusted-schema protections enabled, and
/// removes it before any credential prompt appears. The original profile is never opened for writing or modified.
struct ChromeDatabaseSnapshot: Sendable {
    static let maxHistoryDatabaseBytes = 256 * 1024 * 1024
    static let maxLoginDatabaseBytes = 64 * 1024 * 1024
    static let maxJSONBytes = 64 * 1024 * 1024
    static let stagingDirectoryName = "kolmogor-chrome-snapshots"
    static let folderPrefix = "kolmogor-chrome-snapshot-"
    private static let sidecars = ["-journal", "-wal"]
    private static let staleAgeSeconds: TimeInterval = 600

    let folder: URL
    let database: URL

    /// Returns `true` when macOS TCC or POSIX permissions blocked reading a file or folder.
    static func isPermissionError(_ error: Error) -> Bool {
        if let cocoa = error as? CocoaError, cocoa.code == .fileReadNoPermission { return true }
        if let posix = error as? POSIXError, posix.code == .EPERM || posix.code == .EACCES { return true }
        let ns = error as NSError
        if ns.domain == NSCocoaErrorDomain, ns.code == CocoaError.fileReadNoPermission.rawValue { return true }
        if ns.domain == NSPOSIXErrorDomain, ns.code == Int(EPERM) || ns.code == Int(EACCES) { return true }
        if let underlying = ns.userInfo[NSUnderlyingErrorKey] as? Error { return isPermissionError(underlying) }
        return false
    }

    private static func openError(_ code: Int32) -> CocoaError {
        switch code {
        case ENOENT: CocoaError(.fileReadNoSuchFile)
        case EPERM, EACCES: CocoaError(.fileReadNoPermission)
        default: CocoaError(.fileReadInvalidFileName)
        }
    }

    /// Reads a regular, non-symlink file owned by the current user up to `maxBytes`, avoiding TOCTOU races.
    static func readRegularFile(_ url: URL, maxBytes: Int, requireOwnership: Bool = true) throws -> Data {
        guard url.isFileURL else { throw CocoaError(.fileReadInvalidFileName) }
        let fd = open(url.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { throw openError(errno) }
        defer { Darwin.close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0,
              (info.st_mode & S_IFMT) == S_IFREG,
              (!requireOwnership || info.st_uid == geteuid()),
              info.st_size >= 0,
              info.st_size <= Int64(maxBytes) else {
            throw CocoaError(.fileReadInvalidFileName)
        }
        var data = Data()
        data.reserveCapacity(min(Int(info.st_size), 64 * 1024))
        var chunk = [UInt8](repeating: 0, count: 64 * 1024)
        while true {
            let count = Darwin.read(fd, &chunk, chunk.count)
            if count == 0 { break }
            if count < 0 {
                if errno == EINTR { continue }
                throw CocoaError(.fileReadUnknown)
            }
            if data.count + count > maxBytes { throw CocoaError(.fileReadTooLarge) }
            data.append(chunk, count: count)
        }
        return data
    }

    /// Returns the named regular, non-symlink file in a Chrome profile folder, or `nil` when absent.
    static func existing(_ name: String, in folder: URL, maxBytes: Int = maxLoginDatabaseBytes) throws -> URL? {
        let file = folder.appendingPathComponent(name)
        let fd = open(file.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        if fd < 0 {
            if errno == ENOENT { return nil }
            throw openError(errno)
        }
        defer { Darwin.close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0,
              (info.st_mode & S_IFMT) == S_IFREG,
              info.st_uid == geteuid(),
              info.st_size >= 0,
              info.st_size <= Int64(maxBytes) else {
            throw CocoaError(.fileReadInvalidFileName)
        }
        return file
    }

    /// Copies `source` and retries when the copy caught Chrome mid-write.
    static func make(of source: URL, maxBytes: Int = maxLoginDatabaseBytes, attempts: Int = 3) throws -> ChromeDatabaseSnapshot {
        let fm = FileManager.default
        let staging = try privateStagingDirectory()
        purgeStaleSnapshots(in: staging)
        for attempt in 0..<max(1, attempts) {
            let folder = staging.appendingPathComponent(Self.folderPrefix + UUID().uuidString, isDirectory: true)
            guard mkdir(folder.path, 0o700) == 0 else { throw CocoaError(.fileWriteNoPermission) }
            let snapshot = ChromeDatabaseSnapshot(folder: folder, database: folder.appendingPathComponent(source.lastPathComponent))
            do {
                try copyRegularFile(source, to: snapshot.database, maxBytes: maxBytes)
                for suffix in sidecars {
                    let sidecar = URL(fileURLWithPath: source.path + suffix)
                    try copySidecarIfPresent(sidecar, to: URL(fileURLWithPath: snapshot.database.path + suffix), maxBytes: maxBytes)
                }
            } catch {
                snapshot.remove()
                throw error
            }
            if snapshot.isIntact() { return snapshot }
            snapshot.remove()
            if attempt + 1 < attempts { Thread.sleep(forTimeInterval: 0.25) }
        }
        throw CocoaError(.fileReadCorruptFile)
    }

    /// Applies defensive SQLite pragmas before reading untrusted database files.
    static func harden(_ db: OpaquePointer?, readOnlyQueries: Bool = false) -> Bool {
        guard let db else { return false }
        guard sqlite3_exec(db, "PRAGMA trusted_schema=OFF; PRAGMA cell_size_check=ON;", nil, nil, nil) == SQLITE_OK else {
            return false
        }
        if readOnlyQueries {
            guard sqlite3_exec(db, "PRAGMA query_only=ON;", nil, nil, nil) == SQLITE_OK else { return false }
        }
        return true
    }

    /// Scrubs a mutable `Data` buffer in place with `memset_s` so the compiler cannot elide zeroization.
    static func wipe(_ data: inout Data) {
        let count = data.count
        guard count > 0 else { return }
        data.withUnsafeMutableBytes { buffer in
            guard let base = buffer.baseAddress else { return }
            _ = memset_s(base, count, 0, count)
        }
        data = Data()
    }

    func remove() {
        try? FileManager.default.removeItem(at: folder)
    }

    /// Ensures `<realpath(tmp)>/kolmogor-chrome-snapshots` exists as an owner-only `0700` real directory.
    static func privateStagingDirectory() throws -> URL {
        // macOS temporary folders live under /var, a symlink to /private/var. SQLite opens with NOFOLLOW.
        guard let resolved = realpath(FileManager.default.temporaryDirectory.path, nil) else {
            throw CocoaError(.fileNoSuchFile)
        }
        let base = URL(fileURLWithPath: String(cString: resolved), isDirectory: true)
        free(resolved)
        let dir = base.appendingPathComponent(stagingDirectoryName, isDirectory: true)
        if mkdir(dir.path, 0o700) != 0, errno != EEXIST {
            throw CocoaError(.fileWriteNoPermission)
        }
        let fd = open(dir.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { throw CocoaError(.fileWriteNoPermission) }
        defer { Darwin.close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0,
              (info.st_mode & S_IFMT) == S_IFDIR,
              info.st_uid == geteuid(),
              (info.st_mode & 0o7777) == 0o700 else {
            throw CocoaError(.fileWriteNoPermission)
        }
        return dir
    }

    private static func purgeStaleSnapshots(in staging: URL) {
        let fm = FileManager.default
        guard let entries = try? fm.contentsOfDirectory(at: staging, includingPropertiesForKeys: [.contentModificationDateKey],
                                                        options: [.skipsHiddenFiles]) else { return }
        let cutoff = Date().addingTimeInterval(-staleAgeSeconds)
        for entry in entries where entry.lastPathComponent.hasPrefix(folderPrefix) {
            if let modified = (try? entry.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate,
               modified < cutoff {
                try? fm.removeItem(at: entry)
            }
        }
    }

    private static func copySidecarIfPresent(_ source: URL, to destination: URL, maxBytes: Int) throws {
        do {
            try copyRegularFile(source, to: destination, maxBytes: maxBytes)
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
            return
        }
    }

    private static func copyRegularFile(_ source: URL, to destination: URL, maxBytes: Int) throws {
        let srcFD = open(source.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard srcFD >= 0 else { throw openError(errno) }
        defer { Darwin.close(srcFD) }
        var info = stat()
        guard fstat(srcFD, &info) == 0,
              (info.st_mode & S_IFMT) == S_IFREG,
              info.st_uid == geteuid(),
              info.st_size >= 0,
              info.st_size <= Int64(maxBytes) else {
            throw CocoaError(.fileReadInvalidFileName)
        }
        let dstFD = open(destination.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard dstFD >= 0 else { throw CocoaError(.fileWriteNoPermission) }
        defer { Darwin.close(dstFD) }
        var buffer = [UInt8](repeating: 0, count: 64 * 1024)
        var total = 0
        while true {
            let readCount = Darwin.read(srcFD, &buffer, buffer.count)
            if readCount == 0 { break }
            if readCount < 0 {
                if errno == EINTR { continue }
                throw CocoaError(.fileReadUnknown)
            }
            total += readCount
            if total > maxBytes { throw CocoaError(.fileReadTooLarge) }
            var written = 0
            while written < readCount {
                let wrote = buffer.withUnsafeBytes { ptr in
                    Darwin.write(dstFD, ptr.baseAddress!.advanced(by: written), readCount - written)
                }
                if wrote < 0 {
                    if errno == EINTR { continue }
                    throw CocoaError(.fileWriteUnknown)
                }
                written += wrote
            }
        }
    }

    /// The copy is private, so it is opened read-write. That lets SQLite roll back a hot journal copied mid-transaction.
    private func isIntact() -> Bool {
        var db: OpaquePointer?
        defer { sqlite3_close_v2(db) }
        guard sqlite3_open_v2(database.path, &db, SQLITE_OPEN_READWRITE | SQLITE_OPEN_NOFOLLOW, nil) == SQLITE_OK else { return false }
        guard Self.harden(db) else { return false }
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, "PRAGMA quick_check", -1, &statement, nil) == SQLITE_OK else { return false }
        defer { sqlite3_finalize(statement) }
        guard sqlite3_step(statement) == SQLITE_ROW, let text = sqlite3_column_text(statement, 0) else { return false }
        return String(cString: text) == "ok"
    }
}
