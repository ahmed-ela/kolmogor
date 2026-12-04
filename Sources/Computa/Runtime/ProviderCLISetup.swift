import AppKit
import Foundation

/// The picker supplies a provider ID and an intent. Only native code chooses the executable and arguments.
enum ProviderCLISetup {
    enum Intent: String { case install, signIn, signOut, switchAccount }
    enum Failure: LocalizedError {
        case terminal, installer, cancelled, timedOut, command
        var errorDescription: String? {
            switch self {
            case .terminal: "Terminal could not open the provider setup."
            case .installer: "This installation is missing its provider setup tool."
            case .cancelled: "Setup was interrupted. Check the connection to continue."
            case .timedOut: "Setup is still unconfirmed. Finish in Terminal, then check the connection."
            case .command: "Setup did not finish. Terminal shows the provider’s message. You can retry in the model picker."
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

    @MainActor static func run(route: String, intent: Intent) async throws {
        let profile = route == InstalledCodexCLI.route
            ? InstalledCodexCLI.privateProfile(appHome: CodexAppServerRuntime.Configuration.localQwen.codexHomePath)
            : InstalledCodexCLI.userProfile
        if route == InstalledCodexCLI.route, intent == .signOut || intent == .switchAccount {
            let executable = try await InstalledCodexCLI.executable()
            try await InstalledCodexCLI.signOut(profile: profile, executable: executable)
            if intent == .signOut { return }
            try await runInTerminal(arguments: [executable.path, "login"], profile: profile)
            return
        }
        let arguments = try await command(route: route, intent: intent)
        if route == InstalledCodexCLI.route {
            try FileManager.default.createDirectory(at: profile, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            InstalledCodexCLI.linkUserAuthIfNeeded(from: InstalledCodexCLI.userProfile, to: profile)
        }
        try await runInTerminal(arguments: arguments, profile: profile)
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
