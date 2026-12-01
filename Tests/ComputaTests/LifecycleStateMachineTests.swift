import AutomationCore
import Foundation
import XCTest
@testable import Computa

/// Adversarial concurrency & cancellation state-machine stress tests for Kolmogor lifecycles.
/// Designed to run under Debug (-Onone), Release (-O -wmo), AddressSanitizer, and ThreadSanitizer.
final class LifecycleStateMachineTests: XCTestCase {
    private actor CountingGrounder: VisualGroundingClient {
        private(set) var shutdownCalls = 0
        private let delayNanoseconds: UInt64
        private let issues: [String]

        init(delayNanoseconds: UInt64, issues: [String]) {
            self.delayNanoseconds = delayNanoseconds
            self.issues = issues
        }

        func prepare() async throws {}

        func ground(_ request: VisualGroundingRequest) async throws -> VisualGroundingDecision {
            throw NSError(domain: "LifecycleStateMachineTests", code: 1)
        }

        func shutdown() async -> [String] {
            shutdownCalls += 1
            if delayNanoseconds > 0 {
                try? await Task.sleep(nanoseconds: delayNanoseconds)
            }
            return issues
        }
    }

    /// Verifies that concurrent shutdown callers (some of which cancel mid-flight) coalesce
    /// onto a single `finishShutdown()` execution, never drop `@out.interruptedTurns`, and
    /// converge idempotently to identical reports.
    func testCodexAppServerRuntimeShutdownCoalescesUnderConcurrentCancellation() async {
        for iteration in 0..<6 {
            let root = FileManager.default.temporaryDirectory
                .appendingPathComponent("KolmogorLifecycle-\(iteration)-\(UUID().uuidString)")
            defer { try? FileManager.default.removeItem(at: root) }
            var config = CodexAppServerRuntime.Configuration.localQwen
            config.codexHomePath = root.path
            config.workspacePath = root.path

            let injectedIssues = iteration.isMultiple(of: 2)
                ? ["simulated grounder timeout #\(iteration)"]
                : []
            let grounder = CountingGrounder(delayNanoseconds: 15_000_000, issues: injectedIssues)
            let runtime = CodexAppServerRuntime(configuration: config, visualGrounder: grounder)

            // Spawn 6 racing shutdown tasks; cancel half of them mid-flight to verify
            // caller cancellation cannot corrupt or re-enter the shared shutdown task.
            var tasks: [Task<RuntimeShutdownReport, Never>] = []
            for idx in 0..<6 {
                let task = Task { await runtime.shutdown() }
                if idx.isMultiple(of: 2) {
                    Task {
                        try? await Task.sleep(nanoseconds: UInt64((idx + 1) * 1_500_000))
                        task.cancel()
                    }
                }
                tasks.append(task)
            }

            var reports: [RuntimeShutdownReport] = []
            for task in tasks {
                reports.append(await task.value)
            }
            // Subsequent idempotent calls must return the same report without re-running grounder.shutdown().
            reports.append(await runtime.shutdown())
            reports.append(await runtime.shutdown())

            let calls = await grounder.shutdownCalls
            XCTAssertEqual(calls, 1, "finishShutdown must execute exactly once across all concurrent callers")
            for report in reports {
                XCTAssertEqual(report.issues, injectedIssues)
                XCTAssertEqual(report.succeeded, injectedIssues.isEmpty)
                XCTAssertEqual(report.interruptedTurns.count, 0)
                XCTAssertEqual(report.interruptedTurns, [])
            }
        }
    }

    /// Exercises `SelectableCodexRuntime.shutdown()` (the exact crash site from the 11 crash logs)
    /// under concurrent and repeated invocations.
    func testSelectableCodexRuntimeShutdownConvergesCleanlyUnderConcurrency() async {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("KolmogorSelectableLifecycle-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        var config = CodexAppServerRuntime.Configuration.localQwen
        config.codexHomePath = root.path
        config.workspacePath = root.path

        let runtime = SelectableCodexRuntime(configuration: config, providerCLISearchDirectories: [])
        let reports = await withTaskGroup(of: RuntimeShutdownReport.self) { group in
            for _ in 0..<4 {
                group.addTask { await runtime.shutdown() }
            }
            var collected: [RuntimeShutdownReport] = []
            for await report in group { collected.append(report) }
            return collected
        }
        let again = await runtime.shutdown()
        for report in reports + [again] {
            XCTAssertEqual(report.interruptedTurns.count, 0)
            XCTAssertTrue(report.interruptedTurns.isEmpty)
        }
    }

    /// High-contention create/use/deallocate stress test on both remote workspace transports
    /// to shake out data races (TSan), delegate UAF (ASan), or retain cycles.
    func testRemoteWorkspaceTransportsHighContentionCreateUseDeinit() async throws {
        let origin = try XCTUnwrap(URL(string: "http://127.0.0.1:1"))
        for round in 0..<12 {
            weak var weakImport: RemoteWorkspaceImportTransport?
            weak var weakQueue: RemoteWorkspaceQueueTransport?
            do {
                let signedIn = round.isMultiple(of: 2)
                let importTransport = RemoteWorkspaceImportTransport(origin: origin) {
                    signedIn ? "session=stress-\(round)" : nil
                }
                let queueTransport = RemoteWorkspaceQueueTransport(origin: origin) {
                    signedIn ? "session=stress-\(round)" : nil
                }
                weakImport = importTransport
                weakQueue = queueTransport
                await withTaskGroup(of: Void.self) { group in
                    for _ in 0..<4 {
                        group.addTask {
                            _ = try? await importTransport.importedThreads(sourceOwner: "owner-\(round)")
                        }
                        group.addTask {
                            _ = try? await queueTransport.fetchQueues()
                        }
                    }
                }
            }
            XCTAssertNil(weakImport, "RemoteWorkspaceImportTransport retained after scope exit (round \(round))")
            XCTAssertNil(weakQueue, "RemoteWorkspaceQueueTransport retained after scope exit (round \(round))")
        }
        // Let CFNetwork background invalidation queue drain completely before tearing down test.
        try await Task.sleep(for: .milliseconds(150))
    }
}
