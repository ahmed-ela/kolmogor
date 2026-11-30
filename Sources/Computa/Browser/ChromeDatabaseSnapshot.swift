import Foundation
import SQLite3

/// A private, temporary copy of one of Chrome's SQLite databases.
///
/// Chrome keeps an exclusive lock on its live databases while it runs, so reading them in place fails with
/// `SQLITE_BUSY`. Kolmogor copies the database and any rollback or WAL sidecar into a folder only the current user
/// can read, verifies the copy, and removes it after the import. The original profile is never opened or modified.
struct ChromeDatabaseSnapshot: Sendable {
    static let maxBytes = 1024 * 1024 * 1024
    static let folderPrefix = "kolmogor-chrome-snapshot-"
    private static let sidecars = ["-journal", "-wal"]

    let folder: URL
    let database: URL

    /// Returns the named regular file in a Chrome profile folder, or `nil` when it is absent.
    static func existing(_ name: String, in folder: URL, maxBytes: Int = maxBytes) throws -> URL? {
        let file = folder.appendingPathComponent(name)
        guard FileManager.default.fileExists(atPath: file.path) else { return nil }
        let values = try file.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey])
        guard values.isRegularFile == true, values.isSymbolicLink != true, (values.fileSize ?? Int.max) <= maxBytes else {
            throw CocoaError(.fileReadInvalidFileName)
        }
        return file
    }

    /// Copies `source` and retries when the copy caught Chrome mid-write.
    static func make(of source: URL, attempts: Int = 3) throws -> ChromeDatabaseSnapshot {
        let fm = FileManager.default
        // macOS temporary folders live under /var, a symlink to /private/var. SQLite opens with NOFOLLOW.
        guard let resolved = realpath(fm.temporaryDirectory.path, nil) else { throw CocoaError(.fileNoSuchFile) }
        let base = URL(fileURLWithPath: String(cString: resolved), isDirectory: true)
        free(resolved)
        for attempt in 0..<max(1, attempts) {
            let folder = base.appendingPathComponent(ChromeDatabaseSnapshot.folderPrefix + UUID().uuidString, isDirectory: true)
            try fm.createDirectory(at: folder, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
            let snapshot = ChromeDatabaseSnapshot(folder: folder, database: folder.appendingPathComponent(source.lastPathComponent))
            do {
                try copy(source, to: snapshot.database)
                for suffix in sidecars {
                    let sidecar = URL(fileURLWithPath: source.path + suffix)
                    guard fm.fileExists(atPath: sidecar.path) else { continue }
                    try copy(sidecar, to: URL(fileURLWithPath: snapshot.database.path + suffix))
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

    func remove() {
        try? FileManager.default.removeItem(at: folder)
    }

    private static func copy(_ source: URL, to destination: URL) throws {
        let values = try source.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey])
        guard values.isRegularFile == true, values.isSymbolicLink != true, (values.fileSize ?? Int.max) <= maxBytes else {
            throw CocoaError(.fileReadInvalidFileName)
        }
        try FileManager.default.copyItem(at: source, to: destination)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: destination.path)
    }

    /// The copy is private, so it is opened read-write. That lets SQLite roll back a hot journal copied mid-transaction.
    private func isIntact() -> Bool {
        var db: OpaquePointer?
        defer { sqlite3_close_v2(db) }
        guard sqlite3_open_v2(database.path, &db, SQLITE_OPEN_READWRITE | SQLITE_OPEN_NOFOLLOW, nil) == SQLITE_OK else { return false }
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, "PRAGMA quick_check", -1, &statement, nil) == SQLITE_OK else { return false }
        defer { sqlite3_finalize(statement) }
        guard sqlite3_step(statement) == SQLITE_ROW, let text = sqlite3_column_text(statement, 0) else { return false }
        return String(cString: text) == "ok"
    }
}
