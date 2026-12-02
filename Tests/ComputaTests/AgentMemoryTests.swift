import XCTest
@testable import Computa

@MainActor
final class AgentMemoryTests: XCTestCase {
    func testAgentIsolationSelectionRelaunchAndForget() throws {
        let prefs = isolatedTestPreferences()
        let a = AgentTask(title: "Same name", summary: "", status: .draft, workspace: "", model: "fixture")
        let b = AgentTask(title: "Same name", summary: "", status: .draft, workspace: "", model: "fixture")
        let state = AppState(tasks: [a,b], preferences: prefs)
        defer { state.browserSession.shutdown() }
        state.selectTask(a.id)
        let request = UUID().uuidString
        state.acceptMemoryChange(taskID: a.id, requestID: request, scope: .agent, note: "Prefer charts", forget: false, draft: nil)
        let owner = try XCTUnwrap(state.memoryOwner(a)?.id)
        XCTAssertTrue(state.changeMemory(taskID: a.id, scope: .shared, note: "Use metric units", forget: false))
        XCTAssertTrue(state.changeMemory(taskID: a.id, scope: .agent, note: "Prefer charts", forget: false))
        state.selectTask(b.id)
        XCTAssertFalse(state.changeMemory(taskID: a.id, scope: .agent, note: "Wrong tab", forget: false))
        XCTAssertTrue(state.changeMemory(taskID: b.id, scope: .agent, note: "Prefer tables", forget: false))
        let other = try XCTUnwrap(state.memoryOwner(b)?.id)
        XCTAssertNotEqual(owner, other)
        let reopened = AgentMemoryStore(prefs)
        XCTAssertEqual(reopened.snapshot(owner), .init(agent: ["Prefer charts"], shared: ["Use metric units"]))
        XCTAssertEqual(reopened.snapshot(other), .init(agent: ["Prefer tables"], shared: ["Use metric units"]))
        state.selectTask(a.id)
        XCTAssertTrue(state.changeMemory(taskID: a.id, scope: .agent, note: "Prefer charts", forget: true))
        state.acceptMemoryChange(taskID: a.id, requestID: request, scope: .agent, note: "Prefer charts", forget: false, draft: nil)
        XCTAssertEqual(AgentMemoryStore(prefs).snapshot(owner).agent, [], "A replay cannot resurrect a forgotten note")
        XCTAssertTrue(state.changeMemory(taskID: a.id, scope: .shared, note: "Use metric units", forget: true))
        XCTAssertEqual(AgentMemoryStore(prefs).snapshot(other), .init(agent: ["Prefer tables"], shared: []))
    }

    func testBoundedMemoryAndDraftPromotion() throws {
        let prefs = isolatedTestPreferences()
        let state = AppState(tasks: [], preferences: prefs)
        defer { state.browserSession.shutdown() }
        let task = state.presentNewAgent()
        XCTAssertFalse(state.changeMemory(taskID: task.id, scope: .agent, note: "reading\nreading", forget: false))
        XCTAssertFalse(state.changeMemory(taskID: task.id, scope: .agent, note: String(repeating: "é", count: 257), forget: false))
        XCTAssertTrue(state.tasks.isEmpty)
        for i in 0..<12 { XCTAssertTrue(state.changeMemory(taskID: task.id, scope: .agent, note: "Note \(i)", forget: false)) }
        XCTAssertFalse(state.changeMemory(taskID: task.id, scope: .agent, note: "Full", forget: false))
        XCTAssertEqual(state.tasks.count, 1)
        let persisted = try XCTUnwrap(WorkspaceTabs(defaults: prefs).saved?.agents?[task.id.lowercased()])
        XCTAssertEqual(AgentMemoryStore(prefs).snapshot(persisted.id).agent.count, 12)
        XCTAssertNil(AgentMemoryStore(isolatedTestPreferences()).snapshot(persisted.id).context)
    }
}
