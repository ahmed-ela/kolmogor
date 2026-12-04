import Darwin
import Foundation

/// Only quota data is passed to the composer; the RPC's account, plan, and credit details stay out of the web bridge.
enum CodexCLIUsage {
    struct Window: Codable, Equatable, Sendable {
        let usedPercent: Int
        let windowDurationMins: Int?
        let resetsAt: Int?
    }

    struct Bucket: Codable, Equatable, Sendable {
        let id: String
        let label: String?
        let primary: Window?
        let secondary: Window?
    }

    struct Report: Sendable {
        var revision: UInt64 = 0
        var buckets: [Bucket]?
    }

    private struct WireBucket: Decodable {
        let limitId: String?
        let limitName: String?
        let primary: Window?
        let secondary: Window?

        func bucket(key: String? = nil, includeEmpty: Bool = false) -> Bucket? {
            guard includeEmpty || primary != nil || secondary != nil else { return nil }
            let id = key ?? limitId
            return Bucket(id: id.flatMap { $0.isEmpty ? nil : $0 } ?? "codex",
                          label: limitName, primary: primary, secondary: secondary)
        }
    }

    static func read(_ data: Data) throws -> [Bucket] {
        return try readResultPayload(data, wrapped: true)
    }

    /// AgentCLIConnection unwraps the JSON-RPC result before returning it.
    static func readResultPayload(_ data: Data, wrapped: Bool = false) throws -> [Bucket] {
        struct Result: Decodable {
            let rateLimits: WireBucket?
            let rateLimitsByLimitId: [String: WireBucket]?
        }
        struct Reply: Decodable { let result: Result }
        let result = try wrapped ? JSONDecoder().decode(Reply.self, from: data).result : JSONDecoder().decode(Result.self, from: data)
        let buckets = result.rateLimitsByLimitId?.compactMap { key, value in value.bucket(key: key) } ?? []
        if !buckets.isEmpty { return buckets }
        return result.rateLimits?.bucket().map { [$0] } ?? []
    }

    static func notification(_ params: [String: Any]) -> Bucket? {
        struct Params: Decodable { let rateLimits: WireBucket }
        guard let fields = params["rateLimits"] as? [String: Any], fields["primary"] != nil || fields["secondary"] != nil,
              let data = try? JSONSerialization.data(withJSONObject: params),
              let message = try? JSONDecoder().decode(Params.self, from: data) else { return nil }
        // A snapshot with cleared windows supersedes an older read for this bucket.
        return message.rateLimits.bucket(includeEmpty: true)
    }

    /// Reads replace the account snapshot; notifications replace only their own bucket.
    /// A notification delivered during a read wins over the response for that bucket.
    struct Session {
        private(set) var report = Report()
        private(set) var readID: UUID?
        private var updatesDuringRead: [String: Bucket] = [:]

        mutating func beginRead() -> UUID {
            let id = UUID()
            readID = id
            updatesDuringRead.removeAll()
            return id
        }

        mutating func completeRead(_ id: UUID, buckets: [Bucket]?) -> Report {
            guard id == readID else { return report }
            var snapshot: [String: Bucket] = [:]
            for bucket in buckets ?? [] { snapshot[bucket.id] = bucket }
            snapshot.merge(updatesDuringRead) { _, newer in newer }
            readID = nil
            updatesDuringRead.removeAll()
            return publish(snapshot.isEmpty && buckets == nil ? nil : Array(snapshot.values))
        }

        mutating func apply(_ bucket: Bucket) -> Report {
            if readID != nil { updatesDuringRead[bucket.id] = bucket }
            return publish((report.buckets ?? []).filter { $0.id != bucket.id } + [bucket])
        }

        mutating func invalidate() -> Report {
            readID = nil
            updatesDuringRead.removeAll()
            return publish(nil)
        }

        private mutating func publish(_ buckets: [Bucket]?) -> Report {
            let visible = buckets?.filter { $0.primary != nil || $0.secondary != nil }
            report = Report(revision: report.revision + 1, buckets: visible?.sorted {
                if ($0.id == "codex") != ($1.id == "codex") { return $0.id == "codex" }
                return $0.id < $1.id
            })
            return report
        }
    }
}

enum InstalledCodexCLI {
    static let route = "cli/codex"
    static let prefix = route + "/model/"

    enum Failure: LocalizedError {
        case missing, incompatible, signedOut, invalidCatalog, unavailable, differentRuntime, busy
        var errorDescription: String? {
            switch self {
            case .missing: "Codex CLI is missing. Install it to connect your account."
            case .incompatible: "No installed Codex CLI could provide Kolmogor’s app-server interface. Update Codex CLI and check available models."
            case .signedOut: "Codex CLI is installed. Sign in to load your account’s models."
            case .invalidCatalog: "Codex CLI returned an unreadable model catalog. Update the CLI and check again."
            case .unavailable: "This model is unavailable in the current Codex CLI account. Check available models and select one."
            case .busy: "A message is already being submitted for this chat."
            case .differentRuntime: "Start a new chat to switch between Codex CLI and another provider."
            }
        }
    }

    static let arguments = [
        "app-server", "--listen", "stdio://", "-c", "model_provider=\"openai\"",
        "-c", "project_root_markers=[]", "-c", "allow_login_shell=false",
        "-c", "mcp_servers={}", "-c", "features.hooks=false",
        "-c", "features.plugins=false", "-c", "features.apps=false",
    ]

    static var userProfile: URL {
        if let path = ProcessInfo.processInfo.environment["CODEX_HOME"], path.hasPrefix("/") {
            return URL(fileURLWithPath: path, isDirectory: true)
        }
        return FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".codex", isDirectory: true)
    }

    static func privateProfile(appHome: String) -> URL {
        URL(fileURLWithPath: appHome, isDirectory: true)
            .appendingPathComponent("InstalledCLI/Profile", isDirectory: true)
    }

    static let detachedAuthMarkerName = ".kolmogor-detached-auth"

    /// Reuse the user's file-based Codex CLI credentials without sharing
    /// sessions, SQLite history, or thread writer locks. Symlinking both
    /// `auth.json` and its lock files keeps OAuth refresh-token rotation
    /// synchronized with standalone `codex` and Codex desktop while keeping
    /// all Kolmogor chat history isolated in `privateProfile`.
    static func linkUserAuthIfNeeded(from userProfile: URL, to privateProfile: URL) {
        let manager = FileManager.default
        let sourceRoot = userProfile.resolvingSymlinksInPath()
        let destRoot = privateProfile.resolvingSymlinksInPath()
        guard sourceRoot != destRoot else { return }
        var markerStat = stat()
        if lstat(privateProfile.appendingPathComponent(detachedAuthMarkerName).path, &markerStat) == 0 {
            return
        }
        let sourceAuth = sourceRoot.appendingPathComponent("auth.json")
        guard isValidAuthFile(sourceAuth) else { return }
        do {
            try manager.createDirectory(at: privateProfile, withIntermediateDirectories: true,
                                        attributes: [.posixPermissions: 0o700])
        } catch { return }
        let destAuth = privateProfile.appendingPathComponent("auth.json")
        var destStat = stat()
        if lstat(destAuth.path, &destStat) == 0 {
            // Preserve an existing regular file (explicit private login or test fixture).
            // Only ensure lock symlinks exist when `auth.json` already points to `sourceAuth`.
            guard (destStat.st_mode & S_IFMT) == S_IFLNK,
                  let target = try? manager.destinationOfSymbolicLink(atPath: destAuth.path),
                  URL(fileURLWithPath: target, relativeTo: privateProfile).standardizedFileURL.path == sourceAuth.path
            else { return }
            linkAuthLocks(from: sourceRoot, to: privateProfile)
            return
        }
        guard errno == ENOENT else { return }
        linkAuthLocks(from: sourceRoot, to: privateProfile)
        _ = symlink(sourceAuth.path, destAuth.path)
    }

    /// Detach Kolmogor's private Codex profile from `~/.codex/auth.json` so signing
    /// out or switching accounts never removes the user's standalone CLI credentials
    /// and never silently re-links the previous account on the next launch.
    static func detachUserAuth(in privateProfile: URL) throws {
        let manager = FileManager.default
        try manager.createDirectory(at: privateProfile, withIntermediateDirectories: true,
                                    attributes: [.posixPermissions: 0o700])
        let marker = privateProfile.appendingPathComponent(detachedAuthMarkerName)
        var markerStat = stat()
        if lstat(marker.path, &markerStat) == 0 {
            if (markerStat.st_mode & S_IFMT) != S_IFREG {
                guard unlink(marker.path) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
                try Data("detached-v1\n".utf8).write(to: marker, options: .atomic)
                try manager.setAttributes([.posixPermissions: 0o600], ofItemAtPath: marker.path)
            }
        } else {
            try Data("detached-v1\n".utf8).write(to: marker, options: .atomic)
            try manager.setAttributes([.posixPermissions: 0o600], ofItemAtPath: marker.path)
        }
        for name in ["auth.json", "auth.lock", "auth.json.lock"] {
            let file = privateProfile.appendingPathComponent(name)
            var fileStat = stat()
            if lstat(file.path, &fileStat) == 0, (fileStat.st_mode & S_IFMT) == S_IFLNK {
                guard unlink(file.path) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
            }
        }
    }

    /// Sign out Kolmogor's private Codex CLI profile non-interactively without
    /// disturbing standalone `~/.codex` credentials.
    static func signOut(
        profile: URL,
        executable: URL,
        home: URL = FileManager.default.homeDirectoryForCurrentUser,
        timeout: Duration = .seconds(15)
    ) async throws {
        try detachUserAuth(in: profile)
        var environment = AgentRuntimeIsolation.environment(
            inheriting: ProcessInfo.processInfo.environment,
            userHomePath: home.path,
            codexHomePath: profile.path
        )
        environment["HOME"] = home.path
        environment["CODEX_HOME"] = profile.path
        environment["PATH"] = ProviderCLI.directories(home: home).joined(separator: ":")
        let pid = try OwnedChildProcess.spawn(
            executableURL: executable,
            arguments: ["logout"],
            environment: environment
        )
        let deadline = ContinuousClock.now.advanced(by: timeout)
        var status: Int32 = 0
        var reaped = false
        func reapAndTerminate() {
            guard !reaped else { return }
            _ = kill(-pid, SIGTERM)
            let stopDeadline = ContinuousClock.now.advanced(by: .milliseconds(500))
            while ContinuousClock.now < stopDeadline {
                let waited = waitpid(pid, &status, WNOHANG)
                if waited == pid || (waited == -1 && errno == ECHILD) { reaped = true; return }
                usleep(20_000)
            }
            _ = kill(-pid, SIGKILL)
            let killDeadline = ContinuousClock.now.advanced(by: .milliseconds(500))
            while ContinuousClock.now < killDeadline {
                let waited = waitpid(pid, &status, WNOHANG)
                if waited == pid || (waited == -1 && errno == ECHILD) { reaped = true; return }
                usleep(20_000)
            }
        }
        defer { reapAndTerminate() }
        while ContinuousClock.now < deadline {
            try Task.checkCancellation()
            let waited = waitpid(pid, &status, WNOHANG)
            if waited == pid {
                reaped = true
                let exitedNormally = (status & 0x7f) == 0
                let exitCode = (status >> 8) & 0xff
                guard exitedNormally, exitCode == 0 else { throw ProviderCLISetup.Failure.command }
                return
            }
            if waited == -1 {
                if errno == EINTR { continue }
                reaped = true
                throw ProviderCLISetup.Failure.command
            }
            try await Task.sleep(for: .milliseconds(25))
        }
        throw ProviderCLISetup.Failure.timedOut
    }

    enum LoginFallback: Error {
        case unsupportedRPC
    }

    private struct LoginCompletion: Sendable {
        let loginId: String?
        let success: Bool
        let error: String?
    }

    /// Sign in to Kolmogor's private Codex CLI profile via `codex app-server`'s
    /// native OAuth RPC (`account/login/start`), opening the authorization URL
    /// inside Kolmogor's built-in browser without spawning Terminal.
    static func signInWithAppServer(
        profile: URL,
        executable: URL,
        home: URL = FileManager.default.homeDirectoryForCurrentUser,
        timeout: Duration = .seconds(900),
        openURL: @escaping @MainActor (URL) throws -> Void
    ) async throws {
        try FileManager.default.createDirectory(at: profile, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        var environment = AgentRuntimeIsolation.environment(
            inheriting: ProcessInfo.processInfo.environment,
            userHomePath: home.path,
            codexHomePath: profile.path
        )
        environment["HOME"] = home.path
        environment["CODEX_HOME"] = profile.path
        environment["PATH"] = ProviderCLI.directories(home: home).joined(separator: ":")
        let (notifications, notify) = AsyncStream<LoginCompletion>.makeStream()
        let connection = try AgentCLIConnection(
            executable: executable,
            arguments: arguments,
            directory: home,
            environment: environment,
            codexProtocol: true,
            reportInvalidRequests: true,
            onClose: { notify.finish() }
        ) { data in
            guard let msg = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  msg["method"] as? String == "account/login/completed",
                  let params = msg["params"] as? [String: Any],
                  let success = params["success"] as? Bool else { return }
            notify.yield(LoginCompletion(
                loginId: params["loginId"] as? String,
                success: success,
                error: params["error"] as? String
            ))
        }
        var activeLoginID: String?
        func cancelAndClose() async {
            if let loginID = activeLoginID,
               let params = try? JSONSerialization.data(withJSONObject: ["loginId": loginID]) {
                // Run cancel outside caller cancellation so the CLI stops its loopback listener cleanly.
                let cancelTask = Task {
                    _ = try? await connection.request("account/login/cancel", params: params, timeout: .seconds(2))
                }
                await cancelTask.value
            }
            _ = await connection.close()
        }
        do {
            _ = try await connection.request(
                "initialize",
                params: Data(#"{"clientInfo":{"name":"kolmogor_cli_login","version":"1"},"capabilities":{"experimentalApi":true}}"#.utf8),
                timeout: .seconds(10)
            )
            try await connection.send(Data(#"{"method":"initialized"}"#.utf8))
            let replyData: Data
            do {
                replyData = try await connection.request(
                    "account/login/start",
                    params: Data(#"{"type":"chatgpt"}"#.utf8),
                    timeout: .seconds(15)
                )
            } catch let error as AgentCLIInvalidRequest where error.code == -32601 {
                throw LoginFallback.unsupportedRPC
            }
            struct StartReply: Decodable {
                let type: String
                let loginId: String?
                let authUrl: String?
            }
            let reply = try JSONDecoder().decode(StartReply.self, from: replyData)
            guard reply.type == "chatgpt", let loginID = reply.loginId, !loginID.isEmpty,
                  let rawURL = reply.authUrl, let authURL = URL(string: rawURL),
                  authURL.scheme?.lowercased() == "https" else {
                throw ProviderCLISetup.Failure.command
            }
            try EmbeddedBrowserURLPolicy.validate(authURL)
            activeLoginID = loginID
            try await openURL(authURL)

            enum WaitOutcome: Sendable { case completed(LoginCompletion), closed, timedOut }
            let outcome: WaitOutcome = try await withThrowingTaskGroup(of: WaitOutcome.self) { group in
                group.addTask {
                    for await event in notifications {
                        if event.loginId == nil || event.loginId == loginID {
                            return .completed(event)
                        }
                    }
                    try Task.checkCancellation()
                    return .closed
                }
                group.addTask {
                    try await Task.sleep(for: timeout)
                    return .timedOut
                }
                guard let first = try await group.next() else {
                    group.cancelAll()
                    try Task.checkCancellation()
                    return .closed
                }
                group.cancelAll()
                return first
            }
            try Task.checkCancellation()
            switch outcome {
            case .completed(let event):
                activeLoginID = nil
                _ = await connection.close()
                if event.success { return }
                let detail = event.error?.trimmingCharacters(in: .whitespacesAndNewlines)
                if let detail, !detail.isEmpty {
                    throw ProviderCLISetup.Failure.message(String(detail.prefix(240)))
                }
                throw ProviderCLISetup.Failure.command
            case .timedOut:
                await cancelAndClose()
                throw ProviderCLISetup.Failure.timedOut
            case .closed:
                activeLoginID = nil
                _ = await connection.close()
                throw ProviderCLISetup.Failure.command
            }
        } catch {
            await cancelAndClose()
            throw error
        }
    }

    private static func isValidAuthFile(_ file: URL) -> Bool {
        var st = stat()
        guard stat(file.path, &st) == 0,
              (st.st_mode & S_IFMT) == S_IFREG,
              st.st_size > 0, st.st_size <= 1_048_576,
              let data = try? Data(contentsOf: file),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else { return false }
        if object["tokens"] is [String: Any] { return true }
        if let key = object["OPENAI_API_KEY"] as? String, !key.isEmpty { return true }
        if let mode = object["auth_mode"] as? String, !mode.isEmpty { return true }
        return false
    }

    private static func linkAuthLocks(from sourceRoot: URL, to privateProfile: URL) {
        for name in ["auth.lock", "auth.json.lock"] {
            let source = sourceRoot.appendingPathComponent(name)
            let dest = privateProfile.appendingPathComponent(name)
            var destStat = stat()
            if lstat(dest.path, &destStat) == 0 {
                // Replace a 0-byte local lock file created while signed out so
                // concurrent token refreshes serialize on the shared lock inode.
                guard (destStat.st_mode & S_IFMT) == S_IFREG, destStat.st_size == 0 else { continue }
                guard unlink(dest.path) == 0 else { continue }
            } else if errno != ENOENT {
                continue
            }
            _ = symlink(source.path, dest.path)
        }
    }

    static var candidateURLs: [URL] {
        let home = FileManager.default.homeDirectoryForCurrentUser
        return [home.appendingPathComponent(".local/bin/codex").path,
                home.appendingPathComponent(".local/share/kolmogor/bin/codex").path,
                "/opt/homebrew/bin/codex", "/usr/local/bin/codex",
                "/Applications/ChatGPT.app/Contents/Resources/codex-cli/CodexCLI.app/Contents/MacOS/codex",
                "/Applications/Codex.app/Contents/Resources/codex"].map { URL(fileURLWithPath: $0) }
    }

    static func slug(_ id: String) -> String? {
        guard id.hasPrefix(prefix) else { return nil }
        let slug = String(id.dropFirst(prefix.count))
        guard !slug.isEmpty, slug.utf8.count <= 256, slug.utf8.allSatisfy({ (33...126).contains($0) }) else { return nil }
        return slug
    }

    struct Page: Decodable {
        struct Model: Decodable {
            let model: String
            let displayName: String
            let description: String?
            let hidden: Bool
            struct Effort: Decodable { let reasoningEffort: String }
            var supportedReasoningEfforts: [Effort]?
            var defaultReasoningEffort: String?
        }
        let data: [Model]
        let nextCursor: String?
    }

    static func models(isolation: isolated (any Actor)? = #isolation, page: (String?) async throws -> Page) async throws -> [LocalModelOption] {
        var cursor: String?
        var cursors = Set<String>()
        var seen = Set<String>()
        var options: [LocalModelOption] = []
        repeat {
            let result = try await page(cursor)
            for row in result.data where !row.hidden {
                let id = prefix + row.model
                guard slug(id) != nil, seen.insert(id).inserted else { continue }
                let label = row.displayName.isEmpty ? row.model : row.displayName
                var efforts: [String] = []
                for choice in row.supportedReasoningEfforts ?? [] {
                    let value = choice.reasoningEffort
                    if !value.isEmpty, !efforts.contains(value) { efforts.append(value) }
                }
                options.append(LocalModelOption(id: id, label: "Codex CLI / " + label, detail: row.description ?? row.model,
                    highMemory: false, thinkingEfforts: efforts.isEmpty ? nil : efforts,
                    defaultThinkingEffort: row.defaultReasoningEffort.flatMap { efforts.contains($0) ? $0 : nil }))
            }
            cursor = result.nextCursor
            if let cursor, !cursors.insert(cursor).inserted { throw Failure.invalidCatalog }
        } while cursor != nil
        return options
    }

    static func unavailableTask(threadID: String, modelID: String, error: Error) -> AgentTask {
        var task = AgentTask(id: threadID, runtimeThreadID: threadID, title: "Codex CLI chat",
                  summary: error.localizedDescription, status: .failed, updatedAt: .distantPast,
                  workspace: "", model: modelID,
                  entries: [TimelineEntry(kind: .system, title: "CLI history unavailable", body: error.localizedDescription)])
        task.historyLoadError = error.localizedDescription
        return task
    }

    /// Old entries are bare model IDs. New entries identify a thread committed
    /// to the private profile, including migrated threads with their original ID.
    struct Threads {
        let directory: URL
        init(home: String) {
            directory = URL(fileURLWithPath: home).appendingPathComponent("OwnedCLIThreads", isDirectory: true)
        }
        func save(threadID: String, modelID: String) throws {
            guard UUID(uuidString: threadID) != nil, InstalledCodexCLI.slug(modelID) != nil else { throw Failure.unavailable }
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try Data(("private-v1\n" + modelID).utf8).write(to: directory.appendingPathComponent(threadID), options: .atomic)
        }
        func model(threadID: String) throws -> String? { try entry(threadID: threadID)?.model }

        func entry(threadID: String) throws -> (model: String, isPrivate: Bool)? {
            guard UUID(uuidString: threadID) != nil else { return nil }
            do {
                let value = try String(contentsOf: directory.appendingPathComponent(threadID), encoding: .utf8)
                let prefix = "private-v1\n"
                let isPrivate = value.hasPrefix(prefix)
                let model = isPrivate ? String(value.dropFirst(prefix.count)) : value
                return InstalledCodexCLI.slug(model) == nil ? nil : (model, isPrivate)
            } catch let error as CocoaError where error.code == .fileReadNoSuchFile { return nil }
        }
        func entries() throws -> [String: String] {
            let files: [URL]
            do { files = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil) }
            catch let error as CocoaError where error.code == .fileReadNoSuchFile { return [:] }
            var result: [String: String] = [:]
            for file in files where UUID(uuidString: file.lastPathComponent) != nil {
                result[file.lastPathComponent] = try model(threadID: file.lastPathComponent)
            }
            return result
        }
    }
}

extension InstalledCodexCLI {
    private struct CandidateFingerprint: Hashable, Sendable {
        let path: String
        let device: UInt64
        let inode: UInt64
        let size: Int64
        let modifiedSeconds: Int
        let modifiedNanoseconds: Int

        init?(url: URL) {
            var st = stat()
            guard stat(url.path, &st) == 0 else { return nil }
            path = url.path
            device = UInt64(bitPattern: Int64(st.st_dev))
            inode = UInt64(st.st_ino)
            size = Int64(st.st_size)
            modifiedSeconds = st.st_mtimespec.tv_sec
            modifiedNanoseconds = st.st_mtimespec.tv_nsec
        }
    }

    private actor ExecutableCache {
        private var resolved: [[CandidateFingerprint]: URL] = [:]

        func lookup(_ key: [CandidateFingerprint]) -> URL? { resolved[key] }

        func store(_ url: URL, for key: [CandidateFingerprint]) {
            if resolved.count >= 16 { resolved.removeAll(keepingCapacity: true) }
            resolved[key] = url
        }
    }

    private static let executableCache = ExecutableCache()

    /// Probe in disposable homes. Only the selected server subsequently sees the user's CLI account.
    static func executable(candidates: [URL] = candidateURLs) async throws -> URL {
        var seen = Set<URL>()
        let paths = candidates.map { $0.resolvingSymlinksInPath() }.filter {
            seen.insert($0).inserted && FileManager.default.isExecutableFile(atPath: $0.path)
        }
        guard !paths.isEmpty else { throw Failure.missing }
        let fingerprints = paths.compactMap(CandidateFingerprint.init(url:))
        if fingerprints.count == paths.count, let cached = await executableCache.lookup(fingerprints) {
            return cached
        }
        let best = await withTaskGroup(of: (Int, Version?).self) { group in
            for (index, path) in paths.enumerated() {
                group.addTask { (index, try? await probe(path)) }
            }
            var best: (index: Int, version: Version)?
            for await (index, version) in group {
                guard let version else { continue }
                if let best, best.version > version || (best.version == version && best.index < index) { continue }
                best = (index, version)
            }
            return best
        }
        try Task.checkCancellation()
        guard let best else { throw Failure.incompatible }
        let selected = paths[best.index]
        if fingerprints.count == paths.count {
            await executableCache.store(selected, for: fingerprints)
        }
        return selected
    }

    struct Version: Comparable {
        let core: [Int]
        let prerelease: [Substring]

        init?(_ text: Substring) {
            let pattern = #"^(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)(-[0-9A-Za-z-]+(\.[0-9A-Za-z-]+)*)?(\+[0-9A-Za-z-]+(\.[0-9A-Za-z-]+)*)?$"#
            guard text.range(of: pattern, options: .regularExpression) != nil else { return nil }
            let version = text.prefix { $0 != "+" }.split(separator: "-", maxSplits: 1)
            core = version[0].split(separator: ".").compactMap { Int($0) }
            prerelease = version.count == 2 ? version[1].split(separator: ".") : []
            guard core.count == 3, !prerelease.contains(where: {
                $0.count > 1 && $0.first == "0" && $0.allSatisfy(\.isNumber)
            }) else { return nil }
        }

        static func < (lhs: Self, rhs: Self) -> Bool {
            if lhs.core != rhs.core { return lhs.core.lexicographicallyPrecedes(rhs.core) }
            if lhs.prerelease.isEmpty || rhs.prerelease.isEmpty { return !lhs.prerelease.isEmpty && rhs.prerelease.isEmpty }
            return lhs.prerelease.lexicographicallyPrecedes(rhs.prerelease) { a, b in
                let numeric = a.allSatisfy(\.isNumber), otherNumeric = b.allSatisfy(\.isNumber)
                if numeric != otherNumeric { return numeric }
                if numeric && a.count != b.count { return a.count < b.count }
                return a < b
            }
        }
    }

    private static func probe(_ path: URL) async throws -> Version {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent("ComputaCLI-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: home) }
        let input = Pipe(), output = Pipe()
        let reader = output.fileHandleForReading.fileDescriptor
        guard fcntl(reader, F_SETFL, O_NONBLOCK) == 0,
              fcntl(input.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1) == 0 else { throw Failure.incompatible }
        let child = try OwnedChildProcess(executableURL: path, arguments: arguments + ["-c", "cli_auth_credentials_store=\"file\""],
            environment: AgentRuntimeIsolation.environment(inheriting: [:], userHomePath: home.path, codexHomePath: home.path),
            workingDirectory: home, inputDescriptor: input.fileHandleForReading.fileDescriptor,
            outputDescriptor: output.fileHandleForWriting.fileDescriptor)
        try? input.fileHandleForReading.close()
        try? output.fileHandleForWriting.close()
        let version: Version
        do {
            version = try await probeProtocol(input.fileHandleForWriting, reader: reader)
        } catch {
            _ = await child.stop()
            throw error
        }
        guard await child.stop().succeeded else { throw Failure.incompatible }
        return version
    }

    private static func probeProtocol(_ writer: FileHandle, reader: Int32) async throws -> Version {
        let initialize = #"{"id":1,"method":"initialize","params":{"clientInfo":{"name":"computa_probe","version":"1"},"capabilities":{"experimentalApi":true}}}"#
        try writer.write(contentsOf: Data((initialize + "\n").utf8))
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        var version: Version?, accountRead = false, modelsRead = false
        var buffer = Data(), total = 0
        var chunk = [UInt8](repeating: 0, count: 8192)
        while ContinuousClock.now < deadline {
            try Task.checkCancellation()
            let count = Darwin.read(reader, &chunk, chunk.count)
            if count < 0 && (errno == EAGAIN || errno == EINTR) {
                try await Task.sleep(for: .milliseconds(10))
                continue
            }
            guard count > 0 else { throw Failure.incompatible }
            total += count
            guard total <= 256 * 1024 else { throw Failure.incompatible }
            buffer.append(contentsOf: chunk.prefix(count))
            while let newline = buffer.firstIndex(of: 10) {
                let line = buffer[..<newline]
                buffer.removeSubrange(...newline)
                guard let message = try JSONSerialization.jsonObject(with: line) as? [String: Any],
                      let id = message["id"] as? Int else { continue }
                guard let result = message["result"] as? [String: Any] else { throw Failure.incompatible }
                switch id {
                case 1:
                    guard version == nil, let agent = result["userAgent"] as? String,
                          let product = agent.split(separator: " ").first, let slash = product.firstIndex(of: "/"),
                          let reported = Version(product.suffix(from: product.index(after: slash))) else { throw Failure.incompatible }
                    version = reported
                    let requests = [
                        #"{"method":"initialized"}"#,
                        #"{"id":2,"method":"account/read","params":{}}"#,
                        #"{"id":3,"method":"model/list","params":{"limit":1,"includeHidden":false}}"#,
                    ]
                    try writer.write(contentsOf: Data((requests.joined(separator: "\n") + "\n").utf8))
                case 2:
                    accountRead = result["account"] is NSNull || result["account"] is [String: Any]
                case 3:
                    _ = try JSONDecoder().decode(Page.self, from: JSONSerialization.data(withJSONObject: result))
                    modelsRead = true
                default: break
                }
                if let version, accountRead, modelsRead { return version }
            }
        }
        throw Failure.incompatible
    }
}
