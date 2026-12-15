import AutomationCore
import Foundation
import XCTest
@testable import Computa

/// Regression tests for the three crash classes found in Kolmogor crash logs:
/// 1. Swift 6.4 LLVM DSEPass coroutine miscompilation in CodexAppServerRuntime.Core.shutdown()
///    when finishShutdown() returns non-empty issues under -O/-wmo.
/// 2. RemoteWorkspaceQueueTransport deinit resurrecting a
///    refcount-0 `self` via `lazy var session = URLSession(..., delegate: self)` (UAF in
///    `-[__NSCFURLSessionDelegateWrapper didBecomeInvalidWithError:]`) and leaking via retain cycle.
/// 3. macOS 27 ViewBridge NSRemoteView crash in NSCorrectionPanel triggered by WKWebView
///    automatic spelling correction.
final class CrashRegressionTests: XCTestCase {
    private struct FailingVisualGrounder: VisualGroundingClient {
        let issues: [String]
        func prepare() async throws {}
        func ground(_ request: VisualGroundingRequest) async throws -> VisualGroundingDecision {
            throw NSError(domain: "CrashRegressionTests", code: 1)
        }
        func shutdown() async -> [String] { issues }
    }

    /// Reproduces the exact -O/-wmo SIGSEGV at 0x10 in SelectableCodexRuntime.shutdown()
    /// when CodexAppServerRuntime.Core.finishShutdown() returns non-empty issues.
    func testCodexAppServerRuntimeShutdownWithIssuesReturnsValidInterruptedTurns() async {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("KolmogorShutdownCrashRegression-\(UUID().uuidString)")
        var config = CodexAppServerRuntime.Configuration.localQwen
        config.codexHomePath = root.path
        config.workspacePath = root.path

        let expectedIssues = ["injected grounder shutdown failure"]
        let runtime = CodexAppServerRuntime(
            configuration: config,
            visualGrounder: FailingVisualGrounder(issues: expectedIssues)
        )

        // Exercise concurrent + repeated shutdown calls (coalescing + idempotence).
        let reports = await withTaskGroup(of: RuntimeShutdownReport.self) { group in
            for _ in 0..<4 {
                group.addTask { await runtime.shutdown() }
            }
            var collected: [RuntimeShutdownReport] = []
            for await report in group { collected.append(report) }
            return collected
        }
        let repeated = await runtime.shutdown()
        let all = reports + [repeated]

        for report in all {
            XCTAssertFalse(report.succeeded)
            XCTAssertEqual(report.issues, expectedIssues)
            // Under the Swift 6.4 LLVM DSEPass miscompilation, reading `.interruptedTurns.count`
            // dereferenced NULL + 0x10 and crashed with EXC_BAD_ACCESS (SIGSEGV).
            XCTAssertEqual(report.interruptedTurns.count, 0)
            XCTAssertEqual(report.interruptedTurns, [])
        }
        let flattened = all.flatMap(\.interruptedTurns)
        XCTAssertTrue(flattened.isEmpty)
    }

    func testCodexAppServerRuntimeShutdownCleanlyReturnsEmptyIssuesAndValidTurns() async {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("KolmogorShutdownCleanRegression-\(UUID().uuidString)")
        var config = CodexAppServerRuntime.Configuration.localQwen
        config.codexHomePath = root.path
        config.workspacePath = root.path

        let runtime = CodexAppServerRuntime(
            configuration: config,
            visualGrounder: FailingVisualGrounder(issues: [])
        )
        let report = await runtime.shutdown()
        XCTAssertTrue(report.succeeded)
        XCTAssertTrue(report.issues.isEmpty)
        XCTAssertEqual(report.interruptedTurns, [])
    }

    /// Reproduces the CFNetwork `didBecomeInvalidWithError:` use-after-free when
    /// RemoteWorkspaceQueueTransport is deallocated
    /// before its URLSession is ever accessed, plus verifies no retain cycle after use.
    func testRemoteWorkspaceTransportsDeallocateWithoutResurrectionOrRetainCycle() async throws {
        let origin = try XCTUnwrap(URL(string: "http://127.0.0.1:1"))

        // 1. Unused deallocation burst: previously triggered `lazy var session` inside `deinit`,
        //    passing refcount-0 `self` as URLSession delegate and crashing on CFNetwork's queue.
        for _ in 0..<32 {
            weak var weakQueue: RemoteWorkspaceQueueTransport?
            do {
                let queueTransport = RemoteWorkspaceQueueTransport(origin: origin) { nil }
                weakQueue = queueTransport
                // Trigger signedOut path (exits before touching session)
                do { _ = try await queueTransport.fetchQueues() } catch {}
            }
            XCTAssertNil(weakQueue, "RemoteWorkspaceQueueTransport leaked before session use")
        }

        // 2. Used deallocation + concurrent access: verifies no delegate retain cycle and TSan safety.
        weak var weakUsedQueue: RemoteWorkspaceQueueTransport?
        do {
            let queueTransport = RemoteWorkspaceQueueTransport(origin: origin) { "session=test" }
            weakUsedQueue = queueTransport
            await withTaskGroup(of: Void.self) { group in
                for _ in 0..<4 {
                    group.addTask {
                        _ = try? await queueTransport.fetchQueues()
                    }
                }
            }
        }
        // Allow CFNetwork invalidation queue to drain and verify no UAF or retain cycle.
        try await Task.sleep(for: .milliseconds(150))
        XCTAssertNil(weakUsedQueue, "RemoteWorkspaceQueueTransport leaked due to URLSession delegate cycle")
    }

    func testMacOS27UsesMenuDriverForAllUpdateChecks() {
        XCTAssertFalse(UpdatePresentationPolicy.usesMenuDriver(on: .init(majorVersion: 26, minorVersion: 5, patchVersion: 0)))
        XCTAssertTrue(UpdatePresentationPolicy.usesMenuDriver(on: .init(majorVersion: 27, minorVersion: 0, patchVersion: 0)))
    }

    func testWebSpellingDefaultsOnAndPreservesExplicitChoices() throws {
        let key = "WebContinuousSpellCheckingEnabled"
        let suite = "Computa.Spelling.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        ComputaLaunchMode.applyPlatformWorkarounds(defaults: defaults)
        XCTAssertEqual(defaults.volatileDomain(forName: UserDefaults.registrationDomain)[key] as? Bool, true)
        XCTAssertNil(defaults.persistentDomain(forName: suite)?[key])

        for choice in [false, true] {
            defaults.set(choice, forKey: key)
            ComputaLaunchMode.applyPlatformWorkarounds(defaults: defaults)
            XCTAssertEqual(defaults.object(forKey: key) as? Bool, choice)
        }
    }

    func testPlatformWorkaroundsDisableWebAutomaticCorrectionOnMacOS27Only() {
        let suite27 = "Computa.CrashRegression.macOS27.\(UUID().uuidString)"
        let defaults27 = UserDefaults(suiteName: suite27)!
        defer { defaults27.removePersistentDomain(forName: suite27) }
        ComputaLaunchMode.applyPlatformWorkarounds(
            osVersion: OperatingSystemVersion(majorVersion: 27, minorVersion: 0, patchVersion: 0),
            defaults: defaults27
        )
        XCTAssertEqual(defaults27.object(forKey: "WebAutomaticSpellingCorrectionEnabled") as? Bool, false)

        let suite26 = "Computa.CrashRegression.macOS26.\(UUID().uuidString)"
        let defaults26 = UserDefaults(suiteName: suite26)!
        defer { defaults26.removePersistentDomain(forName: suite26) }
        ComputaLaunchMode.applyPlatformWorkarounds(
            osVersion: OperatingSystemVersion(majorVersion: 26, minorVersion: 5, patchVersion: 0),
            defaults: defaults26
        )
        XCTAssertNil(defaults26.object(forKey: "WebAutomaticSpellingCorrectionEnabled"))
    }
}
