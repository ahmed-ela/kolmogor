import CoreFoundation
import Foundation

/// Native tool definitions and validation for controlling Kolmogor's visible
/// built-in browser interface (tabs, navigation controls, pinning, and pane visibility).
/// Pairs with `EmbeddedBrowserTools` (`browser_tabs`, `browser_bind`, `browser_read`,
/// `browser_click`, `browser_fill`, `browser_wait`, `browser_navigate`) for reading
/// and interacting with webpage content inside any visible tab.
enum WorkspaceBrowserTools {
    enum ValidationError: LocalizedError, Equatable, Sendable {
        case unknownTool(String)
        case invalidArguments(String)

        var errorDescription: String? {
            switch self {
            case .unknownTool(let name): "Unknown built-in browser UI tool: \(name)"
            case .invalidArguments(let detail): detail
            }
        }
    }

    static let names: Set<String> = [
        "browser_tab_list",
        "browser_tab_create",
        "browser_tab_select",
        "browser_tab_close",
        "browser_tab_navigate",
        "browser_tab_pin",
        "browser_tab_reopen",
        "browser_tab_reorder",
        "browser_pane",
    ]

    static func requiresApproval(tool _: String) -> Bool {
        false
    }

    static func definitions() -> [[String: Any]] {
        [
            [
                "type": "function",
                "name": "browser_tab_list",
                "description": "List all visible tabs in Kolmogor's built-in browser UI in display order, along with active tab, pinned state, busy status (whether leased by another active agent task), back/forward availability, and whether the built-in browser pane is open. Returned tab_id values match browser_tabs/browser_bind for reading and interacting with page content.",
                "inputSchema": [
                    "type": "object",
                    "additionalProperties": false,
                    "properties": [String: Any](),
                    "required": [String](),
                ],
            ],
            [
                "type": "function",
                "name": "browser_tab_create",
                "description": "Create a persistent visible tab in Kolmogor's built-in browser tab bar (unlike browser_open, this tab stays open in the user's browser UI after the turn ends). Optionally navigate to an HTTP/HTTPS URL, focus the tab, open the built-in browser pane, or pin the tab. Returns ready_timed_out=true if initial page load was still in progress after the 4s wait. To read or interact with the tab's webpage DOM afterwards, call browser_tabs then browser_bind(tab_id), browser_read, browser_click, or browser_fill.",
                "inputSchema": [
                    "type": "object",
                    "additionalProperties": false,
                    "properties": [
                        "url": [
                            "type": "string",
                            "description": "Optional HTTP or HTTPS URL to open in the new tab. Omit to open a blank new tab.",
                            "minLength": 1,
                        ],
                        "select": [
                            "type": "boolean",
                            "description": "Whether to focus/select the newly created tab (defaults to true).",
                        ],
                        "show_browser": [
                            "type": "boolean",
                            "description": "Whether to open/show the built-in browser pane (defaults to true).",
                        ],
                        "pinned": [
                            "type": "boolean",
                            "description": "Whether to pin the newly created browser tab (defaults to false).",
                        ],
                    ],
                    "required": [String](),
                ],
            ],
            [
                "type": "function",
                "name": "browser_tab_select",
                "description": "Switch to and focus an existing visible tab in Kolmogor's built-in browser UI by its tab_id.",
                "inputSchema": [
                    "type": "object",
                    "additionalProperties": false,
                    "properties": [
                        "tab_id": [
                            "type": "string",
                            "description": "The tab_id (from browser_tab_list, browser_tab_create, or browser_tabs) to activate.",
                            "minLength": 1,
                        ],
                        "show_browser": [
                            "type": "boolean",
                            "description": "Whether to ensure the built-in browser pane is visible (defaults to true).",
                        ],
                    ],
                    "required": ["tab_id"],
                ],
            ],
            [
                "type": "function",
                "name": "browser_tab_close",
                "description": "Close a visible tab in Kolmogor's built-in browser UI. Omit tab_id to close the currently selected browser tab. Dedicated provider sign-in tabs and tabs actively leased by another agent task cannot be closed.",
                "inputSchema": [
                    "type": "object",
                    "additionalProperties": false,
                    "properties": [
                        "tab_id": [
                            "type": "string",
                            "description": "Optional tab_id to close. Defaults to the currently selected visible browser tab.",
                            "minLength": 1,
                        ],
                    ],
                    "required": [String](),
                ],
            ],
            [
                "type": "function",
                "name": "browser_tab_navigate",
                "description": "Control browser navigation on a visible built-in browser tab: load a URL, go back, go forward, or reload. Omit tab_id to target the currently selected browser tab. Tabs actively leased by another agent task cannot be navigated. Returns ready_timed_out=true if navigation was still loading after the 4s wait.",
                "inputSchema": [
                    "type": "object",
                    "additionalProperties": false,
                    "properties": [
                        "tab_id": [
                            "type": "string",
                            "description": "Optional tab_id to navigate. Defaults to the currently selected visible browser tab.",
                            "minLength": 1,
                        ],
                        "action": [
                            "type": "string",
                            "enum": ["url", "back", "forward", "reload"],
                            "description": "Navigation command: 'url' (requires url), 'back', 'forward', or 'reload'.",
                        ],
                        "url": [
                            "type": "string",
                            "description": "HTTP or HTTPS URL to load (required when action is 'url'; omit otherwise).",
                            "minLength": 1,
                        ],
                        "select": [
                            "type": "boolean",
                            "description": "Whether to focus the target tab (defaults to false).",
                        ],
                        "show_browser": [
                            "type": "boolean",
                            "description": "Whether to show the built-in browser pane (defaults to false).",
                        ],
                    ],
                    "required": ["action"],
                ],
            ],
            [
                "type": "function",
                "name": "browser_tab_pin",
                "description": "Pin or unpin a visible tab in Kolmogor's built-in browser UI.",
                "inputSchema": [
                    "type": "object",
                    "additionalProperties": false,
                    "properties": [
                        "tab_id": [
                            "type": "string",
                            "description": "The tab_id of the visible browser tab.",
                            "minLength": 1,
                        ],
                        "pinned": [
                            "type": "boolean",
                            "description": "True to pin the tab, false to unpin it.",
                        ],
                    ],
                    "required": ["tab_id", "pinned"],
                ],
            ],
            [
                "type": "function",
                "name": "browser_tab_reopen",
                "description": "Reopen the most recently closed visible tab in Kolmogor's built-in browser UI (equivalent to Cmd+Shift+T for browser tabs).",
                "inputSchema": [
                    "type": "object",
                    "additionalProperties": false,
                    "properties": [
                        "show_browser": [
                            "type": "boolean",
                            "description": "Whether to show the built-in browser pane after reopening the tab (defaults to true).",
                        ],
                    ],
                    "required": [String](),
                ],
            ],
            [
                "type": "function",
                "name": "browser_tab_reorder",
                "description": "Move a visible tab in Kolmogor's built-in browser UI to a 0-based display index within its pinned or unpinned section.",
                "inputSchema": [
                    "type": "object",
                    "additionalProperties": false,
                    "properties": [
                        "tab_id": [
                            "type": "string",
                            "description": "The tab_id of the visible browser tab to move.",
                            "minLength": 1,
                        ],
                        "index": [
                            "type": "integer",
                            "minimum": 0,
                            "description": "0-based target display index within the window's browser tabs (must stay within the tab's pinned or unpinned section).",
                        ],
                    ],
                    "required": ["tab_id", "index"],
                ],
            ],
            [
                "type": "function",
                "name": "browser_pane",
                "description": "Show or hide Kolmogor's built-in browser side pane.",
                "inputSchema": [
                    "type": "object",
                    "additionalProperties": false,
                    "properties": [
                        "visible": [
                            "type": "boolean",
                            "description": "True to show the built-in browser pane, false to hide it.",
                        ],
                    ],
                    "required": ["visible"],
                ],
            ],
        ]
    }

    static func validate(tool: String, arguments: [String: Any]) throws {
        guard names.contains(tool) else { throw ValidationError.unknownTool(tool) }
        let allowed: Set<String>
        switch tool {
        case "browser_tab_list": allowed = []
        case "browser_tab_create": allowed = ["url", "select", "show_browser", "pinned"]
        case "browser_tab_select": allowed = ["tab_id", "show_browser"]
        case "browser_tab_close": allowed = ["tab_id"]
        case "browser_tab_navigate": allowed = ["tab_id", "action", "url", "select", "show_browser"]
        case "browser_tab_pin": allowed = ["tab_id", "pinned"]
        case "browser_tab_reopen": allowed = ["show_browser"]
        case "browser_tab_reorder": allowed = ["tab_id", "index"]
        case "browser_pane": allowed = ["visible"]
        default: throw ValidationError.unknownTool(tool)
        }
        let unknown = Set(arguments.keys).subtracting(allowed)
        guard unknown.isEmpty else {
            throw ValidationError.invalidArguments("Unexpected argument(s): \(unknown.sorted().joined(separator: ", ")).")
        }

        func checkOptionalBool(_ key: String) throws {
            guard let raw = arguments[key], !(raw is NSNull) else { return }
            guard let number = raw as? NSNumber, CFGetTypeID(number) == CFBooleanGetTypeID() else {
                throw ValidationError.invalidArguments("'\(key)' must be a boolean.")
            }
        }
        func requireBool(_ key: String) throws {
            guard let raw = arguments[key],
                  let number = raw as? NSNumber,
                  CFGetTypeID(number) == CFBooleanGetTypeID() else {
                throw ValidationError.invalidArguments("'\(key)' must be a boolean.")
            }
        }
        func requireNonNegativeInt(_ key: String) throws {
            guard let raw = arguments[key],
                  let number = raw as? NSNumber,
                  CFGetTypeID(number) != CFBooleanGetTypeID(),
                  floor(number.doubleValue) == number.doubleValue,
                  number.intValue >= 0 else {
                throw ValidationError.invalidArguments("'\(key)' must be a non-negative integer.")
            }
        }
        func validateTabID(_ key: String, required: Bool) throws {
            guard let raw = arguments[key], !(raw is NSNull) else {
                if required { throw ValidationError.invalidArguments("'\(key)' is required.") }
                return
            }
            guard let str = raw as? String else {
                throw ValidationError.invalidArguments("'\(key)' must be a string.")
            }
            let trimmed = str.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, UUID(uuidString: trimmed) != nil else {
                throw ValidationError.invalidArguments("'\(key)' must be an exact observed browser tab UUID.")
            }
        }
        func validateURL(_ raw: Any?, required: Bool) throws {
            guard let raw, !(raw is NSNull) else {
                if required { throw ValidationError.invalidArguments("'url' is required when action is 'url'.") }
                return
            }
            guard let str = raw as? String else {
                throw ValidationError.invalidArguments("'url' must be a string.")
            }
            let trimmed = str.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, trimmed.utf8.count <= 2_048,
                  let url = URL(string: trimmed),
                  ["http", "https"].contains(url.scheme?.lowercased() ?? "") else {
                throw ValidationError.invalidArguments("'url' must be a valid HTTP or HTTPS URL.")
            }
            try EmbeddedBrowserURLPolicy.validate(url)
        }

        switch tool {
        case "browser_tab_list":
            break
        case "browser_tab_create":
            try validateURL(arguments["url"], required: false)
            try checkOptionalBool("select")
            try checkOptionalBool("show_browser")
            try checkOptionalBool("pinned")
        case "browser_tab_select":
            try validateTabID("tab_id", required: true)
            try checkOptionalBool("show_browser")
        case "browser_tab_close":
            try validateTabID("tab_id", required: false)
        case "browser_tab_navigate":
            try validateTabID("tab_id", required: false)
            guard let action = arguments["action"] as? String,
                  ["url", "back", "forward", "reload"].contains(action) else {
                throw ValidationError.invalidArguments("'action' must be one of: url, back, forward, reload.")
            }
            if action == "url" {
                try validateURL(arguments["url"], required: true)
            } else if arguments["url"] != nil, !(arguments["url"] is NSNull) {
                throw ValidationError.invalidArguments("'url' is only allowed when action is 'url'.")
            }
            try checkOptionalBool("select")
            try checkOptionalBool("show_browser")
        case "browser_tab_pin":
            try validateTabID("tab_id", required: true)
            try requireBool("pinned")
        case "browser_tab_reopen":
            try checkOptionalBool("show_browser")
        case "browser_tab_reorder":
            try validateTabID("tab_id", required: true)
            try requireNonNegativeInt("index")
        case "browser_pane":
            try requireBool("visible")
        default:
            break
        }
    }
}

/// Bridges native runtime tool calls (`browser_tab_*`, `browser_pane`) onto `AppState` on the main actor.
actor WorkspaceBrowserToolController {
    typealias Handler = @MainActor @Sendable (_ tool: String, _ argumentsData: Data, _ callingTaskID: AgentTask.ID?) async throws -> String

    private let handler: Handler

    init(handler: @escaping Handler) {
        self.handler = handler
    }

    func execute(tool: String, argumentsData: Data, callingTaskID: AgentTask.ID?) async throws -> String {
        guard let object = try JSONSerialization.jsonObject(with: argumentsData) as? [String: Any] else {
            throw WorkspaceBrowserTools.ValidationError.invalidArguments("Arguments must be a JSON object.")
        }
        try WorkspaceBrowserTools.validate(tool: tool, arguments: object)
        let normalized = try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
        return try await handler(tool, normalized, callingTaskID)
    }
}
