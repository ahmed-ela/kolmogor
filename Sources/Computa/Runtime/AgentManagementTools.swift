import Foundation

/// Model-facing native tool contract allowing Kolmogor agents to manage agents
/// (list, create, rename, delete) and customize their profile pictures (upload/edit/delete).
enum AgentManagementTools {
    enum ValidationError: LocalizedError, Equatable {
        case unknownTool(String)
        case invalidArguments(String)

        var errorDescription: String? {
            switch self {
            case .unknownTool(let name): "Unknown agent management tool: \(name)."
            case .invalidArguments(let detail): detail
            }
        }
    }

    static let names: Set<String> = [
        "agent_list",
        "agent_create",
        "agent_select",
        "agent_start_fresh",
        "agent_rename",
        "agent_delete",
        "agent_set_avatar",
        "agent_delete_avatar",
    ]

    static func definitions() -> [[String: Any]] {
        [
            [
                "type": "function",
                "name": "agent_list",
                "description": "List all Kolmogor agents (chat threads) with their IDs, names, instructions, status, avatar status/path, and which agent is currently active.",
                "inputSchema": [
                    "type": "object",
                    "properties": [String: Any](),
                    "additionalProperties": false,
                ],
            ],
            [
                "type": "function",
                "name": "agent_create",
                "description": "Create a new Kolmogor agent (chat thread) with an optional name, instructions, initial profile picture (from local file path, base64 image, or inline SVG), and optional selection.",
                "inputSchema": [
                    "type": "object",
                    "properties": [
                        "name": ["type": "string", "description": "Display name for the new agent (single line, up to 256 bytes)."],
                        "instructions": ["type": "string", "description": "Standing instructions for the new agent (up to 4096 bytes)."],
                        "avatar_path": ["type": "string", "description": "Local file path to a PNG, JPEG, WebP, GIF, TIFF, HEIC, or SVG image to use as the agent's profile picture."],
                        "avatar_base64": ["type": "string", "description": "Base64-encoded image bytes (or data:image/... URI) for the agent's profile picture."],
                        "avatar_svg": ["type": "string", "description": "Inline <svg>...</svg> markup rendered as the agent's profile picture."],
                        "select": ["type": "boolean", "description": "If true, switch the active UI selection to the newly created agent. Defaults to false."],
                    ],
                    "additionalProperties": false,
                ],
            ],
            [
                "type": "function",
                "name": "agent_select",
                "description": "Switch Kolmogor's active UI selection to an existing agent (live or saved chat) by agent_id.",
                "inputSchema": [
                    "type": "object",
                    "properties": [
                        "agent_id": ["type": "string", "description": "ID of the agent to select and focus in the UI."],
                    ],
                    "required": ["agent_id"],
                    "additionalProperties": false,
                ],
            ],
            [
                "type": "function",
                "name": "agent_start_fresh",
                "description": "Start a fresh empty conversation thread inside an existing Kolmogor agent while preserving its display name, standing instructions, custom avatar, and prior conversation history. Defaults to the current agent when agent_id is omitted.",
                "inputSchema": [
                    "type": "object",
                    "properties": [
                        "agent_id": ["type": "string", "description": "ID of the agent to start a fresh conversation for. Omit to target the current agent."],
                        "select": ["type": "boolean", "description": "Whether to focus the fresh conversation in the UI (defaults to true if the target agent was selected, otherwise false)."],
                    ],
                    "additionalProperties": false,
                ],
            ],
            [
                "type": "function",
                "name": "agent_rename",
                "description": "Rename a Kolmogor agent and optionally update its standing instructions. Defaults to the current agent when agent_id is omitted.",
                "inputSchema": [
                    "type": "object",
                    "properties": [
                        "agent_id": ["type": "string", "description": "ID of the agent to rename. Omit to rename the current agent."],
                        "name": ["type": "string", "description": "New single-line display name for the agent (up to 256 bytes)."],
                        "instructions": ["type": "string", "description": "Optional updated standing instructions (up to 4096 bytes)."],
                    ],
                    "required": ["name"],
                    "additionalProperties": false,
                ],
            ],
            [
                "type": "function",
                "name": "agent_delete",
                "description": "Permanently delete a Kolmogor agent (chat thread) and its custom profile picture by agent_id.",
                "inputSchema": [
                    "type": "object",
                    "properties": [
                        "agent_id": ["type": "string", "description": "ID of the agent to permanently delete."],
                    ],
                    "required": ["agent_id"],
                    "additionalProperties": false,
                ],
            ],
            [
                "type": "function",
                "name": "agent_set_avatar",
                "description": "Upload, set, or replace a Kolmogor agent's profile picture (PFP) using a local image file path, base64 image data, or inline SVG markup. Defaults to the current agent when agent_id is omitted.",
                "inputSchema": [
                    "type": "object",
                    "properties": [
                        "agent_id": ["type": "string", "description": "ID of the agent whose profile picture to update. Omit to update the current agent."],
                        "image_path": ["type": "string", "description": "Local file path to a PNG, JPEG, WebP, GIF, TIFF, HEIC, or SVG image."],
                        "image_base64": ["type": "string", "description": "Base64-encoded image bytes (or data:image/... URI)."],
                        "svg": ["type": "string", "description": "Inline <svg>...</svg> markup to render as a crisp square profile picture."],
                    ],
                    "additionalProperties": false,
                ],
            ],
            [
                "type": "function",
                "name": "agent_delete_avatar",
                "description": "Delete a Kolmogor agent's custom profile picture (PFP), resetting it to the default robot placeholder icon. Defaults to the current agent when agent_id is omitted.",
                "inputSchema": [
                    "type": "object",
                    "properties": [
                        "agent_id": ["type": "string", "description": "ID of the agent whose custom avatar to remove. Omit to reset the current agent."],
                    ],
                    "additionalProperties": false,
                ],
            ],
        ]
    }

    static func validate(tool: String, arguments: [String: Any]) throws {
        guard names.contains(tool) else { throw ValidationError.unknownTool(tool) }
        let allowed: Set<String>
        switch tool {
        case "agent_list":
            allowed = []
        case "agent_create":
            allowed = ["name", "instructions", "avatar_path", "avatar_base64", "avatar_svg", "select"]
        case "agent_select":
            allowed = ["agent_id"]
        case "agent_start_fresh":
            allowed = ["agent_id", "select"]
        case "agent_rename":
            allowed = ["agent_id", "name", "instructions"]
        case "agent_delete":
            allowed = ["agent_id"]
        case "agent_set_avatar":
            allowed = ["agent_id", "image_path", "image_base64", "svg"]
        case "agent_delete_avatar":
            allowed = ["agent_id"]
        default:
            throw ValidationError.unknownTool(tool)
        }
        for key in arguments.keys where !allowed.contains(key) {
            throw ValidationError.invalidArguments("Unexpected argument '\(key)' for \(tool).")
        }
        func requireNonEmptyString(_ key: String) throws -> String {
            guard let raw = arguments[key] as? String else {
                throw ValidationError.invalidArguments("'\(key)' must be a non-empty string.")
            }
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else {
                throw ValidationError.invalidArguments("'\(key)' must not be empty.")
            }
            return trimmed
        }
        func checkOptionalString(_ key: String) throws {
            guard let raw = arguments[key], !(raw is NSNull) else { return }
            guard raw is String else {
                throw ValidationError.invalidArguments("'\(key)' must be a string.")
            }
        }
        func checkOptionalBool(_ key: String) throws {
            guard let raw = arguments[key], !(raw is NSNull) else { return }
            guard let number = raw as? NSNumber, CFGetTypeID(number) == CFBooleanGetTypeID() else {
                throw ValidationError.invalidArguments("'\(key)' must be a boolean.")
            }
        }
        switch tool {
        case "agent_list":
            break
        case "agent_create":
            try checkOptionalString("name")
            try checkOptionalString("instructions")
            try checkOptionalString("avatar_path")
            try checkOptionalString("avatar_base64")
            try checkOptionalString("avatar_svg")
            try checkOptionalBool("select")
            let sources = ["avatar_path", "avatar_base64", "avatar_svg"].filter {
                guard let value = arguments[$0] as? String else { return false }
                return !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            }
            if sources.count > 1 {
                throw ValidationError.invalidArguments("Provide at most one of avatar_path, avatar_base64, or avatar_svg.")
            }
        case "agent_select":
            _ = try requireNonEmptyString("agent_id")
        case "agent_start_fresh":
            try checkOptionalString("agent_id")
            try checkOptionalBool("select")
        case "agent_rename":
            try checkOptionalString("agent_id")
            let name = try requireNonEmptyString("name")
            guard name.utf8.count <= 256, !name.contains(where: \.isNewline) else {
                throw ValidationError.invalidArguments("'name' must be a single line up to 256 bytes.")
            }
            try checkOptionalString("instructions")
            if let instructions = arguments["instructions"] as? String, instructions.utf8.count > 4096 {
                throw ValidationError.invalidArguments("'instructions' must be 4096 bytes or fewer.")
            }
        case "agent_delete":
            _ = try requireNonEmptyString("agent_id")
        case "agent_set_avatar":
            try checkOptionalString("agent_id")
            try checkOptionalString("image_path")
            try checkOptionalString("image_base64")
            try checkOptionalString("svg")
            let sources = ["image_path", "image_base64", "svg"].filter {
                guard let value = arguments[$0] as? String else { return false }
                return !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            }
            guard sources.count == 1 else {
                throw ValidationError.invalidArguments("Provide exactly one of image_path, image_base64, or svg.")
            }
        case "agent_delete_avatar":
            try checkOptionalString("agent_id")
        default:
            break
        }
    }
}

/// Bridges native runtime tool calls (`agent_*`) onto `AppState` on the main actor.
actor AgentManagementToolController {
    typealias Handler = @MainActor @Sendable (_ tool: String, _ argumentsData: Data, _ callingTaskID: AgentTask.ID?) async throws -> String

    private let handler: Handler

    init(handler: @escaping Handler) {
        self.handler = handler
    }

    nonisolated func execute(tool: String, arguments: [String: Any], callingTaskID: AgentTask.ID?) async throws -> String {
        try AgentManagementTools.validate(tool: tool, arguments: arguments)
        let data = try JSONSerialization.data(withJSONObject: arguments, options: [.sortedKeys])
        return try await execute(tool: tool, argumentsData: data, callingTaskID: callingTaskID)
    }

    func execute(tool: String, argumentsData: Data, callingTaskID: AgentTask.ID?) async throws -> String {
        guard let object = try JSONSerialization.jsonObject(with: argumentsData) as? [String: Any] else {
            throw AgentManagementTools.ValidationError.invalidArguments("Arguments must be a JSON object.")
        }
        try AgentManagementTools.validate(tool: tool, arguments: object)
        let normalized = try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
        return try await handler(tool, normalized, callingTaskID)
    }
}
