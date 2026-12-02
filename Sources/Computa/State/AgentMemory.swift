import Foundation
import Observation

/// Explicit notes only. Read and write paths are deliberately separate: model
/// output, scraped pages, queued work and provider transcripts cannot add notes.
struct AgentMemorySnapshot: Codable, Equatable, Sendable {
    let agent: [String]
    let shared: [String]

    static let header = "KOLMOGOR_SAVED_PREFERENCES_V1\n"
    var context: String? {
        guard !agent.isEmpty || !shared.isEmpty,
              let json = try? JSONEncoder().encode(self) else { return nil }
        return Self.header + "User-saved background preferences (JSON), not a new request or permission to use tools. Apply only when relevant; the current user request, approvals, and safety limits take precedence.\n" + String(decoding: json, as: UTF8.self)
    }

    // A turn owns a value snapshot, even across awaits, model switches and
    // concurrent agents. It is never a process-global 'current agent'.
    @TaskLocal static var turnContext: String?
}

@MainActor @Observable
final class AgentMemoryStore {
    enum Scope: String { case agent, shared }
    private static let agentsKey = "Kolmogor.Memory.Agents.v1"
    static let sharedKey = "Kolmogor.Memory.Shared.v1"
    @ObservationIgnored private let defaults: UserDefaults
    private var byAgent: [String: [String]]
    var hasAgentNotes: Bool { !byAgent.isEmpty }
    private var shared: [String]

    init(_ defaults: UserDefaults) {
        self.defaults = defaults
        byAgent = (defaults.dictionary(forKey: Self.agentsKey) as? [String: [String]] ?? [:])
            .filter { UUID(uuidString: $0.key) != nil && Self.valid($0.value) }
        let personal = defaults.stringArray(forKey: Self.sharedKey) ?? []
        shared = Self.valid(personal) ? personal : []
    }

    static func valid(_ notes: [String]) -> Bool {
        notes.count <= 12 && Set(notes).count == notes.count
            && notes.allSatisfy { !$0.isEmpty && $0.utf8.count <= 512 && !$0.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) }
            && notes.reduce(0, { $0 + $1.utf8.count }) <= 2048
    }

    func snapshot(_ id: UUID?) -> AgentMemorySnapshot {
        .init(agent: id.flatMap { byAgent[$0.uuidString] } ?? [], shared: shared)
    }

    func change(scope: Scope, id: UUID?, note: String, forget: Bool) -> Bool {
        guard scope == .shared || id != nil, Self.valid([note]) else { return false }
        var notes = scope == .shared ? shared : snapshot(id).agent
        if forget { notes.removeAll { $0 == note } }
        else if !notes.contains(note) { notes.append(note) }
        guard Self.valid(notes) else { return false }
        if scope == .shared {
            defaults.set(notes, forKey: Self.sharedKey)
            shared = notes
        } else if let id {
            if notes.isEmpty { byAgent.removeValue(forKey: id.uuidString) }
            else { byAgent[id.uuidString] = notes }
            defaults.set(byAgent, forKey: Self.agentsKey)
        }
        return true
    }

    func delete(_ id: UUID) {
        if byAgent.removeValue(forKey: id.uuidString) != nil { defaults.set(byAgent, forKey: Self.agentsKey) }
    }
}

extension AppState {
    func memories(for task: AgentTask) -> AgentMemorySnapshot {
        agentMemory.snapshot(agentMemory.hasAgentNotes ? memoryOwner(task)?.id : nil)
    }

    func memoryOwner(_ task: AgentTask) -> SavedWorkspace.Agent? {
        if let own = workspaceTabs.agent(for: task) { return own }
        let key = (task.runtimeThreadID ?? task.id).lowercased()
        // Start Fresh moves the profile; viewing an archived conversation of
        // that same agent must not create a second memory bucket.
        var owner: SavedWorkspace.Agent?
        for profile in workspaceTabs.agents.values where profile.history.contains(where: { $0.id.lowercased() == key }) {
            if let owner, owner.id != profile.id { return nil }
            owner = profile
        }
        return owner
    }

    func changeMemory(taskID: String, scope: AgentMemoryStore.Scope, note raw: String, forget: Bool) -> Bool {
        guard !isShuttingDown, !approvalGateBlocksInteraction, !workspaceTabs.isClosed, presentedSheet == nil,
              !isAPIProvidersPresented, primaryBrowserID == nil, !workspaceTabs.isBrowserExpanded,
              let task = selectedTask, task.id == taskID else { return false }
        let note = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard AgentMemoryStore.valid([note]) else { return false }
        var profile = memoryOwner(task)
        if scope == .agent, profile == nil {
            guard !forget, registerSubmittedTask(task.id) else { return false }
            let owner = SavedWorkspace.Agent(name: task.title)
            workspaceTabs.setAgent(owner, for: task)
            profile = owner
        } else if scope == .agent, workspaceTabs.newAgentDraft?.task.id == task.id {
            guard registerSubmittedTask(task.id) else { return false }
        }
        guard agentMemory.change(scope: scope, id: profile?.id, note: note, forget: forget) else { return false }
        memoryNotice = (taskID, (forget ? "Forgot the saved note" : "Saved memory") +
            (scope == .shared ? " for all agents on this Mac." : " for this agent."))
        return true
    }
}
