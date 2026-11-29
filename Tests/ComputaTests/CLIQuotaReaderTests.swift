import AppKit
import SwiftUI
import WebKit
import XCTest
@testable import Computa

final class CLIQuotaReaderTests: XCTestCase {
    func testClaudeScopesFamilyLimitsAndRejectsInvalidWindows() {
        let five: [String: Any] = ["utilization": 32.5, "resets_at": "2027-01-14T14:32:00.123456+00:00"]
        let week: [String: Any] = ["utilization": 10, "resets_at": "2027-01-16T14:32:00Z"]
        let usage: [String: Any] = ["rate_limits_available": true, "rate_limits": ["five_hour":five, "seven_day":week,
            "seven_day_opus":["utilization":92], "seven_day_sonnet":["utilization":true]]]
        let opus = CLIQuotaReader.claude(usage, slug: "claude-opus-5-5")
        XCTAssertEqual(opus.map(\.id), ["plan", "opus"])
        XCTAssertEqual(opus.first?.primary?.usedPercent, 33)
        XCTAssertNotNil(opus.first?.secondary?.resetsAt)
        XCTAssertEqual(CLIQuotaReader.claude(usage, slug: "sonnet").map(\.id), ["plan"])
        XCTAssertTrue(CLIQuotaReader.claude(["rate_limits_available":false], slug: nil).isEmpty)
        XCTAssertNil(CLIQuotaReader.window(24, minutes: nil, reset: "tomorrow"))
    }

    func testAntigravityRequiresOneMatchingGroupAndACommandReceipt() throws {
        let group: [String: Any] = ["name":"Gemini", "description":"Models within this group: Gemini 4 Hydrogen, Gemini 3.8 Flash",
            "buckets":[["window":"weekly","remaining_fraction":0.8748],["window":"5h","remaining_fraction":0.22]]]
        let other: [String: Any] = ["name":"Other", "description":"Models within this group: GPT-OSS 120B",
            "buckets":[["window":"weekly","remaining_fraction":0.08]]]
        let data = ["groups":[group,other]]
        let selected = CLIQuotaReader.antigravity(data, slug:"gemini-4-hydrogen-xhigh")
        XCTAssertEqual(selected.first?.primary?.usedPercent, 78)
        XCTAssertEqual(selected.first?.secondary?.usedPercent, 13)
        XCTAssertEqual(CLIQuotaReader.antigravity(data, slug:"gpt-oss-120b-medium").first?.secondary?.usedPercent, 92)
        XCTAssertTrue(CLIQuotaReader.antigravity(data, slug:"gemini-4").isEmpty)
        XCTAssertTrue(CLIQuotaReader.antigravity(["groups":[group,group]], slug:"gemini-3.8-flash-high").isEmpty)
        XCTAssertThrowsError(try CLIQuotaReader.googleCommand(Data(#"{"status":"SUCCESS","num_turns":1,"response":"95% left"}"#.utf8),"usage"))
    }

    func testKimiChecksSourceAndUsesMonthlyTotalOnlyOnce() {
        let catalog = ["items":[["model":"k3","provider":"managed:kimi-code"], ["model":"other","provider":"custom"]]]
        XCTAssertTrue(KimiCLIQuota.matches(catalog, slug:"k3"))
        XCTAssertFalse(KimiCLIQuota.matches(catalog, slug:nil))
        XCTAssertFalse(KimiCLIQuota.matches(catalog, slug:"other"))
        let rows = KimiCLIQuota.buckets(["kind":"ok","quota":["usages":["limit5h":["usedRatio":0.2],"monthCode":["usedRatio":0.9],"monthTotal":["usedRatio":0.55]]]])
        XCTAssertEqual(rows.compactMap { $0.primary?.usedPercent }, [20,55])
        XCTAssertTrue(KimiCLIQuota.buckets(["kind":"ok","quota":["usages":[:]]]).isEmpty)
    }

    func testOpenCodeSeparatesGoAllowanceFromConsoleAndPerModelBudgets() {
        let end = 1_810_000_000_000.0
        let meter: [String: Any] = ["percent":15,"resetsAt":end,"limited":false]
        let all: [String: Any] = ["limit":50,"spent":30,"coverage":"all","per":"set","resetsAt":end]
        let specific: [String: Any] = ["limit":10,"spent":9,"coverage":"models","per":"model","resetsAt":end,
            "models":[["providerID":"opencode","modelID":"a","spent":2]]]
        let response: [String:Any] = ["data":["go":["weekly":meter],"budgets":[all,specific]]]
        XCTAssertEqual(CLIQuotaReader.openCode(response, slug:"opencode/a", paidGo:false).compactMap { $0.primary?.usedPercent },[60,20])
        XCTAssertEqual(CLIQuotaReader.openCode(response, slug:"opencode/b", paidGo:false).count,1)
        XCTAssertTrue(CLIQuotaReader.openCode(response, slug:"opencode-go/free", paidGo:false).isEmpty)
        XCTAssertEqual(CLIQuotaReader.openCode(response, slug:"opencode-go/paid", paidGo:true).first?.primary?.resetsAt,1_810_000_000)
        XCTAssertTrue(CLIQuotaReader.openCode(response, slug:"other/a", paidGo:false).isEmpty)
    }
}

extension CLIQuotaReaderTests {
    /// Compare the shipping WebKit composer with an independent, current CLI observation.
    /// Values are percentages, or -1 for a successful response that supplied no windows.
    @MainActor func testLocalSignedInQuotaCircles() async throws {
        guard let text = ProcessInfo.processInfo.environment["KOLMOGOR_QUOTA_REFERENCE"] else {
            throw XCTSkip("Set KOLMOGOR_QUOTA_REFERENCE to a current model → remaining percent JSON map.")
        }
        let reference = try JSONDecoder().decode([String:Int].self, from: Data(text.utf8))
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let db = try CodexImportStore(directory: root)
        let importedModel = try XCTUnwrap(reference.keys.first { InstalledCodexCLI.slug($0) != nil })
        let imported = try db.accepted(owner: "fixture", source: "fixture", snapshot: .init(title: "Usage fixture",
            model: importedModel, pages: [Data(#"{"data":[]}"#.utf8)]))
        let prefs = isolatedTestPreferences()
        let sidebar = try XCTUnwrap(CodexSidebarSync.installed(preferences: prefs, directory: root))
        let tasks = reference.keys.sorted().map { AgentTask(title: $0, summary: "", status: .completed, workspace: root.path, model: $0) }
        let browser = EmbeddedBrowserSession(persistent: false, defaults: prefs)
        defer { browser.shutdown() }
        let app = AppState(tasks: tasks, preferences: prefs, browserSession: browser, desktopSidebar: sidebar)
        let host = NSHostingView(rootView: WebWorkspaceView(state: app))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1000, height: 720),
                              styleMask: [.titled, .closable], backing: .buffered, defer: false)
        window.contentView = host
        window.isReleasedWhenClosed = false
        window.orderBack(nil)
        defer { window.close() }
        func find(_ view: NSView) -> WKWebView? {
            if let wk = view as? WKWebView, wk.configuration.urlSchemeHandler(forURLScheme: WebUIResourceLocator.scheme) != nil { return wk }
            return view.subviews.lazy.compactMap(find).first
        }
        host.layoutSubtreeIfNeeded()
        let web = try XCTUnwrap(find(host))
        func check(_ model: String, _ scope: String) async throws {
            let expected = try XCTUnwrap(reference[model])
            let hint = expected < 0 ? "Usage unavailable" : "\(expected)% left"
            let deadline = ContinuousClock.now + .seconds(35)
            let query = """
                (()=>{const t=document.querySelector('\(scope) .codex-usage-trigger');
                return [t?.getAttribute('aria-label') ?? '',t?.dataset.hint ?? '',t?.querySelector('circle+circle')?.getAttribute('stroke-dasharray') ?? ''];})()
                """
            let provider = try XCTUnwrap(model.split(separator: "/").dropFirst().first)
            let name = ProviderCLI(rawValue: String(provider))?.name.replacingOccurrences(of: " CLI", with: "") ?? "Codex"
            var seen: [String] = []
            while ContinuousClock.now < deadline {
                seen = (try? await web.evaluateJavaScript(query)) as? [String] ?? []
                if seen.count == 3 && seen[0] == "\(name) usage, \(hint)" && seen[1] == hint
                    && (expected <= 0 ? seen[2].isEmpty : seen[2] == "\(expected) 100") {
                    print("Verified \(scope) \(model): \(hint)")
                    return
                }
                try await Task.sleep(for: .milliseconds(150))
            }
            XCTFail("Expected \(model) \(hint), saw \(seen)")
        }
        for task in tasks where InstalledCodexCLI.slug(task.model) == nil {
            // A successful empty native read distinguishes a real missing allowance from a failed probe.
            if ProviderCLI(modelID:task.model) != .qwen, reference[task.model] == -1 {
                let buckets = try await app.readSelectedCLIQuota(task.model, directory: root.path)
                XCTAssertTrue(buckets.isEmpty)
            }
            app.selectTask(task.id)
            try await check(task.model, ".composer-left")
        }
        app.workspaceTabs.showsDesktopChats = true
        sidebar.attach(app.workspaceTabs)
        sidebar.open(imported, in: app.workspaceTabs)
        try await check(importedModel, ".desktop-send")
    }
}
