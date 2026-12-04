import Darwin
import Foundation

/// Only called for IDs in Kolmogor's pre-isolation ownership index. Publish a
/// complete, independent rollout under the original ID so workspace bindings,
/// queue keys and provider-switch records survive the upgrade.
enum InstalledCLIHistoryMigration {
    private static var manager: FileManager { .default }

    /// Single-pass index of legacy desktop rollouts so batch migration scans
    /// `sessions` and `archived_sessions` once instead of once per thread.
    struct RolloutIndex: Sendable {
        fileprivate let files: [String: URL]

        init(desktop: URL) throws {
            var found: [String: URL] = [:]
            for subdir in ["sessions", "archived_sessions"] {
                try Self.scan(under: desktop.appendingPathComponent(subdir, isDirectory: true), into: &found)
            }
            files = found
        }

        private static func scan(under root: URL, into found: inout [String: URL]) throws {
            let manager = FileManager.default
            guard manager.fileExists(atPath: root.path) else { return }
            let canonicalRoot = root.resolvingSymlinksInPath().path + "/"
            var failure: Error?
            let enumerator = manager.enumerator(at: root, includingPropertiesForKeys: [.isRegularFileKey],
                                                options: [.skipsHiddenFiles]) { _, error in
                failure = error
                return false
            }
            guard let enumerator else { throw CocoaError(.fileReadUnknown) }
            for case let file as URL in enumerator {
                let plain = InstalledCLIHistoryMigration.logicalPath(file)
                let name = plain.lastPathComponent
                guard name.hasPrefix("rollout-"), name.lowercased().hasSuffix(".jsonl") else { continue }
                let stem = name.dropLast(".jsonl".count)
                guard stem.count > 37 else { continue }
                let idStart = stem.index(stem.endIndex, offsetBy: -36)
                guard stem[stem.index(before: idStart)] == "-" else { continue }
                let id = String(stem[idStart...]).lowercased()
                guard UUID(uuidString: id) != nil else { continue }
                if let existing = found[id], existing.pathExtension != "zst" { continue }
                let source = manager.fileExists(atPath: plain.path) ? plain : file
                let canonical = source.resolvingSymlinksInPath()
                guard canonical.path.hasPrefix(canonicalRoot),
                      (try? source.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true else { continue }
                found[id] = canonical
            }
            if let failure { throw failure }
        }
    }

    static func copyIfNeeded(id: String, from desktop: URL, to profile: URL, sourceIndex: RolloutIndex? = nil) throws -> URL {
        guard UUID(uuidString: id) != nil,
              desktop.resolvingSymlinksInPath() != profile.resolvingSymlinksInPath() else {
            throw CocoaError(.fileReadInvalidFileName)
        }
        let privateSessions = profile.appendingPathComponent("sessions", isDirectory: true)
        // A crash may leave a committed copy before the ownership marker changes.
        if let existing = try rollout(id: id, under: privateSessions) { return logicalPath(existing) }
        let source: URL?
        if let sourceIndex {
            source = sourceIndex.files[id.lowercased()]
        } else {
            source = try rollout(id: id, under: desktop.appendingPathComponent("sessions"))
                ?? rollout(id: id, under: desktop.appendingPathComponent("archived_sessions"))
        }
        guard let source else { throw CocoaError(.fileNoSuchFile) }

        let lock = desktop.appendingPathComponent("thread-writer-locks/\(id.lowercased()).lock")
        let initialLease = try readLease(lock)
        defer { if let fd = initialLease.fd { close(fd) } }
        let compressed = source.pathExtension == "zst"
        if initialLease.busy, try compressed || !endsWithCompletedTurn(source) { throw busy() }
        let before = try stamp(source)
        let date = source.lastPathComponent.dropFirst("rollout-".count).prefix(10).split(separator: "-")
        guard date.map(\.count) == [4, 2, 2], date.allSatisfy({ $0.allSatisfy(\.isNumber) }) else {
            throw CocoaError(.fileReadCorruptFile)
        }
        let directory = privateSessions.appendingPathComponent(date.joined(separator: "/"), isDirectory: true)
        try manager.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let destination = directory.appendingPathComponent(source.lastPathComponent)
        let staging = directory.appendingPathComponent(".migrating-" + UUID().uuidString)
        defer { try? manager.removeItem(at: staging) }
        try manager.copyItem(at: source, to: staging)
        try manager.setAttributes([.posixPermissions: 0o600], ofItemAtPath: staging.path)
        // Native resume expands a compressed rollout in the private directory
        // and validates its identity before the ownership marker is committed.
        if !compressed { try validateHeader(staging, id: id) }
        // Older CLIs may have no persistent lock file. Detect an intervening
        // writer or replacement and never publish a partially updated transcript.
        let finalLease = try readLease(lock)
        defer { if let fd = finalLease.fd { close(fd) } }
        // Desktop may retain its writer just to display an idle chat. A stable
        // clone ending at a completed turn is a safe snapshot in that case.
        if initialLease.busy || finalLease.busy, try compressed || !endsWithCompletedTurn(staging) { throw busy() }
        guard try stamp(source) == before, try stamp(staging).size == before.size else { throw busy() }
        if renamex_np(staging.path, destination.path, UInt32(RENAME_EXCL)) != 0, errno != EEXIST {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        return logicalPath(destination)
    }

    private static func logicalPath(_ file: URL) -> URL {
        file.pathExtension == "zst" ? file.deletingPathExtension() : file
    }

    private static func rollout(id: String, under root: URL) throws -> URL? {
        guard manager.fileExists(atPath: root.path) else { return nil }
        var failure: Error?
        let files = manager.enumerator(at: root, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]) { _, error in
            failure = error
            return false
        }
        let suffix = "-" + id.lowercased() + ".jsonl"
        guard let files else { throw CocoaError(.fileReadUnknown) }
        for case let file as URL in files {
            let plain = logicalPath(file)
            guard plain.lastPathComponent.lowercased().hasSuffix(suffix), plain.lastPathComponent.hasPrefix("rollout-") else { continue }
            let source = manager.fileExists(atPath: plain.path) ? plain : file
            let canonical = source.resolvingSymlinksInPath()
            guard canonical.path.hasPrefix(root.resolvingSymlinksInPath().path + "/"),
                  try source.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true else {
                throw CocoaError(.fileReadCorruptFile)
            }
            return canonical
        }
        if let failure { throw failure }
        return nil
    }

    private struct Stamp: Equatable {
        let inode: UInt64
        let size: Int64
        let seconds: Int
        let nanos: Int
    }

    private static func stamp(_ file: URL) throws -> Stamp {
        var info = stat()
        guard lstat(file.path, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG else { throw CocoaError(.fileReadUnknown) }
        return Stamp(inode: info.st_ino, size: info.st_size, seconds: info.st_mtimespec.tv_sec, nanos: info.st_mtimespec.tv_nsec)
    }

    private static func busy() -> Error {
        AgentCLIError.unavailable("This Codex conversation is still changing. Let its turn finish, then retry in Kolmogor.")
    }

    /// thread/read exposes individual commands but can omit their still-running
    /// enclosing tool call. Cross-check *this turn* in the private rollout before
    /// a continuation, never treating a truncated suffix as complete evidence.
    static func confirmedCallReturns(profile: URL, thread: String, turn: String) -> Bool {
        guard let id = UUID(uuidString: thread) else { return false }
        do {
            let lease = try readLease(profile.appendingPathComponent("thread-writer-locks/\(id.uuidString.lowercased()).lock"))
            defer { if let fd = lease.fd { close(fd) } }
            guard !lease.busy, let file = try rollout(id: thread, under: profile.appendingPathComponent("sessions")),
                  file.pathExtension == "jsonl" else { return false }
            let before = try stamp(file)
            let handle = try FileHandle(forReadingFrom: file)
            defer { try? handle.close() }
            let end = try handle.seekToEnd(), length = Int(min(end, 16 * 1024 * 1024))
            try handle.seek(toOffset: end - UInt64(length))
            guard let data = try handle.read(upToCount: length), data.count == length, data.last == 10 else { return false }
            var lines = data.split(separator: 10)[...]
            if UInt64(length) < end { lines = lines.dropFirst() }
            struct Record: Decodable {
                struct Payload: Decodable { let type, turn_id, call_id, role, phase: String? }
                let type: String
                let payload: Payload
            }
            var returns = Set<String>()
            let decoder = JSONDecoder()
            for line in lines.reversed() {
                let record = try decoder.decode(Record.self, from: line)
                let p = record.payload
                if record.type == "event_msg" {
                    if p.type == "task_complete" || p.type == "turn_complete" { return false }
                    if p.type == "task_started" || p.type == "turn_started" {
                        return p.turn_id == turn && returns.isEmpty && before == (try? stamp(file))
                    }
                } else if record.type == "response_item", let kind = p.type {
                    if kind == "message", p.role == "assistant", p.phase != "commentary" { return false }
                    if ["function_call", "custom_tool_call", "function_call_output", "custom_tool_call_output"].contains(kind) {
                        guard let key = p.call_id, !key.isEmpty else { return false }
                        let identity = kind.replacingOccurrences(of: "_output", with: "") + ":" + key
                        if kind.hasSuffix("_output") {
                            guard returns.insert(identity).inserted else { return false }
                        } else if returns.remove(identity) == nil { return false }
                    } else if kind.contains("call") { return false }
                }
            }
        } catch { return false }
        return false
    }

    /// Presentation only. An abandoned rollout is not authority to replay it.
    static func hasIdleWriterLock(profile: URL, thread: String) -> Bool {
        guard let id = UUID(uuidString: thread),
              let lease = try? readLease(profile.appendingPathComponent("thread-writer-locks/\(id.uuidString.lowercased()).lock")),
              let fd = lease.fd else { return false }
        close(fd)
        return !lease.busy
    }

    private static func readLease(_ url: URL) throws -> (fd: Int32?, busy: Bool) {
        let fd = open(url.path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW)
        if fd < 0, errno == ENOENT { return (nil, false) }
        guard fd >= 0 else { throw CocoaError(.fileReadUnknown) }
        if flock(fd, LOCK_SH | LOCK_NB) == 0 { return (fd, false) }
        let code = errno
        close(fd)
        guard code == EWOULDBLOCK else { throw POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO) }
        return (nil, true)
    }

    private static func endsWithCompletedTurn(_ file: URL) throws -> Bool {
        struct Event: Decodable {
            struct Payload: Decodable { let type: String }
            let type: String
            let payload: Payload
        }
        let handle = try FileHandle(forReadingFrom: file)
        defer { try? handle.close() }
        var offset = try handle.seekToEnd()
        var chunks: [Data] = []
        while offset > 0 {
            let count = min(64 * 1024, offset)
            offset -= count
            try handle.seek(toOffset: offset)
            guard var chunk = try handle.read(upToCount: Int(count)), chunk.count == count else { return false }
            if chunks.isEmpty {
                guard chunk.last == 10 else { return false }
                chunk.removeLast()
            }
            if let boundary = chunk.lastIndex(of: 10) {
                var line = Data(chunk.suffix(from: boundary + 1))
                for suffix in chunks.reversed() { line.append(suffix) }
                let event = try? JSONDecoder().decode(Event.self, from: line)
                return event?.type == "event_msg" && event?.payload.type == "task_complete"
            }
            chunks.append(chunk)
        }
        return false
    }

    private static func validateHeader(_ file: URL, id: String) throws {
        struct Header: Decodable {
            struct Payload: Decodable { let id: UUID }
            let type: String
            let payload: Payload
        }
        let handle = try FileHandle(forReadingFrom: file)
        defer { try? handle.close() }
        var line = Data()
        while let chunk = try handle.read(upToCount: 64 * 1024), !chunk.isEmpty {
            if let newline = chunk.firstIndex(of: 10) {
                line.append(chunk[..<newline])
                let header = try JSONDecoder().decode(Header.self, from: line)
                guard header.type == "session_meta", header.payload.id == UUID(uuidString: id) else {
                    throw CocoaError(.fileReadCorruptFile)
                }
                return
            }
            line.append(chunk)
        }
        throw CocoaError(.fileReadCorruptFile)
    }
}
