import SwiftUI

enum TaskStatus: String, CaseIterable, Codable, Sendable {
    case running
    case waiting
    case failed
    case completed
    case draft

    var label: String {
        switch self {
        case .running: "Running"
        case .waiting: "Waiting"
        case .failed: "Failed"
        case .completed: "Completed"
        case .draft: "Draft"
        }
    }

}

enum TimelineEntryKind: String, Codable, Sendable {
    case user
    case assistant
    case reasoning
    case tool
    case system

    var label: String {
        switch self {
        case .user: "You"
        case .assistant: "Kolmogor"
        case .reasoning: "Working"
        case .tool: "Tool"
        case .system: "System"
        }
    }

}

enum ToolRunStatus: String, Codable, Sendable {
    case running
    case succeeded
    case needsApproval
    case failed

    var label: String {
        switch self {
        case .running: "Running"
        case .succeeded: "Succeeded"
        case .needsApproval: "Needs approval"
        case .failed: "Failed"
        }
    }

}

struct ToolEvent: Hashable, Codable, Sendable {
    var name: String
    var summary: String
    var status: ToolRunStatus
    var input: String
    var output: String?
    var duration: TimeInterval?
    /// Set by the native command-history decoder, never inferred from tool prose.
    var recordedNonzeroExit: Int? = nil
    /// Set by ProviderCLIChats when an external ACP CLI explicitly reported a settled
    /// tool failure before shutdown/restart cancellation (never for aborted in-flight calls).
    var recordedSettledFailure: Bool? = nil
}

/// Authoritative App Server patch content, separate from the model's prose.
/// Add/delete diffs contain complete file content; update diffs are unified hunks.
struct AgentFileChange: Codable, Hashable, Sendable {
    let path: String
    let kind: String
    let movePath: String?
    let diff: String
}

struct AgentTurnDiff: Codable, Hashable, Sendable {
    let id: String
    var diff: String
}

struct ActionApprovalRequest: Identifiable, Hashable, Sendable {
    enum Kind: String, Sendable {
        case command
        case fileChange
        case computerUse

    }

    let id: String
    let taskID: AgentTask.ID?
    let kind: Kind
    let title: String
    let summary: String
    let details: String
    var requiresExplicitReview = false
}

struct TimelineEntry: Identifiable, Hashable, Codable, Sendable {
    var id: String
    var kind: TimelineEntryKind
    var title: String
    var body: String
    var timestamp: Date
    var toolEvent: ToolEvent?
    /// True only while public text or model reasoning is still provisional.
    var isStreaming: Bool
    /// Original submitted user entry for this live logical turn, including steers.
    /// Historical entries without native ownership remain ungrouped.
    var activityGroupID: String?
    /// Only explicit agent protocol phases are accepted, never inferred from text.
    var assistantPhase: String?
    /// Wall time for the completed user turn, attached only to its final reply.
    var workedForSeconds: TimeInterval?
    var fileChanges: [AgentFileChange]?
    var turnID: String?
    var images: [TimelineImage]?

    init(
        id: String = UUID().uuidString,
        kind: TimelineEntryKind,
        title: String,
        body: String,
        timestamp: Date = .now,
        toolEvent: ToolEvent? = nil,
        workedForSeconds: TimeInterval? = nil,
        isStreaming: Bool = false,
        activityGroupID: String? = nil,
        assistantPhase: String? = nil,
        fileChanges: [AgentFileChange]? = nil,
        turnID: String? = nil,
        images: [TimelineImage]? = nil
    ) {
        self.id = id
        self.kind = kind
        self.title = title
        self.body = body
        self.timestamp = timestamp
        self.toolEvent = toolEvent
        self.workedForSeconds = workedForSeconds
        self.isStreaming = isStreaming
        self.activityGroupID = activityGroupID
        self.assistantPhase = kind == .assistant ? Self.validAssistantPhase(assistantPhase) : nil
        self.fileChanges = fileChanges
        self.turnID = turnID
        self.images = images?.isEmpty == false ? images : nil
    }

    static func validAssistantPhase(_ phase: String?) -> String? {
        guard let phase, phase == "commentary" || phase == "final_answer" else { return nil }
        return phase
    }
}

/// A provider transcript created to continue an existing user conversation.
struct RuntimeHandoffOrigin: Codable, Hashable, Sendable {
    let agentID: String
    let chatID: String

    @TaskLocal static var submitting: RuntimeHandoffOrigin?
}

struct AgentTask: Identifiable, Hashable, Codable, Sendable {
    /// Foundation and the runtime serialize the same UUID with different casing.
    static func identityKey(_ id: String) -> String { UUID(uuidString: id)?.uuidString ?? id }

    func matchesAnyAgentID(in normalizedIDs: Set<String>) -> Bool {
        normalizedIDs.contains(id.lowercased()) || runtimeThreadID.map { normalizedIDs.contains($0.lowercased()) } == true
    }

    let id: String
    /// Engine thread identity survives restarts; the UI's initial task UUID does not.
    var runtimeThreadID: String?
    /// Latest turn for which the runtime can verify an interruption and settled tool state.
    var restartInterruptedTurnID: String?
    var handoffOrigin: RuntimeHandoffOrigin?
    var restartModelFromReceipt: Bool?
    var restartRequiresReceipt: Bool?
    var historyLoadError: String?
    var title: String
    var summary: String
    var status: TaskStatus
    var updatedAt: Date
    var workspace: String
    /// Optional provider-owned artifact root (e.g. ~/.gemini/antigravity-cli/brain/<session-uuid>)
    /// strictly bound to this task's session for local chat image previews.
    var artifactDirectory: String? = nil
    var model: String
    var thinkingEffort: String?
    var branch: String?
    var entries: [TimelineEntry]
    var turnDiffs: [AgentTurnDiff]

    init(
        id: String = UUID().uuidString,
        runtimeThreadID: String? = nil,
        title: String,
        summary: String,
        status: TaskStatus,
        updatedAt: Date = .now,
        workspace: String,
        model: String,
        thinkingEffort: String? = nil,
        branch: String? = nil,
        entries: [TimelineEntry] = [],
        turnDiffs: [AgentTurnDiff] = []
    ) {
        self.id = id
        self.runtimeThreadID = runtimeThreadID
        self.title = title
        self.summary = summary
        self.status = status
        self.updatedAt = updatedAt
        self.workspace = workspace
        self.model = model
        self.thinkingEffort = thinkingEffort
        self.branch = branch
        self.entries = entries
        self.turnDiffs = turnDiffs
    }

    func withID(_ newID: String) -> AgentTask {
        guard newID != id else { return self }
        var copy = AgentTask(
            id: newID,
            runtimeThreadID: runtimeThreadID,
            title: title,
            summary: summary,
            status: status,
            updatedAt: updatedAt,
            workspace: workspace,
            model: model,
            thinkingEffort: thinkingEffort,
            branch: branch,
            entries: entries,
            turnDiffs: turnDiffs
        )
        copy.restartInterruptedTurnID = restartInterruptedTurnID
        copy.restartModelFromReceipt = restartModelFromReceipt
        copy.restartRequiresReceipt = restartRequiresReceipt
        copy.handoffOrigin = handoffOrigin
        copy.historyLoadError = historyLoadError
        copy.artifactDirectory = artifactDirectory
        return copy
    }
}

/// Unsent, app-session-local follow-ups. They are not transcript messages until
/// dispatched, and cannot be edited or reordered while delivery is in flight.
struct QueuedPrompt: Identifiable, Equatable, Codable, Sendable {
    struct ImageAttachment: Codable, Equatable, Sendable {
        let id: UUID
        let mime: String
        let modelID: String
    }
    var imageAttachment: ImageAttachment?
    enum Status: String, Codable, Sendable {
        case queued, editing, sending, failed
    }

    let id: String
    var text: String
    var status: Status = .queued
    var error: String?
    /// Nil remains conservative for older snapshots and uncertain acknowledgements.
    var deliveryUncertain: Bool?
    /// Optional remote model identifier captured when queued from another device.
    var model: String? = nil

    init(id: String = UUID().uuidString, text: String, model: String? = nil) {
        self.id = id
        self.text = text
        self.model = model
    }
}

struct PromptReceipt: Equatable, Codable, Sendable {
    let id: String
    let taskID: String
    let accepted: Bool
    let revision: UInt64
    var error: String? = nil
}

enum AppAppearance: String, CaseIterable, Identifiable, Sendable {
    case system
    case light
    case dark

    var id: String { rawValue }

    var label: String {
        rawValue.capitalized
    }

    var colorScheme: ColorScheme? {
        switch self {
        case .system: nil
        case .light: .light
        case .dark: .dark
        }
    }
}

enum SheetDestination: String, Identifiable, Sendable {
    case settings

    var id: String { rawValue }
}
