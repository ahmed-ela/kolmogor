import CryptoKit
import Foundation
import OSLog

/// Determines whether changing a chat's model can reuse the already-loaded
/// backend thread/session or requires a cross-provider/cross-context handoff
/// onto a fresh backend thread.
enum ModelSwitchCompatibility {
    static func sharesBackendThread(
        from currentModelID: String,
        to targetModelID: String,
        apiProviders: [APIProviderDefinition] = []
    ) -> Bool {
        if currentModelID == targetModelID { return true }
        let currentCLI = ProviderCLI(modelID: currentModelID)
        let targetCLI = ProviderCLI(modelID: targetModelID)
        if currentCLI != nil || targetCLI != nil {
            return currentCLI == targetCLI
        }
        let currentCodex = InstalledCodexCLI.slug(currentModelID) != nil
        let targetCodex = InstalledCodexCLI.slug(targetModelID) != nil
        if currentCodex != targetCodex { return false }
        if currentCodex && targetCodex { return true }

        func resolveAPI(_ id: String) -> (APIModelDefinition?, URL?) {
            guard let identity = APIProviderCatalog.identity(for: id),
                  let provider = apiProviders.first(where: { $0.id == identity.providerID }) else {
                return (nil, nil)
            }
            let model = provider.models.first(where: { $0.id == identity.modelID })
            return (model, provider.baseURL)
        }
        let (curModel, curURL) = resolveAPI(currentModelID)
        let (tgtModel, tgtURL) = resolveAPI(targetModelID)
        return LocalThreadContext.forModel(currentModelID, apiModel: curModel, apiProviderURL: curURL)
            .supportsModelSwitch(to: targetModelID, apiModel: tgtModel, apiProviderURL: tgtURL)
    }

    static func handoffByteBudget(for targetModelID: String, apiProviders: [APIProviderDefinition] = []) -> Int {
        if ProviderCLI(modelID: targetModelID) != nil || InstalledCodexCLI.slug(targetModelID) != nil {
            return 32_000
        }
        if LocalModelCatalog.isWebBrowser(targetModelID) {
            return 28_000
        }
        if let identity = APIProviderCatalog.identity(for: targetModelID) {
            let window = apiProviders
                .first(where: { $0.id == identity.providerID })?
                .models.first(where: { $0.id == identity.modelID })?.contextWindow ?? 65_536
            return min(32_000, max(6_000, window / 2))
        }
        switch LocalThreadContext.forModel(targetModelID) {
        case .constrained, .expanded: return 6_000
        case .smallModelComputerUse: return 14_000
        case .webBrowser, .remoteAPI: return 28_000
        }
    }
}

/// Formats and strips bounded cross-provider conversation handoff envelopes so
/// the newly selected model inherits prior context while the user's timeline
/// remains clean.
enum ModelSwitchHandoff {
    static let startMarker = "[KOLMOGOR_MODEL_SWITCH_HANDOFF_V1]"
    static let endMarker = "[END_KOLMOGOR_MODEL_SWITCH_HANDOFF_V1]"
    static let switchSystemTitle = "Switched model"

    static func digest(_ text: String) -> String {
        SHA256.hash(data: Data(text.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    static func stripHandoffPrefix(_ text: String) -> String {
        guard text.hasPrefix(startMarker),
              let endRange = text.range(of: endMarker) else {
            return text
        }
        let remainder = text[endRange.upperBound...]
        return String(remainder).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func buildWirePrompt(
        userPrompt: String,
        priorEntries: [TimelineEntry],
        previousModelLabel: String,
        targetModelLabel: String,
        agentInstructions: String = "",
        byteBudget: Int = 28_000
    ) -> String {
        let turns = formattedTranscriptLines(from: priorEntries)
        guard !turns.isEmpty else {
            let trimmedInstructions = agentInstructions.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmedInstructions.isEmpty { return userPrompt }
            return userPrompt + "\n\nSaved agent instructions\n" + trimmedInstructions
        }

        let header = """
        \(startMarker)
        The user switched models mid-conversation (from \(previousModelLabel) to \(targetModelLabel)). Continue the same conversation seamlessly without re-introducing yourself or repeating already completed work.
        """
        let footer = "\n\(endMarker)\n\n\(userPrompt)"
        let instructionsBlock: String
        let trimmedInstructions = agentInstructions.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedInstructions.isEmpty {
            instructionsBlock = "\nSaved agent instructions:\n\(trimmedInstructions)\n"
        } else {
            instructionsBlock = ""
        }

        let overhead = header.utf8.count + instructionsBlock.utf8.count + endMarker.utf8.count + 64
        let availableBytes = max(1_024, byteBudget - overhead)
        let body = selectTranscriptWithinBudget(turns, maxBytes: availableBytes)

        return """
        \(header)\(instructionsBlock)
        Prior conversation transcript:
        \(body)
        \(footer)
        """
    }

    private static func formattedTranscriptLines(from entries: [TimelineEntry]) -> [String] {
        var segments: [String] = []
        for entry in entries {
            switch entry.kind {
            case .user:
                var clean = stripHandoffPrefix(entry.body).trimmingCharacters(in: .whitespacesAndNewlines)
                if entry.images?.isEmpty == false, !clean.contains("[Image]") {
                    clean = clean.isEmpty ? "[Image]" : clean + "\n[Image]"
                }
                guard !clean.isEmpty else { continue }
                segments.append("User: " + truncateUTF8(clean, maxBytes: 4_000))
            case .assistant:
                let clean = entry.body.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !clean.isEmpty else { continue }
                segments.append("Assistant: " + truncateUTF8(clean, maxBytes: 4_000))
            case .tool:
                guard let event = entry.toolEvent else { continue }
                let summary = event.summary.trimmingCharacters(in: .whitespacesAndNewlines)
                let label = summary.isEmpty ? event.name : "\(event.name) — \(summary)"
                segments.append("[Tool (\(event.status.rawValue)): \(truncateUTF8(label, maxBytes: 320))]")
            case .system:
                if entry.title == switchSystemTitle { continue }
                let clean = entry.body.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !clean.isEmpty else { continue }
                segments.append("[System — \(entry.title): \(truncateUTF8(clean, maxBytes: 400))]")
            case .reasoning:
                continue
            }
        }
        return segments
    }

    private static func selectTranscriptWithinBudget(_ segments: [String], maxBytes: Int) -> String {
        let joined = segments.joined(separator: "\n\n")
        if joined.utf8.count <= maxBytes { return joined }

        // Always keep the most recent segments verbatim from the tail backwards,
        // and preserve the first user turn when budget allows so the original goal stays clear.
        let omissionNote = "[... earlier turns omitted to fit context budget ...]"
        var tail: [String] = []
        var usedBytes = omissionNote.utf8.count + 4
        let firstUser = segments.first(where: { $0.hasPrefix("User: ") })
        let reserveFirst = firstUser.map { min($0.utf8.count, 1_200) + 4 } ?? 0

        for segment in segments.reversed() {
            let cost = segment.utf8.count + 2
            if !tail.isEmpty && usedBytes + cost + reserveFirst > maxBytes {
                break
            }
            if tail.isEmpty && cost > maxBytes {
                tail.append(truncateUTF8(segment, maxBytes: max(256, maxBytes - omissionNote.utf8.count - 8)))
                usedBytes = maxBytes
                break
            }
            tail.append(segment)
            usedBytes += cost
        }
        tail.reverse()

        var result: [String] = []
        if let first = firstUser, tail.first != first,
           usedBytes + min(first.utf8.count, 1_200) + 4 <= maxBytes {
            result.append(truncateUTF8(first, maxBytes: 1_200))
        }
        result.append(omissionNote)
        result.append(contentsOf: tail)
        return result.joined(separator: "\n\n")
    }

    private static func truncateUTF8(_ text: String, maxBytes: Int) -> String {
        guard text.utf8.count > maxBytes, maxBytes > 16 else { return text }
        let suffix = "…"
        let limit = maxBytes - suffix.utf8.count
        var count = 0
        var end = text.startIndex
        for idx in text.indices {
            let charLen = text[idx].utf8.count
            if count + charLen > limit { break }
            count += charLen
            end = text.index(after: idx)
        }
        return String(text[..<end]) + suffix
    }
}

/// Persists stitched pre-switch timeline history across app restarts so switching
/// models across providers keeps ONE continuous conversation in the sidebar and
/// timeline while hiding superseded backend threads.
struct ModelSwitchTranscriptStore: Sendable {
    static let log = Logger(subsystem: "com.ahmedelamin.LocalCodex", category: "ModelSwitchHandoff")

    struct Record: Codable, Equatable, Sendable {
        var activeThreadID: String
        var localID: String
        var supersededThreadIDs: [String]
        var priorEntries: [TimelineEntry]
        var firstUserDisplayBody: String
        var firstUserImages: [TimelineImage]? = nil
        var firstUserWireDigest: String
        var pendingSourceThreadID: String?
        var previousRecordID: String?
        var workspace: String
        var title: String

        // Providers assign message IDs within their own thread. Give completed
        // segments stable display IDs before another provider can reuse them.
        mutating func scopePriorEntries() {
            func scoped(_ id: String) -> String {
                id.hasPrefix("kolmogor-history/") ? id : "kolmogor-history/" + localID + "/" + id
            }
            for index in priorEntries.indices {
                let id = scoped(priorEntries[index].id)
                let group = priorEntries[index].activityGroupID.map(scoped)
                priorEntries[index].id = id
                priorEntries[index].activityGroupID = group
            }
        }
    }

    static let defaultDirectory: URL = {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support", isDirectory: true)
        return base.appendingPathComponent("Computa/ModelSwitchTranscripts-v1", isDirectory: true)
    }()

    static let shared = ModelSwitchTranscriptStore(directory: defaultDirectory)

    let directory: URL

    init(directory: URL = defaultDirectory) {
        self.directory = directory.standardizedFileURL
    }

    private func fileURL(for localID: String) -> URL? {
        let normalized = localID.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard UUID(uuidString: normalized) != nil else { return nil }
        return directory.appendingPathComponent("\(normalized).json")
    }

    func loadAll() -> [Record] {
        guard let files = try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil) else {
            return []
        }
        let decoder = JSONDecoder()
        return files.compactMap { url in
            guard url.pathExtension == "json",
                  let data = try? Data(contentsOf: url),
                  let record = try? decoder.decode(Record.self, from: data) else {
                return nil
            }
            return record
        }
    }

    func save(_ record: Record) throws {
        guard let url = fileURL(for: record.localID) else { return }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let data = try JSONEncoder().encode(record)
        try data.write(to: url, options: .atomic)
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }

    func remove(localID: String) {
        guard let url = fileURL(for: localID) else { return }
        try? FileManager.default.removeItem(at: url)
    }
}
