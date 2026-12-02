import Foundation
import CoreFoundation

enum CLIQuotaReader {
    typealias Bucket = CodexCLIUsage.Bucket
    typealias Window = CodexCLIUsage.Window
    typealias Object = [String: Any]
    typealias Failure = CLIQuotaCommand.Failure

    static func read(_ model: String, directory: String? = nil) async throws -> [Bucket] {
        guard let provider = ProviderCLI(modelID: model) else { throw Failure.unavailable }
        let slug = ProviderCLI.slug(model)
        let workspace = directory.flatMap { path -> URL? in
            guard path.hasPrefix("/") else { return nil }
            var isDirectory: ObjCBool = false
            guard FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory), isDirectory.boolValue else { return nil }
            return URL(fileURLWithPath: path, isDirectory: true)
        }
        switch provider {
        case .claude:
            let request = Data(#"{"type":"control_request","request_id":"usage","request":{"subtype":"get_usage","skip_behaviors":true}}"#.utf8) + Data([10])
            return try await CLIQuotaCommand.withOutput("claude", ["-p", "--input-format", "stream-json", "--output-format", "stream-json", "--verbose",
                "--no-session-persistence", "--tools", "", "--strict-mcp-config", "--disable-slash-commands",
                "--setting-sources", "user,project,local", "--settings", #"{"disableAllHooks":true}"#], input: request, accountDirectory: workspace) {
                for line in $0.split(separator: 10) {
                    guard let message = try? object(Data(line)), message["type"] as? String == "control_response",
                          let frame = message["response"] as? Object, frame["request_id"] as? String == "usage",
                          frame["subtype"] as? String == "success", let usage = frame["response"] as? Object else { continue }
                    return claude(usage, slug: slug)
                }
                throw Failure.unavailable
            }
        case .antigravity:
            var selected = slug
            if selected == nil || selected == "default" {
                selected = try await CLIQuotaCommand.withOutput("agy", ["-p", "/model", "--output-format", "json"]) {
                    try googleCommand($0, "model")["id"] as? String
                }
            }
            guard let selected else { return [] }
            return try await CLIQuotaCommand.withOutput("agy", ["-p", "/usage", "--output-format", "json"]) {
                try antigravity(googleCommand($0, "usage"), slug: selected)
            }
        case .kimi:
            return try await KimiCLIQuota.read(slug, directory: workspace)
        case .opencode:
            guard let directory, directory.hasPrefix("/") else { return [] }
            let location = URL(fileURLWithPath: directory).standardizedFileURL.resolvingSymlinksInPath()
            func endpoint(_ path: String) -> String {
                var parts = URLComponents()
                parts.path = path
                parts.queryItems = [URLQueryItem(name: "location[directory]", value: location.path)]
                return parts.string!
            }
            @Sendable func scoped(_ data: Data) throws -> Object {
                let response = try object(data)
                guard let reported = (response["location"] as? Object)?["directory"] as? String,
                      URL(fileURLWithPath: reported).standardizedFileURL.resolvingSymlinksInPath().path == location.path
                else { throw Failure.unavailable }
                return response
            }
            var selected = slug
            if selected == nil || selected == "default" {
                selected = try await CLIQuotaCommand.withOutput("opencode", ["api", "GET", endpoint("/api/model/default")]) {
                    guard let row = try scoped($0)["data"] as? Object, let provider = row["providerID"] as? String,
                          let model = row["modelID"] as? String else { return nil as String? }
                    return provider + "/" + model
                }
            }
            guard let selected, selected.hasPrefix("opencode/") || selected.hasPrefix("opencode-go/") else { return [] }
            let paidGo: Bool
            if selected.hasPrefix("opencode-go/") {
                paidGo = try await CLIQuotaCommand.withOutput("opencode", ["api", "GET", endpoint("/api/model")]) {
                    let rows = try scoped($0)["data"] as? [Object] ?? []
                    let row = rows.first { ($0["providerID"] as? String ?? "") + "/" + ($0["modelID"] as? String ?? "") == selected }
                    return (row?["cost"] as? [Object])?.contains { (number($0["input"]) ?? 0) > 0 } == true
                }
            } else { paidGo = false }
            return try await CLIQuotaCommand.withOutput("opencode", ["api", "GET", endpoint("/api/experimental/usage/limits")]) {
                try openCode(scoped($0), slug: selected, paidGo: paidGo)
            }
        case .qwen:
            // Qwen's usage dashboard counts local requests and tokens. It supplies no plan denominator.
            return []
        }
    }

    static func object(_ data: Data) throws -> Object {
        guard let object = try JSONSerialization.jsonObject(with: data) as? Object else { throw Failure.unavailable }
        return object
    }

    static func number(_ value: Any?) -> Double? {
        guard let value = value as? NSNumber, CFGetTypeID(value) != CFBooleanGetTypeID(), value.doubleValue.isFinite else { return nil }
        return value.doubleValue
    }

    static func window(_ used: Double?, minutes: Int?, reset: Any?) -> Window? {
        guard let used, (0...100).contains(used) else { return nil }
        let seconds: Int?
        if let raw = reset as? String {
            guard let date = (try? Date(raw, strategy: .iso8601.time(includingFractionalSeconds: true))) ?? (try? Date(raw, strategy: .iso8601))
            else { return nil }
            seconds = Int(date.timeIntervalSince1970)
        } else if let millis = number(reset), (0...8.64e15).contains(millis) { seconds = Int(millis / 1000) }
        else if reset == nil || reset is NSNull { seconds = nil }
        else { return nil }
        return Window(usedPercent: Int(used.rounded()), windowDurationMins: minutes, resetsAt: seconds)
    }

    static func bucket(_ id: String, _ label: String, _ primary: Window?, _ secondary: Window? = nil) -> Bucket? {
        guard primary != nil || secondary != nil else { return nil }
        return Bucket(id: id, label: label, primary: primary, secondary: secondary)
    }

    static func claude(_ usage: Object, slug: String?) -> [Bucket] {
        guard usage["rate_limits_available"] as? Bool == true, let limits = usage["rate_limits"] as? Object else { return [] }
        func read(_ row: Object?, _ minutes: Int) -> Window? {
            window(number(row?["utilization"]), minutes: minutes, reset: row?["resets_at"])
        }
        var buckets = [bucket("plan", "Plan", read(limits["five_hour"] as? Object, 300), read(limits["seven_day"] as? Object, 10080))].compactMap { $0 }
        let parts = Set((slug ?? "").lowercased().split(separator: "-").map(String.init))
        for family in ["opus", "sonnet"] where parts.contains(family) {
            if let value = bucket(family, family.capitalized, read(limits["seven_day_" + family] as? Object, 10080)) { buckets.append(value) }
        }
        for row in limits["model_scoped"] as? [Object] ?? [] {
            guard let name = row["display_name"] as? String, !name.isEmpty, name.count <= 80, parts.contains(name.lowercased()),
                  let value = bucket("model-" + name, name, read(row, 10080)) else { continue }
            buckets.append(value)
        }
        return buckets
    }

    static func googleCommand(_ raw: Data, _ name: String) throws -> Object {
        let message = try object(raw)
        guard message["status"] as? String == "SUCCESS", message["num_turns"] as? Int == 0,
              let command = message["command"] as? Object, command["name"] as? String == name,
              let data = command["data"] as? Object else { throw Failure.unavailable }
        return data
    }

    static func antigravity(_ data: Object, slug: String) -> [Bucket] {
        func words(_ text: String) -> [String] { text.lowercased().split { !$0.isLetter && !$0.isNumber }.map(String.init) }
        var selected = words(slug)
        if let last = selected.last, ["low","medium","high","xhigh","thinking"].contains(last) { selected.removeLast() }
        let prefix = "Models within this group: "
        let groups = (data["groups"] as? [Object] ?? []).filter { group in
            guard let description = group["description"] as? String, description.hasPrefix(prefix) else { return false }
            return description.dropFirst(prefix.count).split(separator: ",").contains { words(String($0)) == selected }
        }
        guard groups.count == 1, let rows = groups[0]["buckets"] as? [Object], let label = groups[0]["name"] as? String else { return [] }
        func read(_ key: String, _ minutes: Int) -> Window? {
            let matches = rows.filter { $0["window"] as? String == key }
            guard matches.count == 1, let left = number(matches[0]["remaining_fraction"]), (0...1).contains(left) else { return nil }
            return window(100 * (1 - left), minutes: minutes, reset: matches[0]["reset_time"])
        }
        return [bucket("selected", label, read("5h", 300), read("weekly", 10080))].compactMap { $0 }
    }

    static func openCode(_ response: Object, slug: String, paidGo: Bool) -> [Bucket] {
        let ids = slug.split(separator: "/", maxSplits: 1).map(String.init)
        guard ids.count == 2, ["opencode","opencode-go"].contains(ids[0]), let data = response["data"] as? Object else { return [] }
        var result: [Bucket] = []
        if ids[0] == "opencode-go", paidGo, let go = data["go"] as? Object {
            for (key, label, mins) in [("rolling","Go rolling",300 as Int?),("weekly","Go weekly",10080),("monthly","Go monthly",nil)] {
                guard let row = go[key] as? Object,
                      let value = bucket(key, label, window(row["limited"] as? Bool == true ? 100 : number(row["percent"]), minutes: mins, reset: row["resetsAt"])) else { continue }
                result.append(value)
            }
        }
        for (index, row) in (data["budgets"] as? [Object] ?? []).enumerated() {
            guard let limit = number(row["limit"]), limit > 0 else { continue }
            let model = (row["models"] as? [Object])?.first { $0["providerID"] as? String == ids[0] && $0["modelID"] as? String == ids[1] }
            let all = row["coverage"] as? String == "all" && ids[0] == "opencode"
            guard model != nil || all else { continue }
            let spent = !all && row["per"] as? String == "model" ? (number(model?["spent"]) ?? 0) : number(row["spent"])
            guard let spent, spent >= 0, let value = bucket("budget-\(index)", "Console budget",
                window(min(100, 100 * spent / limit), minutes: nil, reset: row["resetsAt"])) else { continue }
            result.append(value)
        }
        return result
    }
}
