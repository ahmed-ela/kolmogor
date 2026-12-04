import AppKit
import Darwin
import Foundation

/// The picker supplies a provider ID and an intent. Only native code chooses the executable and arguments.
enum ProviderCLISetup {
    enum Intent: String { case install, signIn, signOut, switchAccount }
    enum Failure: LocalizedError, Equatable {
        case terminal, installer, cancelled, timedOut, command
        case message(String)
        var errorDescription: String? {
            switch self {
            case .terminal: "Terminal could not open the provider setup."
            case .installer: "This installation is missing its provider setup tool."
            case .cancelled: "Setup was interrupted. Check the connection to continue."
            case .timedOut: "Setup timed out before confirmation. Retry in the model picker."
            case .command: "Setup did not finish. You can retry in the model picker."
            case .message(let text): text
            }
        }
    }

    static func command(route: String, intent: Intent) async throws -> [String] {
        let provider = ProviderCLI.allCases.first { $0.route == route }
        guard provider != nil || route == InstalledCodexCLI.route else { throw Failure.installer }
        if intent == .signOut || intent == .switchAccount {
            guard provider == nil else { throw Failure.installer }
            let executable = try await InstalledCodexCLI.executable().path
            return [executable, intent == .signOut ? "logout" : "login"]
        }
        if intent == .install {
            #if SWIFT_PACKAGE
            let bundle = Bundle.module
            #else
            let bundle = Bundle.main
            #endif
            guard let installer = bundle.url(forResource: "install", withExtension: "sh", subdirectory: "ProviderSetup") else { throw Failure.installer }
            return ["/bin/sh", installer.path, provider?.rawValue ?? "codex"]
        }
        guard let provider else { return [try await InstalledCodexCLI.executable().path, "login"] }
        let name = provider == .claude ? "claude" : provider.executable
        guard let executable = ProviderCLI.locate(name) else { throw AgentCLIError.installationRequired("Install " + provider.name + " first.") }
        switch provider {
        case .claude, .opencode: return [executable.path, "auth", "login"]
        case .kimi: return [executable.path, "login"]
        case .qwen, .antigravity: return [executable.path]
        }
    }

    // A quoted word cannot turn a path from the user's home or an app bundle into a shell command.
    static func shellWord(_ word: String) -> String { "'" + word.replacingOccurrences(of: "'", with: "'\\''") + "'" }

    @MainActor static func run(
        route: String,
        intent: Intent,
        openInBrowser: (@MainActor (URL, Bool) throws -> Void)? = nil
    ) async throws {
        let profile = route == InstalledCodexCLI.route
            ? InstalledCodexCLI.privateProfile(appHome: CodexAppServerRuntime.Configuration.localQwen.codexHomePath)
            : InstalledCodexCLI.userProfile
        if intent == .install {
            let arguments = try await command(route: route, intent: .install)
            if route == InstalledCodexCLI.route {
                try FileManager.default.createDirectory(at: profile, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
                InstalledCodexCLI.linkUserAuthIfNeeded(from: InstalledCodexCLI.userProfile, to: profile)
            }
            let urlHandler: (@MainActor (URL) throws -> Void)?
            if let openInBrowser {
                urlHandler = { @MainActor url in try openInBrowser(url, false) }
            } else {
                urlHandler = nil
            }
            try await runHeadless(arguments: arguments, profile: profile, onURL: urlHandler)
            return
        }
        if route == InstalledCodexCLI.route {
            let executable = try await InstalledCodexCLI.executable()
            if intent == .signOut {
                try await InstalledCodexCLI.signOut(profile: profile, executable: executable)
                return
            }
            if intent == .switchAccount {
                try await InstalledCodexCLI.signOut(profile: profile, executable: executable)
            } else {
                try FileManager.default.createDirectory(at: profile, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
                InstalledCodexCLI.linkUserAuthIfNeeded(from: InstalledCodexCLI.userProfile, to: profile)
            }
            if let openInBrowser {
                let ephemeral = intent == .switchAccount
                do {
                    try await InstalledCodexCLI.signInWithAppServer(
                        profile: profile,
                        executable: executable,
                        openURL: { url in try openInBrowser(url, ephemeral) }
                    )
                    return
                } catch InstalledCodexCLI.LoginFallback.unsupportedRPC {
                    try await runOAuthProcess(
                        arguments: [executable.path, "login"],
                        profile: profile,
                        openURL: { url in try openInBrowser(url, ephemeral) }
                    )
                    return
                }
            }
            try await runInTerminal(arguments: [executable.path, "login"], profile: profile)
            return
        }
        let arguments = try await command(route: route, intent: intent)
        let provider = ProviderCLI.allCases.first { $0.route == route }
        if let openInBrowser, let provider, [.claude, .opencode, .kimi].contains(provider) {
            try await runOAuthProcess(
                arguments: arguments,
                profile: profile,
                openURL: { url in try openInBrowser(url, false) }
            )
            return
        }
        try await runInTerminal(arguments: arguments, profile: profile)
    }

    /// Run a non-interactive setup command (such as `install.sh`) headlessly in
    /// the background without popping open Terminal.
    static func runHeadless(
        arguments: [String],
        profile: URL,
        home: URL = FileManager.default.homeDirectoryForCurrentUser,
        timeout: Duration = .seconds(360),
        onURL: (@MainActor (URL) throws -> Void)? = nil
    ) async throws {
        guard let executablePath = arguments.first, !executablePath.isEmpty else { throw Failure.installer }
        var environment = AgentRuntimeIsolation.environment(
            inheriting: ProcessInfo.processInfo.environment,
            userHomePath: home.path,
            codexHomePath: profile.path
        )
        environment["HOME"] = home.path
        environment["CODEX_HOME"] = profile.path
        environment["PATH"] = ProviderCLI.directories(home: home).joined(separator: ":")
        environment["KOLMOGOR_HEADLESS"] = "1"
        let output = Pipe()
        let readerFD = output.fileHandleForReading.fileDescriptor
        guard fcntl(readerFD, F_SETFL, O_NONBLOCK) == 0 else { throw Failure.command }
        let pid = try OwnedChildProcess.spawn(
            executableURL: URL(fileURLWithPath: executablePath),
            arguments: Array(arguments.dropFirst()),
            environment: environment,
            outputDescriptor: output.fileHandleForWriting.fileDescriptor,
            errorDescriptor: output.fileHandleForWriting.fileDescriptor
        )
        try? output.fileHandleForWriting.close()
        defer { try? output.fileHandleForReading.close() }
        let result = try await waitForOwnedProcess(pid: pid, readerFD: readerFD, urlFile: nil, timeout: timeout, onURL: nil)
        guard result.exitCode == 0 else {
            if let onURL, let url = extractHTTPSURLs(from: result.output).first {
                try? await onURL(url)
            }
            if let summary = lastDiagnosticLine(from: result.output) {
                throw Failure.message(summary)
            }
            throw Failure.command
        }
    }

    /// Run a browser-based OAuth CLI login headlessly, intercepting `open` / `$BROWSER`
    /// and printed `https://` URLs to open them inside Kolmogor's built-in browser.
    static func runOAuthProcess(
        arguments: [String],
        profile: URL,
        home: URL = FileManager.default.homeDirectoryForCurrentUser,
        timeout: Duration = .seconds(900),
        openURL: @escaping @MainActor (URL) throws -> Void
    ) async throws {
        guard let executablePath = arguments.first, !executablePath.isEmpty else { throw Failure.installer }
        let directory = try createPrivateSetupDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let urlFile = directory.appendingPathComponent("urls")
        let opener = directory.appendingPathComponent("open")
        let openerBody = """
        #!/bin/sh
        for arg in "$@"; do
          case "$arg" in
            https://*)
              printf '%s\\n' "$arg" >> \(shellWord(urlFile.path))
              exit 0
              ;;
          esac
        done
        exit 0
        """
        try Data(openerBody.utf8).write(to: opener, options: .withoutOverwriting)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: opener.path)

        var environment = AgentRuntimeIsolation.environment(
            inheriting: ProcessInfo.processInfo.environment,
            userHomePath: home.path,
            codexHomePath: profile.path
        )
        environment["HOME"] = home.path
        environment["CODEX_HOME"] = profile.path
        environment["PATH"] = ([directory.path] + ProviderCLI.directories(home: home)).joined(separator: ":")
        environment["BROWSER"] = opener.path
        environment["KOLMOGOR_HEADLESS"] = "1"
        let output = Pipe()
        let readerFD = output.fileHandleForReading.fileDescriptor
        guard fcntl(readerFD, F_SETFL, O_NONBLOCK) == 0 else { throw Failure.command }
        let pid = try OwnedChildProcess.spawn(
            executableURL: URL(fileURLWithPath: executablePath),
            arguments: Array(arguments.dropFirst()),
            environment: environment,
            outputDescriptor: output.fileHandleForWriting.fileDescriptor,
            errorDescriptor: output.fileHandleForWriting.fileDescriptor
        )
        try? output.fileHandleForWriting.close()
        defer { try? output.fileHandleForReading.close() }
        let result = try await waitForOwnedProcess(pid: pid, readerFD: readerFD, urlFile: urlFile, timeout: timeout, onURL: openURL)
        guard result.exitCode == 0 else {
            if let summary = lastDiagnosticLine(from: result.output) {
                throw Failure.message(summary)
            }
            throw Failure.command
        }
    }

    private struct HeadlessResult {
        let exitCode: Int32
        let output: String
    }

    private static func waitForOwnedProcess(
        pid: pid_t,
        readerFD: Int32,
        urlFile: URL?,
        timeout: Duration,
        onURL: (@MainActor (URL) throws -> Void)?
    ) async throws -> HeadlessResult {
        let deadline = ContinuousClock.now.advanced(by: timeout)
        var status: Int32 = 0
        var reaped = false
        var buffer = Data()
        var chunk = [UInt8](repeating: 0, count: 8192)
        var openedURLs = Set<String>()
        var urlFileOffset = 0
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
        func drainPipe() {
            while true {
                let count = chunk.withUnsafeMutableBytes { Darwin.read(readerFD, $0.baseAddress, $0.count) }
                if count > 0 {
                    buffer.append(contentsOf: chunk.prefix(count))
                    if buffer.count > 32_768 {
                        buffer.removeFirst(buffer.count - 32_768)
                    }
                    continue
                }
                if count < 0 && errno == EINTR { continue }
                break
            }
        }
        func dispatchDiscoveredURLs() async throws {
            guard let onURL else { return }
            var candidates: [URL] = []
            if let urlFile, let data = try? Data(contentsOf: urlFile), data.count > urlFileOffset {
                let slice = data.subdata(in: urlFileOffset..<data.count)
                urlFileOffset = data.count
                let text = String(decoding: slice, as: UTF8.self)
                candidates += extractHTTPSURLs(from: text)
            }
            if !buffer.isEmpty {
                candidates += extractHTTPSURLs(from: String(decoding: buffer, as: UTF8.self))
            }
            for url in candidates where openedURLs.insert(url.absoluteString).inserted {
                try await onURL(url)
            }
        }
        while ContinuousClock.now < deadline {
            try Task.checkCancellation()
            drainPipe()
            try await dispatchDiscoveredURLs()
            let waited = waitpid(pid, &status, WNOHANG)
            if waited == pid {
                reaped = true
                drainPipe()
                try await dispatchDiscoveredURLs()
                let exitedNormally = (status & 0x7f) == 0
                let exitCode = exitedNormally ? ((status >> 8) & 0xff) : -1
                return HeadlessResult(exitCode: exitCode, output: String(decoding: buffer, as: UTF8.self))
            }
            if waited == -1 {
                if errno == EINTR { continue }
                reaped = true
                throw Failure.command
            }
            try await Task.sleep(for: .milliseconds(40))
        }
        throw Failure.timedOut
    }

    static func extractHTTPSURLs(from text: String) -> [URL] {
        // Strip ANSI escape sequences before scanning tokens.
        let cleaned = text.replacingOccurrences(of: #"\u{001B}\[[0-9;]*[A-Za-z]"#, with: "", options: .regularExpression)
        var urls: [URL] = []
        var seen = Set<String>()
        for token in cleaned.split(whereSeparator: \.isWhitespace) {
            let trimmed = token.trimmingCharacters(in: CharacterSet(charactersIn: "<>()[]\"'.,;"))
            guard trimmed.hasPrefix("https://"), let url = URL(string: trimmed),
                  (try? EmbeddedBrowserURLPolicy.validate(url)) != nil,
                  seen.insert(url.absoluteString).inserted else { continue }
            urls.append(url)
        }
        return urls
    }

    private static func lastDiagnosticLine(from text: String) -> String? {
        let cleaned = text.replacingOccurrences(of: #"\u{001B}\[[0-9;]*[A-Za-z]"#, with: "", options: .regularExpression)
        for line in cleaned.components(separatedBy: .newlines).reversed() {
            let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty {
                return String(trimmed.prefix(240))
            }
        }
        return nil
    }

    private static func createPrivateSetupDirectory() throws -> URL {
        var path = [CChar](repeating: 0, count: Int(PATH_MAX))
        let length = confstr(_CS_DARWIN_USER_TEMP_DIR, &path, path.count)
        guard length > 1, length <= path.count else { throw Failure.terminal }
        let root = String(decoding: path.prefix(length - 1).map { UInt8(bitPattern: $0) }, as: UTF8.self)
        guard root.hasPrefix("/"), root.utf8.allSatisfy({ (65...90).contains($0) || (97...122).contains($0)
            || (48...57).contains($0) || [45, 46, 47, 95].contains($0) }) else { throw Failure.terminal }
        let directory = URL(fileURLWithPath: root, isDirectory: true).appendingPathComponent("kolmogor-setup-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        return directory
    }

    @MainActor private static func openSetupDocument(_ document: URL) async throws {
        guard let terminal = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.apple.Terminal") else { throw Failure.terminal }
        _ = try await NSWorkspace.shared.open([document], withApplicationAt: terminal, configuration: .init())
    }

    @MainActor static func runInTerminal(arguments: [String], profile: URL,
                                         home: URL = FileManager.default.homeDirectoryForCurrentUser,
                                         open: @MainActor (URL) async throws -> Void = openSetupDocument) async throws {
        try Task.checkCancellation()
        let manager = FileManager.default
        // Use Darwin's private per-user directory, not a possibly shared or
        // whitespace-containing TMPDIR. Terminal needs just one executable path.
        var path = [CChar](repeating: 0, count: Int(PATH_MAX))
        let length = confstr(_CS_DARWIN_USER_TEMP_DIR, &path, path.count)
        guard length > 1, length <= path.count else { throw Failure.terminal }
        let root = String(decoding: path.prefix(length - 1).map { UInt8(bitPattern: $0) }, as: UTF8.self)
        guard root.hasPrefix("/"), root.utf8.allSatisfy({ (65...90).contains($0) || (97...122).contains($0)
            || (48...57).contains($0) || [45, 46, 47, 95].contains($0) }) else { throw Failure.terminal }
        let directory = URL(fileURLWithPath: root, isDirectory: true).appendingPathComponent("kolmogor-setup-" + UUID().uuidString, isDirectory: true)
        try manager.createDirectory(at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? manager.removeItem(at: directory) }
        let script = directory.appendingPathComponent("setup")
        let result = directory.appendingPathComponent("result")
        let body = """
        #!/bin/sh
        umask 077
        /bin/mkdir \(shellWord(directory.appendingPathComponent("started").path)) || exit 1
        export HOME=\(shellWord(home.path))
        export PATH=\(shellWord(ProviderCLI.directories(home: home).joined(separator: ":")))
        export CODEX_HOME=\(shellWord(profile.path))
        cd "$HOME" || exit 1
        \(arguments.map(shellWord).joined(separator: " "))
        status=$?
        printf '%s\\n' "$status" > \(shellWord(result.path + ".tmp")) && /bin/mv \(shellWord(result.path + ".tmp")) \(shellWord(result.path))
        exit "$status"
        """
        try Data(body.utf8).write(to: script, options: .withoutOverwriting)
        try manager.setAttributes([.posixPermissions: 0o700], ofItemAtPath: script.path)
        // Opening a .command document feeds its filename to a login shell on
        // stdin. A read in .zshrc can consume even the leading slash. In a
        // Terminal profile, RunCommandAsShell means *replace* the shell (the
        // inverse of Terminal's "Run inside shell" checkbox). Keep a real TTY.
        let document = directory.appendingPathComponent("Kolmogor Provider Setup.terminal")
        let settings: [String: Any] = ["type": "Window Settings", "ProfileCurrentVersion": 2.01,
                                       "name": "Kolmogor Provider Setup", "RunCommandAsShell": true,
                                       "CommandString": script.path]
        try PropertyListSerialization.data(fromPropertyList: settings, format: .xml, options: 0)
            .write(to: document, options: .withoutOverwriting)
        try await open(document)
        let deadline = ContinuousClock.now.advanced(by: .seconds(900))
        while ContinuousClock.now < deadline {
            try Task.checkCancellation()
            if let status = try? String(contentsOf: result, encoding: .utf8) {
                guard status == "0\n" else { throw Failure.command }
                return
            }
            try await Task.sleep(for: .seconds(1))
        }
        throw Failure.timedOut
    }
}
