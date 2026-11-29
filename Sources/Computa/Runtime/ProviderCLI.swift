import Foundation

/// Agent Client Protocol over stdio. The publisher's CLI owns its login.
enum ProviderCLI: String, CaseIterable, Sendable, Codable {
    case antigravity, qwen, kimi, opencode, claude

    var name: String {
        switch self {
        case .antigravity: "Antigravity CLI"
        case .qwen: "Qwen Code"
        case .kimi: "Kimi Code"
        case .opencode: "OpenCode"
        case .claude: "Claude Code"
        }
    }

    var executable: String {
        switch self {
        case .antigravity: "agy"
        case .claude: "claude-agent-acp"
        default: rawValue
        }
    }

    var arguments: [String] {
        switch self {
        case .qwen: ["--acp"]
        case .claude: []
        default: ["acp"]
        }
    }

    var route: String { "cli/" + rawValue }
    var modelID: String { route + "/default" }

    init?(modelID: String) {
        let parts = modelID.split(separator: "/", omittingEmptySubsequences: false)
        guard parts.count >= 3, parts[0] == "cli" else { return nil }
        guard (parts.count == 3 && parts[2] == "default") || (parts[2] == "model" && Self.slug(modelID) != nil) else { return nil }
        self.init(rawValue: String(parts[1]))
    }

    static func slug(_ id: String) -> String? {
        let parts = id.split(separator: "/", maxSplits: 3, omittingEmptySubsequences: false)
        guard parts.count == 4, parts[0] == "cli", parts[2] == "model", ProviderCLI(rawValue: String(parts[1])) != nil,
              !parts[3].isEmpty, parts[3].utf8.count <= 512, !parts[3].unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) else { return nil }
        return String(parts[3])
    }

    static func conversationProvider(for modelID: String) -> Self? {
        guard let provider = Self(modelID: modelID), let slug = slug(modelID), slug != "default" else { return nil }
        switch provider {
        case .antigravity: return slug.hasPrefix("gemini-") ? provider : nil
        case .claude: return provider
        default: return nil
        }
    }

    var option: LocalModelOption {
        LocalModelOption(id: modelID, label: name + " / CLI default",
                         detail: "Uses the model, account and tool permissions configured in " + name + ".", highMemory: false)
    }

    static func directories(home: URL = FileManager.default.homeDirectoryForCurrentUser) -> [String] {
        [home.appendingPathComponent(".local/bin").path, "/opt/homebrew/bin", "/usr/local/bin",
         home.appendingPathComponent(".kimi-code/bin").path, home.appendingPathComponent(".opencode/bin").path,
         home.appendingPathComponent(".bun/bin").path, "/usr/bin", "/bin"]
    }

    static func locate(_ executable: String, directories: [String] = directories()) -> URL? {
        directories.lazy.map { URL(fileURLWithPath: $0).appendingPathComponent(executable) }.first {
            var directory: ObjCBool = false
            return FileManager.default.fileExists(atPath: $0.path, isDirectory: &directory)
                && !directory.boolValue && FileManager.default.isExecutableFile(atPath: $0.path)
        }
    }
}

/// Supports both ACP's current config controls and the earlier session model list.
struct AgentCLIModels {
    let configID: String?
    let currentValue: String?
    let entries: [(id: String, label: String)]

    init(session: [String: Any]) {
        let config = (session["configOptions"] as? [[String: Any]])?.first {
            $0["category"] as? String == "model" || $0["id"] as? String == "model"
        }
        func flatten(_ rows: [[String: Any]]) -> [(String, String)] {
            rows.flatMap { row -> [(String, String)] in
                if let group = row["options"] as? [[String: Any]] { return flatten(group) }
                guard let id = row["value"] as? String, !id.isEmpty else { return [] }
                return [(id, row["name"] as? String ?? id)]
            }
        }
        let modern = flatten(config?["options"] as? [[String: Any]] ?? [])
        if !modern.isEmpty, let id = config?["id"] as? String {
            configID = id
            currentValue = config?["currentValue"] as? String
            entries = modern
        } else {
            configID = nil
            let legacy = session["models"] as? [String: Any]
            currentValue = legacy?["currentModelId"] as? String
            entries = (legacy?["availableModels"] as? [[String: Any]] ?? []).compactMap { row in
                guard let id = row["modelId"] as? String else { return nil }
                return (id, row["name"] as? String ?? id)
            }
        }
    }
}

/// Parses ACP's standardized `thought_level` config option (used by Antigravity CLI, Claude Code, etc.).
struct AgentCLIThinkingEffort: Equatable, Sendable {
    let configID: String
    let values: [String]
    let defaultValue: String?
    let currentValue: String?
    let providerDefaultValue: String?

    init?(configOptions: [[String: Any]]) {
        let control = configOptions.first { $0["category"] as? String == "thought_level" }
            ?? configOptions.first { ["thought_level", "effort"].contains($0["id"] as? String ?? "") }
        guard let control, let id = control["id"] as? String, !id.isEmpty else { return nil }
        func flatten(_ rows: [[String: Any]]) -> [String] {
            rows.flatMap { row -> [String] in
                if let group = row["options"] as? [[String: Any]] { return flatten(group) }
                guard let value = row["value"] as? String, !value.isEmpty, value.utf8.count <= 128,
                      !value.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) else { return [] }
                return [value]
            }
        }
        var seen = Set<String>()
        let raw = flatten(control["options"] as? [[String: Any]] ?? []).filter { seen.insert($0).inserted }
        let sentinel = raw.first { $0 == "default" }
        let explicit = raw.filter { $0 != "default" }
        guard !explicit.isEmpty else { return nil }
        let current = control["currentValue"] as? String
        configID = id
        values = explicit
        providerDefaultValue = sentinel
        currentValue = current
        defaultValue = current.flatMap { explicit.contains($0) ? $0 : nil }
    }

    init?(session: [String: Any]) {
        guard let options = session["configOptions"] as? [[String: Any]] else { return nil }
        self.init(configOptions: options)
    }
}
