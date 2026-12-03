import Darwin
import Foundation

/// Reads one publisher command in a private working directory. No shell, inherited proxy,
/// project hooks from the active chat, or provider output in logs or the web bridge.
enum CLIQuotaCommand {
    enum Failure: Error { case unavailable }

    static func withOutput<T: Sendable>(
        _ name: String, _ arguments: [String], input: Data? = nil, firstLine: Bool = false, accountDirectory: URL? = nil,
        searchDirectories: [String] = ProviderCLI.directories(),
        consume: @Sendable (Data) async throws -> T
    ) async throws -> T {
        guard let executable = ProviderCLI.locate(name, directories: searchDirectories) else { throw Failure.unavailable }
        let work = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: work) }
        var env = AgentRuntimeIsolation.environment(inheriting: ProcessInfo.processInfo.environment,
            userHomePath: FileManager.default.homeDirectoryForCurrentUser.path, codexHomePath: work.path)
        env.removeValue(forKey: "CODEX_HOME")
        env["PATH"] = searchDirectories.joined(separator: ":")
        env["USER"] = NSUserName()
        let stdin = Pipe(), stdout = Pipe()
        let writer = stdin.fileHandleForWriting
        guard fcntl(writer.fileDescriptor, F_SETNOSIGPIPE, 1) == 0 else { throw Failure.unavailable }
        let child = try OwnedChildProcess(executableURL: executable, arguments: arguments, environment: env,
            workingDirectory: accountDirectory ?? work, inputDescriptor: stdin.fileHandleForReading.fileDescriptor,
            outputDescriptor: stdout.fileHandleForWriting.fileDescriptor)
        do {
            try stdout.fileHandleForWriting.close()
            try stdin.fileHandleForReading.close()
            if let input { try writer.write(contentsOf: input) }
            try writer.close()
            let output = try await Task.detached(priority: .utility) {
                try capture(stdout.fileHandleForReading, firstLine: firstLine)
            }.value
            let result = try await consume(output)
            guard await child.stop().succeeded else { throw Failure.unavailable }
            return result
        } catch {
            _ = await child.stop()
            throw error
        }
    }

    private static func capture(_ handle: FileHandle, firstLine: Bool) throws -> Data {
        let clock = ContinuousClock(), deadline = ContinuousClock.now + .seconds(12)
        var fd = pollfd(fd: handle.fileDescriptor, events: Int16(POLLIN), revents: 0)
        var bytes = [UInt8](repeating: 0, count: 8192), data = Data()
        while clock.now < deadline, data.count <= 2 * 1024 * 1024 {
            let ready = poll(&fd, 1, 200)
            if ready == 0 || (ready < 0 && errno == EINTR) { continue }
            guard ready > 0 else { throw Failure.unavailable }
            let count = bytes.withUnsafeMutableBytes { Darwin.read(fd.fd, $0.baseAddress, $0.count) }
            if count < 0 && errno == EINTR { continue }
            guard count >= 0 else { throw Failure.unavailable }
            if count == 0 { return data }
            let chunk = bytes.prefix(count)
            if firstLine, let end = chunk.firstIndex(of: 10) {
                data.append(contentsOf: chunk[..<end])
                return data
            }
            data.append(contentsOf: chunk)
        }
        throw Failure.unavailable
    }
}
