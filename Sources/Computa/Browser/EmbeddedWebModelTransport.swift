import AppKit
import CoreFoundation
import CryptoKit
import Darwin
import Foundation
import OSLog
import os
@preconcurrency import WebKit

/// Native-only completed Groq reply identity. Only this file can mint it;
/// page JSON, diagnostic packets and custom transports have no initializer.
/// Each accessor exposes only its own response source.
struct GroqCompletedReplyProof: Equatable, Sendable {
    enum Payload: Equatable, Sendable { case literal, renderedMessage(String) }
    static let renderedMessageSnapshotKey = "groqRenderedMessage"

    let admission: WebModelStartAdmission
    let sessionToken: String
    let documentGeneration: UUID
    let modelChoice: WebsiteModelChoice
    let sequence: Int
    let firstUserFingerprint: String
    let promptFingerprint: String
    let responseSHA256: String
    let payload: Payload

    fileprivate init(admission: WebModelStartAdmission, sessionToken: String, documentGeneration: UUID,
                     modelChoice: WebsiteModelChoice, sequence: Int, firstUserFingerprint: String,
                     promptFingerprint: String, responseSHA256: String, payload: Payload) {
        self.admission = admission; self.sessionToken = sessionToken
        self.documentGeneration = documentGeneration; self.modelChoice = modelChoice; self.sequence = sequence
        self.firstUserFingerprint = firstUserFingerprint; self.promptFingerprint = promptFingerprint
        self.responseSHA256 = responseSHA256
        self.payload = payload
    }
}

/// Native-memory diagnostics only. This record never contributes response,
/// body, selection, action, deadline or cleanup authority.
struct QwenResponseProgressStatus: Sendable {
    static let maximumJournalFieldBytes = 1_536
    let sessionToken: UUID
    let documentGeneration: UUID
    let modelID: String
    let sequence: Int
    private let encoded: Data

    init?(sessionToken: UUID, documentGeneration: UUID, modelID: String, sequence: Int,
          record: [String: Any]) {
        guard sequence == 1, modelID.hasPrefix("browser/qwen"), modelID.utf8.count <= 256,
              Self.valid(record, generation: documentGeneration),
              let data = try? JSONSerialization.data(withJSONObject: record, options: .sortedKeys),
              let field = try? JSONSerialization.data(withJSONObject: ["qwenResponseProgress": record], options: .sortedKeys),
              field.count <= Self.maximumJournalFieldBytes else { return nil }
        self.sessionToken = sessionToken; self.documentGeneration = documentGeneration
        self.modelID = modelID; self.sequence = sequence; encoded = data
    }

    var dictionary: [String: Any] {
        (try? JSONSerialization.jsonObject(with: encoded) as? [String: Any]) ?? [:]
    }

    func matches(sessionToken: String, documentGeneration: UUID?, modelID: String, sequence: Int) -> Bool {
        UUID(uuidString: sessionToken) == self.sessionToken && documentGeneration == self.documentGeneration
            && modelID == self.modelID && sequence == 1 && self.sequence == 1
    }

    private static func integer(_ raw: Any?, _ range: ClosedRange<Int64>) -> Int64? {
        guard let number = raw as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID(),
              number.doubleValue.isFinite, number.doubleValue >= Double(range.lowerBound),
              number.doubleValue <= Double(range.upperBound), Double(number.int64Value) == number.doubleValue else { return nil }
        return number.int64Value
    }
    private static func bool(_ raw: Any?) -> Bool? {
        guard let number = raw as? NSNumber, CFGetTypeID(number) == CFBooleanGetTypeID() else { return nil }
        return number.boolValue
    }
    /// DOM protocol metadata only. Values cannot supply model/output/body proof.
    static func sanitizedReplyUI(_ raw: Any?) -> [String: Any]? {
        let v1Keys: Set<String> = ["version", "scope", "stop", "loading", "footer", "tv", "alert", "reason", "daily", "terminal", "capped", "visibility", "hidden"]
        guard let value = raw as? [String: Any], let version = integer(value["version"], 1...2),
              Set(value.keys) == (version == 1 ? v1Keys : v1Keys.union(["completionBlocker"])),
              let scope = value["scope"] as? String, ["none", "empty_root", "single", "comparison"].contains(scope),
              let capped = bool(value["capped"]), let visibility = value["visibility"] as? String,
              ["unknown", "visible", "hidden", "prerender"].contains(visibility) else { return nil }
        if version == 2 {
            guard scope == "single", bool(value["terminal"]) == false, let blocker = value["completionBlocker"] as? String,
                  ["rail_missing", "rail_ambiguous", "stop_present", "composer_unavailable", "composer_not_empty",
                   "footer_action_missing", "footer_action_ambiguous", "footer_action_disabled"].contains(blocker) else { return nil }
        }
        for key in ["stop", "terminal", "daily", "hidden"] { guard value[key] is NSNull || bool(value[key]) != nil else { return nil } }
        let counts = ["loading", "footer", "tv", "alert"]
        for key in counts { guard value[key] is NSNull || integer(value[key], 0...3) != nil else { return nil } }
        guard capped == counts.contains(where: { integer(value[$0], 0...3) == 3 }) else { return nil }
        if scope != "single" {
            guard counts.allSatisfy({ value[$0] is NSNull }), value["reason"] is NSNull, value["daily"] is NSNull,
                  value["terminal"] is NSNull else { return nil }
        } else {
            guard integer(value["loading"], 0...3) != nil, integer(value["footer"], 0...3) != nil,
                  (value["tv"] is NSNull) == (value["alert"] is NSNull) else { return nil }
            if let tv = integer(value["tv"], 0...3) {
                guard let reason = value["reason"] as? String else { return nil }
                if tv == 0 { guard reason == "none", value["daily"] is NSNull else { return nil } }
                else if tv == 1 { guard ["ExceedLimit", "quota_exhausted", "update_member", "other"].contains(reason) else { return nil } }
                else { guard reason == "ambiguous", value["daily"] is NSNull else { return nil } }
            } else { guard value["reason"] is NSNull, value["daily"] is NSNull else { return nil } }
        }
        return value
    }
    private static func valid(_ value: [String: Any], generation: UUID) -> Bool {
        guard Set(value.keys) == ["version", "documentGeneration", "sequence", "polls", "callbacks", "waitStarts", "waitReturns",
            "waitInFlight", "revisionChanged", "waitDeadlineReached", "readTimeouts", "countsSaturated", "lastState", "last", "state", "native", "outbound"],
              integer(value["version"], 1...1) == 1, integer(value["sequence"], 1...1) == 1,
              value["documentGeneration"] as? String == generation.uuidString.lowercased() else { return false }
        let names = ["polls", "callbacks", "waitStarts", "waitReturns", "readTimeouts"]
        let counts = names.compactMap { integer(value[$0], 0...65_535) }
        guard counts.count == names.count, counts[3] <= counts[2],
              let saturated = bool(value["countsSaturated"]), saturated == counts.contains(65_535),
              let inFlight = bool(value["waitInFlight"]), saturated || inFlight == (counts[2] > counts[3]) else { return false }
        for key in ["revisionChanged", "waitDeadlineReached"] {
            guard value[key] is NSNull || bool(value[key]) != nil else { return false }
        }
        guard let state = value["state"] as? [String: Any],
              Set(state.keys) == ["pendingSubmission", "firstUserBound", "outputAccepted", "completionCandidate", "codeGrant", "choiceGrant"],
              state.values.allSatisfy({ bool($0) != nil }), bool(state["outputAccepted"]) == false,
              bool(state["firstUserBound"]) != true || bool(state["pendingSubmission"]) == false,
              let native = value["native"] as? [String: Any],
              Set(native.keys) == ["scope", "received", "accepted", "revision", "saturated", "attached", "hidden", "window", "visible", "occluded"],
              native["scope"] as? String == "entry_lifetime",
              let received = integer(native["received"], 0...65_535), let accepted = integer(native["accepted"], 0...65_535),
              let revision = integer(native["revision"], 0...65_535), accepted <= received,
              bool(native["saturated"]) == [received, accepted, revision].contains(65_535),
              ["attached", "hidden", "window", "visible", "occluded"].allSatisfy({ bool(native[$0]) != nil }),
              bool(native["window"]) == true || bool(native["visible"]) == false && bool(native["occluded"]) == false,
              let outbound = value["outbound"] as? [String: Any],
              Set(outbound.keys) == ["utf16", "utf16Saturated", "utf8", "utf8Saturated"] else { return false }
        let limits: [(String, Int64)] = [("utf16", 180_200), ("utf8", 720_800)]
        for (key, cap) in limits {
            if outbound[key] is NSNull {
                guard outbound[key + "Saturated"] is NSNull else { return false }
            } else {
                guard let count = integer(outbound[key], 0...cap), bool(outbound[key + "Saturated"]) == (count == cap) else { return false }
            }
        }
        guard let lastState = value["lastState"] as? String, ["missing", "stale", "invalid", "current"].contains(lastState) else { return false }
        if lastState != "current" { return value["last"] is NSNull }
        guard let last = value["last"] as? [String: Any],
              (Set(last.keys) == ["ageMs", "ageSaturated", "pending", "users", "responses", "busy", "complete", "textBytes", "textSaturated"]
                || Set(last.keys) == ["ageMs", "ageSaturated", "pending", "users", "responses", "busy", "complete", "textBytes", "textSaturated", "ui"]),
              let age = integer(last["ageMs"], 0...300_001), bool(last["ageSaturated"]) == (age == 300_001),
              let pending = last["pending"] as? [String: Any],
              Set(pending.keys) == ["provisional", "firstBody", "identity", "choice", "codePayload"],
              pending.values.allSatisfy({ bool($0) != nil }) else { return false }
        if let ui = last["ui"], sanitizedReplyUI(ui) == nil { return false }
        for key in ["users", "responses"] {
            guard last[key] is NSNull || integer(last[key], 0...10_000) != nil else { return false }
        }
        for key in ["busy", "complete"] {
            guard last[key] is NSNull || bool(last[key]) != nil else { return false }
        }
        if last["textBytes"] is NSNull { return last["textSaturated"] is NSNull }
        guard let bytes = integer(last["textBytes"], 0...220_001) else { return false }
        return bool(last["textSaturated"]) == (bytes == 220_001)
    }
}

/// A finite diagnostic returned by the original admitted native read. It has
/// no model/browser operation and cannot supply submission or response proof.
struct ChatSubmissionFailureDiagnostic: Sendable {
    private let encoded: Data

    @MainActor
    init?(adapterValue: Any) {
        guard let safe = EmbeddedWebModelTransport.sanitizedChatSubmissionDiagnostic(adapterValue) else { return nil }
        encoded = Data(safe.utf8)
    }

    var dictionary: [String: Any] {
        (try? JSONSerialization.jsonObject(with: encoded) as? [String: Any]) ?? [:]
    }
}

/// One inference-local, synchronous callback cell. No identity, page data or
/// callback from another inference can be merged into this cell.
final class ChatSubmissionFailureDiagnosticSink: @unchecked Sendable {
    private let lock = NSLock()
    private var first: ChatSubmissionFailureDiagnostic?

    func record(_ diagnostic: ChatSubmissionFailureDiagnostic) {
        lock.lock(); defer { lock.unlock() }
        if first == nil { first = diagnostic }
    }

    var snapshot: ChatSubmissionFailureDiagnostic? {
        lock.lock(); defer { lock.unlock() }
        return first
    }
}

/// Metadata from the original already-rejected Groq read. It never grants
/// selection, response, cleanup, retry or HTTP-cause authority.
struct GroqCountFailureDiagnostic: Sendable {
    let sessionToken: UUID
    let documentGeneration: UUID
    let sequence: Int
    let reason: EmbeddedWebModelTransport.OwnershipReason
    private let encoded: Data

    @MainActor
    init?(sanitizedDiagnostic: String, sessionToken: String, documentGeneration: UUID, sequence: Int) {
        guard sequence == 1, let token = UUID(uuidString: sessionToken),
              sanitizedDiagnostic.utf8.count <= 1_024,
              let value = try? JSONSerialization.jsonObject(with: Data(sanitizedDiagnostic.utf8)),
              let checked = EmbeddedWebModelTransport.groqCountRejection(value, provider: .groq, action: "inspect"),
              checked.diagnostic == sanitizedDiagnostic, let reason = checked.rollback else { return nil }
        self.sessionToken = token; self.documentGeneration = documentGeneration
        self.sequence = sequence; self.reason = reason
        encoded = Data(checked.diagnostic.utf8)
    }

    var dictionary: [String: Any] {
        (try? JSONSerialization.jsonObject(with: encoded) as? [String: Any]) ?? [:]
    }
}

/// One native callback surface; the older Chat-specific overload remains a
/// compatibility adapter. Neither case is sent to the website or model decoder.
enum WebsiteReadFailureDiagnostic: Sendable {
    case chatSubmission(ChatSubmissionFailureDiagnostic)
    case groqCount(GroqCountFailureDiagnostic)
}

final class WebsiteReadFailureDiagnosticSink: @unchecked Sendable {
    private let lock = NSLock()
    private var first: WebsiteReadFailureDiagnostic?
    func record(_ diagnostic: WebsiteReadFailureDiagnostic) {
        lock.lock(); defer { lock.unlock() }
        if first == nil { first = diagnostic }
    }
    var snapshot: WebsiteReadFailureDiagnostic? {
        lock.lock(); defer { lock.unlock() }
        return first
    }
}

/// A finite companion to the native failed journal, not an enriched wire error.
/// The five IDs and projection counts come from native admission, never page JSON.
/// nativeFinalPromptBytes excludes the transport session marker and provider framing.
struct GroqFailureJournalDiagnostic: Sendable {
    private let encoded: Data
    init?(count: GroqCountFailureDiagnostic, statistics: WebsitePromptProjection.Statistics,
          bodyUnits: Int, exactTokenizer: Bool, nativeFinalPromptBytes: Int,
          taskID: String, threadID: String, turnID: String, inferenceID: UUID,
          sessionToken: String, documentGeneration: UUID?, sequence: Int) {
        guard [taskID, threadID, turnID].allSatisfy({ UUID(uuidString: $0)?.uuidString.lowercased() == $0 }),
              UUID(uuidString: sessionToken) == count.sessionToken,
              documentGeneration == count.documentGeneration, sequence == count.sequence,
              (0...WebModelResponseCodec.groqMaximumBodyTokens).contains(bodyUnits),
              nativeFinalPromptBytes > 0,
              let bytes = try? JSONEncoder().encode(statistics), bytes.count <= 1_024,
              let sizes = try? JSONSerialization.jsonObject(with: bytes) as? [String: Any] else { return nil }
        let counters = sizes.compactMapValues { $0 as? Int }
        guard counters.count == sizes.count, counters.values.allSatisfy({ $0 >= 0 }) else { return nil }
        // Raw input is capped at 2 MB, but normalization may expand catalog JSON.
        // Cap finite counters explicitly instead of discarding an admitted read.
        let counterCap = 2_000_000
        let boundedSizes = counters.mapValues { min($0, counterCap) }
        let sizesSaturated = counters.values.contains { $0 > counterCap }
        let value: [String: Any] = ["version": 1, "diagnosticOnly": true,
            "nativeContext": ["taskID": taskID, "threadID": threadID, "turnID": turnID,
                "inferenceID": inferenceID.uuidString.lowercased(),
                "sessionToken": count.sessionToken.uuidString.lowercased(),
                "documentGeneration": count.documentGeneration.uuidString.lowercased(), "sequence": sequence],
            "promptStatistics": boundedSizes, "promptStatisticsCounterCap": counterCap,
            "promptStatisticsSaturated": sizesSaturated,
            "nativeFinalPromptBytes": min(nativeFinalPromptBytes, counterCap),
            "nativeFinalPromptBytesSaturated": nativeFinalPromptBytes > counterCap,
            "bodyUnits": bodyUnits, "exactTokenizer": exactTokenizer,
            "maximumBodyUnits": WebModelResponseCodec.groqMaximumBodyTokens,
            "reservedUnits": WebModelResponseCodec.groqReservedTokens,
            "ownershipReason": count.reason.rawValue, "adapter": count.dictionary]
        guard let data = try? JSONSerialization.data(withJSONObject: value, options: [.sortedKeys]), data.count <= 2_048 else { return nil }
        encoded = data
    }
    var dictionary: [String: Any] {
        (try? JSONSerialization.jsonObject(with: encoded) as? [String: Any]) ?? [:]
    }
}

/// Inference-only browser access. The website has no tool or native IPC handlers.
/// Prompts are data passed to a fixed DOM program in an isolated content world.
@MainActor
final class EmbeddedWebModelTransport: WebModelTransport {
    /// Every session pins one provider. A valid route on another provider can
    /// never satisfy its ownership checks, including before its first submit.
    enum Provider: String, CaseIterable {
        case chatgpt, claude, gemini, groq, grok, kimi, qwen, deepseek

        /// Each provider must explicitly declare the lifecycle its adapter
        /// proves. A new provider never inherits temporary mode by exclusion.
        enum Lifecycle { case temporary, visibleTranscriptClear, savedConversationDelete }

        var lifecycle: Lifecycle {
            switch self {
            case .chatgpt, .claude, .gemini, .grok: .temporary
            case .groq: .visibleTranscriptClear
            case .kimi, .qwen, .deepseek: .savedConversationDelete
            }
        }

        var host: String {
            switch self {
            case .chatgpt: "chatgpt.com"
            case .claude: "claude.ai"
            case .gemini: "gemini.google.com"
            case .groq: "chat.groq.com"
            case .grok: "grok.com"
            case .kimi: "www.kimi.ai"
            case .qwen: "chat.qwen.ai"
            case .deepseek: "chat.deepseek.com"
            }
        }

        var displayName: String {
            switch self {
            case .chatgpt: "ChatGPT"
            case .claude: "Claude"
            case .gemini: "Gemini"
            case .groq: "Groq"
            case .grok: "Grok"
            case .kimi: "Kimi"
            case .qwen: "Qwen"
            case .deepseek: "DeepSeek"
            }
        }

        var startURL: URL {
            switch self {
            case .chatgpt: URL(string: "https://chatgpt.com/")!
            case .claude: URL(string: "https://claude.ai/new?incognito")!
            case .gemini: URL(string: "https://gemini.google.com/app")!
            case .groq: URL(string: "https://chat.groq.com/")!
            case .grok: URL(string: GrokPrivateModeEvidence.root)!
            case .kimi: URL(string: "https://www.kimi.ai/")!
            case .qwen: URL(string: "https://chat.qwen.ai/")!
            case .deepseek: URL(string: "https://chat.deepseek.com/")!
            }
        }

        var usesWebsiteModes: Bool { self == .deepseek }
        /// Internal selection phases keep their existing names; only this closed
        /// native capability selects the adapter's distinct mode API.
        func selectionAdapterAction(_ action: String) -> String {
            guard usesWebsiteModes else { return action }
            return ["discoverModels": "discoverModes", "selectModel": "selectMode", "verifyModel": "verifyMode"][action] ?? action
        }

        var savedConversationPolicy: SavedConversationPolicy? { SavedConversationPolicy(rawValue: rawValue) }

        func savedConversationRoute(_ url: URL) -> SavedConversationRoute? {
            savedConversationPolicy.flatMap { SavedConversationRoute(url, policy: $0) }
        }

        func startURL(choice: WebsiteModelChoice?) -> URL {
            guard self == .groq, let choice, choice.provider == rawValue else { return startURL }
            var components = URLComponents(url: startURL, resolvingAgainstBaseURL: false)!
            components.queryItems = [URLQueryItem(name: "model", value: choice.key)]
            return components.url!
        }

        func acceptsGroqModelQuery(_ url: URL, expectedKey: String? = nil) -> Bool {
            guard self == .groq, originURL(url.absoluteString) != nil, url.path == "/",
                  let components = URLComponents(url: url, resolvingAgainstBaseURL: false), components.fragment == nil else { return false }
            let items = components.queryItems ?? []
            if items.isEmpty { return expectedKey == nil }
            guard items.count == 1, items[0].name == "model", let key = items[0].value,
                  !key.isEmpty, key.utf8.count <= 128,
                  key.range(of: #"^[A-Za-z0-9][A-Za-z0-9._/-]*$"#, options: .regularExpression) != nil,
                  !key.contains(".."), !key.contains("//") else { return false }
            return expectedKey == nil || key == expectedKey
        }

        func accepts(_ raw: String) -> Bool {
            // Private Grok chats remain at this exact root. Saved routes and
            // query/fragment variants have no private-session authority.
            if self == .grok { return raw == GrokPrivateModeEvidence.root }
            guard let url = originURL(raw) else { return false }
            if savedConversationPolicy != nil { return savedConversationRoute(url) != nil }
            return isFreshPath(url.path) || conversationURL(raw) != nil
        }

        func conversationURL(_ raw: String?) -> String? {
            guard let raw, let url = originURL(raw) else { return nil }
            let pattern: String
            switch self {
            case .chatgpt: pattern = #"^/c/(?:[A-Za-z0-9-]+|local-chatgpt(?:%3[Aa]|:)[A-Za-z0-9-]+)/?$"#
            case .claude: pattern = #"^/chat/[A-Za-z0-9-]+/?$"#
            case .gemini: pattern = #"^/(?:u/[0-9]{1,3}/)?app/[A-Za-z0-9_-]+/?$"#
            // Only the root and its model query have been observed. Neither
            // a saved-conversation route nor temporary mode is established.
            case .groq, .grok: return nil
            case .kimi, .qwen, .deepseek: return savedConversationRoute(url)?.conversation
            }
            guard url.path.range(of: pattern, options: .regularExpression) != nil else { return nil }
            return "https://\(host)" + (url.path.hasSuffix("/") ? String(url.path.dropLast()) : url.path)
        }

        func isLocalConversation(_ route: String?) -> Bool {
            self == .chatgpt && route?.contains("/c/local-chatgpt") == true
        }

        /// Gemini may select an account before readiness. Once observed, its
        /// account prefix is immutable, including the first conversation route.
        func routeContext(_ raw: String) -> String? {
            guard accepts(raw), let url = originURL(raw) else { return nil }
            switch self {
            case .chatgpt: return "https://\(host)/"
            case .claude: return "https://\(host)/new"
            case .groq, .grok, .kimi, .qwen, .deepseek: return "https://\(host)/"
            case .gemini:
                guard let range = url.path.range(of: #"^/(?:u/[0-9]{1,3}/)?app(?=/|$)"#, options: .regularExpression) else { return nil }
                return "https://\(host)" + String(url.path[range])
            }
        }

        func acceptsTemporaryToggle(_ url: URL) -> Bool {
            guard accepts(url.absoluteString), conversationURL(url.absoluteString) == nil else { return false }
            let query = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
            switch self {
            case .chatgpt: return query.contains(URLQueryItem(name: "temporary-chat", value: "true"))
            case .claude: return query.contains { $0.name == "incognito" }
            case .gemini, .grok: return false // The mode changes without changing the route.
            case .groq: return false // A model query is not temporary-session proof.
            case .kimi, .qwen, .deepseek: return false // Saved-chat deletion is not temporary mode.
            }
        }

        func acceptsUnboundStart(_ url: URL) -> Bool {
            guard accepts(url.absoluteString), conversationURL(url.absoluteString) == nil else { return false }
            if savedConversationPolicy != nil || self == .grok { return url == startURL }
            return self == .gemini || self == .chatgpt ? true : acceptsTemporaryToggle(url)
        }

        /// Abort-only classification of known provider checkpoints. Never run
        /// the provider adapter on these documents or treat them as ownership
        /// evidence. Query strings can contain IPs or credentials and stay local.
        func blockingFailure(for url: URL?) -> Failure? {
            guard let url, url.scheme == "https", url.user == nil, url.password == nil,
                  url.port == nil || url.port == 443 else { return nil }
            if self == .gemini, ["google.com", "www.google.com"].contains(url.host ?? ""),
               url.path == "/sorry" || url.path.hasPrefix("/sorry/") {
                return .humanVerificationRequired(self)
            }
            if [.gemini, .chatgpt, .groq].contains(self), url.host == "accounts.google.com" {
                return .signInRequired
            }
            guard url.host == host else { return nil }
            if self == .deepseek, url.absoluteString == "https://chat.deepseek.com/sign_in" {
                return .signInRequired
            }
            let authRoots = self == .chatgpt ? ["/auth", "/login"] : self == .claude ? ["/login", "/signup"]
                : self == .groq ? ["/authenticate"] : ["/signin"]
            if authRoots.contains(where: { url.path == $0 || url.path.hasPrefix($0 + "/") }) {
                return .signInRequired
            }
            return nil
        }

        /// Disposal-only recognition for a never-used private ChatGPT view.
        /// External identity-provider pages retain their existing cleanup policy.
        func acceptsUntouchedSignIn(_ url: URL) -> Bool {
            self == .chatgpt && url.host == host && blockingFailure(for: url) == .signInRequired
        }

        private func originURL(_ raw: String) -> URL? {
            guard let url = URL(string: raw), url.scheme == "https", url.host == host,
                  url.port == nil || url.port == 443, url.user == nil, url.password == nil else { return nil }
            return url
        }

        private func isFreshPath(_ path: String) -> Bool {
            switch self {
            case .chatgpt: path == "/"
            case .claude: path == "/new" || path == "/new/"
            case .gemini: path.range(of: #"^/(?:u/[0-9]{1,3}/)?app/?$"#, options: .regularExpression) != nil
            case .groq, .grok, .kimi, .qwen, .deepseek: path == "/"
            }
        }
    }

    enum OwnershipReason: String, Codable, Sendable {
        case documentGenerationBefore = "document_generation_before"
        case documentGenerationAfter = "document_generation_after"
        case routeBefore = "route_before"
        case routeAfter = "route_after"
        case unboundCleanup = "unbound_cleanup"
        case javaScriptDocument = "js_document_changed"
        case javaScriptConversation = "js_conversation_changed"
        case javaScriptOwner = "owner_token"
        case javaScriptUserCount = "user_count"
        case groqDraftRestored = "groq_draft_restored"
        case groqReportedSubmissionError = "groq_reported_submission_error"
        case javaScriptConversationIdentity = "conversation_identity"
        case javaScriptURL = "document_url"
        case javaScriptConversationRoute = "conversation_route"
        case javaScriptFirstUser = "first_user_message"
        case javaScriptSubmission = "submission_message"
        case qwenResponseIdentity = "response_identity"
        case qwenResponseChoiceScope = "response_choice_scope"
        case qwenResponseChoiceSelected = "response_choice_selected"
        case qwenResponseChoiceDeadline = "response_choice_deadline"
        case promotionFirstUser = "promotion_first_user"
        case promotionTemporary = "promotion_temporary"
    }

    private enum SubmissionNativeStage: String {
        case adapterRejected = "adapter_rejected"
        case bindingMissing = "binding_missing"
        case proofMissing = "proof_missing"
        case proofInvalid = "proof_invalid"
        case replacementRefreshRejected = "replacement_refresh_rejected"
        case capabilityMissing = "capability_missing"
        case currentProofMissing = "current_proof_missing"
    }

    enum Failure: Error, LocalizedError, Equatable {
        case invalidRequest, unsupportedProvider, capacity, staleSession, documentChanged, turnLimit, cookieMaintenancePending
        case signInRequired, temporaryUnverified, explicitClearUnverified, savedDeleteUnverified, notFresh, composerUnavailable
        case pageUnavailable, responseTooLarge, responseInterrupted, responseFormatUnavailable, preparationDeadline, deadline
        case submissionObservationPending
        case modelUnverified, modelMismatch, modelUnavailable, productModeUnverified, discoveryCleanupFailed
        case usageLimited(Provider), responseFailed(Provider), responseBlocked(Provider), responseRenderingFailed
        case responseStreamFailed(ChatGPTResponseCompletion.StreamFailureReason)
        case humanVerificationRequired(Provider), unexpectedPage(Provider)
        case editorFailure(String)
        case ownershipFailure(OwnershipReason)

        var diagnosticCode: String? {
            switch self {
            case .capacity: "local_website_session_capacity"
            case .humanVerificationRequired: "website_verification_required"
            case .signInRequired: "sign_in_required"
            case .usageLimited: "website_usage_limit"
            case .responseFailed: "website_response_failed"
            case .responseBlocked: "website_response_blocked"
            case .responseRenderingFailed: "website_response_rendering_failed"
            case .responseFormatUnavailable: "unsupported_website_response"
            case .responseStreamFailed: "website_response_stream_failed"
            case .unexpectedPage: "unexpected_website_page"
            case .productModeUnverified: "product_mode_unverified"
            case .explicitClearUnverified, .savedDeleteUnverified: "website_lifecycle_unverified"
            case .ownershipFailure: "website_ownership_unverified"
            case .turnLimit: "website_turn_limit"
            default: nil
            }
        }

        var requiredAction: String? {
            switch self {
            case .capacity: "free_local_website_session"
            case .humanVerificationRequired: "complete_website_verification"
            case .signInRequired: "sign_in"
            case .usageLimited: "wait_for_quota_reset"
            case .responseFailed: "inspect_website"
            case .responseBlocked: "inspect_website"
            case .responseRenderingFailed, .responseFormatUnavailable: "inspect_website"
            case .responseStreamFailed: "inspect_website"
            case .unexpectedPage: "inspect_website"
            case .productModeUnverified: "inspect_website"
            case .explicitClearUnverified, .savedDeleteUnverified: "inspect_website"
            case .ownershipFailure: "inspect_website"
            default: nil
            }
        }

        /// These account/profile gates affect new sessions too. An unexpected
        /// route or ownership failure can be specific to one tab and must not
        /// disable otherwise healthy sessions for the provider.
        var blocksProviderUntilRefresh: Bool {
            switch self {
            case .humanVerificationRequired, .signInRequired, .usageLimited: true
            default: false
            }
        }

        var errorDescription: String? {
            switch self {
            case .invalidRequest: "The built-in browser model request could not be validated."
            case .turnLimit: "The website turn limit was reached. Earlier actions may have completed. Review their results before continuing; no prompt or action was replayed."
            case .unsupportedProvider: "That model provider is not supported in the built-in browser."
            case .capacity: "Kolmogor’s local website-session slots are full. Finish an active website task or retry cleanup for a paused task. Restarting Kolmogor frees retained local slots. Unconfirmed website cleanup stays recorded."
            case .cookieMaintenancePending: "ChatGPT's previous browser session is still closing. Wait briefly before starting another task."
            case .staleSession: "The owned browser model session is no longer available."
            case .documentChanged: "The owned model page or conversation changed. No prompt was replayed."
            case .ownershipFailure(.groqDraftRestored): "Groq removed the pending message and restored the submitted draft. Kolmogor could not verify a reply."
            case .ownershipFailure(.groqReportedSubmissionError): "Groq displayed a submission error and restored the submitted draft. Kolmogor could not verify a reply."
            case .ownershipFailure(let reason): "The owned model page or conversation changed (\(reason.rawValue)). No prompt was replayed."
            case .signInRequired: "Sign in to the selected AI website in Kolmogor's built-in browser, then refresh website models before retrying."
            case .temporaryUnverified: "The AI website did not confirm temporary or incognito chat mode. No further prompt was sent."
            case .explicitClearUnverified: "The website did not confirm the owned chat's explicit-clear lifecycle. No further prompt was sent."
            case .savedDeleteUnverified: "The website did not confirm the owned saved-chat deletion lifecycle. No further prompt was sent."
            case .responseFormatUnavailable: "The complete website reply could not be read in a supported literal format. No proposed action was executed."
            case .notFresh: "The new model page was not empty. It was not modified."
            case .composerUnavailable: "The website's message editor could not accept the exact prompt. No send was retried."
            case .editorFailure(let reason): "The website's message editor could not accept the exact prompt (\(reason)). No send was retried."
            case .pageUnavailable: "The model page could not be inspected in the built-in browser."
            case .submissionObservationPending: "The submitted message is still appearing on the model page."
            case .modelUnverified: "The website's selected model could not be verified. No prompt was replayed. Refresh the website models and retry."
            case .modelMismatch: "The website changed or reported a different model. Its response was not accepted, and no prompt was replayed."
            case .productModeUnverified: "Kolmogor could not verify normal Chat mode. Open chatgpt.com in Kolmogor’s browser and check that you’re signed in. When the requested model is visible in Chat, start a new task."
            case .modelUnavailable: "That model is not available in the website's current account. Refresh the website models and choose an available model."
            case .discoveryCleanupFailed: "The model menu session could not be closed. Restart Kolmogor to refresh website models."
            case .responseTooLarge: "The website's response exceeded the local browser transport limit."
            case .responseInterrupted: "The website interrupted its response. No send was retried."
            case .responseFailed(let provider): "\(provider.displayName)'s website reported that the response failed to load. Check its page in Kolmogor's built-in browser before starting a new task. No prompt was replayed."
            case .responseBlocked(let provider): "\(provider.displayName)'s website paused this response with a reasoning-extraction warning. No response was accepted and no prompt was replayed. Check its page in Kolmogor's built-in browser before starting a new task."
            case .responseRenderingFailed: "ChatGPT could not render its response. The failed response supplied no tool calls or final answer."
            case .responseStreamFailed(let reason): reason == .emptyStream
                ? "ChatGPT finished its response stream without an answer. No prompt was replayed and no tool calls were released."
                : "ChatGPT reported an error and ended its response stream without an answer. No prompt was replayed and no tool calls were released."
            case .usageLimited(let provider): "\(provider.displayName)'s website usage limit has been reached. After your account's limit resets, restart Kolmogor, then start a fresh task."
            case .humanVerificationRequired(.gemini):
                "Gemini requires website verification. Complete any Google challenge in Kolmogor's built-in browser. While Kolmogor is idle, open or reload https://gemini.google.com/app so Kolmogor can check model access before you retry."
            case .humanVerificationRequired(let provider): "\(provider.displayName) has a saved or current website-verification block. Check its website in Kolmogor's built-in browser and resolve any challenge shown. Once the page is clear, refresh website models before retrying. No prompt was replayed."
            case .unexpectedPage(let provider): "\(provider.displayName)'s website opened an unexpected page. Check its page in Kolmogor's built-in browser before retrying. No prompt was replayed."
            case .preparationDeadline: "The website did not prepare a verified chat session before the 45-second deadline. This website inference was not submitted."
            case .deadline: "The website response timed out while waiting for verified generation or completion."
            }
        }
    }

    private enum QwenPendingFirstBody: Equatable {
        case provisionalRoute
        case displayExpansion(URL)
        case responseIdentity(URL)
        case responseChoice(URL)

        var canonicalURL: URL? {
            switch self {
            case .provisionalRoute: nil
            case .displayExpansion(let url), .responseIdentity(let url), .responseChoice(let url): url
            }
        }

        var reason: String {
            switch self {
            case .provisionalRoute: "qwen_initial_provisional_route_v1"
            case .displayExpansion: "qwen_first_body_expansion_v1"
            case .responseIdentity: "qwen_initial_response_identity_v1"
            case .responseChoice: "qwen_response_preference_v1"
            }
        }
    }

    struct QwenCodePayloadIdentity: Equatable {
        let candidate: String
        let responseID: String
        let rawAnswer: Bool

        init(candidate: String, responseID: String, rawAnswer: Bool = false) {
            self.candidate = candidate; self.responseID = responseID; self.rawAnswer = rawAnswer
        }

        var version: Int { rawAnswer ? 2 : 1 }
    }

    static func qwenCodePayloadIdentity(_ raw: Any?, state: String, grant: String? = nil) -> QwenCodePayloadIdentity? {
        let baseKeys: Set<String> = grant == nil ? ["version", "state", "candidate", "responseID"]
            : ["version", "state", "grant", "candidate", "responseID"]
        guard ["pending", "sampled"].contains(state), (state == "sampled") == (grant != nil),
              let value = raw as? [String: Any],
              let version = value["version"] as? NSNumber, CFGetTypeID(version) != CFBooleanGetTypeID(),
              [1.0, 2.0].contains(version.doubleValue) else { return nil }
        let rawAnswer = version.doubleValue == 2
        guard Set(value.keys) == (rawAnswer ? baseKeys.union(["sourceKind"]) : baseKeys),
              !rawAnswer || value["sourceKind"] as? String == "raw_answer_v1",
              value["state"] as? String == state,
              let candidate = value["candidate"] as? String, UUID(uuidString:candidate)?.uuidString.lowercased() == candidate,
              let responseID = value["responseID"] as? String, UUID(uuidString:responseID)?.uuidString.lowercased() == responseID,
              grant == nil || value["grant"] as? String == grant else { return nil }
        return .init(candidate:candidate,responseID:responseID,rawAnswer:rawAnswer)
    }

    private struct QwenCodePayloadPending {
        let identity: QwenCodePayloadIdentity
        let since: ContinuousClock.Instant
    }

    // An optional browser-adapter action, separate from response acceptance.
    // This identity seals the conversation and observed controls. Anonymous
    // Qwen SMRM cards cannot attest either card's backend model identity.
    struct SavedResponseChoiceIdentity: Equatable {
        let candidate: String
        let responseIDs: [String]
        let fingerprint: String
    }

    struct SavedResponseChoiceObservation: Equatable {
        let identity: SavedResponseChoiceIdentity
        let state: String
        let grant: String?
    }

    static func savedResponseChoiceObservation(_ raw: Any?) -> SavedResponseChoiceObservation? {
        guard let value = raw as? [String: Any], let state = value["state"] as? String,
              ["waiting", "ready", "dispatched", "acknowledged"].contains(state) else { return nil }
        let spent = ["dispatched", "acknowledged"].contains(state)
        let keys: Set<String> = ["version", "kind", "policy", "state", "candidate", "responseIDs", "selectedResponseID", "firstUserFingerprint"]
        guard Set(value.keys) == (spent ? keys.union(["grant"]) : keys),
              let version = value["version"] as? NSNumber, CFGetTypeID(version) != CFBooleanGetTypeID(), version.doubleValue == 1,
              value["kind"] as? String == "qwen_smrm", value["policy"] as? String == "first_observed_card_v1",
              let candidate = value["candidate"] as? String, UUID(uuidString: candidate)?.uuidString.lowercased() == candidate,
              let ids = value["responseIDs"] as? [String], ids.count == 2, ids[0] != ids[1],
              ids.allSatisfy({ UUID(uuidString: $0)?.uuidString.lowercased() == $0 }),
              value["selectedResponseID"] as? String == ids[0],
              let fingerprint = value["firstUserFingerprint"] as? String,
              fingerprint.utf8.count == 64, fingerprint.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }) else { return nil }
        let grant = value["grant"] as? String
        guard !spent || grant.map({ UUID(uuidString: $0)?.uuidString.lowercased() == $0 }) == true else { return nil }
        return .init(identity: .init(candidate: candidate, responseIDs: ids, fingerprint: fingerprint), state: state, grant: grant)
    }

    static func savedResponseChoiceActionReceipt(spent: Bool, acknowledged: Bool) -> [String: Any]? {
        guard !acknowledged || spent else { return nil }
        return WebsiteResponseChoiceReceipt(phase: acknowledged ? .acknowledged : spent ? .grantSpent : .observed).dictionary
    }

    static func validSavedResponseChoiceAcknowledgement(_ value: [String: Any], identity: SavedResponseChoiceIdentity,
                                                         grant: String, codeSampleGrant: String? = nil) -> Bool {
        guard let choice = savedResponseChoiceObservation(value["savedResponseChoice"]),
              choice.state == "acknowledged", choice.identity == identity, choice.grant == grant,
              value["firstUserFingerprint"] as? String == identity.fingerprint,
              firstUserDiagnosticBool(value["firstUserVerified"]) == true,
              firstUserDiagnosticBool(value["firstUserMarkerVerified"]) == true,
              ComputerToolArgumentContract.exactInt64(value["userCount"]) == 1,
              ComputerToolArgumentContract.exactInt64(value["responseCount"]) == 1 else { return false }
        if let raw = value["qwenCodePayload"] {
            guard let payload = qwenCodePayloadIdentity(raw, state: codeSampleGrant == nil ? "pending" : "sampled", grant: codeSampleGrant),
                  payload.responseID == identity.responseIDs[0] else { return false }
        } else if codeSampleGrant != nil { return false }
        return true
    }

    private struct QwenModelRejection {
        enum Stage: String {
            case adapter
            case provisionalRoute = "provisional_route"
            case firstBodyExpansion = "first_body_expansion"
            case initialResponseIdentity = "initial_response_identity"
            case responseChoiceObservation = "response_choice_observation"
            case responseChoicePoll = "response_choice_poll"
            case responseChoiceGrant = "response_choice_grant"
            case responseChoiceDispatch = "response_choice_dispatch"
            case responseChoiceAcknowledgement = "response_choice_acknowledgement"
            case pendingBodyObservation = "pending_body_observation"
            case pendingBodyBinding = "pending_body_binding"
            case pendingBodySnapshot = "pending_body_snapshot"
            case selectionEvidence = "selection_evidence"
            case selectionRecheck = "selection_recheck"
            case quotaScope = "quota_scope"
        }

        enum Action: String { case inspect, verifyModel }

        let stage: Stage
        let action: Action
        let generation: UUID
        let route: URL
    }

    private struct QwenProgressInspection {
        let at: ContinuousClock.Instant
        let generation: UUID
        let sequence: Int
        let url: URL?
        let fields: [String: Any]?
    }
    private struct QwenProgress {
        var polls = 0, callbacks = 0, waitStarts = 0, waitReturns = 0, waitDepth = 0
        var revisionChanged: Bool?, waitDeadlineReached: Bool?
        var readTimeoutBaseline = 0
        var last: QwenProgressInspection?
        var checkedForMissedCompletion = false
    }

    /// Finite last observations for a prompt-free probe of a saved Gemini checkpoint.
    /// These fields are diagnostic only and cannot satisfy discovery or recovery.
    private struct GeminiRecoveryPreparation {
        let checkpointID: UUID
        var enteredMenu = false
        var composer: Bool?
        var temporary: Bool?
        var temporaryActionAvailable: Bool?
        var menuPending: Bool?

        private static func bool(_ raw: Any?) -> Bool? {
            guard let number = raw as? NSNumber, CFGetTypeID(number) == CFBooleanGetTypeID() else { return nil }
            return number.boolValue
        }

        mutating func observeReadiness(_ observed: [String: Any]) {
            composer = Self.bool(observed["composer"])
            temporary = Self.bool(observed["temporary"])
            temporaryActionAvailable = Self.bool(observed["temporaryActionAvailable"])
        }

        mutating func observeMenu(_ observed: [String: Any]) {
            menuPending = Self.bool(observed["pending"])
        }

        func logDescription(temporaryRequested: Bool) -> String {
            func flag(_ value: Bool?) -> String { value.map { String($0) } ?? "unknown" }
            return " geminiRecoveryVersion=1 checkpointID=\(checkpointID.uuidString.lowercased())"
                + " discoveryStage=\(enteredMenu ? "menu" : "readiness")"
                + " lastComposer=\(flag(composer)) lastTemporary=\(flag(temporary))"
                + " lastTemporaryActionAvailable=\(flag(temporaryActionAvailable))"
                + " temporaryRequested=\(temporaryRequested) lastMenuPending=\(flag(menuPending))"
        }
    }

    private enum GroqCompletionSource: Equatable {
        case literal
        case renderedMessage(revision: Int)
    }

    private final class Session {
        let token = UUID().uuidString
        let firstUserMarker = UUID().uuidString
        let tabID: UUID
        let provider: Provider
        let modelChoice: WebsiteModelChoice?
        let modeChoice: WebsiteModeChoice?
        let kimiProfileID: UUID?
        var selectionIntent: WebsiteSelectionIntent? {
            modeChoice.map(WebsiteSelectionIntent.mode) ?? modelChoice.map(WebsiteSelectionIntent.model)
        }
        let isDiscovery: Bool
        let isRecoveryProbe: Bool
        let view: WKWebView
        var geminiRecoveryPreparation: GeminiRecoveryPreparation?
        // Passive synthetic metadata only. Neither this lease nor its snapshot
        // can supply model, ownership, completion or response text evidence.
        var groqOwnedStatus: GroqOwnedStatusLease?
        var groqFailureProgress = GroqOwnedStatusLease.ProgressCache()
        weak var groqFailureProgressOwner: GroqOwnedStatusLease?
        var qwenMarkerWire: QwenMarkerWireLease?
        var qwenMarkerTurn: String?
        var qwenCodePayload: QwenCodePayloadPending?
        var qwenBufferedResponseIsPartial = false
        var qwenProgress = QwenProgress()
        var qwenModelRejection: QwenModelRejection?
        var loggedQwenModelRejection = false
        // Spent before queueing the final source evaluation, including timeout.
        var qwenCodePayloadGrant: String?
        var savedResponseChoice: SavedResponseChoiceIdentity?
        // One native grant is spent before queueing the official choice click.
        // A timeout, cancellation, throw, or lost acknowledgement never resets it.
        var savedResponseChoiceGrant: String?
        var savedResponseChoiceAcknowledged = false
        // Native-only sticky unavailable-choice scope; never supplied by Start or copied into wire errors.
        var qwenModelQuotaScope: String?
        var claudeResponseStream: ClaudeResponseStreamLease?
        var claudeResponseStreamGeneration: UUID?
        var claudeResponseStreamArmAttempted = false
        var claudeResponseStreamCaptureAttempted = false
        // Exact native attempt identity; never supplied by page JSON or wire Start.
        var adapterFailureContext: WebsiteAdapterFailureDiagnostic.Context?
        var adapterFailureDirectory: URL?
        var rejectedReplyDirectory: URL?
        var groqRejectedAttributeNameDiagnostic = false
        var groqRejectedLiteralCaptureAttempted = false
        var adapterFailureCaptureAttempted = false
        var adapterFailurePublication: WebsiteAdapterFailurePublication?
        let initialDocumentGeneration: UUID
        let created = ContinuousClock.now
        var state = "loading"
        var terminalFailure: Failure?
        var retainedForCleanup = false
        var inFlightInferenceRequests = 0
        struct SavedChatSubmissionFailure {
            let generation: UUID
            let sequence: Int
            let diagnostic: ChatSubmissionFailureDiagnostic
        }
        var firstChatSubmissionFailure: SavedChatSubmissionFailure?
        var firstGroqCountFailure: GroqCountFailureDiagnostic?
        // Claimed before dispatch, including calls whose reply is lost. A
        // checkpoint can never turn an ambiguous adapter call into no input.
        var providerAdapterEverDispatched = false
        struct UntouchedCheckpoint {
            let documentGeneration: UUID
            let url: URL
        }
        var untouchedGoogleCheckpoint: UntouchedCheckpoint?
        var untouchedChatGPTSignIn: UntouchedCheckpoint?
        var untouchedKimiSignIn: UntouchedCheckpoint?
        var postBlockDiagnostic: GeminiPostBlockDiagnostic?
        struct InitialCheckpointSettlement {
            let deadline: ContinuousClock.Instant
            var observations = 0
            var finished = false
        }
        // One passive initial window; native navigation changes never renew it.
        var initialCheckpointSettlement: InitialCheckpointSettlement?
        var submitted = false
        // A native Send claim precedes dispatch. Only the validated callback
        // below acknowledges that sequence; a lost reply cannot grant recovery.
        var acknowledgedSendSequence = 0
        var claudeFirstUserSettlementSpent = false
        var temporary = false
        var temporaryRequested = false
        var grokPrivateSubmission: GrokPrivateSubmission?
        var grokFreshStart: OSAllocatedUnfairLock<GrokFreshStartPreparation>?
        var grokFreshStartRouteObservation: NSKeyValueObservation?
        // Retain only the sticky scalar in the observer callback, never this
        // Session or its view (a pending WebKit callback must not keep it alive).
        let grokPrivateRouteChanged = OSAllocatedUnfairLock(initialState: false)
        var grokPrivateRouteObservation: NSKeyValueObservation?
        // Explicit clearing is a separate lifecycle, never temporary mode or
        // a promise about the provider's server-side retention.
        var requiresExplicitClear: Bool { provider.lifecycle == .visibleTranscriptClear && !isDiscovery }
        var explicitClearReady = false
        var requiresSavedDelete: Bool { provider.lifecycle == .savedConversationDelete && !isDiscovery }
        var savedDeleteReady = false
        var savedRoutes: SavedConversationRoutes?
        var kimiProvisionalRouteWaitSpent = false
        var savedDeleteSubmission: FreshSubmissionBinding?
        final class SavedDeleteOperation {
            let id = UUID()
            let generation: UUID, url: URL, conversation: String, fingerprint: String
            let selection: WebsiteSelectionIntent, evidence: WebsiteSelectionEvidence
            var progress = SavedConversationDeletionProgress()
            init(generation: UUID, url: URL, conversation: String, fingerprint: String, selection: WebsiteSelectionIntent, evidence: WebsiteSelectionEvidence) {
                self.generation = generation; self.url = url; self.conversation = conversation
                self.fingerprint = fingerprint; self.selection = selection; self.evidence = evidence
            }
            var dictionary: [String: Any] {
                ["id": id.uuidString, "documentGeneration": generation.uuidString, "sequence": 1,
                 "firstUserFingerprint": fingerprint, "conversationURL": conversation]
            }
        }
        var savedDeleteOperation: SavedDeleteOperation?
        // The first cleanup failure survives later automatic/manual attempts.
        var cleanupFailureDiagnostic: WebsiteCleanupFailureDiagnostic?
        var cleanupFailureStage: WebsiteCleanupFailureDiagnostic.Stage?
        var cleanupAdapterFailure: WebsiteCleanupFailureDiagnostic.Adapter?
        var lifecycleVerified: Bool {
            switch provider.lifecycle {
            case .temporary: temporary
            case .visibleTranscriptClear: explicitClearReady
            case .savedConversationDelete: savedDeleteReady
            }
        }
        struct ExplicitClearSubmission {
            let generation: UUID
            let url: URL
            let promptFingerprint: String
            let outboundFingerprint: String
        }
        var groqStartAdmission: WebModelStartAdmission?
        var groqCompletionSource: GroqCompletionSource?
        var groqCompletedReplyProof: GroqCompletedReplyProof?
        struct ExplicitClearOperation {
            let id: UUID
            let generation: UUID
            let url: URL
            let sequence: Int
            let firstUserFingerprint: String
            let model: WebsiteModelChoice
            var dictionary: [String: Any] {
                ["id": id.uuidString, "documentGeneration": generation.uuidString,
                 "sequence": sequence, "firstUserFingerprint": firstUserFingerprint]
            }
        }
        var explicitClearSubmission: ExplicitClearSubmission?
        var explicitClearOperation: ExplicitClearOperation?
        var chatModeRequested = false
        var productModeEvidence: WebsiteProductModeEvidence?
        var sequence = 0
        struct SubmissionBinding {
            let sequence: Int
            let marker: String
            let promptFingerprint: String
            let outboundFingerprint: String
        }
        var preparedSubmission: SubmissionBinding?
        var currentSubmission: SubmissionBinding?
        var previousSubmission: SubmissionBinding?
        var currentSubmissionVerified = false
        // Claude proves only the first request of a fresh owned page. This is
        // separate from retained-turn ownership and grants no continuation.
        struct FreshSubmissionBinding {
            let generation: UUID
            let promptFingerprint: String
            let outboundFingerprint: String
        }
        struct FreshSubmissionCompletion {
            let binding: FreshSubmissionBinding
            let url: URL
            let responseFingerprint: String
            let selectionEvidence: WebsiteSelectionEvidence
        }
        var freshSubmissionBinding: FreshSubmissionBinding?
        var freshSubmissionCompletion: FreshSubmissionCompletion?
        var retainsClaudeTurn = false
        var supportsFreshSessionSubmission: Bool { provider == .claude && !isDiscovery && !retainsClaudeTurn }
        var submittedUTF8Count = 0
        var usesSubmissionOwnership: Bool { !isDiscovery && (provider == .gemini || provider == .chatgpt || retainsClaudeTurn) }
        var usesBoundedTurn: Bool { usesSubmissionOwnership && (provider == .chatgpt || retainsClaudeTurn) }
        var loggedGroqUserCountDiagnostic = false
        var confirmedUsers = 0
        var pendingSubmission = false
        var baseline = 0
        var response = ""
        var lastChanged = ContinuousClock.now
        var turnStarted = ContinuousClock.now
        var lastVerifiedGeneration: ContinuousClock.Instant?
        func responseDeadline(idleTimeout: Duration) -> ContinuousClock.Instant {
            (lastVerifiedGeneration ?? turnStarted) + idleTimeout
        }
        var responseProfile: WebsiteResponseProfile?
        var completionObserverArmed = false
        var completionMatchDiagnostic: (reason: String, routeKind: String)?
        var profiledFirstPositive = false
        var profiledFirstCompletionCandidate = false
        var profiledCompletionTransitions = 0
        enum NativeLifecyclePhase: String { case submitted, firstPositive, completion }
        var loggedNativeLifecyclePhases = Set<NativeLifecyclePhase>()
        func profileCompletionTransition(_ phase: WebsiteResponseProfile.Phase) {
            guard let responseProfile, profiledCompletionTransitions < 32 else { return }
            profiledCompletionTransitions += 1
            responseProfile.mark(phase)
        }
        var readTimeoutCount = 0
        var responseReadRetryUsed = false
        var firstBodyReadRecoveryActive = false
        var conversation: String?
        var routeContext: String?
        var conversationIdentity: String?
        var temporaryCookieRoutes = ChatGPTTemporaryConversationRoutes()
        var firstUserFingerprint: String?
        var promoted = false
        var documentGeneration: UUID?
        var completionCandidate = false
        var candidateSince: ContinuousClock.Instant?
        var initialReadRetry: ContinuousClock.Instant?
        var coldNamedChatRootRead = false
        var priorEmptyRootGeneration: UUID?
        var initialRootActionDispatched = false
        var initialRootReplacementSpent = false
        var initialReadFailures = 0
        var lastInspection: InspectionSignature?
        var loggedStructure = false
        var loggedReadinessStages: Set<Bool> = []
        var loggedCodeSequence: Int?
        var loggedCodeResponseCount: Int?
        var claudeCompletionDiagnosticLog = ClaudeCompletionDiagnosticLogBudget()
        var loggedFirstUserStructure = false
        var loggedGroqComposerFailure = false
        var loggedGrokComposerFailure = false
        var loggedGrokPrivateFailure = false
        var loggedGrokModelFailure = false
        var loggedGrokFirstUserFailure = false
        var loggedGrokUnexpectedRoute = false
        var loggedGroqSendFailure = false
        var loggedGroqSendReveal = false
        var loggedSavedAdapterFailure = false
        var loggedDeepSeekModeObservation = false
        var kimiDiscoveryProgress = KimiDiscoveryProgressLogBudget()
        var quotaDiagnosticLog = QuotaDiagnosticLogBudget()
        var modelSelectionRequested = false
        var modelSelectionVerified = false
        // Running observations retain negative pins, but never claim a fresh picker proof.
        var modelVerificationPending = false
        // Claude may temporarily detach its header before any reply exists.
        // This separate negative state never carries model or answer proof.
        var claudeModelObservationPending = false
        var deepSeekComposerHandoffPending = false
        var qwenPendingFirstBody: QwenPendingFirstBody?
        var loggedPendingModelVerification = false
        var selectionEvidence: WebsiteSelectionEvidence?
        var lastModelDiagnostic: String?
        var loggedClaudeRemountHostFailure = false
        var loggedModelMismatch = false
        var lastProductModeDiagnostic: String?
        var observedResponseCount = 0
        var responseCodeStructure: [String: Any]?
        var benchmarkObservationLogCount = 0
        var lastBenchmarkObservationLog: String?
        var failedPageDiagnosticAttempted = false
        var outboundUTF16Count: Int?
        var outboundUTF8Count: Int?
        // Diagnostic-only immutable hashes; populated only by a saved synthetic capture.
        var benchmarkObservationBinding: WebsiteBenchmarkCaptureLease.ObservationBinding?
        var resourceTimingSignatures: [String: String] = [:]
        struct ResponseProgressInspection {
            let sequence: Int
            let generation: UUID
            let fields: [String: Any]
            let responseNotice: String?
            let answerScope: String?
            let rendererGuard: String?
        }
        var responseProgressInspection: ResponseProgressInspection?
        var responseProgressEmitted = false
        // Private troubleshooting only; never part of response/model authority.
        var rendererWorkDiagnostic: (generation: UUID, sequence: Int, expiry: Double, value: [String: Any])?

        init(provider: Provider, tabID: UUID, view: WKWebView, documentGeneration: UUID, modelChoice: WebsiteModelChoice? = nil, modeChoice: WebsiteModeChoice? = nil,
             isDiscovery: Bool = false, isRecoveryProbe: Bool = false, kimiProfileID: UUID? = nil) {
            self.provider = provider
            savedRoutes = provider.savedConversationPolicy.map { SavedConversationRoutes(policy: $0) }
            self.modelChoice = modelChoice
            self.modeChoice = modeChoice
            self.kimiProfileID = kimiProfileID
            self.isDiscovery = isDiscovery
            self.isRecoveryProbe = isRecoveryProbe
            self.tabID = tabID
            self.view = view
            initialDocumentGeneration = documentGeneration
        }
    }


    private final class GeminiPostBlockDiagnostic {
        let id = UUID()
        let started: ContinuousClock.Instant
        let deadline: ContinuousClock.Instant
        let checkpointID: UUID
        var lease: EmbeddedBrowserSession.GeminiPostBlockNativeLease?
        var task: Task<Data, Never>?
        var generations: [UUID: Int] = [:]
        var lastSignature: String?
        var records = 0
        var truncated = false
        var completed = false
        var physicallyClosed = false
        var interruption: String?

        init(duration: Duration, checkpointID: UUID) {
            let started = ContinuousClock.now
            self.started = started
            deadline = started + duration
            self.checkpointID = checkpointID
        }
    }

    private static var compiledPostBlockDiagnostic: Bool {
        #if COMPUTA_GEMINI_POST_BLOCK_DIAGNOSTIC
        true
        #else
        false
        #endif
    }

    private let browser: EmbeddedBrowserSession
    private let geminiPostBlockDiagnosticEnabled: Bool
    private var geminiPostBlockDiagnosticDuration: Duration = .seconds(5)
    private let createTab: @MainActor (URL) throws -> UUID
    private let createKimiTab: @MainActor (URL, UUID) throws -> UUID
    private let isolatesChatGPTInference: Bool
    private var pendingInferenceStarts = 0
    private static let maximumActiveInferences = 4
    private static let maximumAdditionalCleanupHandles = 4
    private var occupiedInferenceSlots: Int {
        var owned = 0, cleanupOnly = 0
        for session in sessions.values where !session.isDiscovery {
            owned += 1
            if session.retainedForCleanup && session.inFlightInferenceRequests == 0 { cleanupOnly += 1 }
        }
        // Excess cleanup handles still occupy ordinary slots. Keep unresolved
        // profile preparations charged until their real callbacks have drained.
        return owned - min(cleanupOnly, Self.maximumAdditionalCleanupHandles)
            + pendingInferenceStarts + browser.failedChatGPTInferenceCookiePreparationCount
    }
    private let world = WKContentWorld.world(name: "computa-chatgpt-model-v1")
    private var sessions: [String: Session] = [:]
    private var finishingTasks: [String: Task<Data, Never>] = [:]
    private var closedSessions: [String: (created: ContinuousClock.Instant, receipt: Data)] = [:]
    private struct ProviderGate {
        let id = UUID()
        let failure: Failure
        let kimiProfileID: UUID?

        init(failure: Failure, kimiProfileID: UUID? = nil) {
            self.failure = failure
            self.kimiProfileID = kimiProfileID
        }
    }
    // Verification and quota gates still apply across Kimi profiles. A sign-in
    // observation belongs only to the store that made it (nil is the regular store).
    private var providerGates: [Provider: ProviderGate] = [:]
    private var kimiSignInGates: [UUID?: ProviderGate] = [:]

    private func providerGate(_ provider: Provider, kimiProfileID: UUID?) -> ProviderGate? {
        providerGates[provider] ?? (provider == .kimi ? kimiSignInGates[kimiProfileID] : nil)
    }

    /// A normal human landing may request read-only recovery of one observed
    /// sign-in gate. This token never clears a gate or authorizes a model Send.
    struct SignInRecoveryGate {
        fileprivate let owner: UUID
        fileprivate let provider: Provider
        fileprivate let id: UUID
        fileprivate init(owner: UUID, provider: Provider, id: UUID) {
            self.owner = owner; self.provider = provider; self.id = id
        }
    }
    private let signInRecoveryOwner = UUID()

    func signInRecoveryGate(provider rawProvider: String) -> SignInRecoveryGate? {
        guard let provider = Provider(rawValue: rawProvider), provider == .deepseek || provider == .chatgpt else { return nil }
        synchronizeProviderGate(provider)
        guard let gate = providerGates[provider], gate.failure == .signInRequired else { return nil }
        return SignInRecoveryGate(owner: signInRecoveryOwner, provider: provider, id: gate.id)
    }

    func isSignInRecoveryGateCurrent(_ token: SignInRecoveryGate) -> Bool {
        guard token.owner == signInRecoveryOwner, token.provider == .deepseek || token.provider == .chatgpt else { return false }
        synchronizeProviderGate(token.provider)
        return providerGates[token.provider].map { $0.id == token.id && $0.failure == .signInRequired } == true
    }

    private func signInRecoveryIsQuiescent(_ token: SignInRecoveryGate) -> Bool {
        pendingInferenceStarts == 0 && !sessions.values.contains {
            $0.provider == token.provider && !$0.isDiscovery
        }
    }

    func canRecoverSignInGate(_ token: SignInRecoveryGate) -> Bool {
        isSignInRecoveryGateCurrent(token) && signInRecoveryIsQuiescent(token)
    }

    /// Post-discovery bookkeeping only. Native discovery owns the unchanged
    /// exact mode, cleanup and newer-gate checks that actually remove the gate.
    func didClearSignInRecoveryGate(_ token: SignInRecoveryGate) -> Bool {
        guard token.owner == signInRecoveryOwner, token.provider == .deepseek || token.provider == .chatgpt else { return false }
        synchronizeProviderGate(token.provider)
        return providerGates[token.provider] == nil && signInRecoveryIsQuiescent(token)
    }
    private var qwenModelUsageGates: [String: ProviderGate] = [:]
    private var chatGPTPrewarmingEnabled = false
    private var scripts: [Provider: String] = [:]
    private var observationDiagnosticSource: String?
    private var observationDiagnosticLogBudgets: [String: ChatGPTObservationDiagnostic.LogBudget] = [:]
    private var preparationTimeout: Duration = .seconds(45)
    private var responseTimeout: Duration = .seconds(300)
    private var inspectionTimeout: Duration = .seconds(30)
    private static let completionQuietInterval: Duration = .milliseconds(1_600)
    private static let qwenCompletionCheckLead: Duration = .seconds(8)
    private var initialCheckpointSettlementTimeout: Duration = .seconds(3)
    private static let inspectionLog = Logger(subsystem: "com.ahmedelamin.LocalCodex", category: "EmbeddedWebModel")
    private struct InspectionSignature: Equatable {
        let responses: Int, users: Int, sequence: Int, textBytes: Int
        let pending: Bool, busy: Bool, answerComplete: Bool, ownershipPending: Bool, composer: Bool, temporary: Bool, temporaryActionAvailable: Bool
        let modernMarkers: Int, logicalAnswers: Int, scopedCopies: Int, enabledCopies: Int, depth: Int
    }

    /// Only finite picker state, never model/response/ownership evidence.
    struct KimiDiscoveryProgressDiagnostic: Hashable {
        enum Phase: String, CaseIterable { case unclaimed, opening, moreOpening, moreClosing, selected, verifying, closing, verified, other }
        let phase: Phase
        let mainMenuPresent: Bool, mainExpanded: Bool, mainCollapsed: Bool
        let submenuClaimed: Bool, submenuPresent: Bool, submenuExpanded: Bool, submenuCollapsed: Bool

        init?(_ raw: Any?) {
            let flags = ["mainMenuPresent", "mainExpanded", "mainCollapsed", "submenuClaimed",
                         "submenuPresent", "submenuExpanded", "submenuCollapsed"]
            guard let value = raw as? [String: Any], Set(value.keys) == Set(flags + ["phase"]),
                  let rawPhase = value["phase"] as? String, let phase = Phase(rawValue: rawPhase) else { return nil }
            var parsed: [String: Bool] = [:]
            for key in flags {
                guard let flag = value[key] as? NSNumber, CFGetTypeID(flag) == CFBooleanGetTypeID() else { return nil }
                parsed[key] = flag.boolValue
            }
            self.phase = phase
            mainMenuPresent = parsed["mainMenuPresent"]!; mainExpanded = parsed["mainExpanded"]!; mainCollapsed = parsed["mainCollapsed"]!
            submenuClaimed = parsed["submenuClaimed"]!; submenuPresent = parsed["submenuPresent"]!
            submenuExpanded = parsed["submenuExpanded"]!; submenuCollapsed = parsed["submenuCollapsed"]!
        }

        var logFields: String {
            "phase=\(phase.rawValue) mainMenuPresent=\(mainMenuPresent) mainExpanded=\(mainExpanded) mainCollapsed=\(mainCollapsed) submenuClaimed=\(submenuClaimed) submenuPresent=\(submenuPresent) submenuExpanded=\(submenuExpanded) submenuCollapsed=\(submenuCollapsed)"
        }
    }

    /// Distinct-state deduplication has a fixed budget. Even when it is spent,
    /// retain one latest finite observation for the pre-cleanup terminal record.
    struct KimiDiscoveryProgressLogBudget {
        private var seen = Set<KimiDiscoveryProgressDiagnostic>()
        private var latest: KimiDiscoveryProgressDiagnostic?
        private var finished = false
        mutating func observe(_ diagnostic: KimiDiscoveryProgressDiagnostic) -> String? {
            guard !finished else { return nil }
            latest = diagnostic
            guard seen.count < 12, seen.insert(diagnostic).inserted else { return nil }
            return diagnostic.logFields
        }
        mutating func finish() -> String? {
            guard !finished else { return nil }
            finished = true
            return latest?.logFields
        }
    }

    static func removeKimiDiscoveryProgressDiagnostic(from observation: inout [String: Any],
        provider: Provider, action: String) -> KimiDiscoveryProgressDiagnostic? {
        let raw = observation.removeValue(forKey: "discoveryProgressDiagnostic")
        guard provider == .kimi, ["discoverModels", "selectModel"].contains(action) else { return nil }
        return KimiDiscoveryProgressDiagnostic(raw)
    }

    /// Diagnostic-only budget: two changed progress shapes, a reserved first
    /// idle-incomplete shape, and one completion per acknowledged submission.
    /// Old observations cannot renew it; unknown busy state is not idle.
    struct ClaudeCompletionDiagnosticLogBudget {
        private var sequence = 0
        private var last: String?
        private var progressRecords = 0
        private var idleRecorded = false
        private var completed = false

        @MainActor mutating func admit(_ value: String, sequence current: Int, busy: Bool?, complete: Bool) -> Bool {
            guard (1...EmbeddedWebModelTransport.maximumTurnSubmissions).contains(current), current >= sequence else { return false }
            if current != sequence {
                sequence = current; last = nil; progressRecords = 0; idleRecorded = false; completed = false
            }
            guard !completed else { return false }
            if complete {
                completed = true; last = value
                return true
            }
            if busy == false, !idleRecorded {
                idleRecorded = true; last = value
                return true
            }
            guard value != last, progressRecords < 2 else { return false }
            last = value; progressRecords += 1
            return true
        }
    }
    /// At most five observations per owned session. Progress cannot consume
    /// either the first failure or the cleanup stop proof's reserved slot.
    /// These records never affect provider gates or cleanup authority.
    struct QuotaDiagnosticLogBudget {
        private var last: [String]?
        private var lastAction: String?
        private var progressRecords = 0
        private var failureRecorded = false
        private var stopRecorded = false

        mutating func admit(_ records: [String], action: String, force: Bool, discovery: Bool = false) -> Bool {
            if action == "stop" {
                guard !stopRecorded else { return false }
                stopRecorded = true
            } else if force {
                guard !failureRecorded else { return false }
                failureRecorded = true
            } else {
                // Reserve the third discovery observation for the closed picker.
                let limit = discovery && action != "discoverModels" ? 2 : 3
                guard records != last || action != lastAction, progressRecords < limit else { return false }
                progressRecords += 1
            }
            last = records; lastAction = action
            return true
        }
    }
    #if DEBUG
    enum FirstUserExpansionRouteCheckpoint { case routeAccepted, continuationInput }
    struct ModelValidationObservationForTesting: Codable, Sendable {
        enum Action: String, Codable, Sendable { case inspect, submit, verifyModel, verifyProductMode, other }
        let action: Action
        let enforceModel: Bool
        let allowPending: Bool
        let recheck: Bool
        let pending: Bool
        let evidencePresent: Bool
    }
    private var modelValidationObserverForTesting: (@MainActor (ModelValidationObservationForTesting) -> Void)?
    private var beforePageResultValidationForTesting: (@MainActor (String) async -> Void)?
    private var qwenQuotaObservationTransformForTesting: (([String: Any]) -> [String: Any])?
    private var preparedEditorReadinessTransformForTesting: (@MainActor (Any?) -> Any?)?
    private var beforePageResultValidationDetailedForTesting: (@MainActor (String, Bool) async -> Void)?
    private var firstUserDiagnosticsObserverForTesting: (@MainActor ([String]) -> Void)?
    private var deepSeekModeDiagnosticObserverForTesting: (@MainActor (String) -> Void)?
    private var routeDiscardDiagnosticsObserverForTesting: (@MainActor ([String]) -> Void)?
    private var boundCertificateDiagnosticsObserverForTesting: (@MainActor (String) -> Void)?
    private var claudeCompletionDiagnosticsObserverForTesting: (@MainActor (String) -> Void)?
    private var claudeSendFailureObserverForTesting: (@MainActor (String) -> Void)?
    private var submissionDiagnosticsObserverForTesting: (@MainActor (String, String) -> Void)?
    private var firstUserStructureEmissionObserverForTesting: (@MainActor (Bool, String) -> Void)?
    private var kimiDiscoveryProgressObserverForTesting: (@MainActor (String) -> Void)?
    private var kimiSavedRouteRejectionObserverForTesting: (@MainActor (String) -> Void)?
    private var kimiProvisionalRouteWaitObserverForTesting: (@MainActor (String) -> Void)?
    private var modelDiagnosticsObserverForTesting: (@MainActor (String) -> Void)?
    private var claudeRemountHostObserverForTesting: (@MainActor (String) -> Void)?
    private var adapterTimeoutObserverForTesting: (@MainActor (String) -> Void)?
    private var failedPageDiagnosticObserverForTesting: (@MainActor (String) -> Void)?
    private var groqSendRevealObserverForTesting: (@MainActor (String) -> Void)?
    private var resourceTimingDiagnosticObserverForTesting: (@MainActor (String) -> Void)?
    private var responseProgressDiagnosticObserverForTesting: (@MainActor (String) -> Void)?
    private var completionObserverDiagnosticObserverForTesting: (@MainActor (String) -> Void)?
    private var userCountDiagnosticObserverForTesting: (@MainActor (String) -> Void)?
    private var rendererGuardDiagnosticObserverForTesting: (@MainActor (String) -> Void)?
    private var initialCheckpointSettlementObserverForTesting: (@MainActor ([String: Any]) -> Void)?
    private var geminiPostBlockObserverForTesting: (@MainActor ([String: Any]) -> Void)?
    private var firstUserExpansionRouteCheckpointForTesting: (@MainActor (FirstUserExpansionRouteCheckpoint) async -> Void)?
    private var adapterFailureBeforeCommitForTesting: (@MainActor () -> Void)?
    func setAdapterFailureBeforeCommitForTesting(_ hook: @escaping @MainActor () -> Void) {
        adapterFailureBeforeCommitForTesting = hook
    }
    private var rendererFailureDiagnosticDefaultsForTesting: UserDefaults?
    private var rendererFailureDiagnosticSourceForTesting: String?
    private var rendererFailureDiagnosticSinkForTesting: ((Data) -> Void)?

    func setRendererFailureDiagnosticForTesting(defaults: UserDefaults, source: String?, sink: @escaping (Data) -> Void) {
        rendererFailureDiagnosticDefaultsForTesting = defaults
        rendererFailureDiagnosticSourceForTesting = source
        rendererFailureDiagnosticSinkForTesting = sink
    }

    func rendererWorkDiagnosticForTesting(sessionToken: String) -> [String: Any]? {
        sessions[sessionToken]?.rendererWorkDiagnostic?.value
    }
    #endif

    init(browser: EmbeddedBrowserSession, geminiPostBlockDiagnostic: Bool? = nil) {
        self.geminiPostBlockDiagnosticEnabled = geminiPostBlockDiagnostic ?? Self.compiledPostBlockDiagnostic
        self.browser = browser
        self.createTab = { try browser.createModelTab(url: $0) }
        self.createKimiTab = { try browser.createKimiModelTab(url: $0, profileID: $1) }
        self.isolatesChatGPTInference = true
    }

    #if DEBUG
    init(browser: EmbeddedBrowserSession, geminiPostBlockDiagnostic: Bool? = nil,
         createKimiTabForTesting: (@MainActor (URL, UUID) throws -> UUID)? = nil,
         createTabForTesting: @escaping @MainActor (URL) throws -> UUID) {
        self.geminiPostBlockDiagnosticEnabled = geminiPostBlockDiagnostic ?? Self.compiledPostBlockDiagnostic
        self.browser = browser
        self.createTab = createTabForTesting
        self.createKimiTab = createKimiTabForTesting ?? { try browser.createKimiModelTab(url: $0, profileID: $1) }
        self.isolatesChatGPTInference = false
    }


    @discardableResult
    func setGeminiPostBlockDiagnosticWindowForTesting(_ duration: Duration) -> Bool {
        guard !browser.hasConsumedGeminiPostBlockDiagnostic else { return false }
        geminiPostBlockDiagnosticDuration = max(.milliseconds(1), min(.seconds(5), duration))
        return true
    }

    func setGeminiPostBlockDiagnosticObserverForTesting(_ observer: (@MainActor ([String: Any]) -> Void)?) {
        geminiPostBlockObserverForTesting = observer
    }

    func geminiPostBlockDiagnosticDeadlineForTesting(sessionToken: String) -> ContinuousClock.Instant? {
        sessions[sessionToken]?.postBlockDiagnostic?.deadline
    }

    func canDisposeUntouchedGoogleCheckpointForTesting(sessionToken: String) -> Bool {
        sessions[sessionToken].map(canDisposeUntouchedGoogleCheckpoint) ?? false
    }

    /// Negative fixtures can only remove eligibility, never create proof or input.
    func invalidateGeminiPostBlockEligibilityForTesting(sessionToken: String, submitted: Bool, adapterDispatched: Bool) {
        guard let session = sessions[sessionToken] else { return }
        if submitted { session.submitted = true; session.sequence = max(1, session.sequence) }
        if adapterDispatched { session.providerAdapterEverDispatched = true }
    }

    func revokeGeminiPostBlockObservationForTesting(sessionToken: String) {
        guard let lease = sessions[sessionToken]?.postBlockDiagnostic?.lease else { return }
        browser.endGeminiPostBlockNativeObservation(lease)
    }

    func createGeminiPostBlockRoleSessionForTesting(provider: Provider, isDiscovery: Bool, isRecoveryProbe: Bool) throws -> String {
        guard providerGates[provider] == nil, !browser.savedHumanVerificationProviders.contains(provider.rawValue) else {
            throw Failure.humanVerificationRequired(provider)
        }
        return try createSession(provider: provider, choice: nil, isDiscovery: isDiscovery,
                                 isRecoveryProbe: isRecoveryProbe).token
    }

    func setBeforePageResultValidationForTesting(_ hook: (@MainActor (String) async -> Void)?) {
        beforePageResultValidationForTesting = hook
    }

    func setGroqSendRevealObserverForTesting(_ observer: (@MainActor (String) -> Void)?) {
        groqSendRevealObserverForTesting = observer
    }

    /// Synthetic native-receipt tests only; never part of a release observation.
    func setQwenQuotaObservationTransformForTesting(_ transform: (([String: Any]) -> [String: Any])?) {
        qwenQuotaObservationTransformForTesting = transform
    }

    func setPreparedEditorReadinessTransformForTesting(_ transform: (@MainActor (Any?) -> Any?)?) {
        preparedEditorReadinessTransformForTesting = transform
    }

    /// Separate model-enforced reads from product-only lineage observations.
    func setBeforePageResultValidationDetailedForTesting(_ hook: (@MainActor (String, Bool) async -> Void)?) {
        beforePageResultValidationDetailedForTesting = hook
    }

    func setSubmissionDiagnosticsObserverForTesting(_ observer: (@MainActor (String, String) -> Void)?) {
        submissionDiagnosticsObserverForTesting = observer
    }

    func setDeepSeekModeDiagnosticObserverForTesting(_ observer: (@MainActor (String) -> Void)?) {
        deepSeekModeDiagnosticObserverForTesting = observer
    }

    func setFirstUserDiagnosticsObserverForTesting(_ observer: (@MainActor ([String]) -> Void)?) {
        firstUserDiagnosticsObserverForTesting = observer
    }

    func setRouteDiscardDiagnosticsObserverForTesting(_ observer: (@MainActor ([String]) -> Void)?) {
        routeDiscardDiagnosticsObserverForTesting = observer
    }

    func setBoundCertificateDiagnosticsObserverForTesting(_ observer: (@MainActor (String) -> Void)?) {
        boundCertificateDiagnosticsObserverForTesting = observer
    }

    func setClaudeCompletionDiagnosticsObserverForTesting(_ observer: (@MainActor (String) -> Void)?) {
        claudeCompletionDiagnosticsObserverForTesting = observer
    }

    func setClaudeSendFailureObserverForTesting(_ observer: (@MainActor (String) -> Void)?) {
        claudeSendFailureObserverForTesting = observer
    }

    /// Exercise the ordinary full-model observation without the running-answer
    /// optimization. This read cannot insert, submit, or select a model.
    func inspectWithFullModelForTesting(sessionToken: String) async throws -> [String: Any] {
        guard let session = sessions[sessionToken], session.state == "running", session.submitted else {
            throw Failure.invalidRequest
        }
        _ = try await page(session, action: "inspect", allowPendingChatGPTModelVerification: false)
        guard let state = try JSONSerialization.jsonObject(with: snapshot(session)) as? [String: Any] else {
            throw Failure.invalidRequest
        }
        return state
    }

    func setFirstUserStructureEmissionObserverForTesting(_ observer: (@MainActor (Bool, String) -> Void)?) {
        firstUserStructureEmissionObserverForTesting = observer
    }

    func setModelValidationObserverForTesting(_ observer: (@MainActor (ModelValidationObservationForTesting) -> Void)?) {
        modelValidationObserverForTesting = observer
    }

    func setKimiDiscoveryProgressObserverForTesting(_ observer: (@MainActor (String) -> Void)?) {
        kimiDiscoveryProgressObserverForTesting = observer
    }

    func setKimiSavedRouteRejectionObserverForTesting(_ observer: (@MainActor (String) -> Void)?) {
        kimiSavedRouteRejectionObserverForTesting = observer
    }

    func setKimiProvisionalRouteWaitObserverForTesting(_ observer: (@MainActor (String) -> Void)?) {
        kimiProvisionalRouteWaitObserverForTesting = observer
    }

    func setModelDiagnosticsObserverForTesting(_ observer: (@MainActor (String) -> Void)?) {
        modelDiagnosticsObserverForTesting = observer
    }

    func setClaudeRemountHostObserverForTesting(_ observer: (@MainActor (String) -> Void)?) {
        claudeRemountHostObserverForTesting = observer
    }

    func setAdapterTimeoutObserverForTesting(_ observer: (@MainActor (String) -> Void)?) {
        adapterTimeoutObserverForTesting = observer
    }

    func setFailedPageDiagnosticObserverForTesting(_ observer: (@MainActor (String) -> Void)?) {
        failedPageDiagnosticObserverForTesting = observer
    }

    func setResourceTimingDiagnosticObserverForTesting(_ observer: (@MainActor (String) -> Void)?) {
        resourceTimingDiagnosticObserverForTesting = observer
    }

    func setResponseProgressDiagnosticObserverForTesting(_ observer: (@MainActor (String) -> Void)?) {
        responseProgressDiagnosticObserverForTesting = observer
    }

    func setCompletionObserverDiagnosticObserverForTesting(_ observer: (@MainActor (String) -> Void)?) {
        completionObserverDiagnosticObserverForTesting = observer
    }

    func setUserCountDiagnosticObserverForTesting(_ observer: (@MainActor (String) -> Void)?) {
        userCountDiagnosticObserverForTesting = observer
    }

    func setRendererGuardDiagnosticObserverForTesting(_ observer: (@MainActor (String) -> Void)?) {
        rendererGuardDiagnosticObserverForTesting = observer
    }

    func setFirstUserExpansionRouteCheckpointForTesting(_ hook: (@MainActor (FirstUserExpansionRouteCheckpoint) async -> Void)?) {
        firstUserExpansionRouteCheckpointForTesting = hook
    }

    /// Shorten only before any checkpoint window starts; tests cannot renew one.
    @discardableResult
    func setInitialCheckpointSettlementTimeoutForTesting(_ timeout: Duration) -> Bool {
        guard sessions.values.allSatisfy({ $0.initialCheckpointSettlement == nil }) else { return false }
        initialCheckpointSettlementTimeout = max(.milliseconds(1), min(.seconds(3), timeout))
        return true
    }

    func initialCheckpointSettlementDeadlineForTesting(sessionToken: String) -> ContinuousClock.Instant? {
        sessions[sessionToken]?.initialCheckpointSettlement?.deadline
    }

    func setInitialCheckpointSettlementObserverForTesting(_ observer: (@MainActor ([String: Any]) -> Void)?) {
        initialCheckpointSettlementObserverForTesting = observer
    }

    func setTimeoutsForTesting(preparation: Duration, response: Duration) {
        preparationTimeout = max(.milliseconds(1), min(.seconds(45), preparation))
        responseTimeout = max(.milliseconds(1), min(.seconds(300), response))
    }

    /// Establish the test's original response deadline after its owned queue
    /// blocker has started; this never runs in production or renews a retry.
    func anchorResponseDeadlineForTesting(sessionToken: String) -> Bool {
        guard let session = sessions[sessionToken], session.state == "running", session.submitted,
              session.firstUserFingerprint != nil, !session.pendingSubmission else { return false }
        session.turnStarted = .now
        session.lastVerifiedGeneration = nil
        return true
    }

    func setInspectionTimeoutForTesting(_ timeout: Duration) {
        inspectionTimeout = max(.milliseconds(1), min(.seconds(30), timeout))
    }

    /// Negative-only: removing a receipt cannot authorize a read or input.
    func revokeAcknowledgedSendForTesting(sessionToken: String) -> Bool {
        guard let session = sessions[sessionToken], session.acknowledgedSendSequence > 0 else { return false }
        session.acknowledgedSendSequence = 0
        return true
    }
    #endif

    /// Called only through the native server's manually armed handoff, never request().
    func grantInspectorDiagnostic(_ authorization: ChatGPTInspectorLease, sessionToken: String) async -> Bool {
        guard !Task.isCancelled, let session = sessions[sessionToken], session.provider == .chatgpt,
              !session.isDiscovery, !session.isRecoveryProbe, ["ready", "complete"].contains(session.state),
              session.temporary, session.modelSelectionVerified, session.selectionEvidence != nil,
              browser.webView(for: session.tabID) === session.view,
              let generation = browser.documentGeneration(for: session.tabID),
              generation == (session.documentGeneration ?? session.initialDocumentGeneration),
              let binding = authorization.bind(view: ObjectIdentifier(session.view), ownerToken: session.token, generation: generation) else { return false }
        return browser.grantModelInspectorDiagnostic(binding, tabID: session.tabID, view: session.view,
            ownerToken: session.token, generation: generation)
    }

    func revokeInspectorDiagnostic(sessionToken: String) async {
        guard let session = sessions[sessionToken] else { return }
        browser.revokeModelInspectorDiagnostic(tabID: session.tabID, ownerToken: session.token)
    }

    /// Called only after the ordinary loading Poll has proved this empty owned
    /// page ready. The task-local child was joined to its exact native Start.
    /// Failure is diagnostic-only; no wait, new request, Send gate or retry.
    private func grantGroqFixtureInspectorIfReady(_ session: Session) {
        guard !Task.isCancelled, sessions[session.token] === session,
              let lease = session.groqOwnedStatus, lease.isCurrent, lease.inspectorOrdinal != nil,
              session.provider == .groq, session.modelChoice == GroqOwnedStatusLease.Profile.gptoss120b.choice,
              session.modelChoice == lease.modelChoice, !session.isDiscovery, !session.isRecoveryProbe,
              session.state == "ready", !session.submitted, !session.pendingSubmission,
              session.sequence == 0, session.acknowledgedSendSequence == 0,
              session.baseline == 0, session.confirmedUsers == 0, session.firstUserFingerprint == nil,
              !session.temporary, session.explicitClearReady, session.lifecycleVerified,
              session.modelSelectionVerified, case .model(let proof)? = session.selectionEvidence,
              proof.selected.key == lease.modelChoice.key, proof.selected.label == lease.modelChoice.label,
              browser.webView(for: session.tabID) === session.view,
              let generation = session.documentGeneration,
              browser.documentGeneration(for: session.tabID) == generation,
              session.view.url == session.provider.startURL(choice: session.modelChoice),
              let binding = lease.bindInspector(view: ObjectIdentifier(session.view), ownerToken: session.token, generation: generation) else { return }
        if !browser.grantGroqFixtureInspectorDiagnostic(binding, tabID: session.tabID, view: session.view,
            ownerToken: session.token, generation: generation) { binding.revoke() }
    }

    /// Only this native transport can attest that the invocation never acquired
    /// an inference page. The original model error remains separate from that proof.
    struct PrecreationRejection: Error, Sendable {
        let admission: WebModelStartAdmission
        let failure: any Error

        fileprivate init(admission: WebModelStartAdmission, failure: Failure) {
            self.admission = admission
            self.failure = failure
        }

        fileprivate init(invalidChatGPTCookieSource admission: WebModelStartAdmission) {
            self.admission = admission
            self.failure = ChatGPTInferenceCookieSeed.Failure.invalidSource
        }
    }

    func start(params: Data, admission: WebModelStartAdmission,
               authorization: ChatGPTRequestMetadataLease?) async throws -> Data {
        var admitted = false
        defer { if !admitted { ClaudeResponseStreamLease.current?.revoke(); QwenMarkerWireLease.current?.revoke() } }
        guard admission.parameters == params,
              let values = try JSONSerialization.jsonObject(with: params) as? [String: String],
              let selection = WebsiteModelCatalog.inferenceSelection(for: admission.modelID),
              values["provider"] == admission.provider, selection.provider == admission.provider,
              selection.choice?.canonicalJSONString == values["modelChoice"],
              authorization == nil || admission.provider == "chatgpt" else {
            authorization?.revoke()
            ClaudeResponseStreamLease.current?.revoke()
            throw Failure.invalidRequest
        }
        admitted = true
        return try await start(values, requestMetadata: authorization, admission: admission)
    }

    func startWithRequestMetadata(params: Data, authorization: ChatGPTRequestMetadataLease) async throws -> Data {
        QwenMarkerWireLease.current?.revoke()
        ClaudeResponseStreamLease.current?.revoke()
        guard let values = try JSONSerialization.jsonObject(with: params) as? [String: String],
              values["provider"] == "chatgpt" else { authorization.revoke(); throw Failure.invalidRequest }
        return try await start(values, requestMetadata: authorization)
    }

    func activateRequestMetadata(sessionToken: String) async -> Bool {
        guard let session = sessions[sessionToken], session.provider == .chatgpt, !session.isDiscovery,
              !session.isRecoveryProbe, session.state == "ready", !session.submitted,
              session.temporary, session.modelSelectionVerified, session.selectionEvidence != nil else { return false }
        let snapshot = await browser.modelRequestMetadata(command: "activate", tabID: session.tabID,
            view: session.view, ownerToken: session.token)
        return snapshot?.active == true && snapshot?.expired == false
    }

    func stopRequestMetadata(sessionToken: String) async -> ChatGPTRequestMetadataSnapshot? {
        guard let session = sessions[sessionToken], session.provider == .chatgpt else { return nil }
        return await browser.modelRequestMetadata(command: "stop", tabID: session.tabID,
            view: session.view, ownerToken: session.token)
    }

    func snapshotRequestMetadata(sessionToken: String) async -> ChatGPTRequestMetadataSnapshot? {
        guard let session = sessions[sessionToken], session.provider == .chatgpt else { return nil }
        return await browser.modelRequestMetadata(command: "snapshot", tabID: session.tabID,
            view: session.view, ownerToken: session.token)
    }

    /// Return only the frozen native completed-reply proof. This performs no
    /// page read and cannot mint a proof from a diagnostic or cached text alone.
    func snapshotGroqCompletedLiteralProof(sessionToken: String) async -> GroqCompletedReplyProof? {
        guard let proof = currentGroqCompletedReplyProof(sessionToken: sessionToken),
              case .literal = proof.payload else { return nil }
        return proof
    }

    func snapshotGroqCompletedRenderedMessageProof(sessionToken: String) async -> GroqCompletedReplyProof? {
        guard let proof = currentGroqCompletedReplyProof(sessionToken: sessionToken),
              case .renderedMessage = proof.payload else { return nil }
        return proof
    }

    private func currentGroqCompletedReplyProof(sessionToken: String) -> GroqCompletedReplyProof? {
        guard !Task.isCancelled, let session = sessions[sessionToken],
              let proof = session.groqCompletedReplyProof,
              session.provider == .groq, session.state == "complete", session.terminalFailure == nil,
              !session.isDiscovery, !session.isRecoveryProbe, !session.temporary,
              finishingTasks[sessionToken] == nil, session.explicitClearOperation == nil,
              session.groqStartAdmission == proof.admission, proof.admission.provider == "groq",
              session.token == proof.sessionToken, session.modelChoice == proof.modelChoice,
              proof.admission.modelID == proof.modelChoice.modelID, session.modelSelectionVerified,
              case .model(let model)? = session.selectionEvidence,
              model.selected.key == proof.modelChoice.key, model.selected.label == proof.modelChoice.label,
              session.sequence == 1, proof.sequence == 1, session.baseline == 0,
              session.submitted, session.acknowledgedSendSequence == 1,
              !session.pendingSubmission, session.confirmedUsers == 1, session.observedResponseCount == 1,
              session.documentGeneration == proof.documentGeneration,
              browser.webView(for: session.tabID) === session.view,
              browser.documentGeneration(for: session.tabID) == proof.documentGeneration,
              let binding = session.explicitClearSubmission,
              binding.generation == proof.documentGeneration, session.view.url == binding.url,
              binding.url == session.provider.startURL(choice: proof.modelChoice),
              session.explicitClearReady, session.firstUserFingerprint == proof.firstUserFingerprint,
              binding.outboundFingerprint == proof.firstUserFingerprint,
              binding.promptFingerprint == proof.promptFingerprint,
              Self.promptFingerprint(session.response) == proof.responseSHA256 else { return nil }
        do { try checkProviderGate(session) } catch { return nil }
        return proof
    }

    func snapshotResponseChoiceStatus(sessionToken: String) async -> WebsiteResponseChoiceStatus? {
        // No page evaluation, DOM/model read, await, or action. Cancellation
        // does not erase a spent claim; a lost native binding returns absence.
        guard let session = sessions[sessionToken], session.provider == .qwen,
              session.savedResponseChoice != nil, session.sequence == 1, session.acknowledgedSendSequence == 1,
              session.submitted, session.requiresSavedDelete, session.savedDeleteReady, session.lifecycleVerified,
              let choice = session.modelChoice, choice.key == choice.label,
              ["Qwen3.7-Plus", "Qwen3.8-Max"].contains(choice.label),
              let binding = session.savedDeleteSubmission, session.documentGeneration == binding.generation,
              sessions[session.token] === session, finishingTasks[session.token] == nil,
              browser.webView(for: session.tabID) === session.view,
              browser.documentGeneration(for: session.tabID) == binding.generation,
              let token = UUID(uuidString: session.token),
              let raw = Self.savedResponseChoiceActionReceipt(spent: session.savedResponseChoiceGrant != nil,
                acknowledged: session.savedResponseChoiceAcknowledged), let receipt = WebsiteResponseChoiceReceipt(raw) else { return nil }
        return .init(sessionToken: token, documentGeneration: binding.generation, modelID: choice.modelID, sequence: 1, receipt: receipt)
    }

    /// Snapshot native memory only. It never waits, evaluates WebKit, reads the
    /// provider or supplies a fresh body/model/output proof.
    func snapshotQwenResponseProgress(sessionToken: String) async -> QwenResponseProgressStatus? {
        // A terminal native format rejection may retain only the prior cache.
        // This does not revive the session or authorize another page operation.
        guard let session = sessions[sessionToken], session.provider == .qwen, !session.isDiscovery,
              !session.isRecoveryProbe, !session.retainedForCleanup,
              (session.state == "running" || session.state == "failed"
                && session.terminalFailure == .responseFormatUnavailable), session.submitted,
              session.sequence == 1, session.acknowledgedSendSequence == 1,
              sessions[session.token] === session, finishingTasks[session.token] == nil,
              let binding = session.savedDeleteSubmission, session.documentGeneration == binding.generation,
              browser.webView(for: session.tabID) === session.view,
              browser.documentGeneration(for: session.tabID) == binding.generation,
              let native = browser.modelSignalProgress(tabID: session.tabID, view: session.view,
                  ownerToken: session.token, generation: binding.generation),
              let token = UUID(uuidString: session.token), let model = session.modelChoice else { return nil }
        let progress = session.qwenProgress
        var last: Any = NSNull()
        let lastState: String
        if let held = progress.last {
            if held.generation != binding.generation || held.sequence != session.sequence || held.url != session.view.url {
                lastState = "stale"
            } else if var fields = held.fields {
                let elapsed = (ContinuousClock.now - held.at).components
                let rawAge = max(0, Double(elapsed.seconds) * 1_000 + Double(elapsed.attoseconds) / 1e15)
                let age = Int(min(300_001, rawAge))
                fields["ageMs"] = age; fields["ageSaturated"] = age == 300_001
                last = fields; lastState = "current"
            } else { lastState = "invalid" }
        } else { lastState = "missing" }
        let timeouts = Self.qwenProgressReadTimeouts(current: session.readTimeoutCount, baseline: progress.readTimeoutBaseline)
        var outbound: [String: Any] = [:]
        for (key, count, cap) in [("utf16", session.outboundUTF16Count, 180_200), ("utf8", session.outboundUTF8Count, 720_800)] {
            if let count {
                outbound[key] = min(cap, max(0, count)); outbound[key + "Saturated"] = count >= cap
            } else { outbound[key] = NSNull(); outbound[key + "Saturated"] = NSNull() }
        }
        let record: [String: Any] = ["version": 1, "documentGeneration": binding.generation.uuidString.lowercased(), "sequence": session.sequence,
            "polls": progress.polls, "callbacks": progress.callbacks, "waitStarts": progress.waitStarts, "waitReturns": progress.waitReturns,
            "waitInFlight": progress.waitDepth > 0, "revisionChanged": progress.revisionChanged.map { $0 as Any } ?? NSNull(),
            "waitDeadlineReached": progress.waitDeadlineReached.map { $0 as Any } ?? NSNull(), "readTimeouts": timeouts,
            "countsSaturated": [progress.polls, progress.callbacks, progress.waitStarts, progress.waitReturns, timeouts].contains(65_535),
            "lastState": lastState, "last": last,
            "state": ["pendingSubmission": session.pendingSubmission,
                "firstUserBound": session.firstUserFingerprint != nil && !session.pendingSubmission,
                "outputAccepted": session.state == "complete", "completionCandidate": session.completionCandidate,
                "codeGrant": session.qwenCodePayloadGrant != nil, "choiceGrant": session.savedResponseChoiceGrant != nil],
            "native": ["scope": "entry_lifetime", "received": native.received, "accepted": native.accepted,
                "revision": native.revision, "saturated": native.saturated, "attached": native.attached,
                "hidden": native.hidden, "window": native.windowPresent, "visible": native.visible, "occluded": native.occluded],
            "outbound": outbound]
        return QwenResponseProgressStatus(sessionToken: token, documentGeneration: binding.generation,
            modelID: model.modelID, sequence: session.sequence, record: record)
    }

    /// Only a successful, already native-fenced inspect callback can enter this
    /// diagnostic cache. Negative receipts do not become body/output proof.
    private func cacheQwenResponseProgress(_ observed: [String: Any], session: Session, action: String, cleanup: Bool, replyUI: [String: Any]?) {
        guard session.provider == .qwen, action == "inspect", !cleanup, session.state == "running", session.submitted,
              session.sequence == 1, session.acknowledgedSendSequence == 1,
              sessions[session.token] === session, browser.webView(for: session.tabID) === session.view,
              let generation = browser.documentGeneration(for: session.tabID),
              generation == session.documentGeneration else { return }
        session.qwenProgress.callbacks = min(65_535, session.qwenProgress.callbacks + 1)
        session.qwenProgress.last = .init(at: .now, generation: generation, sequence: session.sequence,
            url: session.view.url, fields: Self.qwenResponseProgressFields(observed, replyUI: replyUI))
    }

    static func qwenProgressReadTimeouts(current: Int, baseline: Int) -> Int {
        // Keep the policy counter unchanged; only response-period diagnostics use this delta.
        min(65_535, max(0, max(0, current) - max(0, baseline)))
    }

    static func qwenResponseProgressFields(_ observed: [String: Any], replyUI: [String: Any]? = nil) -> [String: Any]? {
        let choice = savedResponseChoiceObservation(observed["savedResponseChoice"])
        var fields: [String: Any] = ["pending": [
            "provisional": observed["qwenProvisionalRoutePending"] != nil,
            "firstBody": observed["qwenFirstBodyExpansionPending"] != nil,
            "identity": observed["qwenInitialResponseIdentityPending"] != nil,
            "choice": choice.map { $0.state != "acknowledged" } ?? false,
            "codePayload": (observed["qwenCodePayload"] as? [String: Any])?["state"] as? String == "pending"]]
        for (key, name) in [("userCount", "users"), ("responseCount", "responses")] {
            guard let raw = observed[key] else { fields[name] = NSNull(); continue }
            guard let value = ComputerToolArgumentContract.exactInt64(raw), (0...10_000).contains(value) else { return nil }
            fields[name] = value
        }
        for (key, name) in [("busy", "busy"), ("answerComplete", "complete")] {
            guard let raw = observed[key] else { fields[name] = NSNull(); continue }
            guard let value = firstUserDiagnosticBool(raw) else { return nil }
            fields[name] = value
        }
        if let raw = observed["text"] {
            guard let text = raw as? String else { return nil }
            let bytes = text.utf8.prefix(220_001).count
            fields["textBytes"] = bytes; fields["textSaturated"] = bytes == 220_001
        } else { fields["textBytes"] = NSNull(); fields["textSaturated"] = NSNull() }
        if let ui = QwenResponseProgressStatus.sanitizedReplyUI(replyUI) { fields["ui"] = ui }
        return fields
    }

    func revokeRequestMetadata(sessionToken: String) async {
        guard let session = sessions[sessionToken] else { return }
        browser.revokeModelRequestMetadata(tabID: session.tabID, ownerToken: session.token)
    }

    /// A blank root may load before Send; it has no model Session, prompt,
    /// adapter ownership or inference result. Actual Start still establishes
    /// all of those using the unchanged preparation and submission checks.
    func setChatGPTPrewarmingEnabled(_ enabled: Bool, preserveUnusedRoot: Bool = false) {
        chatGPTPrewarmingEnabled = enabled
        synchronizeProviderGate(.chatgpt)
        browser.setChatGPTInferencePrewarmingEnabled(enabled && providerGates[.chatgpt] == nil,
            preserveUnusedRoot: preserveUnusedRoot && !enabled && providerGates[.chatgpt] == nil) { [weak self] in
            guard let self, self.chatGPTPrewarmingEnabled else { throw CancellationError() }
            self.synchronizeProviderGate(.chatgpt)
            if let gate = self.providerGates[.chatgpt] { throw gate.failure }
            try Task.checkCancellation()
        }
    }

    /// A read-only probe of the unclaimed root. Only an explicit eviction
    /// signal matters. Ordinary preparation still verifies every adopted page.
    private func discardUnmarkedChatStandby(_ view: WKWebView, until limit: ContinuousClock.Instant) async -> Bool {
        guard let source = script(for: .chatgpt) else { return false }
        let deadline = min(limit, ContinuousClock.now + .milliseconds(500))
        let result = EmbeddedScriptResult()
        let bytes = try? await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                result.install(continuation)
                result.setTimeout(Task {
                    do { try await Task.sleep(until: deadline) } catch { return }
                    result.complete(.failure(Failure.pageUnavailable))
                })
                guard result.isPending else { return }
                let input = ["provider": "chatgpt", "action": "discardUnmarkedStandby",
                             "expectedURL": Provider.chatgpt.startURL.absoluteString]
                view.callAsyncJavaScript(source, arguments: ["input": input], in: nil, in: world) { reply in
                    result.complete(reply.map { Data([$0 as? Bool == true ? 1 : 0]) })
                }
            }
        } onCancel: { result.complete(.failure(CancellationError())) }
        return bytes?.first == 1
    }

    private func revokeClaudeResponseStream(_ session: Session) {
        session.claudeResponseStream?.revoke()
        session.claudeResponseStream = nil
        browser.revokeClaudeResponseStream(tabID: session.tabID, ownerToken: session.token)
    }

    /// Persist finite rejected-read metadata before ordinary error cleanup.
    /// No extra page read, action, proof update or public payload logging.
    private func captureAdapterFailureStructure(_ session: Session, packet: WebsiteAdapterFailureDiagnostic.Packet,
                                                error: String, detail: String, generation: UUID) async {
        guard !Task.isCancelled, !session.adapterFailureCaptureAttempted,
              let context = session.adapterFailureContext, let directory = session.adapterFailureDirectory,
              !session.isDiscovery, !session.isRecoveryProbe, session.state == "running",
              session.submitted, session.sequence == 1, session.acknowledgedSendSequence == 1,
              context.provider == session.provider.rawValue, packet.provider == context.provider,
              context.modelID == (session.modelChoice?.modelID ?? session.modeChoice?.requestID),
              session.documentGeneration == generation,
              session.savedDeleteSubmission?.generation == generation,
              sessions[session.token] === session, finishingTasks[session.token] == nil,
              browser.webView(for: session.tabID) === session.view,
              browser.documentGeneration(for: session.tabID) == generation,
              let token = UUID(uuidString: session.token) else { return }
        session.adapterFailureCaptureAttempted = true
        let deadline = ContinuousClock.now + .seconds(1)
        let publication = WebsiteAdapterFailurePublication(deadline: deadline)
        session.adapterFailurePublication = publication
        defer { publication.revoke(); session.adapterFailurePublication = nil }
        let binding = WebsiteAdapterFailureDiagnostic.Binding(sessionToken: token, documentGeneration: generation,
            sequence: session.sequence, previousFirstBodyBound: session.firstUserFingerprint != nil,
            priorModelSelectionVerified: session.modelSelectionVerified)
        let capturedURL = session.view.url
        let eligibility: @MainActor @Sendable () -> Bool = { [weak self, weak session] in
            guard let self, let session else { return false }
            #if DEBUG
            let hook = self.adapterFailureBeforeCommitForTesting
            self.adapterFailureBeforeCommitForTesting = nil
            hook?()
            #endif
            return self.sessions[session.token] === session && self.finishingTasks[session.token] == nil
                && session.adapterFailurePublication === publication
                && session.adapterFailureContext == context && session.documentGeneration == generation
                && session.state == "running" && session.submitted && session.sequence == 1 && session.acknowledgedSendSequence == 1
                && context.modelID == (session.modelChoice?.modelID ?? session.modeChoice?.requestID)
                && self.browser.webView(for: session.tabID) === session.view
                && self.browser.documentGeneration(for: session.tabID) == generation
                && session.view.url == capturedURL && session.savedDeleteSubmission?.generation == generation
        }
        let completion = EmbeddedScriptResult()
        _ = try? await withTaskCancellationHandler(operation: {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Data, Error>) in
                completion.install(continuation)
                completion.setTimeout(Task.detached {
                    do {
                        try await Task.sleep(until: deadline)
                        publication.revoke(); completion.complete(.success(Data()))
                    } catch { }
                })
                Task.detached {
                    _ = publication.publish(directory: directory, context: context, binding: binding,
                        packet: packet, error: error, detail: detail, commitEligibility: eligibility)
                    completion.complete(.success(Data()))
                }
            }
        }, onCancel: {
            publication.revoke(); completion.complete(.success(Data()))
        })
    }

    private func qwenMarkerForm(_ session: Session, _ observation: [String: Any]) -> (user: String, answer: String, chat: String)? {
        guard let lease = session.qwenMarkerWire, let choice = session.modelChoice,
              let generation = session.documentGeneration, session.provider == .qwen, session.savedDeleteReady,
              session.submitted, session.acknowledgedSendSequence == 1, session.sequence == 1, !session.pendingSubmission,
              sessions[session.token] === session, browser.webView(for: session.tabID) === session.view,
              browser.documentGeneration(for: session.tabID) == generation,
              lease.matches(view: ObjectIdentifier(session.view), ownerToken: session.token, generation: generation),
              let canonical = session.view.url?.absoluteString, canonical == observation["url"] as? String,
              let chat = session.view.url?.lastPathComponent, canonical == "https://chat.qwen.ai/c/" + chat,
              let first = session.firstUserFingerprint, first == session.savedDeleteSubmission?.outboundFingerprint,
              first == observation["firstUserFingerprint"] as? String, observation["firstUserVerified"] as? Bool == true,
              observation["firstUserMarkerVerified"] as? Bool == true, observation["busy"] as? Bool == false,
              observation["interrupted"] as? Bool == false, observation["answerComplete"] as? Bool == true,
              count(observation,"responseCount") == 1, count(observation,"userCount") == 1,
              let proof = try? WebsiteSelectionEvidence.parse(snapshot:observation, intent:.model(choice)),
              session.selectionEvidence?.isSameResolvedSelection(as: proof) == true,
              let user = observation["firstUserIdentity"] as? String,
              let answer = observation["qwenShadowResponseID"] as? String,
              [chat,user,answer].allSatisfy({ UUID(uuidString:$0)?.uuidString.lowercased() == $0 }),
              Set([chat,user,answer]).count == 3 else { return nil }
        return (user,answer,chat)
    }

    // Closed native error classes only: never render an Error or read its
    // localized text/userInfo into the private diagnostic.
    static func groqFailureProgressAttemptError(_ error: Error) -> GroqOwnedStatusLease.AttemptError {
        if error is CancellationError { return .cancelled }
        if let failure = error as? Failure {
            switch failure {
            case .pageUnavailable: return .pageUnavailable
            case .deadline, .preparationDeadline: return .deadline
            case .modelUnverified: return .modelUnverified
            case .modelMismatch: return .modelMismatch
            case .ownershipFailure: return .ownership
            default: return .nativeRefusal
            }
        }
        let native = error as NSError
        if native.domain == NSCocoaErrorDomain && native.code == 3840 { return .jsonDecode }
        return .other
    }

    private enum GroqResponseFormatFailureStage: String {
        case initialCandidate = "initial_candidate"
        case finalReread = "final_reread"
        case nativeProof = "native_proof"
    }

    nonisolated static func sanitizedGroqRenderedMessageShape(_ raw: Any?) -> String? {
        guard let shape = raw as? String else { return nil }
        switch shape {
        case "answer_child_count", "answer_text_child", "answer_child_kind", "paragraph_namespace", "paragraph_tag",
             "paragraph_child_count", "paragraph_editable", "paragraph_hidden", "attribute_count", "attribute_namespace",
             "attribute_name", "attribute_value", "attribute_style", "attribute_data", "attribute_aria",
             "attribute_id", "attribute_title", "attribute_role", "attribute_tabindex", "attribute_contenteditable",
             "attribute_draggable", "attribute_align", "attribute_translate", "attribute_spellcheck", "attribute_popover",
             "attribute_event_handler",
             "leaf_not_text", "text_mismatch", "revision_exhausted", "matched":
            return shape
        default: return nil
        }
    }

    nonisolated static func sanitizedGroqRejectedAttributeName(_ raw: Any?) -> String? {
        guard let name = raw as? String, (1...32).contains(name.utf8.count),
              let first = name.utf8.first, (97...122).contains(first),
              name.utf8.dropFirst().allSatisfy({ (97...122).contains($0) || (48...57).contains($0) || $0 == 45 })
        else { return nil }
        return name
    }

    /// Record the failed verification gate before cleanup removes the page.
    /// Only closed categories and the native inference ID may leave this method.
    private func logGroqResponseFormatFailure(_ session: Session, observed: [String: Any],
        stage: GroqResponseFormatFailureStage, currentSource: GroqCompletionSource? = nil,
        expectedSource: GroqCompletionSource? = nil) {
        guard !Task.isCancelled, session.provider == .groq, session.state == "running",
              sessions[session.token] === session, let admission = session.groqStartAdmission,
              admission.modelID == session.modelChoice?.modelID, session.modelSelectionVerified,
              let binding = session.explicitClearSubmission, session.documentGeneration == binding.generation,
              browser.webView(for: session.tabID) === session.view,
              browser.documentGeneration(for: session.tabID) == binding.generation,
              session.view.url == binding.url, observed["url"] as? String == binding.url.absoluteString,
              session.submitted, !session.pendingSubmission, session.acknowledgedSendSequence == 1,
              session.firstUserFingerprint == binding.outboundFingerprint,
              observed["firstUserFingerprint"] as? String == binding.outboundFingerprint,
              Self.firstUserDiagnosticBool(observed["firstUserVerified"]) == true,
              Self.firstUserDiagnosticBool(observed["firstUserMarkerVerified"]) == true,
              Self.firstUserDiagnosticBool(observed["answerComplete"]) == true,
              Self.firstUserDiagnosticBool(observed["busy"]) == false,
              count(observed, "userCount") == 1, count(observed, "responseCount") == 1 else { return }

        let reason: String
        switch (stage, currentSource, expectedSource) {
        case (.nativeProof, _, _): reason = "native_proof_unavailable"
        case (.finalReread, .renderedMessage?, .renderedMessage?): reason = "rendered_revision_changed"
        case (.finalReread, .some, .some): reason = "source_kind_changed"
        default:
            let revision = observed["groqRenderedMessageRevision"]
            switch Self.firstUserDiagnosticBool(observed["groqLiteralResponse"]) {
            case true?: reason = "conflicting_witness"
            case false?:
                if let value = ComputerToolArgumentContract.exactInt64(revision), (1...1_024).contains(value) {
                    reason = "closed_message_rejected"
                } else {
                    reason = revision == nil ? "rendered_witness_missing" : "rendered_witness_invalid"
                }
            case nil: reason = "literal_flag_unverified"
            }
        }
        let shape = Self.sanitizedGroqRenderedMessageShape(observed["groqRenderedMessageShape"]) ?? "unavailable"
        Self.inspectionLog.notice("groqResponseFormatFailure version=1 inference=\(admission.inferenceID.uuidString.lowercased(), privacy: .public) stage=\(stage.rawValue, privacy: .public) reason=\(reason, privacy: .public) renderedShape=\(shape, privacy: .public)")
    }

    /// Private exact-task evidence only. The rejected adapter candidate is not
    /// literal/API text and cannot enter response, tool or cleanup admission.
    private func captureGroqRejectedLiteralCandidate(_ session: Session, observed: [String: Any],
        stage: GroqResponseFormatFailureStage, deadline: ContinuousClock.Instant, rejectedAttributeName: String? = nil) {
        guard !session.groqRejectedLiteralCaptureAttempted,
              let directory = session.rejectedReplyDirectory, let context = session.adapterFailureContext,
              let generation = session.documentGeneration, let model = session.modelChoice,
              context.modelID.utf8.count <= 2_048,
              let first = session.firstUserFingerprint, let submission = session.explicitClearSubmission,
              let text = observed["text"] as? String, !text.isEmpty,
              text.utf8.count <= WebModelRejectedReplyCapture.maximumReplyBytes,
              Self.firstUserDiagnosticBool(observed["groqLiteralResponse"]) != true,
              let token = UUID(uuidString: session.token) else { return }
        func isCurrent() -> Bool {
            guard !Task.isCancelled, ContinuousClock.now < deadline,
                  sessions[session.token] === session, finishingTasks[session.token] == nil,
                  session.provider == .groq, !session.isDiscovery, !session.isRecoveryProbe, !session.temporary,
                  session.state == "running", session.terminalFailure == nil,
                  session.adapterFailureContext == context, session.rejectedReplyDirectory == directory,
                  context.provider == "groq", context.modelID == model.modelID,
                  session.modelChoice == model, session.modelSelectionVerified,
                  case .model(let proof)? = session.selectionEvidence,
                  proof.selected.key == model.key, proof.selected.label == model.label,
                  session.documentGeneration == generation,
                  browser.webView(for: session.tabID) === session.view,
                  browser.documentGeneration(for: session.tabID) == generation,
                  session.view.url == submission.url, submission.url == session.provider.startURL(choice: model),
                  submission.generation == generation,
                  session.explicitClearSubmission.map({ $0.generation == generation && $0.url == submission.url && $0.outboundFingerprint == first }) == true,
                  session.explicitClearReady, session.explicitClearOperation == nil,
                  session.submitted, !session.pendingSubmission, session.sequence == 1, session.acknowledgedSendSequence == 1,
                  session.confirmedUsers == 1, session.baseline == 0,
                  session.firstUserFingerprint == first, first == submission.outboundFingerprint else { return false }
            return true
        }
        guard isCurrent(), count(observed, "userCount") == 1, count(observed, "responseCount") == 1,
              Self.firstUserDiagnosticBool(observed["busy"]) == false,
              Self.firstUserDiagnosticBool(observed["answerComplete"]) == true else { return }
        session.groqRejectedLiteralCaptureAttempted = true
        let flag = Self.firstUserDiagnosticBool(observed["groqLiteralResponse"])
        let literalState = flag == false ? "false" : observed["groqLiteralResponse"] == nil ? "missing" : "invalid"
        var facts: [String: Any] = ["reason": "unsupported_website_response", "stage": stage.rawValue,
            "literalState": literalState, "literalResponse": flag.map { $0 as Any } ?? NSNull(), "utf8Bytes": text.utf8.count]
        if let shape = Self.sanitizedGroqRenderedMessageShape(observed["groqRenderedMessageShape"]) {
            facts["renderedShape"] = shape
            if shape == "attribute_name", let rejectedAttributeName {
                facts["rejectedAttributeName"] = rejectedAttributeName
            }
        }
        for key in ["userCount", "responseCount"] {
            if let value = ComputerToolArgumentContract.exactInt64(observed[key]), (0...10_000).contains(value) { facts[key] = value }
        }
        for key in ["busy", "answerComplete"] {
            if let value = Self.firstUserDiagnosticBool(observed[key]) { facts[key] = value }
        }
        var record: [String: Any] = ["schemaVersion": 1, "timestamp": ISO8601DateFormatter().string(from: Date()),
            "evidenceClass": "rejected_adapter_candidate_only", "source": "rendered_nonliteral",
            "automaticReplay": false, "responseAuthorityGranted": false,
            "taskID": context.taskID.uuidString.lowercased(), "threadID": context.threadID.uuidString.lowercased(),
            "turnID": context.turnID.uuidString.lowercased(), "runtimeGeneration": context.runtimeGeneration.uuidString.lowercased(),
            "preparationID": context.preparationID.uuidString.lowercased(), "transportGeneration": context.transportGeneration.uuidString.lowercased(),
            "inferenceID": context.inferenceID.uuidString.lowercased(), "provider": "groq", "modelID": context.modelID,
            "sessionToken": token.uuidString.lowercased(), "documentGeneration": generation.uuidString.lowercased(),
            "sequence": session.sequence, "firstUserFingerprint": first,
            "replyText": text, "replySHA256": GroqOwnedStatusLease.digest(text), "diagnostic": facts]
        if let completion = observed["completionEvidence"] as? [String: Any], let raw = completion["codeStructure"] as? [String: Any],
           let safe = Self.sanitizedCodeStructure(raw), safe.utf8.count <= 8_192,
           let value = try? JSONSerialization.jsonObject(with: Data(safe.utf8)) {
            record["codeStructure"] = value
        }
        guard let bytes = try? JSONSerialization.data(withJSONObject: record, options: [.sortedKeys, .withoutEscapingSlashes]) else { return }
        _ = WebModelRejectedReplyCapture.capture(directory: directory, taskID: context.taskID, record: bytes, isCurrent: isCurrent)
    }

    // Native-only diagnostic opt-in. No page field or model argument can mint it.
    // Rechecked at dispatch, admission and failure publication, including awaits.
    private func groqFailureProgressLease(_ session: Session, allowingPending: Bool = false, allowingFailed: Bool = false) -> GroqOwnedStatusLease? {
        guard !Task.isCancelled, let lease = session.groqOwnedStatus, lease.capturesFailureProgress,
              case .model(let proof)? = session.selectionEvidence,
              proof.selected.key == lease.modelChoice.key, proof.selected.label == lease.modelChoice.label,
              sessions[session.token] === session, session.provider == .groq,
              !session.isDiscovery, !session.isRecoveryProbe, !session.temporary,
              session.state == "running" || allowingFailed && session.state == "failed",
              session.explicitClearReady, session.modelChoice == lease.modelChoice, session.modelSelectionVerified,
              let generation = session.documentGeneration,
              browser.webView(for: session.tabID) === session.view, browser.documentGeneration(for: session.tabID) == generation,
              let submission = session.explicitClearSubmission, session.view.url == submission.url,
              submission.url == session.provider.startURL(choice: session.modelChoice), submission.generation == generation,
              session.submitted, session.sequence == 1, session.acknowledgedSendSequence == 1,
              session.baseline == 0, session.explicitClearOperation == nil else { return nil }
        let bound = !session.pendingSubmission && session.confirmedUsers == 1
            && session.firstUserFingerprint == submission.outboundFingerprint
        // This weaker branch grants only optional finite reporting on the
        // existing first inspect. Admission/publication never uses it.
        let pending = allowingPending && session.pendingSubmission && session.confirmedUsers == 0
            && session.firstUserFingerprint == nil && submission.outboundFingerprint.utf8.count == 64
        guard bound || pending else { return nil }
        if session.groqFailureProgressOwner !== lease {
            session.groqFailureProgress = .init()
            session.groqFailureProgressOwner = lease
        }
        return lease
    }

    func observeGroqStatus(sessionToken:String,lease:GroqOwnedStatusLease) async -> GroqOwnedStatusLease.Observation? {
        guard let session=sessions[sessionToken],session.groqOwnedStatus===lease,let generation=session.documentGeneration,
              let first=session.firstUserFingerprint,let submission=session.explicitClearSubmission else{return nil}
        func stillBound()->Bool {
            guard case .model(let proof)?=session.selectionEvidence,proof.selected.key==lease.modelChoice.key,
                  proof.selected.label==lease.modelChoice.label else {return false}
            return !Task.isCancelled && sessions[sessionToken]===session && session.groqOwnedStatus===lease
                && session.provider == .groq && !session.isDiscovery && !session.isRecoveryProbe && !session.temporary
                && session.explicitClearReady && session.modelChoice==lease.modelChoice && session.modelSelectionVerified
                && browser.webView(for:session.tabID)===session.view
                && session.documentGeneration==generation && browser.documentGeneration(for:session.tabID)==generation
                && session.view.url==submission.url && submission.url==session.provider.startURL(choice:session.modelChoice)
                && session.submitted && !session.pendingSubmission && session.sequence==1 && session.acknowledgedSendSequence==1
                && session.confirmedUsers==1 && session.baseline==0 && session.firstUserFingerprint==first
                && first==submission.outboundFingerprint && submission.generation==generation && session.explicitClearOperation==nil
        }
        guard lease.isCurrent,stillBound() else{return nil}
        let value: String?
        var responseMetadata: GroqOwnedStatusLease.ResponseStreamMetadata?
        if lease.capturesResponseStreamMetadata {
            let observed = await browser.groqResponseStreamStatusResult(session.tabID, view: session.view,
                owner: sessionToken, generation: generation, fingerprint: first)
            value = observed?.stage
            responseMetadata = observed?.metadata
        } else {
            value = await browser.groqStatusResult(session.tabID,view:session.view,owner:sessionToken,
                generation:generation,fingerprint:first)
        }
        guard lease.isCurrent,stillBound() else{return nil}
        #if DEBUG
        await beforePageResultValidationForTesting?("groqOwnedStatusObserved")
        #endif
        guard lease.isCurrent,stillBound(),let stage=value ?? lease.unavailableStage else{return nil}
        // The existing accepted failure observation may already have marked
        // this session failed. Only this snapshot site may retain its cache.
        let progress = groqFailureProgressLease(session, allowingFailed: true) === lease
            ? session.groqFailureProgress.snapshot(candidate: session.completionCandidate, changed: session.lastChanged,
                quietSince: session.candidateSince.map { max($0, session.lastChanged) }) : nil
        return .init(stage:stage,sessionToken:sessionToken,generation:generation,failureProgress:progress,
                     responseStreamMetadata:responseMetadata)
    }

    private func prepareQwenMarker(_ session: Session, prompt: String, outbound: String) async {
        guard let lease = session.qwenMarkerWire else { return }
        guard lease.isCurrent, lease.matchesPrompt(prompt), session.provider == .qwen, session.savedDeleteReady,
              !session.isDiscovery, !session.isRecoveryProbe, session.state == "ready", session.sequence == 0,
              !session.submitted, session.baseline == 0, session.confirmedUsers == 0, session.firstUserFingerprint == nil,
              session.modelSelectionVerified, let choice = session.modelChoice, let turn = session.qwenMarkerTurn,
              let generation = session.documentGeneration, sessions[session.token] === session,
              browser.webView(for: session.tabID) === session.view, browser.documentGeneration(for: session.tabID) == generation,
              session.view.url?.absoluteString == "https://chat.qwen.ai/",
              outbound.utf8.elementsEqual((prompt + "\n\nComputa session marker: " + session.firstUserMarker).utf8) else {
            lease.revoke(); return
        }
        await browser.prepareQwenMarker(tabID:session.tabID, view:session.view, owner:session.token, turn:turn,
            label:choice.label, generation:generation, outbound:outbound, fingerprint:Self.outboundFingerprint(outbound))
    }

    private func compareQwenMarker(_ session: Session, observed: [String: Any], response: String) async -> String? {
        guard let form = qwenMarkerForm(session,observed), let lease = session.qwenMarkerWire,
              let generation = session.documentGeneration, let turn = session.qwenMarkerTurn, let label = session.modelChoice?.label,
              response.utf8.count <= 1_024, (observed["text"] as? String)?.utf8.elementsEqual(response.utf8) == true,
              let data = response.data(using:.utf8), APIModelCorrectionJSON.isUnambiguous(data),
              let envelope = (try? JSONSerialization.jsonObject(with:data)) as? [String:String],
              envelope == ["type":"message","text":lease.expectedMarker] else { return nil }
        return await browser.finishQwenMarker(tabID:session.tabID, view:session.view, owner:session.token, generation:generation,
            packet:["turn":turn,"generation":generation.uuidString.lowercased(),"visibleModel":label,
                    "chat":form.chat,"user":form.user,"response":form.answer,"expectedWireText":response,
                    "exactFirstBody":true,"completionControls":true,"singleOwnedAssistant":true,"visibleAnswerPhases":1,
                    "documentCurrent":true,"submissionVerified":true,"promptBound":true])
    }

    private func armClaudeResponseStream(_ session: Session, prompt: String, outbound: String) async {
        guard let lease = session.claudeResponseStream else { return }
        guard !session.claudeResponseStreamArmAttempted else {
            revokeClaudeResponseStream(session)
            return
        }
        session.claudeResponseStreamArmAttempted = true
        guard lease.isCurrent, lease.matchesPrompt(prompt), session.provider == .claude,
              !session.isDiscovery, !session.isRecoveryProbe, !session.submitted,
              session.state == "ready", session.sequence == 0, session.baseline == 0,
              session.confirmedUsers == 0, session.firstUserFingerprint == nil,
              session.temporary, session.modelSelectionVerified, session.modelChoice != nil,
              outbound.components(separatedBy: lease.expectedMarker).count == 2,
              let generation = session.documentGeneration,
              sessions[session.token] === session,
              browser.webView(for: session.tabID) === session.view,
              browser.documentGeneration(for: session.tabID) == generation,
              let url = session.view.url, session.provider.accepts(url.absoluteString),
              session.provider.conversationURL(url.absoluteString) == nil else {
            revokeClaudeResponseStream(session)
            return
        }
        let armed = await browser.armClaudeResponseStream(tabID: session.tabID, view: session.view,
            ownerToken: session.token, expectedPrompt: outbound)
        guard armed, lease.matches(view: ObjectIdentifier(session.view), ownerToken: session.token, generation: generation),
              sessions[session.token] === session,
              browser.webView(for: session.tabID) === session.view,
              browser.documentGeneration(for: session.tabID) == generation else {
            revokeClaudeResponseStream(session)
            return
        }
        session.claudeResponseStreamGeneration = generation
    }

    /// Capture is opt-in and one-shot. Stop is bounded by the browser wrapper;
    /// persistence has its own one-second ceiling and never blocks MainActor on
    /// file I/O. Expired/late work cannot publish after lease revocation.
    private func captureClaudeResponseStream(_ session: Session) async {
        guard let lease = session.claudeResponseStream, !session.claudeResponseStreamCaptureAttempted else { return }
        session.claudeResponseStreamCaptureAttempted = true
        defer { revokeClaudeResponseStream(session) }
        guard let generation = session.claudeResponseStreamGeneration,
              lease.matches(view: ObjectIdentifier(session.view), ownerToken: session.token, generation: generation),
              browser.webView(for: session.tabID) === session.view,
              browser.documentGeneration(for: session.tabID) == generation,
              let snapshot = await browser.stopClaudeResponseStream(tabID: session.tabID, view: session.view,
                  ownerToken: session.token),
              lease.matches(view: ObjectIdentifier(session.view), ownerToken: session.token, generation: generation),
              browser.webView(for: session.tabID) === session.view,
              browser.documentGeneration(for: session.tabID) == generation else { return }
        let view = ObjectIdentifier(session.view), owner = session.token
        let deadline = ContinuousClock.now + .seconds(1)
        let completion = EmbeddedScriptResult()
        _ = try? await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Data, Error>) in
            completion.install(continuation)
            let timer = Task.detached {
                do {
                    try await Task.sleep(until: deadline)
                    lease.revoke()
                    completion.complete(.success(Data()))
                } catch { }
            }
            completion.setTimeout(timer)
            Task.detached {
                _ = lease.persist(snapshot: snapshot, view: view, ownerToken: owner, generation: generation,
                    commitDeadline: deadline)
                completion.complete(.success(Data()))
            }
        }
    }

    private func start(_ values: [String: String], requestMetadata: ChatGPTRequestMetadataLease? = nil,
                       admission: WebModelStartAdmission? = nil) async throws -> Data {
        let groqCandidate=GroqOwnedStatusLease.current
        var groqRetained=false
        defer {if !groqRetained {groqCandidate?.revoke()}}
        let qwenCandidate = QwenMarkerWireLease.current
        var qwenRetained = false
        defer { if !qwenRetained { qwenCandidate?.revoke() } }
        let streamCandidate = ClaudeResponseStreamLease.current
        var streamRetained = false
        defer { if !streamRetained { streamCandidate?.revoke() } }
        try Task.checkCancellation()
        guard Set(values.keys) == ["provider"] || Set(values.keys) == ["provider", "modelChoice"]
            || Set(values.keys) == ["provider", "modeChoice"] else { throw Failure.invalidRequest }
        guard let raw = values["provider"], let provider = Provider(rawValue: raw) else { throw Failure.unsupportedProvider }
        let choice: WebsiteModelChoice?
        if let encoded = values["modelChoice"] {
            guard let parsed = WebsiteModelChoice.parse(encoded), parsed.provider == raw,
                  parsed.isSelectable else { throw Failure.invalidRequest }
            choice = parsed
        } else { choice = nil }
        let modeChoice: WebsiteModeChoice?
        if let encoded = values["modeChoice"] {
            guard let parsed = WebsiteModeChoice.parse(encoded), parsed.provider == raw else { throw Failure.invalidRequest }
            modeChoice = parsed
        } else { modeChoice = nil }
        guard provider.usesWebsiteModes ? choice == nil && modeChoice != nil : modeChoice == nil else { throw Failure.invalidRequest }
        guard provider != .chatgpt || choice?.isSelectable == true else { throw Failure.invalidRequest }
        guard provider != .grok || choice != nil else { throw Failure.invalidRequest }
        guard provider.lifecycle == .temporary || choice != nil || modeChoice != nil else { throw Failure.invalidRequest }
        let groqLease = provider == .groq && choice==groqCandidate?.modelChoice && admission != nil && groqCandidate?.admission==admission ? groqCandidate : nil
        let qwenLease = provider == .qwen && choice != nil && admission.map({ qwenCandidate?.matches(admission:$0) == true }) == true ? qwenCandidate : nil
        let claudeResponseStream: ClaudeResponseStreamLease?
        if let candidate = streamCandidate, provider == .claude, choice != nil,
           let admission, admission.provider == provider.rawValue, admission.modelID == choice?.modelID,
           let taskID = UUID(uuidString: admission.taskID), let threadID = UUID(uuidString: admission.threadID),
           let turnID = UUID(uuidString: admission.turnID),
           candidate.matches(context: .init(taskID: taskID, threadID: threadID, turnID: turnID,
               runtimeGeneration: admission.runtimeGeneration, preparationID: admission.preparationID,
               inferenceID: admission.inferenceID, modelID: admission.modelID)) {
            claudeResponseStream = candidate
        } else {
            // Plain wire Start, discovery, other models and unrelated native
            // invocations never inherit an operator's one-shot diagnostic.
            streamCandidate?.revoke()
            claudeResponseStream = nil
        }
        if provider == .chatgpt {
            guard await browser.admitChatGPTAfterCookieCallbacks(until: .now + .seconds(2)) else { throw Failure.cookieMaintenancePending }
            try Task.checkCancellation()
        }
        synchronizeProviderGate(provider)
        let kimiProfileID = provider == .kimi ? browser.kimiModelProfileID : nil
        if let gate = providerGate(provider, kimiProfileID: kimiProfileID) {
            // The gate blocks before reservation, prewarm acquisition,
            // cookie-profile preparation or session creation.
            if let admission { throw PrecreationRejection(admission: admission, failure: gate.failure) }
            throw gate.failure
        }
        if provider == .qwen, let choice, let gate = qwenModelUsageGates[choice.modelID] {
            if let admission { throw PrecreationRejection(admission: admission, failure: gate.failure) }
            throw gate.failure
        }
        guard occupiedInferenceSlots < Self.maximumActiveInferences else {
            if let admission { throw PrecreationRejection(admission: admission, failure: .capacity) }
            throw Failure.capacity
        }
        guard script(for: provider) != nil else { throw Failure.pageUnavailable }
        pendingInferenceStarts += 1
        defer { pendingInferenceStarts -= 1 }
        let preparedTab: UUID?
        var coldNamedChatRootRead = false
        if provider == .chatgpt, isolatesChatGPTInference {
            let admit: @MainActor () throws -> Void = {
                self.synchronizeProviderGate(provider)
                if let gate = self.providerGates[provider] { throw gate.failure }
                try Task.checkCancellation()
            }
            // Metadata capture must be installed before the first navigation;
            // its explicitly authorized diagnostic path always stays cold.
            let warmTab = requestMetadata == nil
                ? try await browser.takePrewarmedChatGPTInferenceTab(until: .now + .seconds(2),
                    discardIfUnmarked: discardUnmarkedChatStandby, admit: admit) : nil
            coldNamedChatRootRead = Self.permitsInitialChatRootRead(choice, warm: warmTab != nil, diagnostics: requestMetadata != nil)
            if let warmTab { preparedTab = warmTab }
            else {
                do {
                    preparedTab = try await browser.createChatGPTInferenceTab(requestMetadata: requestMetadata, admit: admit)
                } catch ChatGPTInferenceCookieSeed.Failure.invalidSource {
                    // Source validation fails before any destination access or
                    // tab creation. Other preparation errors carry no such proof.
                    if let admission { throw PrecreationRejection(invalidChatGPTCookieSource: admission) }
                    throw ChatGPTInferenceCookieSeed.Failure.invalidSource
                }
            }
        } else { preparedTab = nil }
        let session: Session
        do {
            try Task.checkCancellation()
            session = try createSession(provider: provider, choice: choice, modeChoice: modeChoice, isDiscovery: false,
                requestMetadata: requestMetadata, claudeResponseStream: claudeResponseStream, qwenMarker: qwenLease, groqStatus:groqLease,
                preparedTab: preparedTab, reservedStart: true, kimiProfileID: kimiProfileID)
        } catch {
            if let preparedTab { browser.closeTab(preparedTab) }
            throw error
        }
        if provider == .groq, admission?.provider == "groq", admission?.modelID == choice?.modelID {
            session.groqStartAdmission = admission
        }
        session.coldNamedChatRootRead = coldNamedChatRootRead
        session.retainsClaudeTurn = admission?.retainClaudeTurn == true && provider == .claude
            && choice?.supportsClaudeTurnPilot == true && admission?.modelID == choice?.modelID
        if let admission, let context = WebsiteAdapterFailureDiagnostic.Context(admission: admission),
           context.modelID == (session.modelChoice?.modelID ?? session.modeChoice?.requestID) {
            if let directory = admission.adapterFailureDirectory {
                session.adapterFailureContext = context
                session.adapterFailureDirectory = directory
            }
            if provider == .groq, let directory = admission.rejectedReplyDirectory {
                session.adapterFailureContext = context
                session.rejectedReplyDirectory = directory
                session.groqRejectedAttributeNameDiagnostic = WebModelRejectedReplyCapture.isArmed(
                    directory: directory, taskID: context.taskID)
            }
        }
        session.groqOwnedStatus=groqLease
        groqRetained=groqLease?.isCurrent==true
        session.qwenMarkerWire = qwenLease
        session.qwenMarkerTurn = qwenLease == nil ? nil : admission?.turnID
        let result = try snapshot(session)
        qwenRetained = session.qwenMarkerWire?.isCurrent == true
        streamRetained = session.claudeResponseStream != nil
        return result
    }

    func request(operation: String, params: Data) async throws -> Data {
        try await request(operation: operation, params: params, onChatSubmissionFailure: nil)
    }

    func request(operation: String, params: Data,
                 onChatSubmissionFailure: (@Sendable (ChatSubmissionFailureDiagnostic) -> Void)?) async throws -> Data {
        guard let onChatSubmissionFailure else {
            return try await request(operation: operation, params: params, onReadFailure: nil)
        }
        return try await request(operation: operation, params: params, onReadFailure: { diagnostic in
            if case let .chatSubmission(value) = diagnostic { onChatSubmissionFailure(value) }
        })
    }

    func request(operation: String, params: Data,
                 onReadFailure: (@Sendable (WebsiteReadFailureDiagnostic) -> Void)?) async throws -> Data {
        // The wire protocol has no authority to acquire this native diagnostic,
        // including malformed Start requests that fail before decoding.
        if operation == "webProviderStart" { ClaudeResponseStreamLease.current?.revoke(); QwenMarkerWireLease.current?.revoke() }
        guard let values = try JSONSerialization.jsonObject(with: params) as? [String: String] else {
            throw Failure.invalidRequest
        }
        if operation == "webProviderStart" {
            return try await start(values)
        }
        let expectedKeys: Set<String> = operation == "webProviderSend" ? ["sessionToken", "prompt"] : ["sessionToken"]
        let cancellationKeys: Set<String> = ["sessionToken", "cleanupCause"]
        guard ["webProviderPoll", "webProviderSend", "webProviderFinish", "webProviderCancel"].contains(operation),
              Set(values.keys) == expectedKeys || operation == "webProviderCancel" && Set(values.keys) == cancellationKeys,
              let token = values["sessionToken"] else { throw Failure.staleSession }
        let isCleanup = operation == "webProviderFinish" || operation == "webProviderCancel"
        if isCleanup {
            if let task = finishingTasks[token] { return await task.value }
            if let closed = closedSessions[token], ContinuousClock.now - closed.created < .seconds(3_600) { return closed.receipt }
        }
        guard let session = sessions[token] else { throw Failure.staleSession }
        if !isCleanup {
            // A later provider-wide verification/sign-in observation must take
            // precedence over this choice's earlier quota at every entry point.
            if session.qwenModelQuotaScope != nil { try checkProviderGate(session) }
            if let failure = session.terminalFailure { throw failure }
            guard !session.retainedForCleanup, finishingTasks[token] == nil else { throw Failure.staleSession }
            session.inFlightInferenceRequests += 1
        }
        defer {
            if !isCleanup { session.inFlightInferenceRequests -= 1 }
            if operation == "webProviderPoll" { session.qwenModelRejection = nil }
        }
        do {
            switch operation {
            case "webProviderFinish", "webProviderCancel":
                let cause = values["cleanupCause"].flatMap(WebModelCleanupCause.init(rawValue:)) ?? .cancelled
                return await finish(session, cancel: operation == "webProviderCancel", cleanupCause: cause)
            case "webProviderSend":
                guard !session.isDiscovery else { throw Failure.invalidRequest }
                try Task.checkCancellation()
                guard let prompt = values["prompt"], !prompt.isEmpty, prompt.utf8.count <= Self.maximumSubmissionUTF8Bytes,
                      ["ready", "complete"].contains(session.state), !session.pendingSubmission else {
                    throw Failure.invalidRequest
                }
                guard !session.requiresExplicitClear || !session.submitted && session.sequence == 0
                    && session.explicitClearOperation == nil else { throw Failure.invalidRequest }
                guard !session.requiresSavedDelete || !session.submitted && session.sequence == 0
                    && session.savedDeleteOperation == nil else { throw Failure.invalidRequest }
                browser.revokeChatGPTResponseCompletion(tabID: session.tabID, ownerToken: session.token)
                // Count the full outbound bytes, including the ownership marker.
                // These are finite engineering bounds, not provider context sizes.
                let submissionMarker = session.submitted && session.usesSubmissionOwnership
                    ? UUID().uuidString.lowercased() : session.firstUserMarker
                let outbound = !session.submitted || session.usesSubmissionOwnership
                    ? "\(prompt)\n\nComputa session marker: \(submissionMarker)" : prompt
                let outboundBytes = outbound.utf8.count
                guard outboundBytes <= Self.maximumSubmissionUTF8Bytes else { throw Failure.invalidRequest }
                if session.usesBoundedTurn {
                    guard session.sequence < Self.maximumTurnSubmissions,
                          outboundBytes <= Self.maximumTurnUTF8Bytes - session.submittedUTF8Count else {
                        throw Failure.turnLimit
                    }
                }
                if session.usesSubmissionOwnership, session.submitted {
                    // Re-prove the completed round before any preparation can
                    // focus or change the editor. Read-only remount recovery
                    // cannot become an insertion or Send retry.
                    guard session.currentSubmissionVerified, session.firstUserFingerprint != nil,
                          let binding = session.currentSubmission, binding.sequence == session.sequence,
                          session.confirmedUsers == session.sequence else {
                        throw Failure.ownershipFailure(.javaScriptSubmission)
                    }
                    let preflight = try await page(session, action: "inspect")
                    if session.retainsClaudeTurn {
                        guard preflight["answerComplete"] as? Bool == true, preflight["busy"] as? Bool == false,
                              preflight["interrupted"] as? Bool == false, count(preflight, "responseCount") == binding.sequence,
                              let answer = preflight["text"] as? String, answer.utf8.elementsEqual(session.response.utf8)
                        else { throw Failure.ownershipFailure(.javaScriptSubmission) }
                    }
                    guard preflight["temporary"] as? Bool == true,
                          count(preflight, "userCount") == binding.sequence,
                          preflight["submissionOwnershipCapability"] as? String == Self.turnContinuationCapability,
                          let preflightProof = preflight["submissionProof"],
                          Self.validSubmissionProof(preflightProof,
                              sequence: binding.sequence, fingerprint: binding.outboundFingerprint) else {
                        throw Failure.ownershipFailure(.javaScriptSubmission)
                    }
                }
                // A first Instant insert can validate focus inside its existing
                // full precheck/final-proof pair. Other models and retained rounds keep
                // their separate preparation and observed response baseline.
                let prepareFirstInstantInInsert = canPrepareFirstInstantInInsert(session)
                if !prepareFirstInstantInInsert {
                    let before = try await page(session, action: "prepare",
                        recheckModelAfterAwait: session.provider != .chatgpt)
                    try requireLifecycle(before, session: session)
                    guard before["prepared"] as? Bool == true else { throw Failure.editorFailure("focus_unavailable") }
                    if !session.submitted {
                        guard count(before, "responseCount") == 0, count(before, "userCount") == 0,
                              session.provider.conversationURL(before["url"] as? String) == nil else { throw Failure.notFresh }
                    }
                    session.baseline = count(before, "responseCount")
                }
                // Opt-in evidence only, at the actual first native insertion.
                // The preceding ordinary prepare already proved a fresh page;
                // this scope never grants focus, Inspector or response authority.
                if let capture = ClaudeRequestCapture.firstRequest, session.provider == .claude,
                   !session.submitted, session.sequence == 0, session.baseline == 0,
                   let choice = session.modelChoice, ClaudeRequestCapture.isFirstRequestModel(choice.modelID),
                   let generation = session.documentGeneration,
                   browser.webView(for: session.tabID) === session.view,
                   browser.documentGeneration(for: session.tabID) == generation,
                   let url = session.view.url, url.scheme == "https", url.host == "claude.ai",
                   session.provider.conversationURL(url.absoluteString) == nil {
                    capture.capture(prompt: prompt, outbound: outbound, modelID: choice.modelID,
                        sessionToken: session.token, documentGeneration: generation,
                        marker: submissionMarker, nativeFirstFresh: true)
                }
                // Ordinary prepare has already proved the empty owned page.
                // Failed/expired instrumentation is discarded without changing
                // insertion, Send, model verification or their error handling.
                await armClaudeResponseStream(session, prompt: prompt, outbound: outbound)
                if let lease=session.groqOwnedStatus,lease.matches(prompt),session.provider == .groq,session.explicitClearReady,
                   session.modelChoice==lease.modelChoice,session.modelSelectionVerified,case .model(let selected)?=session.selectionEvidence,
                   selected.selected.key==lease.modelChoice.key,selected.selected.label==lease.modelChoice.label,
                   session.state=="ready",session.sequence==0,!session.submitted,session.baseline==0,session.confirmedUsers==0,
                   session.firstUserFingerprint==nil,let generation=session.documentGeneration,
                   sessions[session.token]===session,browser.webView(for:session.tabID)===session.view,
                   browser.documentGeneration(for:session.tabID)==generation,session.view.url==session.provider.startURL(choice:session.modelChoice),
                   outbound.utf8.elementsEqual((prompt + "\n\nComputa session marker: " + session.firstUserMarker).utf8) {
                    await browser.prepareGroqStatus(session.tabID,view:session.view,owner:session.token,generation:generation,
                        outbound:outbound,fingerprint:Self.outboundFingerprint(outbound),lease:lease)
                } else if let lease = session.groqOwnedStatus {
                    lease.recordSetupReason(.transportPreconditionsSkipped)
                }
                if session.qwenMarkerWire != nil { await prepareQwenMarker(session, prompt:prompt, outbound:outbound) }
                if let benchmark = WebsiteBenchmarkCaptureLease.current, prepareFirstInstantInInsert,
                   canPrepareFirstInstantInInsert(session), session.provider == .chatgpt,
                   let choice = session.modelChoice, choice.key == "chat/latest/instant",
                   let generation = session.documentGeneration,
                   browser.webView(for: session.tabID) === session.view,
                   browser.documentGeneration(for: session.tabID) == generation,
                   let url = session.view.url, url.scheme == "https", url.host == "chatgpt.com", url.path == "/" {
                    let captureStarted = ContinuousClock.now
                    let saved = benchmark.capture(prompt: prompt, outbound: outbound, modelID: choice.modelID,
                        sessionToken: session.token, generation: generation, marker: submissionMarker,
                        nativeFirstFreshInstant: true)
                    if saved { session.benchmarkObservationBinding = benchmark.observationBinding }
                    let elapsed = WebsiteBenchmarkCaptureLease.milliseconds(.now - captureStarted)
                    Self.inspectionLog.notice("benchmarkPayloadCapture version=1 nonce=\(benchmark.nonce.uuidString.lowercased(), privacy: .public) saved=\(saved) elapsedMs=\(elapsed)")
                    #if DEBUG || COMPUTA_NATIVE_FOCUS_DIAGNOSTIC
                    if saved, let binding = benchmark.bindNativeFocusDiagnostic(view: ObjectIdentifier(session.view),
                        ownerToken: session.token, generation: generation) {
                        browser.grantSyntheticBenchmarkNativeFocusDiagnostic(binding, tabID: session.tabID,
                            view: session.view, ownerToken: session.token, generation: generation)
                    }
                    #endif
                }
                // Each proof-capable round has a unique transport-only suffix.
                if session.usesSubmissionOwnership {
                    session.preparedSubmission = Session.SubmissionBinding(sequence: session.sequence + 1,
                        marker: submissionMarker, promptFingerprint: Self.promptFingerprint(prompt),
                        outboundFingerprint: Self.outboundFingerprint(outbound))
                }
                if session.supportsFreshSessionSubmission {
                    session.freshSubmissionCompletion = nil
                    if !session.submitted, session.sequence == 0, session.confirmedUsers == 0,
                       session.baseline == 0, session.firstUserFingerprint == nil,
                       let generation = session.documentGeneration,
                       browser.webView(for: session.tabID) === session.view,
                       browser.documentGeneration(for: session.tabID) == generation {
                        // Bind the actual canonical request before insertion and
                        // the single Send, never from a later website echo.
                        session.freshSubmissionBinding = .init(generation: generation,
                            promptFingerprint: Self.promptFingerprint(prompt),
                            outboundFingerprint: Self.outboundFingerprint(outbound))
                    } else { session.freshSubmissionBinding = nil }
                }
                if session.requiresExplicitClear {
                    guard session.explicitClearSubmission == nil, let generation = session.documentGeneration,
                          let url = session.view.url, session.sequence == 0, !session.submitted,
                          session.baseline == 0, session.confirmedUsers == 0 else { throw Failure.notFresh }
                    session.explicitClearSubmission = .init(generation: generation, url: url,
                        promptFingerprint: Self.promptFingerprint(prompt), outboundFingerprint: Self.outboundFingerprint(outbound))
                }
                if session.requiresSavedDelete {
                    guard session.savedDeleteSubmission == nil, let generation = session.documentGeneration,
                          session.view.url == session.provider.startURL, session.sequence == 0, !session.submitted,
                          session.baseline == 0, session.confirmedUsers == 0 else { throw Failure.notFresh }
                    if session.provider == .qwen { session.outboundUTF16Count = outbound.utf16.count }
                    session.savedDeleteSubmission = .init(generation: generation,
                        promptFingerprint: Self.promptFingerprint(prompt), outboundFingerprint: Self.outboundFingerprint(outbound))
                }
                let readinessRequest = firstInstantReadinessRequest(session)
                var readinessReceipt: PreparedEditorReadinessReceipt?
                let inserted = try await page(session, action: "insert", prompt: outbound,
                    prepareFirstInstantInInsert: prepareFirstInstantInInsert,
                    preparedReadinessRequest: readinessRequest, preparedReadinessSink: { readinessReceipt = $0 })
                guard inserted["inserted"] as? Bool == true || canAwaitKimiInsertion(inserted, session: session) else {
                    throw Failure.editorFailure("insertion_unconfirmed")
                }
                if prepareFirstInstantInInsert {
                    guard inserted["temporary"] as? Bool == true, session.temporary else { throw Failure.temporaryUnverified }
                    guard count(inserted, "responseCount") == 0, count(inserted, "userCount") == 0,
                          session.provider.conversationURL(inserted["url"] as? String) == nil else { throw Failure.notFresh }
                    session.baseline = 0
                }
                // Wait only through read-only checks. Site normalization can enable
                // Send later; insertion and the eventual click are never repeated.
                let alreadyReady = readinessRequest.map {
                    readinessReceipt?.requestID == $0.id && isCurrent($0, session: session)
                } ?? false
                if !alreadyReady { try await waitForSendReady(session, prompt: outbound) }
                try Task.checkCancellation()
                // This optional observer cannot Send or grant ownership. Arm it
                // for precisely this outgoing body before the existing single
                // dispatch; an unsupported decoder retains the quiet fallback.
                session.completionObserverArmed = false
                session.completionMatchDiagnostic = nil
                if session.provider == .chatgpt, session.usesSubmissionOwnership,
                   session.modelSelectionVerified, session.modelChoice != nil,
                   let generation = session.documentGeneration {
                    session.completionObserverArmed = await browser.prepareChatGPTResponseCompletion(tabID: session.tabID, view: session.view,
                        ownerToken: session.token, generation: generation, sequence: session.sequence + 1,
                        outboundSHA256: Self.promptFingerprint(outbound), outboundUTF8Bytes: outboundBytes,
                        deadline: .now + responseTimeout)
                    try Task.checkCancellation()
                    guard sessions[session.token] === session,
                          browser.webView(for: session.tabID) === session.view,
                          browser.documentGeneration(for: session.tabID) == generation else { throw Failure.staleSession }
                }
                session.response = ""
                session.qwenBufferedResponseIsPartial = false
                session.responseCodeStructure = nil
                session.completionCandidate = false
                session.candidateSince = nil
                session.lastChanged = .now
                session.turnStarted = .now
                session.lastVerifiedGeneration = nil
                session.responseProfile = session.provider == .chatgpt
                    ? WebsiteResponseProfile.begin(source: .nativeTurn, sessionToken: session.token,
                        sequence: session.sequence + 1, started: session.turnStarted) : nil
                session.profiledFirstPositive = false
                session.profiledFirstCompletionCandidate = false
                session.profiledCompletionTransitions = 0
                session.loggedNativeLifecyclePhases.removeAll(keepingCapacity: true)
                session.responseReadRetryUsed = false
                session.failedPageDiagnosticAttempted = false
                session.resourceTimingSignatures.removeAll()
                session.responseProgressInspection = nil
                session.responseProgressEmitted = false
                if session.provider == .qwen {
                    session.qwenProgress = QwenProgress(readTimeoutBaseline: session.readTimeoutCount)
                    session.outboundUTF8Count = outboundBytes
                }
                // Claim submission before clicking: even a lost reply must not replay Send.
                if session.provider == .grok {
                    guard let generation = session.documentGeneration,
                          browser.documentGeneration(for: session.tabID) == generation,
                          let url = session.view.url?.absoluteString,
                          !session.grokPrivateRouteChanged.withLock({ $0 }),
                          session.grokPrivateSubmission?.claim(ownerToken: session.token, generation: generation,
                            url: url, outboundFingerprint: Self.outboundFingerprint(outbound)) == true else {
                        throw Failure.temporaryUnverified
                    }
                }
                session.submitted = true
                session.sequence += 1
                if session.usesSubmissionOwnership { session.submittedUTF8Count += outboundBytes }
                if session.provider == .chatgpt {
                    session.outboundUTF16Count = outbound.utf16.count
                    session.outboundUTF8Count = outbound.utf8.count
                    // Retained finite metadata makes healthy and failed rounds
                    // comparable. A native claim is not backend acceptance.
                    Self.inspectionLog.error("outboundSize provider=chatgpt sequence=\(session.sequence) claimed=true outboundUTF16Count=\(outbound.utf16.count) outboundUTF8Count=\(outbound.utf8.count)")
                } else if session.provider == .groq {
                    // A local Send claim does not prove website acceptance.
                    // Counts only; never log the body, marker or owner token.
                    Self.inspectionLog.info("outboundSize provider=groq sequence=\(session.sequence) claimed=true promptUTF8Count=\(prompt.utf8.count) outboundUTF16Count=\(outbound.utf16.count) outboundUTF8Count=\(outboundBytes)")
                }
                if session.usesSubmissionOwnership {
                    guard let binding = session.preparedSubmission, binding.sequence == session.sequence else { throw Failure.invalidRequest }
                    session.previousSubmission = session.currentSubmission
                    session.currentSubmission = binding
                    session.currentSubmissionVerified = false
                }
                session.pendingSubmission = true
                session.modelVerificationPending = session.provider == .chatgpt
                    && session.modelSelectionVerified && session.modelChoice != nil
                session.loggedPendingModelVerification = false
                session.state = "running"
                let submittedSequence = session.sequence
                // Saved-conversation callbacks prove only this one dispatch. A nested
                // first-body read cannot run before its acknowledgement below.
                // The next poll still proves canonical ownership and the model.
                let sent = try await page(session, action: "submit", prompt: outbound,
                    recheckModelAfterAwait: session.provider.savedConversationPolicy == nil)
                guard sent["submitted"] as? Bool == true else { throw Failure.editorFailure("submission_unconfirmed") }
                session.acknowledgedSendSequence = submittedSequence
                logModelNativeLifecycle(session, phase: .submitted)
                return try snapshot(session)
            default:
                return try await poll(session)
            }
        } catch {
            if operation == "webProviderPoll", (error as? Failure) == .modelUnverified {
                logQwenModelRejection(session)
            }
            if case .renderedMessage? = session.groqCompletionSource { session.response = "" }
            session.groqCompletionSource = nil
            session.groqCompletedReplyProof = nil
            session.freshSubmissionCompletion = nil
            browser.revokeChatGPTResponseCompletion(tabID: session.tabID, ownerToken: session.token)
            logResponseProgressFailure(session, cause: error is CancellationError ? "cancelled"
                : (error as? Failure) == .deadline ? "response_deadline" : "request_error")
            // Recognized website gates are terminal for this inference. Even a
            // caller that keeps polling cannot inspect, insert, or Send again.
            // Finish still uses the original ownership/cleanup checks.
            if let failure = error as? Failure, failure.diagnosticCode != nil {
                _ = recordedWebsiteBlocker(failure, session: session)
                session.terminalFailure = failure
                session.state = "failed"
                session.initialReadRetry = nil
            }
            // This callback belongs to this original request's returned error,
            // not a queued phase notification or a later cleanup inspection.
            if !Task.isCancelled, let onReadFailure,
               (error as? Failure) == .ownershipFailure(.javaScriptSubmission),
               session.provider == .chatgpt, let saved = session.firstChatSubmissionFailure,
               saved.sequence == session.sequence, sessions[session.token] === session,
               browser.webView(for: session.tabID) === session.view,
               browser.documentGeneration(for: session.tabID) == saved.generation {
                session.firstChatSubmissionFailure = nil
                onReadFailure(.chatSubmission(saved.diagnostic))
            }
            if !Task.isCancelled, let onReadFailure, session.provider == .groq,
               let saved = session.firstGroqCountFailure,
               (error as? Failure) == .ownershipFailure(saved.reason),
               saved.sequence == session.sequence, sessions[session.token] === session,
               browser.webView(for: session.tabID) === session.view,
               browser.documentGeneration(for: session.tabID) == saved.documentGeneration {
                session.firstGroqCountFailure = nil
                onReadFailure(.groqCount(saved))
            }
            throw error
        }
    }

    func changeRevision(sessionToken: String) async throws -> UInt64? {
        guard let session = sessions[sessionToken] else { throw Failure.staleSession }
        return try browser.modelChangeRevision(for: session.tabID)
    }

    private func recordProviderGate(_ error: Error, provider: Provider, kimiProfileID: UUID? = nil) {
        guard let failure = error as? Failure, failure.blocksProviderUntilRefresh else { return }
        // Propagation of the same gate is not a new website observation and
        // must not invalidate a successful recovery already in progress.
        let scopedSignIn = provider == .kimi && failure == .signInRequired
        if scopedSignIn {
            guard kimiSignInGates[kimiProfileID] == nil else { return }
            kimiSignInGates[kimiProfileID] = ProviderGate(failure: failure, kimiProfileID: kimiProfileID)
        } else {
            guard providerGates[provider]?.failure != failure else { return }
            if case .humanVerificationRequired = failure {
                browser.recordHumanVerificationRequired(provider: provider.rawValue)
            }
            providerGates[provider] = ProviderGate(failure: failure, kimiProfileID: kimiProfileID)
        }
        if provider == .chatgpt {
            browser.setChatGPTInferencePrewarmingEnabled(false, admit: { throw failure })
        }
        for session in sessions.values where session.provider == provider && !session.isRecoveryProbe
            && (!scopedSignIn || session.kimiProfileID == kimiProfileID) {
            if session.terminalFailure == nil { session.terminalFailure = failure }
            session.state = "failed"
            session.initialReadRetry = nil
            browser.notifyModelSessionChange(tabID: session.tabID)
        }
    }

    private func synchronizeProviderGate(_ provider: Provider) {
        if browser.savedHumanVerificationProviders.contains(provider.rawValue) {
            recordProviderGate(Failure.humanVerificationRequired(provider), provider: provider)
        }
    }

    /// Only the trusted adapter's closed owned-page receipt plus fresh model
    /// evidence may create a model scope. The returned key is always native.
    static func qwenModelQuotaModelID(_ raw: Any?, expected: WebsiteModelChoice) -> String? {
        guard expected.provider == "qwen", expected.key == "Qwen3.8-Max", expected.label == expected.key,
              let value = raw as? [String: Any], Set(value.keys) == ["version", "kind", "surface", "reason", "scene", "choice"],
              ComputerToolArgumentContract.exactInt64(value["version"]) == 1,
              value["kind"] as? String == "qwen_model_quota_v1", value["surface"] as? String == "tv_card",
              // These are provider UI metadata, not authenticated backend
              // error codes. The isolated adapter also requires the exact
              // current Max daily-limit notice in its owned TV component.
              let reason = value["reason"] as? String, ["ExceedLimit", "quota_exhausted", "update_member"].contains(reason),
              value["scene"] as? String == "t2t", let choice = value["choice"] as? [String: String],
              Set(choice.keys) == ["key", "label"], choice["key"] == expected.key, choice["label"] == expected.label else { return nil }
        return expected.modelID
    }

    private func recordQwenModelUsageGate(_ modelID: String) {
        guard qwenModelUsageGates[modelID] == nil else { return }
        let failure = Failure.usageLimited(.qwen)
        qwenModelUsageGates[modelID] = ProviderGate(failure: failure)
        for candidate in sessions.values where candidate.provider == .qwen && !candidate.isRecoveryProbe && !candidate.isDiscovery
            && candidate.modelChoice?.modelID == modelID {
            candidate.qwenModelQuotaScope = modelID
            if candidate.terminalFailure == nil { candidate.terminalFailure = failure }
            candidate.state = "failed"; candidate.initialReadRetry = nil
            browser.notifyModelSessionChange(tabID: candidate.tabID)
        }
    }

    private func recordedWebsiteBlocker(_ failure: Failure, session: Session) -> Failure {
        if session.provider == .qwen, failure == .usageLimited(.qwen), let modelID = session.modelChoice?.modelID,
           session.qwenModelQuotaScope == modelID || qwenModelUsageGates[modelID] != nil {
            // Includes a same-choice gate propagated before this page observed
            // its own notice. Cleanup/send-catch propagation cannot widen it.
            session.qwenModelQuotaScope = modelID
            recordQwenModelUsageGate(modelID)
            return failure
        }
        // Cleanup may inspect an old failed page after an explicit recovery.
        // Its already-latched failure cannot invalidate that newer recovery.
        if session.terminalFailure != failure {
            recordProviderGate(failure, provider: session.provider, kimiProfileID: session.kimiProfileID)
        }
        return failure
    }

    private func checkProviderGate(_ session: Session, allowGroqFormatCleanupModelRead: Bool = false) throws {
        synchronizeProviderGate(session.provider)
        if session.qwenModelQuotaScope != nil, !session.isRecoveryProbe, let gate = providerGates[session.provider] {
            throw gate.failure // A broader verification/sign-in gate still takes precedence.
        }
        if let failure = session.terminalFailure,
           !(allowGroqFormatCleanupModelRead && failure == .responseFormatUnavailable
             && permitsGroqFormatCleanupModelRead(session)) { throw failure }
        if !session.isRecoveryProbe, let gate = providerGate(session.provider, kimiProfileID: session.kimiProfileID) {
            throw gate.failure
        }
        if session.provider == .qwen, !session.isRecoveryProbe, !session.isDiscovery, let modelID = session.modelChoice?.modelID,
           let gate = qwenModelUsageGates[modelID] {
            session.qwenModelQuotaScope = modelID
            throw gate.failure
        }
    }

    /// Ignore only this session's latched format failure for the ordinary fresh
    /// model recheck inside an active, exactly bound Clear cleanup. Current
    /// provider gates and every page/model/body/clear proof still apply.
    private func permitsGroqFormatCleanupModelRead(_ session: Session) -> Bool {
        guard session.provider == .groq, session.state == "failed",
              session.terminalFailure == .responseFormatUnavailable,
              finishingTasks[session.token] != nil, sessions[session.token] === session,
              session.requiresExplicitClear, session.explicitClearReady, !session.temporary,
              session.submitted, session.sequence == 1, session.confirmedUsers == 1,
              session.acknowledgedSendSequence == 1, !session.pendingSubmission,
              session.explicitClearOperation == nil, session.modelSelectionVerified,
              session.modelChoice != nil, session.selectionEvidence != nil,
              let submitted = session.explicitClearSubmission,
              let fingerprint = session.firstUserFingerprint else { return false }
        return submitted.outboundFingerprint == fingerprint
            && session.documentGeneration == submitted.generation
            && browser.documentGeneration(for: session.tabID) == submitted.generation
            && browser.webView(for: session.tabID) === session.view
            && session.view.url == submitted.url
    }

    private func createSession(provider: Provider, choice: WebsiteModelChoice?, modeChoice: WebsiteModeChoice? = nil, isDiscovery: Bool,
                               isRecoveryProbe: Bool = false, requestMetadata: ChatGPTRequestMetadataLease? = nil,
                               claudeResponseStream: ClaudeResponseStreamLease? = nil, qwenMarker: QwenMarkerWireLease? = nil, groqStatus:GroqOwnedStatusLease? = nil,
                               preparedTab: UUID? = nil, reservedStart: Bool = false, kimiProfileID: UUID? = nil) throws -> Session {
        closedSessions = closedSessions.filter { ContinuousClock.now - $0.value.created < .seconds(3_600) }
        synchronizeProviderGate(provider)
        if provider == .kimi, browser.kimiModelProfileID != kimiProfileID { throw CancellationError() }
        if let gate = providerGate(provider, kimiProfileID: kimiProfileID),
           !isRecoveryProbe || provider == .kimi && gate.kimiProfileID != kimiProfileID { throw gate.failure }
        if provider == .qwen, !isRecoveryProbe, !isDiscovery, let choice, let gate = qwenModelUsageGates[choice.modelID] { throw gate.failure }
        if isDiscovery {
            guard !sessions.values.contains(where: \.isDiscovery) else { throw Failure.capacity }
        } else {
            // The synchronous owner already charged this reservation. A later
            // failure cannot attest that this invocation acquired no resources.
            let occupiedAfterAcquisition = occupiedInferenceSlots + (reservedStart ? 0 : 1)
            guard occupiedAfterAcquisition <= Self.maximumActiveInferences else { throw Failure.capacity }
        }
        guard script(for: provider) != nil else { throw Failure.pageUnavailable }
        let id: UUID
        if let preparedTab { id = preparedTab }
        else if provider == .kimi, let kimiProfileID {
            do { id = try createKimiTab(provider.startURL(choice: choice), kimiProfileID) }
            catch EmbeddedBrowserSession.Failure.kimiProfileUnavailable { throw Failure.signInRequired }
        }
        else if let groqStatus,provider == .groq,choice==groqStatus.modelChoice,!isDiscovery,!isRecoveryProbe {
            id=try browser.createGroqStatusTab(url:provider.startURL(choice:choice),lease:groqStatus)
        } else if let qwenMarker, let choice, provider == .qwen, !isDiscovery, !isRecoveryProbe {
            id = try browser.createQwenMarkerTab(url:provider.startURL(choice:choice), label:choice.label, lease:qwenMarker)
        }
        else if let claudeResponseStream, provider == .claude, !isDiscovery, !isRecoveryProbe {
            id = try browser.createModelTab(url: provider.startURL(choice: choice), claudeResponseStream: claudeResponseStream)
        }
        else if let requestMetadata, provider == .chatgpt, !isDiscovery, !isRecoveryProbe {
            id = try browser.createModelTab(url: provider.startURL(choice: choice), requestMetadata: requestMetadata)
        } else if provider == .chatgpt, isDiscovery {
            id = try createTab(EmbeddedBrowserSession.chatGPTInferenceEntryURL)
        } else { id = try createTab(provider.startURL(choice: choice)) }
        guard let view = browser.webView(for: id), let generation = browser.documentGeneration(for: id) else { throw Failure.staleSession }
        let session = Session(provider: provider, tabID: id, view: view, documentGeneration: generation,
                              modelChoice: choice, modeChoice: modeChoice, isDiscovery: isDiscovery,
                              isRecoveryProbe: isRecoveryProbe, kimiProfileID: kimiProfileID)
        if provider == .claude, !isDiscovery, !isRecoveryProbe, preparedTab == nil,
           claudeResponseStream?.isCurrent == true {
            session.claudeResponseStream = claudeResponseStream
        }
        do { try browser.installModelChangeSignal(tabID: id, ownerToken: session.token, world: world, originHost: provider.host) }
        catch { browser.closeTab(id); throw error }
        sessions[session.token] = session
        if let proof = browser.chatGPTInferenceCookieSummary(tabID: id, view: view) {
            Self.inspectionLog.info("inferenceCookieSeed policyVersion=1 isolatedStoreVerified=true destinationVerified=true sourceMutations=0 sequence=0 sourceCookieCount=\(proof.sourceCookieCount) eligibleCookieCount=\(proof.eligibleCookieCount) excludedConversationCookieCount=\(proof.excludedConversationCookieCount) seededCookieCount=\(proof.seededCookieCount) profileEstimateAvailable=\(proof.estimatedCookieHeaderUTF8Bytes != nil) estimatedCookieHeaderUTF8Bytes=\(proof.estimatedCookieHeaderUTF8Bytes ?? -1)")
        }
        return session
    }

    /// Read available choices on an empty owned page, without sending a prompt.
    func discoverModels(provider rawProvider: String, retryBlocked: Bool = false,
                        recoveryCandidateIsCurrent: (@MainActor () -> Bool)? = nil) async throws -> [WebsiteModelChoice] {
        try Task.checkCancellation()
        guard let provider = Provider(rawValue: rawProvider) else { throw Failure.unsupportedProvider }
        guard !provider.usesWebsiteModes else { throw Failure.invalidRequest }
        return try await discoverSelections(provider: rawProvider, retryBlocked: retryBlocked,
            recoveryCandidateIsCurrent: recoveryCandidateIsCurrent).models
    }

    /// Observe website modes without pretending that a toggle identifies a backend model.
    func discoverModes(provider rawProvider: String, retryBlocked: Bool = false,
                       recoveryCandidateIsCurrent: (@MainActor () -> Bool)? = nil) async throws -> [WebsiteModeChoice] {
        try Task.checkCancellation()
        guard let provider = Provider(rawValue: rawProvider) else { throw Failure.unsupportedProvider }
        guard provider.usesWebsiteModes else { throw Failure.invalidRequest }
        return try await discoverSelections(provider: rawProvider, retryBlocked: retryBlocked,
            recoveryCandidateIsCurrent: recoveryCandidateIsCurrent).modes
    }

    private func discoverSelections(provider rawProvider: String, retryBlocked: Bool,
        recoveryCandidateIsCurrent: (@MainActor () -> Bool)?) async throws -> (models: [WebsiteModelChoice], modes: [WebsiteModeChoice]) {
        try Task.checkCancellation()
        guard let provider = Provider(rawValue: rawProvider) else { throw Failure.unsupportedProvider }
        guard recoveryCandidateIsCurrent?() != false else { throw CancellationError() }
        // An explicit refresh or validated human recovery can probe a blocked
        // provider. Keep its gate in place until this prompt-free check succeeds.
        synchronizeProviderGate(provider)
        let kimiProfileID = provider == .kimi ? browser.kimiModelProfileID : nil
        let previousKimiSignInGateID = provider == .kimi ? kimiSignInGates[kimiProfileID]?.id : nil
        let previousGateID = providerGates[provider]?.id
        let previousVerificationID = browser.savedHumanVerificationCheckpointIDs[provider.rawValue]
        if provider == .chatgpt {
            guard await browser.admitChatGPTAfterCookieCallbacks(until: .now + .seconds(2)) else { throw Failure.cookieMaintenancePending }
            try Task.checkCancellation()
        }
        let session = try createSession(provider: provider, choice: nil, isDiscovery: true, isRecoveryProbe: retryBlocked,
                                        kimiProfileID: kimiProfileID)
        if provider == .gemini, retryBlocked, let checkpointID = previousVerificationID {
            session.geminiRecoveryPreparation = GeminiRecoveryPreparation(checkpointID: checkpointID)
        }
        let token = session.token
        var closed = false
        do {
            let deadline = session.created + preparationTimeout
            while session.state != "ready" {
                try Task.checkCancellation()
                let revision = try browser.modelChangeRevision(for: session.tabID)
                _ = try await poll(session)
                guard ContinuousClock.now < deadline else { throw preparationFailure(session) }
                if session.state != "ready" { _ = try await waitForChange(sessionToken: token, after: revision, until: deadline) }
            }
            session.geminiRecoveryPreparation?.enteredMenu = true
            while ContinuousClock.now < deadline {
                try Task.checkCancellation()
                let revision = try browser.modelChangeRevision(for: session.tabID)
                session.modelSelectionRequested = true
                let result = try await page(session, action: "discoverModels", maximumWait: min(.seconds(10), deadline - .now))
                session.geminiRecoveryPreparation?.observeMenu(result)
                if result["pending"] as? Bool != true {
                    let qualified: [WebsiteModelChoice]
                    let modes: [WebsiteModeChoice]
                    if provider.usesWebsiteModes {
                        guard result["modelChoices"] == nil, let rawModes = result["modeChoices"] as? [[String: Any]],
                              rawModes.count == WebsiteModeChoice.DeepSeekMode.allCases.count else { throw Failure.modelUnverified }
                        modes = try rawModes.map { raw in
                            guard let mode = WebsiteModeChoice.parse(raw, provider: rawProvider) else { throw Failure.modelUnverified }
                            return mode
                        }
                        guard Set(modes.map(\.key)).count == modes.count else { throw Failure.modelUnverified }
                        qualified = []
                    } else {
                        guard result["modeChoices"] == nil else { throw Failure.modelUnverified }
                        guard let choices = result["modelChoices"] as? [[String: String]], !choices.isEmpty, choices.count <= 32 else { throw Failure.modelUnverified }
                        let parsed = try choices.map { choice -> WebsiteModelChoice in
                            guard Set(choice.keys) == ["key", "label"], let key = choice["key"], let label = choice["label"] else { throw Failure.modelUnverified }
                            let model = WebsiteModelChoice(provider: rawProvider, key: key, label: label)
                            guard model.isValid else { throw Failure.modelUnverified }
                            return model
                        }
                        guard Set(parsed.map(\.key)).count == parsed.count, Set(parsed.map(\.label)).count == parsed.count else { throw Failure.modelUnverified }
                        // Qwen's menu also offers the unqualified Omni choice. Keep
                        // pilot admission native and validate the entire raw menu
                        // before filtering; excluded entries cannot conceal defects.
                        guard provider != .qwen || parsed.allSatisfy({ $0.key == $0.label }) else { throw Failure.modelUnverified }
                        qualified = provider == .qwen ? parsed.filter(\.isObservedChoice) : parsed
                        guard !qualified.isEmpty, qualified.allSatisfy(\.isObservedChoice) else { throw Failure.modelUnverified }
                        modes = []
                    }
                    if provider == .claude, !Task.isCancelled, recoveryCandidateIsCurrent?() != false,
                       ContinuousClock.now < deadline, sessions[token] === session,
                       browser.webView(for: session.tabID) === session.view,
                       let generation = session.documentGeneration, browser.documentGeneration(for: session.tabID) == generation,
                       let raw = result["quotaDiagnostic"] as? String {
                        logQuotaDiagnostic(raw, session: session, action: "discoverModels")
                    }
                    let cleanup = await finish(session, cancel: false)
                    guard let receipt = try JSONSerialization.jsonObject(with: cleanup) as? [String: Any],
                          receipt["cleanup"] as? String == "not_created" else { throw Failure.modelUnverified }
                    closed = true
                    if let gate = providerGates[provider], gate.id != previousGateID {
                        // A newer failure from another inference takes precedence;
                        // do not report recovery while new tasks remain blocked.
                        throw gate.failure
                    }
                    if provider == .kimi, let gate = kimiSignInGates[kimiProfileID], gate.id != previousKimiSignInGateID {
                        throw gate.failure
                    }
                    if browser.savedHumanVerificationCheckpointIDs[provider.rawValue] != previousVerificationID {
                        // A human tab can observe a new checkpoint while this
                        // read-only recovery awaits. Never erase that observation.
                        throw Failure.humanVerificationRequired(provider)
                    }
                    try Task.checkCancellation()
                    guard recoveryCandidateIsCurrent?() != false,
                          provider != .kimi || browser.kimiModelProfileID == kimiProfileID else { throw CancellationError() }
                    try Task.checkCancellation()
                    if retryBlocked {
                        browser.clearHumanVerificationRequired(provider: provider.rawValue)
                        providerGates.removeValue(forKey: provider)
                        if provider == .kimi { kimiSignInGates.removeValue(forKey: kimiProfileID) }
                    }
                    return (qualified, modes)
                }
                _ = try await waitForChange(sessionToken: token, after: revision, until: deadline)
            }
            throw preparationFailure(session)
        } catch {
            logKimiDiscoveryTerminal(session, error: error)
            recordProviderGate(error, provider: provider, kimiProfileID: kimiProfileID)
            if closed { throw error }
            let cleanup = await finish(session, cancel: true)
            guard let result = try? JSONSerialization.jsonObject(with: cleanup) as? [String: Any],
                  result["cleanup"] as? String == "not_created" else { throw Failure.discoveryCleanupFailed }
            throw error
        }
    }

    func waitForChange(sessionToken: String, after revision: UInt64,
                       until deadline: ContinuousClock.Instant) async throws -> UInt64? {
        guard let session = sessions[sessionToken] else { throw Failure.staleSession }
        try checkProviderGate(session)
        var wake = deadline
        if session.state == "loading" { wake = min(wake, session.created + preparationTimeout) }
        else if session.state == "running" { wake = min(wake, session.responseDeadline(idleTimeout: responseTimeout)) }
        let responseEnd = wake
        if session.state == "running", let pending = session.qwenCodePayload, session.qwenCodePayloadGrant == nil {
            wake = min(wake, pending.since + Self.completionQuietInterval)
        }
        if session.state == "running", session.completionCandidate, let since = session.candidateSince {
            wake = min(wake, max(since, session.lastChanged) + Self.completionQuietInterval)
        }
        if let retry = session.initialReadRetry { wake = min(wake, retry) }
        if let settlement = session.initialCheckpointSettlement, !settlement.finished {
            wake = min(wake, settlement.deadline)
        }
        let tracksQwen = session.provider == .qwen && session.state == "running" && session.submitted
        var checksForMissedCompletion = false
        if tracksQwen, wake == responseEnd, !session.qwenProgress.checkedForMissedCompletion,
           session.firstUserFingerprint != nil, !session.pendingSubmission, !session.completionCandidate,
           session.qwenCodePayload == nil, session.savedResponseChoice == nil {
            // Reserve one ordinary guarded poll in case the terminal DOM change
            // never wakes the waiter. Leave time for the existing quiet check
            // and preserve the earlier of the native and server deadlines.
            let lead = min(Self.qwenCompletionCheckLead, (responseEnd - session.turnStarted) / 2)
            if lead > Self.completionQuietInterval, ContinuousClock.now < responseEnd - Self.completionQuietInterval {
                wake = responseEnd - lead
                checksForMissedCompletion = true
            }
        }
        // A long reasoning step may leave the Stop control visible without DOM
        // mutations. Reinspect the owned page before the activity watchdog expires.
        if session.state == "running", session.lastVerifiedGeneration != nil {
            wake = min(wake, .now + responseTimeout / 2)
        }
        let groqProgress = groqFailureProgressLease(session, allowingPending: true)
        if groqProgress != nil { session.groqFailureProgress.waitStarted() }
        defer {
            if let groqProgress, groqFailureProgressLease(session, allowingPending: true) === groqProgress { session.groqFailureProgress.waitReturned() }
        }
        let profileQuietWait = session.state == "running" && session.completionCandidate && session.candidateSince != nil
        if profileQuietWait { session.profileCompletionTransition(.quietWaitStarted) }
        if tracksQwen {
            session.qwenProgress.waitStarts = min(65_535, session.qwenProgress.waitStarts + 1)
            session.qwenProgress.waitDepth += 1
            session.qwenProgress.revisionChanged = nil
            session.qwenProgress.waitDeadlineReached = nil
        }
        defer {
            if tracksQwen {
                session.qwenProgress.waitReturns = min(65_535, session.qwenProgress.waitReturns + 1)
                session.qwenProgress.waitDepth -= 1
            }
        }
        let changed: UInt64
        do {
            defer { if profileQuietWait { session.profileCompletionTransition(.quietWaitFinished) } }
            changed = try await browser.waitForModelChange(tabID: session.tabID, after: revision, until: wake)
        }
        if tracksQwen {
            let reachedWake = ContinuousClock.now >= wake
            session.qwenProgress.revisionChanged = changed != revision
            session.qwenProgress.waitDeadlineReached = reachedWake
            if checksForMissedCompletion && reachedWake { session.qwenProgress.checkedForMissedCompletion = true }
        }
        try checkProviderGate(session)
        return changed
    }

    private static func isGroqHydrationObservation(_ observed: [String: Any]) -> Bool {
        guard Set(observed.keys) == ["pending", "sessionLifecycle", "temporary", "composer"],
              observed["sessionLifecycle"] as? String == "explicit_clear" else { return false }
        return [("pending", true), ("temporary", false), ("composer", false)].allSatisfy { key, expected in
            guard let value = observed[key] as? NSNumber, CFGetTypeID(value) == CFBooleanGetTypeID() else { return false }
            return value.boolValue == expected
        }
    }

    static func isKimiInitialHydrationObservation(_ observed: [String: Any]) -> Bool {
        guard Set(observed.keys) == ["pending", "sessionLifecycle", "temporary", "composer"],
              observed["sessionLifecycle"] as? String == "saved_conversation_delete" else { return false }
        return [("pending", true), ("temporary", false), ("composer", false)].allSatisfy { key, expected in
            guard let value = observed[key] as? NSNumber, CFGetTypeID(value) == CFBooleanGetTypeID() else { return false }
            return value.boolValue == expected
        }
    }

    static func isGrokInitialHydrationObservation(_ observed: [String: Any]) -> Bool {
        guard Set(observed.keys) == ["grokInitialHydrationPending", "pending", "composer"] else { return false }
        return [("grokInitialHydrationPending", true), ("pending", true), ("composer", false)].allSatisfy { key, expected in
            guard let value = observed[key] as? NSNumber, CFGetTypeID(value) == CFBooleanGetTypeID() else { return false }
            return value.boolValue == expected
        }
    }

    private func isUnboundGrokPreparation(_ session: Session) -> Bool {
        session.provider == .grok && session.state == "loading" && session.terminalFailure == nil && !Task.isCancelled
            && sessions[session.token] === session && session.documentGeneration == nil && session.routeContext == nil
            && !session.modelSelectionRequested && !session.modelSelectionVerified && session.selectionEvidence == nil
            && !session.temporaryRequested && !session.temporary && !session.submitted && !session.pendingSubmission
            && session.grokPrivateSubmission == nil && session.grokPrivateRouteObservation == nil
            && !session.grokPrivateRouteChanged.withLock({ $0 })
            && session.sequence == 0 && session.acknowledgedSendSequence == 0
            && session.firstUserFingerprint == nil && session.conversation == nil && session.conversationIdentity == nil
            && browser.webView(for: session.tabID) === session.view
    }

    private func canObserveGrokInitialHydration(_ session: Session) -> Bool {
        isUnboundGrokPreparation(session) && session.view.url?.absoluteString == GrokPrivateModeEvidence.root
            && (session.grokFreshStart == nil || session.grokFreshStart?.withLock { $0.verified && !$0.failed } == true)
    }

    private struct GrokFreshStartReadDiscarded: Error {}

    private func shouldPrepareGrokFreshStart(_ session: Session) -> Bool {
        isUnboundGrokPreparation(session) && session.grokFreshStart == nil
            && session.view.url.flatMap { GrokFreshStartPreparation.Route($0.absoluteString) } != nil
    }

    /// A separate navigation-only evaluator keeps saved routes outside page(),
    /// whose exact-root inference and cleanup policy remains unchanged.
    private func prepareGrokFreshStart(_ session: Session) async throws -> Bool {
        guard session.provider == .grok else { return false }
        if session.grokFreshStart?.withLock({ $0.verified && !$0.failed }) == true { return false }
        guard session.grokFreshStart != nil || shouldPrepareGrokFreshStart(session) else { return false }
        let deadline = session.created + preparationTimeout
        guard ContinuousClock.now < deadline else { throw preparationFailure(session) }
        guard isUnboundGrokPreparation(session), let generation = browser.documentGeneration(for: session.tabID) else {
            throw Failure.ownershipFailure(.documentGenerationBefore)
        }
        // Match ordinary initial inspection: a provisional document cannot
        // establish a lease. Once established, any generation change still fails.
        if session.grokFreshStart == nil, session.view.isLoading { return true }
        if session.grokFreshStart == nil {
            guard let url = session.view.url?.absoluteString,
                  let preparation = GrokFreshStartPreparation(url: url, owner: session.token, generation: generation) else {
                throw Failure.ownershipFailure(.routeBefore)
            }
            let lease = OSAllocatedUnfairLock(initialState: preparation)
            session.grokFreshStart = lease
            Self.inspectionLog.notice("grokFreshStart provider=grok phase=started expanded=false newChatClaimed=false")
            // Retain only scalar route state; never retain the Session or view.
            session.grokFreshStartRouteObservation = session.view.observe(\.url, options: [.new]) { _, change in
                let url = (change.newValue ?? nil)?.absoluteString
                _ = lease.withLock { $0.observe(url) }
            }
        }
        guard let lease = session.grokFreshStart else { throw Failure.staleSession }
        var failureDiagnostic = "error=native_failure detail=absent"
        var lastAction = "none"
        do {
            try checkProviderGate(session)
            let owner = session.token, initialURL = session.view.url?.absoluteString
            guard lease.withLock({ $0.owner == owner && $0.generation == generation && $0.observe(initialURL) }) else {
                throw Failure.ownershipFailure(.routeBefore)
            }
            if session.view.isLoading { return true }
            // At most inspect/expand/inspect/new-chat/verify in one poll. A
            // pending read yields to the existing DOM signal and original deadline.
            for _ in 0..<5 {
                try Task.checkCancellation()
                guard ContinuousClock.now < deadline else { throw preparationFailure(session) }
                let currentURL = session.view.url?.absoluteString
                guard isUnboundGrokPreparation(session), browser.documentGeneration(for: session.tabID) == generation,
                      lease.withLock({ $0.observe(currentURL) }),
                      let action = lease.withLock({ $0.nextAction() }),
                      let url = session.view.url?.absoluteString, let source = script(for: .grok) else {
                    throw Failure.ownershipFailure(.routeBefore)
                }
                lastAction = action.rawValue
                let token = lease.withLock { $0.token }
                let input: [String: Any] = ["provider": "grok", "action": action.rawValue,
                    "ownerToken": session.token, "documentGeneration": generation.uuidString, "bindOwner": true,
                    "expectedURL": url, "allowGrokFreshStart": true, "grokFreshStartToken": token]
                let evaluationDeadline = min(deadline, ContinuousClock.now + inspectionTimeout)
                let result = EmbeddedScriptResult()
                session.providerAdapterEverDispatched = true
                let bytes = try await withTaskCancellationHandler {
                    try await withCheckedThrowingContinuation { continuation in
                        result.install(continuation)
                        result.setTimeout(Task {
                            do {
                                try await Task.sleep(until: evaluationDeadline, clock: .continuous)
                                result.complete(.failure(Failure.pageUnavailable))
                            } catch { }
                        })
                        guard result.isPending else { return }
                        session.view.callAsyncJavaScript(source, arguments: ["input": input], in: nil, in: world) { reply in
                            switch reply {
                            case .success(let value):
                                do { result.complete(.success(try JSONSerialization.data(withJSONObject: value))) }
                                catch { result.complete(.failure(Failure.pageUnavailable)) }
                            case .failure: result.complete(.failure(Failure.pageUnavailable))
                            }
                        }
                    }
                } onCancel: { result.complete(.failure(CancellationError())) }
                #if DEBUG
                await beforePageResultValidationForTesting?(action.rawValue)
                #endif
                try Task.checkCancellation()
                try checkProviderGate(session)
                guard ContinuousClock.now < evaluationDeadline else { throw Failure.pageUnavailable }
                let returnedURL = session.view.url?.absoluteString
                guard isUnboundGrokPreparation(session), browser.documentGeneration(for: session.tabID) == generation,
                      lease.withLock({ $0.observe(returnedURL) }) else {
                    throw Failure.ownershipFailure(.routeAfter)
                }
                guard let observed = try JSONSerialization.jsonObject(with: bytes) as? [String: Any] else { throw Failure.pageUnavailable }
                if let error = observed["error"] as? String {
                    failureDiagnostic = GrokFreshStartPreparation.failureDiagnostic(error: error, detail: observed["detail"])
                    switch error {
                    case "composer_not_empty", "composer_unavailable": throw Failure.editorFailure(error)
                    case "not_fresh": throw Failure.notFresh
                    case "model_unverified": throw Failure.modelUnverified
                    case "temporary_mode_unverified": throw Failure.temporaryUnverified
                    default: throw Failure.ownershipFailure(.javaScriptConversation)
                    }
                }
                guard let observation = GrokFreshStartPreparation.parse(observed), lease.withLock({ $0.accept(observation, action: action) }) else { throw Failure.ownershipFailure(.javaScriptConversation) }
                if let readiness = lease.withLock({ $0.newlyObservedReadiness(observation) }) {
                    let host = browser.modelDiagnosticSnapshot(tabID: session.tabID)
                    Self.inspectionLog.notice("grokFreshStart provider=grok phase=waiting target=\(readiness.target.rawValue, privacy: .public) reason=\(readiness.reason.rawValue, privacy: .public) host={\(host, privacy: .public)}")
                }
                if lease.withLock({ $0.verified }) {
                    let expanded = lease.withLock { $0.expanded }
                    let claimed = lease.withLock { $0.newChatClaimed }
                    Self.inspectionLog.notice("grokFreshStart provider=grok phase=verified expanded=\(expanded) newChatClaimed=\(claimed)")
                    return false
                }
                if lease.withLock({ $0.stage == .pending }) { return true }
            }
            return true
        } catch {
            let stage = lease.withLock { $0.stage?.rawValue ?? "initial" }
            let category = error is CancellationError ? "cancelled" : (error as? Failure)?.diagnosticCode ?? "unavailable"
            Self.inspectionLog.error("grokFreshStart provider=grok phase=rejected action=\(lastAction, privacy: .public) stage=\(stage, privacy: .public) category=\(category, privacy: .public) \(failureDiagnostic, privacy: .public)")
            lease.withLock { $0.reject() }
            throw error
        }
    }

    private func canObserveKimiInitialHydration(_ session: Session) -> Bool {
        session.state == "loading" && session.terminalFailure == nil && !Task.isCancelled && isUnboundKimiPage(session)
    }

    private func isUnboundKimiPage(_ session: Session) -> Bool {
        session.provider == .kimi && sessions[session.token] === session && session.documentGeneration == nil
            && !session.modelSelectionRequested && !session.modelSelectionVerified && session.selectionEvidence == nil
            && !session.savedDeleteReady && session.savedDeleteSubmission == nil && session.savedDeleteOperation == nil
            && !session.temporaryRequested && !session.temporary && !session.submitted && !session.pendingSubmission
            && session.sequence == 0 && session.acknowledgedSendSequence == 0
            && session.firstUserFingerprint == nil && session.conversation == nil && session.conversationIdentity == nil
            && browser.webView(for: session.tabID) === session.view && session.view.url == Provider.kimi.startURL
    }

    private func canDisposeUntouchedKimiSignIn(_ session: Session) -> Bool {
        guard session.terminalFailure == .signInRequired, let receipt = session.untouchedKimiSignIn,
              !session.isDiscovery, !session.isRecoveryProbe, isUnboundKimiPage(session),
              browser.documentGeneration(for: session.tabID) == receipt.documentGeneration,
              session.view.url == receipt.url else { return false }
        return true
    }

    /// A closed extension of the existing negative-only Kimi envelope. No
    /// caller-supplied provider, URL, answer or selection can widen this shape.
    static func isSavedInitialHydrationObservation(_ observed: [String: Any], provider: Provider) -> Bool {
        switch provider {
        case .kimi, .qwen, .deepseek: isKimiInitialHydrationObservation(observed)
        default: false
        }
    }

    private func canObserveSavedInitialHydration(_ session: Session) -> Bool {
        if session.provider == .kimi { return canObserveKimiInitialHydration(session) }
        // The newer providers have no provisional or account-selection root.
        // All original preclaim fences remain mandatory before adopting any
        // document generation, lifecycle, mode/model, draft or Send proof.
        guard session.provider == .qwen || session.provider == .deepseek else { return false }
        return sessions[session.token] === session && session.terminalFailure == nil && !Task.isCancelled
            && session.state == "loading" && session.documentGeneration == nil
            && !session.modelSelectionRequested && !session.modelSelectionVerified && session.selectionEvidence == nil
            && !session.savedDeleteReady && session.savedDeleteSubmission == nil && session.savedDeleteOperation == nil
            && !session.temporaryRequested && !session.temporary && !session.submitted && !session.pendingSubmission
            && session.sequence == 0 && session.acknowledgedSendSequence == 0
            && session.firstUserFingerprint == nil && session.conversation == nil && session.conversationIdentity == nil
            && browser.webView(for: session.tabID) === session.view && session.view.url == session.provider.startURL
    }

    private static let kimiFirstUserFailureDetails = [
        "first_body_count", "first_root_hidden", "first_root_id_invalid", "first_turn_link_mismatch", "first_body_shape",
        "first_submission_unclaimed", "first_insertion_missing", "first_full_echo_mismatch", "first_marker_invalid",
        "first_marker_mismatch", "first_marker_suffix", "first_changed_during_hash", "first_pinned_identity_changed",
        "first_pinned_fingerprint_mismatch", "first_expected_fingerprint_mismatch", "first_binding_not_authorized", "first_disappeared",
    ]

    /// Finite Kimi details preserve the original first-user ownership category.
    /// The body-count check retains its original document_changed error.
    static func isKimiFirstUserFailure(_ observed: [String: Any], provider: Provider) -> Bool {
        guard provider == .kimi, let detail = observed["detail"] as? String,
              kimiFirstUserFailureDetails.contains(detail) else { return false }
        return observed["error"] as? String == (detail == "first_body_count" ? "document_changed" : "conversation_changed")
    }

    private enum KimiSavedRouteRejectionStage: String { case before, after }

    /// Observe only the original route guard. URL values stay native and are never logged.
    private func logKimiSavedRouteRejection(_ session: Session, generation: UUID, action: String,
        cleanupInspection: Bool, stage: KimiSavedRouteRejectionStage, reason: SavedConversationRoutes.Rejection,
        previous: URL?, attempted: URL) {
        guard session.provider == .kimi, let token = UUID(uuidString: session.token) else { return }
        func routeClass(_ url: URL?) -> String {
            guard let url else { return "none" }
            switch session.provider.savedConversationRoute(url) {
            case .fresh?: return "fresh"
            case .provisional?: return "provisional"
            case .canonical?: return "canonical"
            case nil: return "unrecognized"
            }
        }
        let operation: String = switch action {
        case "inspect": cleanupInspection ? "cleanup_inspect" : "inspect"
        case "verifyModel": "verify_model"
        case "submit": "submit"
        default: "other"
        }
        let acknowledged = session.submitted && session.sequence == 1 && session.acknowledgedSendSequence == 1
        let record = "savedRouteRejection version=2 provider=kimi session=\(token.uuidString.lowercased()) generation=\(generation.uuidString.lowercased())"
            + " sequence=\(session.sequence) stage=\(stage.rawValue) action=\(operation) reason=\(reason.rawValue)"
            + " previousRoute=\(routeClass(previous)) attemptedRoute=\(routeClass(attempted))"
            + " provisionalPinned=\(session.savedRoutes?.provisional != nil) canonicalPinned=\(session.savedRoutes?.canonical != nil)"
            + " generationBound=\(session.documentGeneration == generation) submitted=\(session.submitted) acknowledged=\(acknowledged)"
            + " pendingSubmission=\(session.pendingSubmission) firstUserBound=\(session.firstUserFingerprint != nil)"
        Self.inspectionLog.error("\(record, privacy: .public)")
        #if DEBUG
        kimiSavedRouteRejectionObserverForTesting?(record)
        #endif
    }

    private enum KimiProvisionalRouteWaitOutcome: String {
        case waiting, returned, expired, cancelled
        case routeChanged = "route_changed"
        case scopeChanged = "scope_changed"
    }

    private enum KimiProvisionalRouteObservation: Equatable, Sendable {
        case fresh, returned, changed
    }

    private func logKimiProvisionalRouteWait(_ session: Session, generation: UUID,
        outcome: KimiProvisionalRouteWaitOutcome, elapsed: Duration = .zero) {
        let components = elapsed.components
        let elapsedMs = Int(max(0, min(30_000,
            Double(components.seconds) * 1_000 + Double(components.attoseconds) / 1e15)))
        let record = "kimiProvisionalRouteWait version=2 provider=kimi session=\(session.token.lowercased())"
            + " generation=\(generation.uuidString.lowercased()) sequence=1 elapsedMs=\(elapsedMs) outcome=\(outcome.rawValue)"
        Self.inspectionLog.notice("\(record, privacy: .public)")
        #if DEBUG
        kimiProvisionalRouteWaitObserverForTesting?(record)
        #endif
    }

    private func isCurrentKimiProvisionalRouteInspection(_ session: Session) -> Bool {
        sessions[session.token] === session && finishingTasks[session.token] == nil
            && !session.retainedForCleanup && session.terminalFailure == nil && session.inFlightInferenceRequests == 1
    }

    /// Wait on the original owned page for its exact provisional URL. The
    /// rejected route and this wait supply no adapter, response or cleanup proof.
    private func awaitKimiProvisionalRouteReturn(_ session: Session, from fresh: URL, to previous: URL,
                                                  generation: UUID, deadline: ContinuousClock.Instant) async throws -> Bool {
        guard session.provider == .kimi, fresh.absoluteString == session.provider.startURL.absoluteString,
              !session.kimiProvisionalRouteWaitSpent, let model = session.modelChoice,
              case .model(let evidence)? = session.selectionEvidence, evidence.response == nil,
              evidence.selected.key == model.key, evidence.selected.label == model.label,
              evidence.source == "model_picker_label", evidence.verification == "website_selection",
              case .provisional(let pinnedPath)? = session.provider.savedConversationRoute(previous),
              let binding = session.savedDeleteSubmission, binding.generation == generation else { return false }
        func isCurrent() -> Bool {
            isCurrentKimiProvisionalRouteInspection(session) && session.requiresSavedDelete && session.savedDeleteReady
                && !session.isRecoveryProbe && !session.temporary && session.savedDeleteOperation == nil
                && session.state == "running" && session.submitted && session.pendingSubmission
                && session.sequence == 1 && session.acknowledgedSendSequence == 1
                && session.confirmedUsers == 0 && session.baseline == 0 && session.observedResponseCount == 0
                && session.response.isEmpty && !session.completionCandidate && session.firstUserFingerprint == nil
                && session.conversation == nil && session.conversationIdentity == nil && !session.promoted
                && session.modelChoice == model && session.modelSelectionVerified && session.selectionEvidence == .model(evidence)
                && session.savedDeleteSubmission?.generation == binding.generation
                && session.savedDeleteSubmission?.promptFingerprint == binding.promptFingerprint
                && session.savedDeleteSubmission?.outboundFingerprint == binding.outboundFingerprint
                && session.savedRoutes?.last?.absoluteString == previous.absoluteString
                && session.savedRoutes?.provisional == pinnedPath && session.savedRoutes?.canonical == nil
                && session.documentGeneration == generation
                && browser.modelSignalProgress(tabID: session.tabID, view: session.view,
                    ownerToken: session.token, generation: generation) != nil
        }
        try Task.checkCancellation()
        // A slow return is observation only: retain the exact route and every
        // ownership guard, within the original inspection/response deadlines.
        let waitStarted = ContinuousClock.now
        let limit = min(deadline, session.responseDeadline(idleTimeout: responseTimeout), waitStarted + .seconds(10))
        guard ContinuousClock.now < limit, session.view.url == fresh, isCurrent() else { return false }
        session.kimiProvisionalRouteWaitSpent = true

        // The shared model channel wakes the reader. Latch the actual native URL
        // notifications because a wakeup can coalesce more than one change.
        let freshURL = fresh.absoluteString, previousURL = previous.absoluteString
        let route = OSAllocatedUnfairLock(initialState: KimiProvisionalRouteObservation.fresh)
        let observation = session.view.observe(\.url, options: [.initial, .new]) { _, change in
            let observed = (change.newValue ?? nil)?.absoluteString
            route.withLock { state in
                guard state != .changed else { return }
                if observed == previousURL { state = .returned }
                else if observed != freshURL || state == .returned { state = .changed }
            }
        }
        var outcome = KimiProvisionalRouteWaitOutcome.expired
        defer {
            observation.invalidate()
            logKimiProvisionalRouteWait(session, generation: generation, outcome: outcome,
                elapsed: ContinuousClock.now - waitStarted)
        }
        logKimiProvisionalRouteWait(session, generation: generation, outcome: .waiting)
        do {
            while ContinuousClock.now < limit {
                try Task.checkCancellation()
                guard isCurrent() else { outcome = .scopeChanged; throw Failure.staleSession }
                let revision = try browser.modelChangeRevision(for: session.tabID)
                let observed = route.withLock { $0 }
                let url = session.view.url?.absoluteString
                if observed == .returned, url == previousURL, ContinuousClock.now < limit {
                    outcome = .returned
                    return true
                }
                if observed == .changed || url != freshURL && url != previousURL {
                    outcome = .routeChanged
                    return false
                }
                _ = try await browser.waitForModelChange(tabID: session.tabID, after: revision, until: limit)
            }
            try Task.checkCancellation()
            guard isCurrent() else { outcome = .scopeChanged; throw Failure.staleSession }
            return false
        } catch is CancellationError {
            outcome = .cancelled
            throw CancellationError()
        } catch {
            outcome = .scopeChanged
            throw Failure.staleSession
        }
    }

    /// Project only the categories available at the existing invalid-ID rejection.
    static func kimiFirstRootIDDiagnostic(_ raw: Any?, observed: [String: Any],
                                          provider: Provider, action: String) -> String? {
        guard provider == .kimi, action == "inspect", observed["error"] as? String == "conversation_changed",
              observed["detail"] as? String == "first_root_id_invalid",
              let packet = raw as? [String: Any],
              Set(packet.keys) == ["version", "routeKind", "rootIDClass", "turnIDClass", "userCount", "assistantCount"],
              ComputerToolArgumentContract.exactInt64(packet["version"]) == 1,
              let route = packet["routeKind"] as? String, ["fresh", "provisional", "canonical"].contains(route),
              let root = packet["rootIDClass"] as? String, ["missing", "empty", "other"].contains(root),
              let turn = packet["turnIDClass"] as? String, ["missing", "empty", "uuid", "other"].contains(turn),
              ComputerToolArgumentContract.exactInt64(packet["userCount"]) == 1,
              let assistants = ComputerToolArgumentContract.exactInt64(packet["assistantCount"]), (0...1).contains(assistants)
        else { return nil }
        return "route=\(route) rootID=\(root) turnID=\(turn) users=1 assistants=\(assistants)"
    }

    /// Failure-only shared-engine tags. Pairwise allowlists prevent arbitrary
    /// adapter text from reaching logs; no tag participates in ownership proof.
    /// Count evidence can describe an existing terminal rejection but cannot supply ownership or cleanup proof.
    static func qwenCountFailureFields(_ raw: Any?, expected: [Int], confirmed: Int, pending: Bool) -> String? {
        guard let value = raw as? [String: Any], Set(value.keys) == ["site", "users", "answers", "adapterFirstBound"],
              let site = value["site"] as? String, let users = ComputerToolArgumentContract.exactInt64(value["users"]),
              let answers = ComputerToolArgumentContract.exactInt64(value["answers"]), (0...2).contains(users), (0...2).contains(answers),
              let bound = firstUserDiagnosticBool(value["adapterFirstBound"]), (0...1).contains(confirmed),
              expected == (pending ? [confirmed, 1] : [confirmed]), Set(expected).count == expected.count else { return nil }
        let invalidTranscript = users > 1 || answers > 1 || answers > users
        guard site == "transcript" && invalidTranscript || site == "expected" && !invalidTranscript && !expected.contains(Int(users)) else { return nil }
        let expectedCounts = expected.map(String.init).joined(separator: ",")
        return "countSite=\(site) users=\(users) answers=\(answers) expectedUsers=\(expectedCounts) nativeConfirmed=\(confirmed) nativePending=\(pending) adapterFirstBound=\(bound)"
    }

    static func qwenFirstUserBindingDiagnostic(_ observed: [String: Any], provider: Provider, inspectCover: Bool = false) -> String? {
        guard provider == .qwen, observed["error"] as? String == "conversation_changed",
              observed["detail"] as? String == "first_user_message",
              let packet = observed["qwenFirstUserBindingDiagnostic"] as? [String: Any],
              ComputerToolArgumentContract.exactInt64(packet["version"]) == 1,
              let stage = packet["stage"] as? String, let reason = packet["reason"] as? String else { return nil }
        let reasons: [String: Set<String>] = [
            "provisional_admission": ["action_not_inspect", "native_grant_missing", "cleanup_inspection", "insertion_missing", "preparation_missing", "send_missing", "model_missing", "selection_pending", "deletion_started", "binding_not_authorized", "expected_fingerprint_present", "marker_invalid", "marker_mismatch", "marker_suffix", "model_choice_mismatch", "submitted_fingerprint_invalid", "submitted_fingerprint_mismatch", "predicate_changed", "submission_unclaimed", "first_already_bound", "canonical_already_bound"],
            "initial_response_admission": ["action_not_inspect", "native_grant_missing", "cleanup_inspection", "insertion_missing", "preparation_missing", "send_missing", "model_missing", "selection_pending", "deletion_started", "binding_not_authorized", "expected_fingerprint_present", "marker_invalid", "marker_mismatch", "marker_suffix", "model_choice_mismatch", "submitted_fingerprint_invalid", "submitted_fingerprint_mismatch", "predicate_changed"],
            "initial_response_body": ["user_count", "answer_count", "first_missing", "full_prompt_mismatch", "counts_not_array", "counts_empty", "counts_limit", "counts_invalid", "one_user_not_expected", "predicate_changed"],
            "initial_response_digest": ["hash_input_invalid", "submitted_fingerprint_mismatch"],
            "binding_digest": ["hash_input_invalid"],
            "display_scope": ["held_claim_ineligible", "display_grant_missing"],
            "display_observation": ["user_count_expectation", "composer_not_ready", "initial_not_collapsed", "initial_empty_no_pending_answer", "initial_prefix_mismatch", "initial_length_mismatch", "recollapsed", "preview_prefix_mismatch", "preview_length_mismatch", "not_collapsed"],
            "display_held": ["presentation_missing", "route_changed", "user_id_changed", "answer_id_changed", "pin_count_changed", "body_changed", "control_changed", "user_ancestry_changed", "answer_ancestry_changed"],
            "display_completed": ["presentation_missing", "route_changed", "user_id_changed", "answer_id_changed", "pin_count_changed", "body_changed", "control_changed", "user_ancestry_changed", "answer_ancestry_changed", "recollapsed", "full_text_changed"],
            "display_preclick": ["presentation_missing", "route_changed", "user_id_changed", "answer_id_changed", "pin_count_changed", "body_changed", "control_changed", "user_ancestry_changed", "answer_ancestry_changed", "not_collapsed", "preview_changed", "composer_not_empty", "composer_changed"],
            "display_hit": ["disabled", "invalid_geometry", "outside_viewport", "occluded"],
            "display_preclick_hit": ["disabled", "invalid_geometry", "outside_viewport", "occluded"],
            "display_reveal_hit": ["disabled", "invalid_geometry", "outside_viewport", "occluded", "occluded_ancestor", "occluded_unrelated", "occluded_descendant", "occluded_none", "occluded_mixed", "scroll_failed"],
            "display_settlement": ["render_binding_changed", "render_deadline"],
            "binding": ["first_not_submitted", "first_prompt_mismatch", "first_marker_invalid", "first_marker_mismatch", "first_marker_suffix", "first_changed_after_hash", "first_pinned_node_changed", "first_pinned_hash_mismatch", "first_expected_hash_mismatch", "first_binding_not_authorized", "first_disappeared"],
        ]
        guard reasons[stage]?.contains(reason) == true else { return nil }
        let message = "firstUserStage=\(stage) firstUserReason=\(reason)"
        if Set(packet.keys) == ["version", "stage", "reason"] {
            guard inspectCover, stage == "display_reveal_hit", reason == "occluded_unrelated",
                  let cover = observed["qwenDisplayCover"] as? [String: String],
                  Set(cover.keys) == ["phase", "probe", "clip", "hits", "scope", "anchor"],
                  let phase = cover["phase"], ["revealed", "settled"].contains(phase),
                  let probe = cover["probe"], ["grid", "witness"].contains(probe),
                  let clip = cover["clip"], ["unmeasured", "unchanged", "reduced", "empty"].contains(clip),
                  let hits = cover["hits"], ["one", "several"].contains(hits),
                  let scope = cover["scope"], ["composer", "user", "answer", "elsewhere", "mixed"].contains(scope),
                  let anchor = cover["anchor"], ["fixed", "sticky", "none", "mixed", "unknown"].contains(anchor),
                  probe != "witness" || (hits == "one" && clip == "unmeasured"),
                  hits != "one" || (scope != "mixed" && anchor != "mixed") else { return message }
            return message + " displayCover phase=\(phase) probe=\(probe) clip=\(clip) hits=\(hits) scope=\(scope) anchor=\(anchor)"
        }
        if stage == "display_held", reason == "answer_ancestry_changed" {
            guard Set(packet.keys) == ["version", "stage", "reason", "ancestry"],
                  let facts = packet["ancestry"] as? [String: Any],
                  let path = facts["path"] as? String, ["claim", "witness"].contains(path),
                  let branch = facts["branch"] as? String, ["pins", "comparison_scope", "comparison_prior"].contains(branch),
                  let slot = facts["slot"] as? String, let previous = facts["previous"] as? String,
                  let current = facts["current"] as? String,
                  let comparison = firstUserDiagnosticBool(facts["comparison"]) else { return nil }
            let ancestryKeys: Set<String> = ["path", "branch", "index", "count", "slot", "previous", "current", "comparison"]
            let keys = Set(facts.keys)
            guard keys == ancestryKeys || keys == ancestryKeys.union(["continuity"])
                    || keys == ancestryKeys.union(["turnContinuity"]) else { return nil }
            let index: String, count: String
            if branch == "pins" {
                guard let i = ComputerToolArgumentContract.exactInt64(facts["index"]),
                      let n = ComputerToolArgumentContract.exactInt64(facts["count"]), (3...23).contains(n),
                      (n-3..<n).contains(i),
                      slot == (i == n-3 ? "assistant_root" : i == n-2 ? "assistant_turn" : "response_content"),
                      ["null", "undefined", "object", "other"].contains(previous),
                      ["null", "undefined", "object", "other"].contains(current) else { return nil }
                index = String(i); count = String(n)
            } else {
                guard path == "witness", comparison, facts["index"] is NSNull, facts["count"] is NSNull,
                      slot == "none", previous == "unknown", current == "unknown" else { return nil }
                index = "none"; count = "none"
            }
            let ancestry = message + " ancestry path=\(path) branch=\(branch) index=\(index) count=\(count) slot=\(slot) previous=\(previous) current=\(current) comparison=\(comparison)"
            if let raw = facts["turnContinuity"] {
                guard path == "witness", branch == "pins", slot == "assistant_turn", comparison,
                      previous == "object", current == "object", let continuity = raw as? [String: Any],
                      Set(continuity.keys) == ["oldRootDetached", "oldTurnDetached", "sameOuter", "adjacentToUser", "priorResponse"],
                      let oldRootDetached = firstUserDiagnosticBool(continuity["oldRootDetached"]),
                      let oldTurnDetached = firstUserDiagnosticBool(continuity["oldTurnDetached"]),
                      let sameOuter = firstUserDiagnosticBool(continuity["sameOuter"]),
                      let adjacentToUser = firstUserDiagnosticBool(continuity["adjacentToUser"]), !adjacentToUser || sameOuter,
                      let priorResponse = continuity["priorResponse"] as? String,
                      ["first_card", "second_card", "detached"].contains(priorResponse) else { return nil }
                return ancestry + " turnContinuity oldRootDetached=\(oldRootDetached) oldTurnDetached=\(oldTurnDetached) sameOuter=\(sameOuter) adjacentToUser=\(adjacentToUser) priorResponse=\(priorResponse)"
            }
            guard let rawContinuity = facts["continuity"] else { return ancestry }
            guard path == "witness", branch == "pins", slot == "assistant_root", comparison,
                  previous == "object", current == "object",
                  let continuity = rawContinuity as? [String: Any],
                  Set(continuity.keys) == ["oldRootDetached", "priorResponse", "assistantTurnMatches", "pairRootMatches"],
                  let oldRootDetached = firstUserDiagnosticBool(continuity["oldRootDetached"]),
                  let priorResponse = continuity["priorResponse"] as? String,
                  ["first_card", "second_card", "detached"].contains(priorResponse),
                  let assistantTurnMatches = firstUserDiagnosticBool(continuity["assistantTurnMatches"]),
                  let pairRootMatches = firstUserDiagnosticBool(continuity["pairRootMatches"]),
                  !(oldRootDetached && pairRootMatches && (priorResponse == "first_card"
                    || priorResponse == "detached")) else { return nil }
            return ancestry + " continuity oldRootDetached=\(oldRootDetached) priorResponse=\(priorResponse) assistantTurnMatches=\(assistantTurnMatches) pairRootMatches=\(pairRootMatches)"
        }
        guard stage == "display_completed", reason == "user_id_changed",
              Set(packet.keys) == ["version", "stage", "reason", "change"],
              let facts = packet["change"] as? [String: Any] else { return nil }
        let fields: [(String, Set<String>)] = [
            ("point", ["ordinary_read", "id_candidate", "id_digest_check", "body_digest_check"]),
            ("spelling", ["different_uuid", "case_only"]), ("pins", ["same", "changed"]),
            ("body", ["exact", "changed"]), ("display", ["expanded", "collapsed"]),
            ("reply", ["pending", "settled_now", "stable", "changed"]), ("responseIdentity", ["held", "absent"])
        ]
        guard facts.count == fields.count else { return nil }
        var result = message
        for (key, allowed) in fields {
            guard let value = facts[key] as? String, allowed.contains(value) else { return nil }
            result += " \(key)=\(value)"
        }
        return result
    }

    /// Finite failure-only Qwen first-user predicates. This cannot grant
    /// ownership, replace an error category, or relax first-message binding.
    static func qwenFirstUserDiagnostic(_ observed: [String: Any], provider: Provider) -> String? {
        guard provider == .qwen, observed["error"] as? String == "conversation_changed",
              observed["detail"] as? String == "first_user_message",
              let packet = observed["qwenFirstUserDiagnostic"] as? [String: Any],
              Set(packet.keys) == ["version", "reason", "rootVisible", "messageIDValid", "chatIDMatches",
                  "turnClassMatches", "outerClassMatches", "messageIDPresent", "messageIDEmpty", "chatIDPresent", "chatIDEmpty"],
              ComputerToolArgumentContract.exactInt64(packet["version"]) == 1,
              let reason = packet["reason"] as? String else { return nil }
        var flags: [String: Bool] = [:]
        var safe: [String: Any] = ["version": 1, "reason": reason]
        for key in ["rootVisible", "messageIDValid", "chatIDMatches", "turnClassMatches", "outerClassMatches",
                    "messageIDPresent", "messageIDEmpty", "chatIDPresent", "chatIDEmpty"] {
            guard let value = firstUserDiagnosticBool(packet[key]) else { return nil }
            flags[key] = value; safe[key] = value
        }
        guard flags["messageIDEmpty"] != true || flags["messageIDPresent"] == true,
              flags["messageIDValid"] != true || flags["messageIDPresent"] == true && flags["messageIDEmpty"] == false,
              flags["chatIDEmpty"] != true || flags["chatIDPresent"] == true,
              flags["chatIDMatches"] != true || flags["chatIDPresent"] == true && flags["chatIDEmpty"] == false else { return nil }
        let expected: String
        if flags["rootVisible"] == false { expected = "root_hidden" }
        else if flags["messageIDValid"] == false { expected = "message_id_invalid" }
        else if flags["chatIDMatches"] == false { expected = "chat_id_mismatch" }
        else if flags["turnClassMatches"] == false { expected = "turn_class_missing" }
        else if flags["outerClassMatches"] == false { expected = "outer_class_missing" }
        else { return nil }
        guard reason == expected,
              let data = try? JSONSerialization.data(withJSONObject: safe, options: .sortedKeys), data.count <= 512,
              let result = String(data: data, encoding: .utf8) else { return nil }
        return result
    }

    /// Metadata from an already rejected Kimi selection read. This validates
    /// a closed finite schema and cannot authorize selection or recovery.
    static func kimiModelEvidenceDiagnostic(_ observed: [String: Any], provider: Provider) -> String? {
        guard provider == .kimi, observed["error"] as? String == "model_unverified",
              let packet = observed["modelEvidenceDiagnostic"] as? [String: Any],
              Set(packet.keys) == ["version", "reason", "stage", "required", "submitted", "firstBodyBound",
                  "selectionPending", "boundSelectionPresent", "pickerClosed", "triggerSameNode", "boundTriggerConnected", "labelMatches"],
              ComputerToolArgumentContract.exactInt64(packet["version"]) == 1,
              let reason = packet["reason"] as? String, kimiModelEvidenceFailureDetails.contains(reason),
              observed["detail"] as? String == reason,
              let stage = packet["stage"] as? String,
              ["action", "optimistic_first", "canonical_first_hash", "prepare_recheck", "insert_recheck"].contains(stage) else { return nil }
        var safe: [String: Any] = ["version": 1, "reason": reason, "stage": stage]
        var flags: [String: Bool] = [:]
        for key in ["required", "submitted", "firstBodyBound", "selectionPending", "boundSelectionPresent",
                    "pickerClosed", "triggerSameNode", "boundTriggerConnected", "labelMatches"] {
            guard let value = firstUserDiagnosticBool(packet[key]) else { return nil }
            flags[key] = value; safe[key] = value
        }
        guard flags["required"] == true,
              flags["firstBodyBound"] != true || flags["submitted"] == true,
              flags["triggerSameNode"] != true || flags["boundSelectionPresent"] == true && flags["boundTriggerConnected"] == true,
              flags["labelMatches"] != true || flags["boundSelectionPresent"] == true else { return nil }
        if stage == "optimistic_first" {
            guard flags["submitted"] == true, flags["firstBodyBound"] == false else { return nil }
        } else if stage == "canonical_first_hash" {
            guard flags["submitted"] == true else { return nil }
        }
        let expected: String
        if flags["selectionPending"] == true { expected = "model_evidence_selection_pending" }
        else if flags["boundSelectionPresent"] == false { expected = "model_evidence_unbound" }
        else if flags["pickerClosed"] == false { expected = "model_evidence_picker_open" }
        else if flags["triggerSameNode"] == false { expected = "model_evidence_trigger_replaced" }
        else if flags["labelMatches"] == false { expected = "model_evidence_label_changed" }
        else { return nil }
        guard reason == expected,
              let data = try? JSONSerialization.data(withJSONObject: safe, options: .sortedKeys), data.count <= 640,
              let result = String(data: data, encoding: .utf8) else { return nil }
        return result
    }

    private static let kimiModelEvidenceFailureDetails = ["model_evidence_selection_pending", "model_evidence_unbound",
        "model_evidence_picker_open", "model_evidence_trigger_replaced", "model_evidence_label_changed"]

    private static let deepSeekFirstUserFailureDetails = [
        "first_root_hidden", "first_id_invalid", "first_container_children", "first_wrapper_children", "first_container_text", "first_root_text",
        "first_not_submitted", "first_prompt_mismatch", "first_marker_invalid", "first_marker_mismatch", "first_marker_suffix", "first_changed_after_hash",
        "first_pinned_node_changed", "first_pinned_hash_mismatch", "first_expected_hash_mismatch", "first_binding_not_authorized", "first_disappeared",
    ]

    /// Detailed DeepSeek diagnostics retain the original first-user failure category.
    /// Unknown details and errors do not acquire that classification.
    static func isDeepSeekFirstUserFailure(_ observed: [String: Any], provider: Provider) -> Bool {
        guard provider == .deepseek, observed["error"] as? String == "conversation_changed",
              let detail = observed["detail"] as? String else { return false }
        return deepSeekFirstUserFailureDetails.contains(detail)
    }

    /// A rejected mode observation, never current selection authority. The
    /// optional JS proof can be null before a first user is visible; preserve
    /// its finite reason before native validation throws modelUnverified.
    static func deepSeekModeObservationDiagnostic(_ observed: [String: Any], provider: Provider) -> String? {
        guard provider == .deepseek,
              let packet = observed["modeObservationDiagnostic"] as? [String: Any],
              Set(packet.keys) == ["version", "reason", "required", "boundSelectionPresent", "boundMode",
                  "deepThinkSelected", "searchSelected", "deepThinkSameNode", "searchSameNode", "modeMatches",
                  "deepThinkWasConnected", "searchWasConnected", "composerSameNode", "composerWasConnected", "firstBodyBound"],
              ComputerToolArgumentContract.exactInt64(packet["version"]) == 1,
              let reason = packet["reason"] as? String,
              ["mode_unbound", "search_selected", "deepthink_replaced", "search_replaced", "mode_choice_changed"].contains(reason),
              let boundMode = packet["boundMode"] as? String, ["absent", "chat", "deepthink", "other"].contains(boundMode) else { return nil }
        var safe: [String: Any] = ["version": 1, "reason": reason, "boundMode": boundMode]
        var flags: [String: Bool] = [:]
        for key in ["required", "boundSelectionPresent", "deepThinkSelected", "searchSelected", "deepThinkSameNode",
                    "searchSameNode", "modeMatches", "deepThinkWasConnected", "searchWasConnected",
                    "composerSameNode", "composerWasConnected", "firstBodyBound"] {
            guard let value = firstUserDiagnosticBool(packet[key]) else { return nil }
            flags[key] = value; safe[key] = value
        }
        let required = flags["required"] == true, bound = flags["boundSelectionPresent"] == true
        guard bound == (boundMode != "absent") else { return nil }
        if required {
            guard observed["error"] as? String == "mode_unverified", observed["detail"] as? String == reason else { return nil }
        } else {
            guard observed["error"] == nil, observed["modeEvidence"] is NSNull else { return nil }
        }
        switch reason {
        case "mode_unbound": guard !bound else { return nil }
        case "search_selected": guard bound, flags["searchSelected"] == true else { return nil }
        case "deepthink_replaced": guard bound, flags["searchSelected"] == false, flags["deepThinkSameNode"] == false else { return nil }
        case "search_replaced": guard bound, flags["searchSelected"] == false, flags["deepThinkSameNode"] == true,
            flags["searchSameNode"] == false else { return nil }
        case "mode_choice_changed": guard bound, flags["searchSelected"] == false, flags["deepThinkSameNode"] == true,
            flags["searchSameNode"] == true, flags["modeMatches"] == false else { return nil }
        default: return nil
        }
        guard let bytes = try? JSONSerialization.data(withJSONObject: safe, options: .sortedKeys), bytes.count <= 768,
              let value = String(data: bytes, encoding: .utf8) else { return nil }
        return value
    }

    private func logDeepSeekModeObservation(_ observed: [String: Any], session: Session, action: String) {
        guard session.provider == .deepseek, session.state == "running", session.submitted,
              session.sequence == 1, session.modelSelectionVerified, !session.loggedDeepSeekModeObservation,
              let diagnostic = Self.deepSeekModeObservationDiagnostic(observed, provider: session.provider) else { return }
        session.loggedDeepSeekModeObservation = true
        let safeAction = ["inspect", "verifyModel", "stop"].contains(action) ? action : "other"
        Self.inspectionLog.error("modeObservationDiagnostic version=1 provider=deepseek action=\(safeAction, privacy: .public) sequence=1 structure=\(diagnostic, privacy: .public)")
        #if DEBUG
        deepSeekModeDiagnosticObserverForTesting?(diagnostic)
        #endif
    }

    /// Failure-time layout only; never an ownership proof. Reconstruct fixed
    /// records from exact keys/types, at most four children and capped counts.
    static func deepSeekFirstContainerDiagnosticRecords(_ observed: [String: Any], provider: Provider) -> [String]? {
        guard provider == .deepseek, observed["error"] as? String == "conversation_changed",
              observed["detail"] as? String == "first_container_children",
              let packet = observed["firstContainerDiagnostic"] as? [String: Any],
              Set(packet.keys) == ["version", "containerChildren", "wrapperChildren", "bodyChildren",
                  "rootEqualsBody", "containerEqualsBody", "rootEmpty", "containerEmpty", "bodyEmpty", "childrenOmitted", "children"],
              ComputerToolArgumentContract.exactInt64(packet["version"]) == 1,
              let count = ComputerToolArgumentContract.exactInt64(packet["containerChildren"]), (2...16).contains(count),
              let wrapperCount = ComputerToolArgumentContract.exactInt64(packet["wrapperChildren"]), (0...16).contains(wrapperCount),
              ComputerToolArgumentContract.exactInt64(packet["bodyChildren"]) == 0,
              let omitted = firstUserDiagnosticBool(packet["childrenOmitted"]), omitted == (count > 4),
              let children = packet["children"] as? [[String: Any]], children.count == min(4, Int(count)) else { return nil }
        var summary: [String: Any] = ["version": 1, "containerChildren": count, "wrapperChildren": wrapperCount,
            "bodyChildren": 0, "childrenOmitted": omitted]
        for key in ["rootEqualsBody", "containerEqualsBody", "rootEmpty", "containerEmpty", "bodyEmpty"] {
            guard let flag = firstUserDiagnosticBool(packet[key]) else { return nil }
            summary[key] = flag
        }
        var records: [[String: Any]] = [summary]
        for (index, child) in children.enumerated() {
            guard Set(child.keys) == ["tag", "children", "empty", "containsBody"],
                  let tag = child["tag"] as? String, ["DIV", "SPAN", "BUTTON", "SVG", "P", "BR", "INPUT", "TEXTAREA", "other"].contains(tag),
                  let childCount = ComputerToolArgumentContract.exactInt64(child["children"]), (0...16).contains(childCount),
                  let empty = firstUserDiagnosticBool(child["empty"]),
                  let containsBody = firstUserDiagnosticBool(child["containsBody"]) else { return nil }
            records.append(["index": index, "tag": tag, "children": childCount, "empty": empty, "containsBody": containsBody])
        }
        var encoded: [String] = []
        for record in records {
            guard let data = try? JSONSerialization.data(withJSONObject: record, options: .sortedKeys), data.count <= 512,
                  let string = String(data: data, encoding: .utf8) else { return nil }
            encoded.append(string)
        }
        return encoded
    }

    /// Translate only fixed adapter detail names. The new response reasons are
    /// Qwen-only diagnostics; every existing rejection and fallback is retained.
    static func savedAdapterOwnershipReason(error: String, detail: String?, provider: Provider,
                                            isFirstUserFailure: Bool) -> OwnershipReason {
        if isFirstUserFailure { return .javaScriptFirstUser }
        let allowedDetails: [String: OwnershipReason] = [
            "owner_token": .javaScriptOwner, "user_count": .javaScriptUserCount,
            "conversation_identity": .javaScriptConversationIdentity, "document_url": .javaScriptURL,
            "conversation_route": .javaScriptConversationRoute, "first_user_message": .javaScriptFirstUser,
            "submission_message": .javaScriptSubmission,
        ]
        if let detail, let reason = allowedDetails[detail] { return reason }
        if provider == .qwen, error == "conversation_changed" {
            switch detail {
            case "response_identity": return .qwenResponseIdentity
            case "response_choice_scope": return .qwenResponseChoiceScope
            case "response_choice_selected": return .qwenResponseChoiceSelected
            case "response_choice_deadline": return .qwenResponseChoiceDeadline
            default: break
            }
        }
        return error == "document_changed" ? .javaScriptDocument : .javaScriptConversation
    }

    /// Fixed native identifiers only. Page prose, URLs, exception messages and
    /// arbitrary detail fields never enter the diagnostic, even on failure.
    static func savedAdapterFailureDiagnostic(_ observed: [String: Any], provider: Provider, action: String) -> String? {
        guard [Provider.kimi, .qwen, .deepseek].contains(provider), let error = observed["error"] as? String else { return nil }
        let actions = ["inspect", "prepare", "insert", "sendReady", "submit", "stop", "deleteConversation",
            "selectConversationDeletion", "confirmConversationDeletion", "observeDeletedConversation"]
            + (provider == .deepseek ? ["discoverModes", "selectMode", "verifyMode"] : ["discoverModels", "selectModel", "verifyModel"])
        let errors = ["document_changed", "conversation_changed", "model_unverified", "model_mismatch", "model_unavailable",
            "composer_unavailable", "composer_not_empty", "prompt_not_inserted", "send_unavailable", "unsupported_response_format",
            "not_fresh", "response_too_large", "unknown_action"]
            + (provider == .deepseek ? ["mode_unverified", "mode_mismatch"] : [])
            + (provider == .kimi && action == "inspect" ? ["sign_in_required"] : [])
        let commonDetails = ["composer", "composer_scope", "send_control", "structure_limit", "owner_token", "document_url",
            "ambiguous_structure", "conversation_url", "first_user_container", "first_user_message", "user_count",
            "response_scope", "authored_source", "terminal_operation", "deleting_session", "delete_operation", "delete_ownership",
            "delete_phase", "delete_not_ready", "delete_route", "delete_header", "delete_trigger", "delete_menu", "delete_control",
            "delete_confirmation", "delete_dialog", "delete_title", "delete_body"]
        let providerDetails: [String]
        switch provider {
        case .kimi:
            providerDetails = ["model_trigger", "model_label", "unexpected_exception", "picker_binding", "picker_label", "picker_menu_binding",
                "picker_menu_replaced", "model_row_shape", "model_choices_duplicate", "model_checked_count", "picker_not_closed",
                "picker_menu_ambiguous", "picker_menu_labelledby", "picker_menu_scope", "picker_menu_expansion",
                "option_close_binding", "option_close_selection",
                "initial_model_remount_unbound", "initial_model_remount_changed",
                "initial_model_remount_first_changed", "initial_model_remount_fingerprint",
                "authored_source_markdown_count", "authored_source_markdown_visibility", "authored_source_markdown_scope",
                "authored_source_json_count", "authored_source_pre_shape", "authored_source_highlighter_shape",
                "authored_source_segment_scope", "authored_source_code_visibility", "authored_source_outside_content",
                "editor_hit_disabled", "editor_hit_invalid_geometry", "editor_hit_outside_viewport", "editor_hit_ancestor_limit",
                "editor_hit_ancestor_changed", "editor_hit_outside_clip", "editor_hit_occluded",
                "more_binding", "more_row_shape", "more_checked_count", "more_selected_label",
                "more_aria_links_changed", "more_boundary_spent", "more_center_changed",
                "more_center_invalid", "more_center_occluded", "more_point_outside", "more_claim_changed",
                "more_event_coordinates", "more_event_point_outside", "more_event_point_occluded",
                "more_claim_missing", "more_close_policy", "more_current_label_changed",
                "more_initial_expansion", "more_label_changed", "more_label_count",
                "more_label_value", "more_main_menu_changed", "more_main_trigger_changed",
                "more_related_changed", "more_related_disconnected", "more_selection_state",
                "more_submenu_changed", "more_submenu_count", "more_submenu_expansion",
                "more_submenu_labelledby", "more_top_checked", "more_trigger_changed",
                "more_trigger_count", "more_trigger_disabled", "more_trigger_links"] + kimiFirstUserFailureDetails + kimiModelEvidenceFailureDetails
                + ["picker_open", "picker_close", "model_option", "more_open", "more_close"].flatMap { stage in
                    ["disabled", "invalid_geometry", "outside_viewport", "occluded"].map { stage + "_" + $0 }
                }
        case .qwen:
            providerDetails = ["model_trigger", "model_label", "model_menu", "stop_control", "stop_conversation",
                "response_actions", "response_container", "response_container_empty", "response_container_multiple",
                "response_identity", "response_choice_scope", "response_choice_selected", "response_choice_deadline",
                "response_container_hidden", "delete_cancel", "delete_confirm",
                "initial_picker_not_closed", "initial_model_label", "initial_menu_present", "picker_expanded_invalid",
                "picker_menu_shape", "picker_menu_collapsed", "picker_menu_missing", "picker_menu_binding", "picker_menu_replaced",
                "model_choice_invalid", "model_option_disabled", "model_selected_invalid", "model_selected_contradiction",
                "model_choices_empty", "model_choices_duplicate", "model_checked_count", "picker_selected_label",
                "selection_binding", "selection_target", "picker_not_closed", "model_target_missing"]
                + ["picker_open", "picker_verify", "model_option", "picker_close"].flatMap { stage in
                    ["disabled", "invalid_geometry", "outside_viewport", "occluded"].map { stage + "_" + $0 }
                }
        case .deepseek:
            providerDetails = ["mode_toggle", "deepthink_control", "deepthink_control_label", "search_control", "search_control_label",
                "mode_named_input", "mode_unbound", "search_selected", "deepthink_replaced", "search_replaced", "mode_choice_changed",
                "composer_handoff_ineligible", "composer_handoff_binding", "composer_handoff_changed",
                "delete_anchor", "delete_buttons",
                "delete_menu_open_unacknowledged", "delete_menu_selection_spent", "delete_confirm_menu_unacknowledged",
                "delete_confirm_selection_unacknowledged", "delete_confirm_menu_unbound", "delete_confirm_menu_still_visible"] + deepSeekFirstUserFailureDetails
        default: return nil
        }
        let details = commonDetails + providerDetails, detail = observed["detail"] as? String
        let firstBinding = qwenFirstUserBindingDiagnostic(observed, provider: provider, inspectCover: action == "inspect").map { " " + $0 } ?? ""
        return "action=\(actions.contains(action) ? action : "other") error=\(errors.contains(error) ? error : "other") detail=\(detail.map { details.contains($0) ? $0 : "other" } ?? "absent")" + firstBinding + qwenSelectionBindingDiagnostic(observed, provider: provider) + qwenResponseChoiceDiagnostic(observed, provider: provider)
    }

    private static func qwenResponseChoiceDiagnostic(_ observed: [String: Any], provider: Provider) -> String {
        guard provider == .qwen, observed["error"] as? String == "conversation_changed",
              observed["detail"] as? String == "response_choice_scope",
              let stage = observed["qwenResponseChoiceStage"] as? String, stage.utf8.count <= 64 else { return "" }
        let stages = [
            "admission_action", "admission_choice_grant", "admission_cleanup",
            "admission_code_payload", "admission_counts_array", "admission_counts_limit",
            "admission_counts_one", "admission_counts_values", "admission_deletion",
            "admission_display_witness", "admission_first_bind_grant", "admission_identity_grant",
            "admission_inserted", "admission_marker_match", "admission_marker_uuid",
            "admission_model", "admission_model_choice", "admission_prepared",
            "admission_prior_fingerprint", "admission_prompt_marker", "admission_response_identity",
            "admission_selection", "admission_send", "admission_submission_match",
            "admission_submitted_digest", "display_ack", "full_body",
            "grant_scope", "hash_scope", "initial_pair",
            "pair_ack_state", "pair_after_hash", "pair_scope",
            "reveal_scope", "selected_ack", "selected_scope",
        ]
        return stages.contains(stage) ? " responseChoiceStage=\(stage)" : ""
    }

    private static func qwenSelectionBindingDiagnostic(_ observed: [String: Any], provider: Provider) -> String {
        guard provider == .qwen, observed["error"] as? String == "model_unverified",
              observed["detail"] as? String == "selection_binding",
              let value = observed["qwenSelectionBinding"] as? String, value.utf8.count <= 64 else { return "" }
        let parts = value.split(separator: "/", omittingEmptySubsequences: false)
        guard parts.count == 2 else { return "" }
        let stage = String(parts[0]), reason = String(parts[1])
        let reasons: [String]
        switch stage {
        case "closing":
            reasons = ["trigger_replaced", "trigger_detached", "previous_menu_missing", "previous_checked_missing", "choice_invalid",
                       "label_changed", "checked_node_changed", "checked_choice_changed", "row_count_changed", "row_choices_changed"]
        case "selecting":
            reasons = ["trigger_replaced", "trigger_detached", "previous_menu_missing", "option_missing", "previous_option_missing",
                       "target_invalid", "previous_choice_invalid", "label_changed", "target_node_changed", "checked_node_changed",
                       "row_count_changed", "row_choices_changed"]
        case "bound", "display_before_click", "display_preclick", "display_after_click", "id_before_hash", "id_after_hash", "body_after_hash":
            reasons = ["selection_pending", "choice_unbound", "picker_open", "trigger_replaced", "trigger_detached", "label_changed"]
        default: return ""
        }
        return reasons.contains(reason) ? " selectionStage=\(stage) selectionReason=\(reason)" : ""
    }

    // Preserve the existing Kimi diagnostic entry point for its focused tests.
    static func kimiAdapterFailureDiagnostic(_ observed: [String: Any], action: String) -> String? {
        savedAdapterFailureDiagnostic(observed, provider: .kimi, action: action)
    }

    private func observesLifecycle(_ observed: [String: Any], session: Session) -> Bool {
        switch session.provider.lifecycle {
        case .temporary:
            return observed["temporary"] as? Bool == true
        case .savedConversationDelete:
            guard observed["sessionLifecycle"] as? String == "saved_conversation_delete",
                  let temporary = observed["temporary"] as? NSNumber,
                  CFGetTypeID(temporary) == CFBooleanGetTypeID() else { return false }
            return !temporary.boolValue
        case .visibleTranscriptClear:
            guard observed["sessionLifecycle"] as? String == "explicit_clear",
                  let temporary = observed["temporary"] as? NSNumber,
                  CFGetTypeID(temporary) == CFBooleanGetTypeID() else { return false }
            return !temporary.boolValue
        }
    }

    private func requireLifecycle(_ observed: [String: Any], session: Session) throws {
        guard session.lifecycleVerified, observesLifecycle(observed, session: session) else {
            switch session.provider.lifecycle {
            case .temporary: throw Failure.temporaryUnverified
            case .visibleTranscriptClear: throw Failure.explicitClearUnverified
            case .savedConversationDelete: throw Failure.savedDeleteUnverified
            }
        }
    }

    private enum GrokRenderingWaitContext: Equatable { case submitRecheck, acknowledgedRead }

    /// A rendered transcript is still required before any body or reply can
    /// bind. This predicate permits only a negative read after the sole Send.
    private func canObservePendingGrokTranscript(_ session: Session, context: GrokRenderingWaitContext) -> Bool {
        guard !Task.isCancelled, session.provider == .grok, !session.isDiscovery, !session.isRecoveryProbe,
              session.state == "running", session.terminalFailure == nil, session.submitted,
              session.sequence == 1, session.acknowledgedSendSequence == (context == .submitRecheck ? 0 : 1),
              session.pendingSubmission, session.confirmedUsers == 0, session.firstUserFingerprint == nil,
              session.baseline == 0, session.observedResponseCount == 0, session.response.isEmpty,
              !session.completionCandidate, session.responseCodeStructure == nil,
              session.conversation == nil, session.conversationIdentity == nil,
              session.temporary, session.lifecycleVerified, session.modelSelectionVerified,
              session.modelChoice != nil, session.selectionEvidence != nil,
              let submission = session.grokPrivateSubmission, submission.claimed,
              submission.ownerToken == session.token, session.documentGeneration == submission.generation,
              sessions[session.token] === session, browser.webView(for: session.tabID) === session.view,
              browser.documentGeneration(for: session.tabID) == submission.generation,
              session.view.url?.absoluteString == GrokPrivateModeEvidence.root,
              !session.grokPrivateRouteChanged.withLock({ $0 }) else { return false }
        return true
    }

    static func isGrokTranscriptRenderingPendingObservation(_ observed: [String: Any]) -> Bool {
        Set(observed.keys) == ["grokTranscriptRenderingPending"]
            && firstUserDiagnosticBool(observed["grokTranscriptRenderingPending"]) == true
    }

    /// The adapter's post-Send provenance is insufficient on its own. Match it
    /// against the native one-shot claim from the immediately preceding ready
    /// observation, then bind the full outbound body in the ordinary ownership gate.
    private func validateGrokPrivateEvidence(_ observed: [String: Any], session: Session,
                                             generation: UUID, action: String) throws {
        guard session.provider == .grok else { return }
        guard !session.grokPrivateRouteChanged.withLock({ $0 }),
              session.view.url?.absoluteString == GrokPrivateModeEvidence.root,
              observed["url"] as? String == GrokPrivateModeEvidence.root else { throw Failure.ownershipFailure(.routeAfter) }
        guard observed["temporary"] as? Bool == true else {
            guard !session.temporary, !session.submitted, observed["grokPrivateEvidence"] == nil else {
                throw Failure.temporaryUnverified
            }
            return
        }
        guard let evidence = GrokPrivateModeEvidence.parse(observed["grokPrivateEvidence"],
            ownerToken: session.token, generation: generation) else { throw Failure.temporaryUnverified }
        if session.submitted {
            guard let submission = session.grokPrivateSubmission, submission.claimed,
                  submission.generation == generation, submission.ownerToken == session.token,
                  session.sequence == 1 else { throw Failure.temporaryUnverified }
            if action == "submit" {
                // This callback acknowledges the dispatch using its pre-click
                // observation. It cannot authorize a response or cleanup.
                guard evidence.source == .current, count(observed, "userCount") == 0,
                      count(observed, "responseCount") == 0 else { throw Failure.temporaryUnverified }
            } else if !submission.accepts(evidence, sequence: session.sequence) { throw Failure.temporaryUnverified }
        } else if evidence.source != .current { throw Failure.temporaryUnverified }
        if session.grokPrivateRouteObservation == nil {
            let changed = session.grokPrivateRouteChanged
            session.grokPrivateRouteObservation = session.view.observe(\.url, options: [.initial, .new]) { _, change in
                let url = change.newValue ?? nil
                if url?.absoluteString != GrokPrivateModeEvidence.root { changed.withLock { $0 = true } }
            }
        }
        guard !session.grokPrivateRouteChanged.withLock({ $0 }) else { throw Failure.ownershipFailure(.routeAfter) }
    }

    private func waitForSendReady(_ session: Session, prompt: String) async throws {
        let deadline = ContinuousClock.now + .seconds(3)
        // Diagnostic only, local to this one bounded readiness wait. A previous
        // false observation cannot authorize Send or replace a later error.
        var lastGroqDiagnostic: String?
        var lastClaudeObservation: (generation: UUID, reason: ClaudeSendFailureReason, diagnostic: String?)?
        @MainActor func timeoutFailure() -> Failure {
            let observation = lastClaudeObservation?.generation == session.documentGeneration ? lastClaudeObservation : nil
            logClaudeSendFailure(session, stage: .readinessTimeout, reason: observation?.reason, diagnostic: observation?.diagnostic)
            return sendReadinessFailure(session, diagnostic: lastGroqDiagnostic)
        }
        while ContinuousClock.now < deadline {
            try Task.checkCancellation()
            let remaining = deadline - .now
            guard remaining > .zero else { break }
            let revision = try browser.modelChangeRevision(for: session.tabID)
            let observed: [String: Any]
            do {
                observed = try await page(session, action: "sendReady", prompt: prompt, maximumWait: remaining)
            } catch {
                if ContinuousClock.now >= deadline, (error as? Failure) == .pageUnavailable {
                    throw timeoutFailure()
                }
                throw error
            }
            if let ready = observed["sendReady"] as? NSNumber, CFGetTypeID(ready) == CFBooleanGetTypeID(), !ready.boolValue {
                if session.provider == .groq {
                    lastGroqDiagnostic = Self.groqSendFailureDiagnostic(action: "sendReady", stage: "last_observation",
                        detail: observed["sendReadinessFailure"])
                } else if session.provider == .claude, let generation = session.documentGeneration,
                          observesLifecycle(observed, session: session) {
                    lastClaudeObservation = (generation, ClaudeSendFailureReason.adapterReason(observed["claudeSendReadiness"]),
                        Self.claudeSendDiagnostic(observed["claudeSendDiagnostic"]))
                }
            }
            guard ContinuousClock.now < deadline else { break }
            try requireLifecycle(observed, session: session)
            if observed["sendReady"] as? Bool == true {
                if session.provider == .grok {
                    guard !session.submitted, session.sequence == 0,
                          count(observed, "userCount") == 0, count(observed, "responseCount") == 0,
                          let generation = session.documentGeneration,
                          browser.documentGeneration(for: session.tabID) == generation,
                          session.view.url?.absoluteString == GrokPrivateModeEvidence.root,
                          !session.grokPrivateRouteChanged.withLock({ $0 }),
                          let evidence = GrokPrivateModeEvidence.parse(observed["grokPrivateEvidence"],
                            ownerToken: session.token, generation: generation),
                          let submission = GrokPrivateSubmission(ready: evidence,
                            outboundFingerprint: Self.outboundFingerprint(prompt)) else { throw Failure.temporaryUnverified }
                    session.grokPrivateSubmission = submission
                }
                return
            }
            _ = try await browser.waitForModelChange(tabID: session.tabID, after: revision, until: deadline)
        }
        throw timeoutFailure()
    }

    private enum ClaudeSendFailureStage: String {
        case readinessTimeout = "readiness_timeout"
        case submitGuard = "submit_guard"
    }

    private enum ClaudeSendFailureReason: String {
        case noVisibleExactSend = "no_visible_exact_send"
        case disabledOrHidden = "disabled_or_hidden"
        case notUnobstructed = "not_unobstructed"
        case unknown

        static func adapterReason(_ detail: Any?) -> Self {
            (detail as? String).flatMap(Self.init(rawValue:)) ?? .unknown
        }
    }

    /// Project fixed structure from the failed adapter read. No content, DOM
    /// identifiers or site-controlled strings can enter the diagnostic log.
    private static func claudeSendDiagnostic(_ raw: Any?) -> String? {
        let flags = ["selectedVisible", "sendHasLayout", "sendCSSHidden", "sendAriaHidden", "sendInert", "sendNativeDisabled",
            "sendAriaDisabled", "firstChildParagraph", "nativeDisabledCleared", "ariaDisabledCleared"]
        let counts: [String: ClosedRange<Int64>] = ["candidateCount": 0...4, "editorChildElements": 0...16,
            "draftUTF8Bytes": 1...540_000, "draftLines": 1...4_096]
        guard let packet = raw as? [String: Any],
              Set(packet.keys) == Set(flags + Array(counts.keys) + ["version", "editorKind", "mutationTracking"]),
              ComputerToolArgumentContract.exactInt64(packet["version"]) == 1,
              let editorKind = packet["editorKind"] as? String, ["textarea", "prosemirror", "contenteditable"].contains(editorKind),
              let tracking = packet["mutationTracking"] as? String,
              ["unavailable", "different_target", "overflow", "same_target"].contains(tracking) else { return nil }
        var projected: [String: Any] = ["version": 1, "editorKind": editorKind, "mutationTracking": tracking]
        for key in flags {
            guard let value = firstUserDiagnosticBool(packet[key]) else { return nil }
            projected[key] = value
        }
        for (key, range) in counts {
            guard let value = ComputerToolArgumentContract.exactInt64(packet[key]), range.contains(value) else { return nil }
            projected[key] = value
        }
        guard let encoded = try? JSONSerialization.data(withJSONObject: projected, options: .sortedKeys), encoded.count <= 768 else { return nil }
        return String(data: encoded, encoding: .utf8)
    }

    /// Record only finite negative evidence from the current owned document.
    private func logClaudeSendFailure(_ session: Session, stage: ClaudeSendFailureStage,
                                      reason: ClaudeSendFailureReason?, diagnostic: String?) {
        guard session.provider == .claude, sessions[session.token] === session,
              !Task.isCancelled, session.terminalFailure == nil, let generation = session.documentGeneration,
              browser.webView(for: session.tabID) === session.view,
              browser.documentGeneration(for: session.tabID) == generation else { return }
        let claimed = session.submitted && session.sequence > session.acknowledgedSendSequence
        let record = "claudeSendFailure version=1 provider=claude session=\(session.token.lowercased())"
            + " generation=\(generation.uuidString.lowercased()) nativeSequence=\(session.sequence)"
            + " stage=\(stage.rawValue) reason=\(reason?.rawValue ?? "not_observed") claimed=\(claimed)"
        Self.inspectionLog.notice("\(record, privacy: .public)")
        if let diagnostic {
            Self.inspectionLog.notice("claudeSendReadinessDiagnostic session=\(session.token.lowercased(), privacy: .public) generation=\(generation.uuidString.lowercased(), privacy: .public) stage=\(stage.rawValue, privacy: .public) structure=\(diagnostic, privacy: .public)")
        }
        #if DEBUG
        claudeSendFailureObserverForTesting?(record)
        #endif
    }

    /// A successful input dispatch can precede Lexical's DOM commit. This
    /// receipt authorizes only the existing bounded, read-only readiness wait;
    /// it is not prompt verification, a Send receipt or conversation ownership.
    private func canAwaitKimiInsertion(_ observed: [String: Any], session: Session) -> Bool {
        func flag(_ key: String, _ expected: Bool) -> Bool {
            guard let value = observed[key] as? NSNumber, CFGetTypeID(value) == CFBooleanGetTypeID() else { return false }
            return value.boolValue == expected
        }
        guard session.provider == .kimi, session.requiresSavedDelete, session.savedDeleteReady, !session.temporary,
              sessions[session.token] === session, session.terminalFailure == nil, !Task.isCancelled,
              session.state == "ready", session.sequence == 0, !session.submitted, !session.pendingSubmission,
              session.acknowledgedSendSequence == 0, session.firstUserFingerprint == nil, session.conversation == nil,
              session.modelSelectionVerified, session.modelChoice != nil,
              let generation = session.documentGeneration, let binding = session.savedDeleteSubmission,
              binding.generation == generation, browser.webView(for: session.tabID) === session.view,
              browser.documentGeneration(for: session.tabID) == generation,
              session.view.url == session.provider.startURL, observed["url"] as? String == session.provider.startURL.absoluteString,
              ComputerToolArgumentContract.exactInt64(observed["userCount"]) == 0,
              ComputerToolArgumentContract.exactInt64(observed["responseCount"]) == 0,
              flag("inserted", false), flag("insertionDispatched", true), flag("insertionPending", true), flag("pending", true),
              SavedConversationSubmissionAcknowledgement.matches(observed["insertionAcknowledgement"], owner: session.token,
                  generation: generation, fingerprint: binding.outboundFingerprint) else { return false }
        return true
    }

    private func sendReadinessFailure(_ session: Session, diagnostic: String?) -> Failure {
        guard session.provider == .groq, let diagnostic else { return .editorFailure("send_unavailable") }
        if !session.loggedGroqSendFailure {
            session.loggedGroqSendFailure = true
            Self.inspectionLog.notice("sendFailure provider=groq \(diagnostic, privacy: .public)")
        }
        return .editorFailure(diagnostic)
    }

    private func logKimiDiscoveryProgress(_ diagnostic: KimiDiscoveryProgressDiagnostic?, session: Session) {
        guard session.provider == .kimi, session.isDiscovery, !session.submitted,
              let diagnostic, let fields = session.kimiDiscoveryProgress.observe(diagnostic) else { return }
        let record = "event=observation " + fields
        Self.inspectionLog.notice("kimiDiscoveryProgress version=1 provider=kimi sessionID=\(session.token.lowercased(), privacy: .public) \(record, privacy: .public)")
        #if DEBUG
        kimiDiscoveryProgressObserverForTesting?(record)
        #endif
    }

    private func logKimiDiscoveryTerminal(_ session: Session, error: Error) {
        guard session.provider == .kimi, session.isDiscovery,
              let fields = session.kimiDiscoveryProgress.finish() else { return }
        let reason = error is CancellationError ? "cancelled" : (error as? Failure) == .preparationDeadline ? "preparation_timeout" : "failed"
        // Historical last validated callback, emitted before cleanup can close
        // its document. No fresh page read, poll, action or authority is added.
        let record = "event=terminal reason=" + reason + " lastObservation " + fields
        Self.inspectionLog.error("kimiDiscoveryProgress version=1 provider=kimi sessionID=\(session.token.lowercased(), privacy: .public) \(record, privacy: .public)")
        #if DEBUG
        kimiDiscoveryProgressObserverForTesting?(record)
        #endif
    }

    private func preparationFailure(_ session: Session) -> Failure {
        let diagnostic = browser.modelDiagnosticSnapshot(tabID: session.tabID)
        let navigation = browser.modelNavigationDiagnostic(tabID: session.tabID, view: session.view)?.logDescription
            ?? EmbeddedBrowserSession.ModelNavigationDiagnostic.unknownLogDescription
        let recovery = session.geminiRecoveryPreparation?.logDescription(temporaryRequested: session.temporaryRequested) ?? ""
        Self.inspectionLog.error("preparationTimeout provider=\(session.provider.rawValue, privacy: .public)\(recovery, privacy: .public) \(navigation, privacy: .public) \(diagnostic, privacy: .public)")
        return .preparationDeadline
    }

    /// At most three synchronous native snapshots per submitted round. These
    /// content-free lifecycle facts cannot wake, inspect or authorize a page.
    private func logModelNativeLifecycle(_ session: Session, phase: Session.NativeLifecyclePhase) {
        guard session.provider == .chatgpt, !session.isDiscovery, session.submitted,
              sessions[session.token] === session, (1...Self.maximumTurnSubmissions).contains(session.sequence),
              session.acknowledgedSendSequence == session.sequence,
              browser.webView(for: session.tabID) === session.view,
              session.loggedNativeLifecyclePhases.insert(phase).inserted else { return }
        let diagnostic = browser.modelDiagnosticSnapshot(tabID: session.tabID)
        Self.inspectionLog.notice("modelNativeLifecycle version=1 provider=chatgpt sessionID=\(session.token.lowercased(), privacy: .public) tabID=\(session.tabID.uuidString.lowercased(), privacy: .public) sequence=\(session.sequence) phase=\(phase.rawValue, privacy: .public) \(diagnostic, privacy: .public)")
    }

    /// An abort-only observation, separate from inference and cleanup proofs.
    /// A queued WebContent operation cannot extend this one-second budget or
    /// publish after the exact owned view/document/session has changed.
    private func logFailedPageDiagnostic(_ session: Session) async {
        guard session.provider == .chatgpt, session.state == "running", session.submitted,
              !session.failedPageDiagnosticAttempted, !Task.isCancelled else { return }
        session.failedPageDiagnosticAttempted = true
        let sequence = session.sequence
        let outboundUTF16Count = session.outboundUTF16Count ?? -1
        let outboundUTF8Count = session.outboundUTF8Count ?? -1
        let ownedGeneration = session.documentGeneration ?? session.initialDocumentGeneration
        let url = session.view.url
        func current() -> Bool {
            sessions[session.token] === session && session.sequence == sequence && session.state == "running"
                && browser.webView(for: session.tabID) === session.view
                && browser.documentGeneration(for: session.tabID) == ownedGeneration
                && session.view.url == url && url.map { session.provider.accepts($0.absoluteString) } == true
        }
        func unavailable(_ category: String) {
            Self.inspectionLog.error("failedPageDiagnostic provider=chatgpt sequence=\(sequence) result=\(category, privacy: .public) outboundUTF16Count=\(outboundUTF16Count) outboundUTF8Count=\(outboundUTF8Count)")
            #if DEBUG
            failedPageDiagnosticObserverForTesting?(category)
            #endif
        }
        guard current(), let url, let script = script(for: .chatgpt) else { unavailable("stale"); return }
        let deadline = ContinuousClock.now + .seconds(1)
        let result = EmbeddedScriptResult()
        do {
            let bytes = try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Data, Error>) in
                    result.install(continuation)
                    let timer = Task {
                        do {
                            try await Task.sleep(until: deadline, clock: .continuous)
                            result.complete(.failure(Failure.pageUnavailable))
                        } catch { }
                    }
                    result.setTimeout(timer)
                    guard result.isPending else { return }
                    // No model/menu reads, first-message expansion or owner
                    // binding. The fixed adapter returns before any async work.
                    var input: [String: Any] = ["provider": "chatgpt", "action": "failedPageDiagnostic",
                        "expectedURL": url.absoluteString, "ownerToken": session.token, "bindOwner": false]
                    if session.modelChoice?.key == "chat/latest/instant", session.sequence == 1,
                       observationDiagnosticSource != nil, let binding = session.benchmarkObservationBinding {
                        input["matchedObservationDiagnostic"] = ["schemaVersion": 1, "nonce": binding.nonce.uuidString.lowercased(),
                            "expectedSHA256": binding.rawOutboundSHA, "expectedCanonicalSHA256": binding.canonicalOutboundSHA,
                            "expectedUTF8Bytes": binding.utf8Bytes]
                    }
                    session.providerAdapterEverDispatched = true
                    session.view.callAsyncJavaScript(script, arguments: ["input": input], in: nil, in: world) { reply in
                        switch reply {
                        case .success(let value):
                            do { result.complete(.success(try JSONSerialization.data(withJSONObject: value))) }
                            catch { result.complete(.failure(Failure.pageUnavailable)) }
                        case .failure:
                            result.complete(.failure(Failure.pageUnavailable))
                        }
                    }
                }
            } onCancel: { result.complete(.failure(CancellationError())) }
            #if DEBUG
            await beforePageResultValidationForTesting?("failedPageDiagnostic")
            #endif
            guard !Task.isCancelled, ContinuousClock.now < deadline else { unavailable("timed_out"); return }
            guard current() else { unavailable("stale"); return }
            guard bytes.count <= 8_192,
                  var observed = try JSONSerialization.jsonObject(with: bytes) as? [String: Any] else { unavailable("unavailable"); return }
            let observationDiagnostic = ChatGPTObservationDiagnostic.remove(from: &observed, binding: session.benchmarkObservationBinding)
            logObservationDiagnostic(observationDiagnostic, session: session)
            guard observed["error"] == nil,
                  let raw = observed["failureDiagnostic"] as? [String: Any],
                  let safe = Self.sanitizedFailedPageDiagnostic(raw) else { unavailable("unavailable"); return }
            logResourceTimingDiagnostic(observed["resourceTimingDiagnostic"], session: session, phase: "failure")
            #if DEBUG
            failedPageDiagnosticObserverForTesting?(safe)
            #endif
            // Use bounded chunks to avoid Unified Logging truncating a finite
            // structure; no page strings or identifiers enter this projection.
            let data = Data(safe.utf8), identifier = UUID().uuidString
            let chunks = stride(from: 0, to: data.count, by: 512).map { offset in
                data.subdata(in: offset..<min(offset + 512, data.count)).base64EncodedString()
            }
            for (index, chunk) in chunks.enumerated() {
                Self.inspectionLog.error("failedPageDiagnostic provider=chatgpt sequence=\(sequence) id=\(identifier, privacy: .public) part=\(index + 1)/\(chunks.count) base64=\(chunk, privacy: .public)")
            }
        } catch {
            unavailable(ContinuousClock.now >= deadline ? "timed_out" : "unavailable")
        }
    }

    /// Relationship observations only. No strings, identity or response authority.
    static func sanitizedResponseNoticeDiagnostic(_ raw: Any?) -> String? {
        guard let value = raw as? [String: Any],
              Set(value.keys) == ["kind", "retryCount", "observationsTruncated", "observations"],
              value["kind"] as? String == "chatgpt_response_notice_v1" else { return nil }
        func integer(_ raw: Any?, maximum: Int) -> Int? {
            guard let number = raw as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID(),
                  number.doubleValue.isFinite, number.doubleValue.rounded(.towardZero) == number.doubleValue,
                  (0...Double(maximum)).contains(number.doubleValue) else { return nil }
            return number.intValue
        }
        guard let count = integer(value["retryCount"], maximum: 10_000),
              let truncated = firstUserDiagnosticBool(value["observationsTruncated"]), truncated == (count > 2),
              let observations = value["observations"] as? [[String: Any]], observations.count == min(count, 2) else { return nil }
        let keys: Set<String> = ["excludedAncestor", "contentExcluded", "retryEnabled", "noticeRole", "pairing",
                                 "sameWidget", "knownError", "labelStructure", "labelScanTruncated"]
        var projected: [[String: Any]] = []
        for observation in observations {
            guard Set(observation.keys) == keys,
                  let ancestor = observation["excludedAncestor"] as? String,
                  ["none", "menu", "dialog", "nav", "aside"].contains(ancestor),
                  let role = observation["noticeRole"] as? String, ["none", "alert", "status"].contains(role),
                  let pairing = observation["pairing"] as? String, ["none", "ambiguous", "ancestor", "shared_parent"].contains(pairing),
                  let known = observation["knownError"] as? String, ["none", "unknown", "load_failed"].contains(known),
                  let structure = observation["labelStructure"] as? String, ["none", "leaf", "nested", "multiple"].contains(structure),
                  let excluded = firstUserDiagnosticBool(observation["contentExcluded"]),
                  let enabled = firstUserDiagnosticBool(observation["retryEnabled"]),
                  let sameWidget = firstUserDiagnosticBool(observation["sameWidget"]),
                  let scanTruncated = firstUserDiagnosticBool(observation["labelScanTruncated"]),
                  sameWidget == ["ancestor", "shared_parent"].contains(pairing),
                  sameWidget == (role != "none"), sameWidget == (known != "none"),
                  (known == "load_failed") == (structure != "none"),
                  !scanTruncated || (sameWidget && known == "unknown" && structure == "none"),
                  !(excluded || ["menu", "nav", "aside"].contains(ancestor)) || pairing == "none" else { return nil }
            projected.append(["excludedAncestor": ancestor, "contentExcluded": excluded, "retryEnabled": enabled,
                              "noticeRole": role, "pairing": pairing, "sameWidget": sameWidget,
                              "knownError": known, "labelStructure": structure, "labelScanTruncated": scanTruncated])
        }
        let safe: [String: Any] = ["kind": "chatgpt_response_notice_v1", "retryCount": count,
                                   "observationsTruncated": truncated, "observations": projected]
        guard let bytes = try? JSONSerialization.data(withJSONObject: safe, options: .sortedKeys), bytes.count <= 768 else { return nil }
        return String(decoding: bytes, as: UTF8.self)
    }

    /// Fixed rendering counts only. This projection cannot establish answer
    /// ownership, completion or content, and never retains page strings.
    static func sanitizedAnswerScopeDiagnostic(_ raw: Any?) -> String? {
        guard let value = raw as? [String: Any],
              Set(value.keys) == ["kind", "rootPresent", "bodyPresent", "rootTextLength", "bodyTextLength",
                                  "rootChildren", "bodyChildren"],
              value["kind"] as? String == "chatgpt_answer_scope_v1",
              let rootPresent = firstUserDiagnosticBool(value["rootPresent"]),
              let bodyPresent = firstUserDiagnosticBool(value["bodyPresent"]) else { return nil }
        var safe: [String: Any] = ["kind": "chatgpt_answer_scope_v1",
                                   "rootPresent": rootPresent, "bodyPresent": bodyPresent]
        for (key, maximum): (String, Int64) in [("rootTextLength", 220_001), ("bodyTextLength", 220_001),
                                              ("rootChildren", 1_000), ("bodyChildren", 1_000)] {
            guard let count = ComputerToolArgumentContract.exactInt64(value[key]),
                  (0...maximum).contains(count) else { return nil }
            safe[key] = count
        }
        guard let bytes = try? JSONSerialization.data(withJSONObject: safe, options: .sortedKeys),
              bytes.count <= 512 else { return nil }
        return String(decoding: bytes, as: UTF8.self)
    }

    static func sanitizedFailedPageDiagnostic(_ value: [String: Any]) -> String? {
        guard value["kind"] as? String == "chatgpt_failed_page_v1",
              let route = value["route"] as? String, ["root", "local_conversation", "server_conversation", "other"].contains(route),
              let category = value["errorCategory"] as? String,
              ["none", "load_failed", "sign_in_required", "unrecognized_notice"].contains(category) else { return nil }
        func integer(_ raw: Any?, maximum: Int) -> Int? {
            guard let number = raw as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID(),
                  number.doubleValue.isFinite, number.doubleValue.rounded(.towardZero) == number.doubleValue,
                  (0...Double(maximum)).contains(number.doubleValue) else { return nil }
            return number.intValue
        }
        var safe: [String: Any] = ["kind": "chatgpt_failed_page_v1", "route": route, "errorCategory": category]
        if let rawNotice = value["responseNoticeDiagnostic"] {
            guard let encoded = sanitizedResponseNoticeDiagnostic(rawNotice),
                  let projected = try? JSONSerialization.jsonObject(with: Data(encoded.utf8)) as? [String: Any] else { return nil }
            safe["responseNoticeDiagnostic"] = projected
        }
        let sizeKeys = ["outboundUTF16Count", "outboundUTF8Count"]
        if sizeKeys.contains(where: { value[$0] != nil }) {
            if value[sizeKeys[0]] is NSNull, value[sizeKeys[1]] is NSNull {
                safe[sizeKeys[0]] = NSNull(); safe[sizeKeys[1]] = NSNull()
            } else {
                guard let utf16 = integer(value[sizeKeys[0]], maximum: 180_200),
                      let utf8 = integer(value[sizeKeys[1]], maximum: 720_800),
                      utf8 >= utf16, utf8 <= 3 * utf16 else { return nil }
                safe[sizeKeys[0]] = utf16; safe[sizeKeys[1]] = utf8
            }
        }
        for key in ["modernUsers", "legacyUsers", "modernAssistants", "legacyAssistants"] {
            guard let roots = value[key] as? [String: Any], let connected = integer(roots["connected"], maximum: 10_000),
                  let visible = integer(roots["visible"], maximum: connected) else { return nil }
            safe[key] = ["connected": connected, "visible": visible]
        }
        for key in ["stopPresent", "composerPresent", "composerEnabled", "copyPresent", "copyEnabled",
                    "retryPresent", "retryInsideUserMessage", "retryInsideAssistantMessage", "retryInsideCodeOrEditor",
                    "retryInsideMenuOrNavigation", "retryOutsideExcludedContent",
                    "temporaryRendered", "temporaryVerified", "noticesTruncated"] {
            guard let flag = firstUserDiagnosticBool(value[key]) else { return nil }
            safe[key] = flag
        }
        guard !(safe["composerEnabled"] as? Bool == true && safe["composerPresent"] as? Bool != true),
              !(safe["copyEnabled"] as? Bool == true && safe["copyPresent"] as? Bool != true),
              !(safe["temporaryVerified"] as? Bool == true && safe["temporaryRendered"] as? Bool != true) else { return nil }
        if safe["retryPresent"] as? Bool != true,
           ["retryInsideUserMessage", "retryInsideAssistantMessage", "retryInsideCodeOrEditor",
            "retryInsideMenuOrNavigation", "retryOutsideExcludedContent"].contains(where: { safe[$0] as? Bool == true }) { return nil }
        for (countKey, lengthsKey) in [("alertCount", "alertTextLengths"), ("statusCount", "statusTextLengths")] {
            guard let count = integer(value[countKey], maximum: 10_000), let raw = value[lengthsKey] as? [Any],
                  raw.count == min(count, 8) else { return nil }
            let lengths = raw.compactMap { integer($0, maximum: 220_001) }
            guard lengths.count == raw.count else { return nil }
            safe[countKey] = count; safe[lengthsKey] = lengths
        }
        guard safe["noticesTruncated"] as? Bool == ((safe["alertCount"] as? Int ?? 0) > 8 || (safe["statusCount"] as? Int ?? 0) > 8),
              let bytes = try? JSONSerialization.data(withJSONObject: safe, options: .sortedKeys), bytes.count <= 2_048 else { return nil }
        return String(data: bytes, encoding: .utf8)
    }

    /// Only ended resource observations, never dispatch, upload or acceptance proof.
    static func sanitizedResourceTimingDiagnostic(_ raw: Any?, phase: String, sequence: Int) -> String? {
        var keys: Set<String> = ["kind", "phase", "sequence", "available", "sendMarkAvailable", "scanTruncated",
                                 "scannedCount", "conversationCount", "preparationCount", "observations",
                                 "observationsTruncated", "absenceInconclusive"]
        guard ["send", "completion", "failure"].contains(phase), (1...10_000).contains(sequence),
              let value = raw as? [String: Any],
              let kind = value["kind"] as? String,
              ["chatgpt_resource_timing_v1", "chatgpt_resource_timing_v2", "chatgpt_resource_timing_v3"].contains(kind),
              value["phase"] as? String == phase,
              ComputerToolArgumentContract.exactInt64(value["sequence"]) == Int64(sequence) else { return nil }
        let hasScripts = kind == "chatgpt_resource_timing_v3"
        if hasScripts {
            guard phase == "failure" else { return nil }
            keys.insert("scriptResources")
        }
        guard Set(value.keys) == keys else { return nil }
        func integer(_ raw: Any?, maximum: Int64) -> Int? {
            guard let number = ComputerToolArgumentContract.exactInt64(raw), (0...maximum).contains(number) else { return nil }
            return Int(number)
        }
        var safe: [String: Any] = ["kind": kind, "phase": phase, "sequence": sequence]
        for key in ["available", "sendMarkAvailable", "scanTruncated", "observationsTruncated", "absenceInconclusive"] {
            guard let flag = firstUserDiagnosticBool(value[key]) else { return nil }; safe[key] = flag
        }
        guard safe["absenceInconclusive"] as? Bool == true,
              let scanned = integer(value["scannedCount"], maximum: 256),
              let conversation = integer(value["conversationCount"], maximum: 256),
              let preparation = integer(value["preparationCount"], maximum: 256), conversation + preparation <= scanned,
              let observations = value["observations"] as? [[String: Any]], observations.count == min(conversation + preparation, 4),
              safe["observationsTruncated"] as? Bool == (conversation + preparation > 4),
              !(safe["scanTruncated"] as? Bool == true && scanned != 256) else { return nil }
        if safe["available"] as? Bool != true || safe["sendMarkAvailable"] as? Bool != true {
            guard scanned == 0, conversation == 0, preparation == 0, safe["scanTruncated"] as? Bool == false else { return nil }
        }
        let timingKeys = ["requestStartOffsetMs", "responseStartOffsetMs", "responseEndOffsetMs"]
        var sampleKeys: Set<String> = ["endpoint", "initiator", "startOffsetMs", "durationMs", "transferBytes",
                                      "encodedBodyBytes", "decodedBodyBytes", "responseStatusAvailable", "responseStatus"]
        if kind != "chatgpt_resource_timing_v1" { sampleKeys.formUnion(timingKeys) }
        var samples: [[String: Any]] = []
        for sample in observations {
            guard Set(sample.keys) == sampleKeys, let endpoint = sample["endpoint"] as? String,
                  ["conversation", "preparation"].contains(endpoint), let initiator = sample["initiator"] as? String,
                  ["fetch", "xmlhttprequest", "other"].contains(initiator),
                  let statusAvailable = firstUserDiagnosticBool(sample["responseStatusAvailable"]) else { return nil }
            var projected: [String: Any] = ["endpoint": endpoint, "initiator": initiator, "responseStatusAvailable": statusAvailable]
            for key in ["startOffsetMs", "durationMs", "transferBytes", "encodedBodyBytes", "decodedBodyBytes"] {
                guard let number = integer(sample[key], maximum: key.hasSuffix("Ms") ? 3_600_000 : 2_147_483_647) else { return nil }
                projected[key] = number
            }
            if kind != "chatgpt_resource_timing_v1" {
                var previous = projected["startOffsetMs"] as? Int ?? 0
                for key in timingKeys {
                    if sample[key] is NSNull { projected[key] = NSNull(); continue }
                    guard let number = integer(sample[key], maximum: 3_600_000), number >= previous else { return nil }
                    projected[key] = number; previous = number
                }
            }
            if statusAvailable {
                guard let status = integer(sample["responseStatus"], maximum: 599) else { return nil }; projected["responseStatus"] = status
            } else {
                guard sample["responseStatus"] is NSNull else { return nil }; projected["responseStatus"] = NSNull()
            }
            samples.append(projected)
        }
        guard samples.filter({ $0["endpoint"] as? String == "conversation" }).count <= conversation,
              samples.filter({ $0["endpoint"] as? String == "preparation" }).count <= preparation else { return nil }
        safe["scannedCount"] = scanned; safe["conversationCount"] = conversation; safe["preparationCount"] = preparation
        safe["observations"] = samples
        if hasScripts {
            let scriptKeys: Set<String> = ["count", "unknownStatusCount", "httpFailureCount", "failuresTruncated", "failures"]
            guard let scripts = value["scriptResources"] as? [String: Any], Set(scripts.keys) == scriptKeys,
                  let count = integer(scripts["count"], maximum: 256), count + conversation + preparation <= scanned,
                  let unknown = integer(scripts["unknownStatusCount"], maximum: 256),
                  let failed = integer(scripts["httpFailureCount"], maximum: 256), unknown + failed <= count,
                  let truncated = firstUserDiagnosticBool(scripts["failuresTruncated"]), truncated == (failed > 2),
                  let failures = scripts["failures"] as? [[String: Any]], failures.count == min(failed, 2) else { return nil }
            var projected: [[String: Any]] = []
            for failure in failures {
                guard Set(failure.keys) == ["asset", "responseStatus", "startOffsetMs", "durationMs"],
                      let asset = failure["asset"] as? String, asset.utf8.count <= 20,
                      asset.range(of: #"\A[0-9]{1,6}\.[0-9a-f]{10}\.js\z"#, options: .regularExpression) != nil,
                      let status = integer(failure["responseStatus"], maximum: 599), status >= 400,
                      let start = integer(failure["startOffsetMs"], maximum: 3_600_000),
                      let duration = integer(failure["durationMs"], maximum: 3_600_000) else { return nil }
                projected.append(["asset": asset, "responseStatus": status, "startOffsetMs": start, "durationMs": duration])
            }
            safe["scriptResources"] = ["count": count, "unknownStatusCount": unknown, "httpFailureCount": failed,
                "failuresTruncated": truncated, "failures": projected]
        }
        guard let data = try? JSONSerialization.data(withJSONObject: safe, options: .sortedKeys), data.count <= 2_048 else { return nil }
        return String(decoding: data, as: UTF8.self)
    }

    private func logResourceTimingDiagnostic(_ raw: Any?, session: Session, phase: String) {
        guard session.provider == .chatgpt, session.state == "running", session.submitted,
              sessions[session.token] === session, browser.webView(for: session.tabID) === session.view,
              browser.documentGeneration(for: session.tabID) == (session.documentGeneration ?? session.initialDocumentGeneration),
              session.view.url.map({ session.provider.accepts($0.absoluteString) }) == true,
              let safe = Self.sanitizedResourceTimingDiagnostic(raw, phase: phase, sequence: session.sequence),
              session.resourceTimingSignatures[phase] == nil else { return }
        session.resourceTimingSignatures[phase] = safe
        #if DEBUG
        resourceTimingDiagnosticObserverForTesting?(safe)
        #endif
        let data = Data(safe.utf8), identifier = UUID().uuidString
        let chunks = stride(from: 0, to: data.count, by: 512).map {
            data.subdata(in: $0..<min($0 + 512, data.count)).base64EncodedString()
        }
        for (index, chunk) in chunks.enumerated() {
            Self.inspectionLog.error("resourceTimingDiagnostic provider=chatgpt sequence=\(session.sequence) phase=\(phase, privacy: .public) id=\(identifier, privacy: .public) part=\(index + 1)/\(chunks.count) base64=\(chunk, privacy: .public)")
        }
    }

    /// A separate, synthetic-only sink. Its records cannot change any session
    /// proof, result, retry, deadline or cleanup decision.
    private func logObservationDiagnostic(_ snapshot: ChatGPTObservationDiagnostic.Snapshot?, session: Session) {
        guard let snapshot, session.provider == .chatgpt, session.modelChoice?.key == "chat/latest/instant",
              session.sequence == 1, let binding = session.benchmarkObservationBinding,
              sessions[session.token] === session, browser.webView(for: session.tabID) === session.view,
              browser.documentGeneration(for: session.tabID) == (session.documentGeneration ?? session.initialDocumentGeneration) else { return }
        var budget = observationDiagnosticLogBudgets[session.token] ?? .init()
        guard let log = budget.consume(snapshot, binding: binding, sessionToken: session.token, sequence: session.sequence) else { return }
        observationDiagnosticLogBudgets[session.token] = budget
        for record in log.records { Self.inspectionLog.notice("\(record, privacy: .public)") }
    }

    private enum InitialCheckpointPhase: String {
        case waitStarted = "wait_started"
        case providerRouteObserved = "provider_route_observed"
        case nativeStateRejected = "native_state_rejected"
        case foreignRouteObserved = "foreign_route_observed"
        case authorityRejected = "authority_rejected"
        case budgetExpired = "budget_expired"
        case preparationExpired = "preparation_expired"
        case cancelled, finished
    }

    private func initialCheckpointRoute(_ session: Session) -> String {
        guard let url = session.view.url else { return "unknown" }
        if session.provider.blockingFailure(for: url) == .humanVerificationRequired(.gemini) {
            return "google_verification"
        }
        return session.provider.accepts(url.absoluteString) ? "provider" : "other"
    }

    /// Native observations only. No URL, document content, identity or input.
    private func logInitialCheckpointSettlement(_ session: Session, phase: InitialCheckpointPhase) {
        guard let window = session.initialCheckpointSettlement else { return }
        let facts = browser.modelNavigationDiagnostic(tabID: session.tabID, view: session.view)
        let record: [String: Any] = [
            "kind": "gemini_initial_checkpoint_settlement_v1", "phase": phase.rawValue,
            "routeClass": initialCheckpointRoute(session), "observations": window.observations,
            "maximumMilliseconds": 3_000, "originalPreparationDeadlineRetained": true,
            "nativeFactsAvailable": facts != nil,
            "committed": facts.map { $0.generationCommitted as Any } ?? NSNull(),
            "finished": facts.map { $0.generationFinished as Any } ?? NSNull(),
            "loading": facts.map { $0.viewLoading as Any } ?? NSNull(),
            "navigationPending": facts.map { $0.navigationPending as Any } ?? NSNull(),
            "navigationError": facts.map { $0.navigationError as Any } ?? NSNull(),
            "geminiCommitObserved": facts.map { $0.geminiDocumentCommitObserved as Any } ?? NSNull(),
            "serverRedirectObserved": facts.map { $0.serverRedirectObservedInCurrentNavigation as Any } ?? NSNull(),
        ]
        guard let data = try? JSONSerialization.data(withJSONObject: record, options: .sortedKeys), data.count <= 768 else { return }
        #if DEBUG
        initialCheckpointSettlementObserverForTesting?(record)
        #endif
        let safe = String(decoding: data, as: UTF8.self)
        Self.inspectionLog.error("initialCheckpointSettlement provider=gemini \(safe, privacy: .public)")
    }

    private func finishInitialCheckpointSettlement(_ session: Session, phase: InitialCheckpointPhase) {
        guard session.initialCheckpointSettlement?.finished == false else { return }
        session.initialCheckpointSettlement?.finished = true
        logInitialCheckpointSettlement(session, phase: phase)
    }

    /// Observe this existing initial navigation for at most three seconds.
    /// A committed but unfinished Google checkpoint may finish naturally; no
    /// provider adapter, prompt, refresh or challenge action is permitted here.
    private func waitForInitialCheckpointSettlement(_ session: Session) throws -> Bool {
        guard session.state == "loading", session.terminalFailure == nil, isUntouchedInference(session),
              sessions[session.token] === session, browser.webView(for: session.tabID) === session.view else {
            finishInitialCheckpointSettlement(session, phase: .authorityRejected)
            return false
        }
        guard session.initialCheckpointSettlement?.finished != true else { return false }
        let route = initialCheckpointRoute(session)
        // This experiment cannot postpone a gate saved by another session or
        // human tab, including when a native navigation has changed the route.
        if session.initialCheckpointSettlement != nil || route == "google_verification" {
            do { try checkProviderGate(session) }
            catch {
                finishInitialCheckpointSettlement(session, phase: .authorityRejected)
                throw error
            }
        }
        let now = ContinuousClock.now
        if session.initialCheckpointSettlement != nil, now >= session.created + preparationTimeout {
            finishInitialCheckpointSettlement(session, phase: .preparationExpired)
            throw preparationFailure(session)
        }
        if let window = session.initialCheckpointSettlement, now >= window.deadline {
            finishInitialCheckpointSettlement(session, phase: .budgetExpired)
            // A current Google route still takes the original blocker below.
            // Do not label a late provider/foreign route as a Google checkpoint.
            if route != "google_verification" { throw preparationFailure(session) }
            return false
        }
        guard route == "google_verification" else {
            finishInitialCheckpointSettlement(session,
                phase: route == "provider" ? .providerRouteObserved : .foreignRouteObserved)
            return false
        }
        guard let facts = browser.modelNavigationDiagnostic(tabID: session.tabID, view: session.view),
              facts.viewLoading, facts.tabLoading, facts.navigationPending,
              !facts.generationFinished, !facts.navigationError, !facts.geminiDocumentCommitObserved else {
            finishInitialCheckpointSettlement(session, phase: .nativeStateRejected)
            return false
        }
        let first = session.initialCheckpointSettlement == nil
        if first {
            session.initialCheckpointSettlement = .init(deadline: min(now + initialCheckpointSettlementTimeout,
                session.created + preparationTimeout))
        }
        if var window = session.initialCheckpointSettlement {
            window.observations = min(10_000, window.observations + 1)
            session.initialCheckpointSettlement = window
        }
        if now >= session.created + preparationTimeout {
            finishInitialCheckpointSettlement(session, phase: .preparationExpired)
            throw preparationFailure(session)
        }
        if first { logInitialCheckpointSettlement(session, phase: .waitStarted) }
        return true
    }

    private func canRecoverPendingFirstBodyRead(_ session: Session) -> Bool {
        guard !Task.isCancelled, session.provider == .chatgpt, !session.isDiscovery, !session.isRecoveryProbe,
              sessions[session.token] === session, session.terminalFailure == nil,
              session.state == "running", session.submitted, session.sequence == 1,
              session.acknowledgedSendSequence == 1, session.confirmedUsers == 0,
              session.pendingSubmission, session.firstUserFingerprint == nil, !session.currentSubmissionVerified,
              session.temporaryRequested, session.temporary,
              session.productModeEvidence?.temporaryTransition == .acknowledged,
              session.modelSelectionVerified, session.modelChoice != nil,
              let prepared = session.preparedSubmission, let current = session.currentSubmission,
              prepared.sequence == 1, current.sequence == 1,
              prepared.marker == session.firstUserMarker, prepared.marker == current.marker,
              !prepared.promptFingerprint.isEmpty, prepared.promptFingerprint == current.promptFingerprint,
              !prepared.outboundFingerprint.isEmpty, prepared.outboundFingerprint == current.outboundFingerprint,
              let generation = session.documentGeneration,
              browser.webView(for: session.tabID) === session.view,
              browser.documentGeneration(for: session.tabID) == generation else { return false }
        return true
    }

    /// Only the original first submit's post-click product recheck can run
    /// before native accepts its Send acknowledgment. It must not inspect or
    /// bind a message that the provider is still rendering optimistically.
    private func canRecheckUnacknowledgedChatGPTProduct(_ session: Session) -> Bool {
        guard !Task.isCancelled, session.provider == .chatgpt, !session.isDiscovery, !session.isRecoveryProbe,
              sessions[session.token] === session, session.terminalFailure == nil,
              session.state == "running", session.submitted, session.usesSubmissionOwnership,
              session.sequence == 1, session.acknowledgedSendSequence == 0, session.confirmedUsers == 0,
              session.pendingSubmission, !session.currentSubmissionVerified, session.firstUserFingerprint == nil,
              session.temporaryRequested, session.temporary,
              session.productModeEvidence?.temporaryTransition == .acknowledged,
              session.modelSelectionVerified, session.modelChoice != nil,
              let current = session.currentSubmission, let prepared = session.preparedSubmission,
              current.sequence == 1, prepared.sequence == 1,
              current.marker == session.firstUserMarker, prepared.marker == current.marker,
              !current.promptFingerprint.isEmpty, prepared.promptFingerprint == current.promptFingerprint,
              !current.outboundFingerprint.isEmpty, prepared.outboundFingerprint == current.outboundFingerprint else { return false }
        return true
    }

    /// An already stable candidate still needs one fresh, complete answer/model
    /// proof. Use it as this poll's observation instead of first queueing a
    /// deferred observation and then immediately inspecting the same answer.
    /// A changed answer, missing footer or resumed generation rearms the usual
    /// quiet interval below; a positive proof is never retained for a later poll.
    private func canInspectQuietChatGPTCompletion(_ session: Session) -> Bool {
        guard session.provider == .chatgpt, session.state == "running", session.submitted,
              session.completionCandidate, let since = session.candidateSince,
              ContinuousClock.now - max(since, session.lastChanged) >= Self.completionQuietInterval,
              session.modelVerificationPending, session.modelSelectionVerified, session.modelChoice != nil,
              session.temporary, session.temporaryRequested, session.firstUserFingerprint != nil,
              !session.pendingSubmission, session.currentSubmissionVerified,
              session.currentSubmission?.sequence == session.sequence, session.confirmedUsers == session.sequence,
              !session.response.isEmpty, session.observedResponseCount > session.baseline else { return false }
        return true
    }

    /// Provider observations are only an alternative to the quiet timer. The
    /// adapter must bind their exact final bytes/message to the current owned
    /// answer, and the unchanged fresh full proof must still succeed.
    static func completionMatchDiagnostic(_ raw: Any?) -> (reason: String, routeKind: String)? {
        guard let value = raw as? [String: Any], Set(value.keys) == ["reason", "routeKind"],
              let reason = value["reason"] as? String,
              ["absent_candidate", "route_mismatch", "context_invalid", "current_body_invalid",
               "text_relation", "assistant_id", "matched"].contains(reason),
              let route = value["routeKind"] as? String,
              ["local", "server", "root", "other"].contains(route) else { return nil }
        return (reason, route)
    }

    private func terminalCompletionReceipt(_ session: Session) -> ChatGPTResponseCompletion.Receipt? {
        guard session.provider == .chatgpt, session.state == "running", session.submitted,
              session.acknowledgedSendSequence == session.sequence, session.usesSubmissionOwnership,
              session.currentSubmission?.sequence == session.sequence,
              session.modelSelectionVerified, session.modelChoice != nil,
              let generation = session.documentGeneration else { return nil }
        return browser.chatGPTResponseCompletionReceipt(tabID: session.tabID, view: session.view,
            ownerToken: session.token, generation: generation, sequence: session.sequence)
    }

    private func terminalFailureReceipt(_ session: Session) -> ChatGPTResponseCompletion.FailureReceipt? {
        // A candidate can request fresh proof while the post-Send body is still
        // pending. Only the post-inspection branch below can accept a failure.
        guard session.provider == .chatgpt, session.state == "running", session.submitted,
              session.acknowledgedSendSequence == session.sequence, session.usesSubmissionOwnership,
              session.currentSubmission?.sequence == session.sequence,
              session.modelSelectionVerified, session.modelChoice != nil,
              let generation = session.documentGeneration else { return nil }
        return browser.chatGPTResponseFailureReceipt(tabID: session.tabID, view: session.view,
            ownerToken: session.token, generation: generation, sequence: session.sequence)
    }

    private func requireQwenCodePayloadContext(_ observation: [String: Any], session: Session) throws {
        guard session.provider == .qwen, !session.isDiscovery, !session.isRecoveryProbe,
              session.state == "running", session.terminalFailure == nil, sessions[session.token] === session,
              let choice = session.modelChoice, choice.key == choice.label,
              ["Qwen3.7-Plus", "Qwen3.8-Max"].contains(choice.label),
              session.lifecycleVerified, session.requiresSavedDelete, observesLifecycle(observation, session:session),
              session.submitted, session.sequence == 1, session.acknowledgedSendSequence == 1,
              session.confirmedUsers == 1, !session.pendingSubmission, session.conversation != nil,
              count(observation,"userCount") == 1, count(observation,"responseCount") == 1,
              Self.firstUserDiagnosticBool(observation["interrupted"]) == false,
              Self.firstUserDiagnosticBool(observation["firstUserVerified"]) == true,
              Self.firstUserDiagnosticBool(observation["firstUserMarkerVerified"]) == true,
              let fingerprint = session.firstUserFingerprint,
              observation["firstUserFingerprint"] as? String == fingerprint,
              session.savedDeleteSubmission?.outboundFingerprint == fingerprint else { throw Failure.responseFormatUnavailable }
        _ = try validatedSelectionEvidence(observation,session:session,action:"inspect")
    }

    private func pollQwenCodePayload(_ session: Session, observed: [String: Any], deadline: ContinuousClock.Instant) async throws -> Data {
        try requireQwenCodePayloadContext(observed,session:session)
        guard session.qwenCodePayloadGrant == nil,
              observed["text"] as? String == "", Self.firstUserDiagnosticBool(observed["answerComplete"]) == false,
              Self.firstUserDiagnosticBool(observed["busy"]) == true,
              let identity = Self.qwenCodePayloadIdentity(observed["qwenCodePayload"],state:"pending") else { throw Failure.responseFormatUnavailable }
        if let held = session.qwenCodePayload {
            guard held.identity == identity, session.response.isEmpty else { throw Failure.responseFormatUnavailable }
        } else {
            if !session.response.isEmpty {
                // Only buffered streaming text may give way to the first exact
                // source candidate. An ordinary completion candidate stays a refusal.
                guard session.qwenBufferedResponseIsPartial, !session.profiledFirstCompletionCandidate else {
                    throw Failure.responseFormatUnavailable
                }
                session.response = ""
                session.qwenBufferedResponseIsPartial = false
            }
            session.qwenCodePayload = .init(identity:identity,since:.now)
        }
        guard let held = session.qwenCodePayload else { throw Failure.responseFormatUnavailable }
        guard ContinuousClock.now - held.since >= Self.completionQuietInterval else { return try snapshot(session) }
        guard ContinuousClock.now < deadline else { throw Failure.deadline }
        let grant = UUID().uuidString.lowercased()
        session.qwenCodePayloadGrant = grant
        // Wire comparison is deliberately ineligible here. The only exact bytes
        // arrive at this final sample, after all model/body proof awaits.
        let final = try await page(session,action:"inspect",recheckModelAfterAwait:false,recheckProductAfterAwait:false,
            refreshReadOnlyObservation:false,qwenCodePayloadSample:grant,
            maximumWait:min(inspectionTimeout,deadline - .now))
        try Task.checkCancellation()
        try requireQwenCodePayloadContext(final,session:session)
        guard ContinuousClock.now < deadline,
              Self.qwenCodePayloadIdentity(final["qwenCodePayload"],state:"sampled",grant:grant) == identity,
              Self.firstUserDiagnosticBool(final["answerComplete"]) == true,
              Self.firstUserDiagnosticBool(final["busy"]) == false,
              let text = final["text"] as? String, !text.isEmpty else { throw Failure.responseFormatUnavailable }
        guard text.utf8.count <= 220_000 else { throw Failure.responseTooLarge }
        session.response = text
        session.lastChanged = .now
        session.completionCandidate = true
        session.responseProfile?.mark(.firstPositive)
        session.responseProfile?.mark(.transportComplete)
        session.state = "complete"
        logModelNativeLifecycle(session,phase:.completion)
        return try snapshot(session)
    }

    /// Remember a native refusal until this poll returns its original error.
    /// A reclassified deadline or a later cleanup read cannot publish it.
    private func qwenModelUnverified(_ session: Session, stage: QwenModelRejection.Stage,
                                     action: String = "inspect") -> Failure {
        if session.provider == .qwen, let action = QwenModelRejection.Action(rawValue: action),
           !session.loggedQwenModelRejection, session.qwenModelRejection == nil,
           let generation = session.documentGeneration, let route = session.savedRoutes?.last,
           qwenModelRejectionContext(session, generation: generation, route: route) != nil {
            session.qwenModelRejection = .init(stage: stage, action: action, generation: generation, route: route)
        }
        return .modelUnverified
    }

    private func qwenModelRejectionContext(_ session: Session, generation: UUID,
                                           route: URL) -> WebsiteAdapterFailureDiagnostic.Context? {
        guard session.provider == .qwen, !Task.isCancelled, !session.isDiscovery, !session.isRecoveryProbe,
              !session.retainedForCleanup, session.terminalFailure == nil, session.state == "running",
              session.inFlightInferenceRequests == 1, session.submitted, session.sequence == 1,
              session.acknowledgedSendSequence == 1, session.requiresSavedDelete, session.savedDeleteReady,
              session.lifecycleVerified, session.savedDeleteOperation == nil,
              session.documentGeneration == generation, session.savedDeleteSubmission?.generation == generation,
              sessions[session.token] === session, finishingTasks[session.token] == nil,
              browser.webView(for: session.tabID) === session.view,
              browser.documentGeneration(for: session.tabID) == generation,
              session.view.url == route, session.savedRoutes?.last == route,
              let context = session.adapterFailureContext, context.provider == "qwen",
              context.modelID == session.modelChoice?.modelID else { return nil }
        return context
    }

    private func logQwenModelRejection(_ session: Session) {
        guard !session.loggedQwenModelRejection, let rejection = session.qwenModelRejection,
              let context = qwenModelRejectionContext(session, generation: rejection.generation,
                                                       route: rejection.route) else { return }
        session.loggedQwenModelRejection = true
        let record = "qwenModelRejection version=1 provider=qwen action=\(rejection.action.rawValue)"
            + " stage=\(rejection.stage.rawValue) sequence=1 firstBodyBound=\(session.firstUserFingerprint != nil)"
            + " task=\(context.taskID.uuidString.lowercased()) thread=\(context.threadID.uuidString.lowercased())"
            + " turn=\(context.turnID.uuidString.lowercased()) inference=\(context.inferenceID.uuidString.lowercased())"
            + " session=\(session.token.lowercased()) generation=\(rejection.generation.uuidString.lowercased())"
        Self.inspectionLog.error("\(record, privacy: .public)")
        #if DEBUG
        modelDiagnosticsObserverForTesting?(record)
        #endif
    }

    private func pollSavedResponseChoice(_ session: Session, observed: [String: Any], deadline: ContinuousClock.Instant) async throws -> Data {
        guard canObservePendingQwenProvisionalRoute(session),
              let pending = Self.savedResponseChoiceObservation(observed["savedResponseChoice"]),
              pending.identity == session.savedResponseChoice,
              pending.identity.fingerprint == session.savedDeleteSubmission?.outboundFingerprint else {
            throw qwenModelUnverified(session, stage: .responseChoicePoll)
        }
        if pending.state == "ready" {
            guard session.savedResponseChoiceGrant == nil, !session.savedResponseChoiceAcknowledged,
                  ContinuousClock.now < deadline else {
                throw qwenModelUnverified(session, stage: .responseChoiceGrant)
            }
            let grant = UUID().uuidString.lowercased()
            session.savedResponseChoiceGrant = grant
            Self.inspectionLog.notice("savedResponseChoice version=1 provider=qwen phase=grant_spent policy=first_observed_card_v1 sequence=1")
            let dispatched = try await page(session, action: "inspect", refreshChangedRoute: false,
                recheckModelAfterAwait: false, recheckProductAfterAwait: false, refreshReadOnlyObservation: false,
                allowPendingQwenInitialResponseIdentity: true, allowPendingSavedResponseChoice: true,
                savedResponseChoiceGrant: grant, maximumWait: min(inspectionTimeout, deadline - .now))
            try Task.checkCancellation()
            guard ContinuousClock.now < deadline,
                  let receipt = Self.savedResponseChoiceObservation(dispatched["savedResponseChoice"]),
                  receipt.identity == pending.identity, receipt.state == "dispatched", receipt.grant == grant else {
                throw qwenModelUnverified(session, stage: .responseChoiceDispatch)
            }
            // Official acknowledgement is a separate read. This receipt cannot
            // accept either card or renew the original response deadline.
        } else {
            guard pending.state == "waiting" && session.savedResponseChoiceGrant == nil
                || pending.state == "dispatched" && pending.grant == session.savedResponseChoiceGrant else {
                throw qwenModelUnverified(session, stage: .responseChoicePoll)
            }
        }
        return try snapshot(session)
    }

    private enum ClaudeFirstUserObservation {
        case initial, settlement
    }

    private struct ClaudeDetachedFirstUser: Error {
        let revision: UInt64
        let generation: UUID
        let url: URL
        let diagnostic: String
    }

    private func canSettleClaudeFirstUser(_ session: Session) -> Bool {
        guard session.provider == .claude, session.state == "running", session.terminalFailure == nil,
              session.submitted, session.sequence == 1, session.acknowledgedSendSequence == 1,
              session.confirmedUsers == 1, !session.pendingSubmission, session.temporary, session.lifecycleVerified,
              session.modelSelectionVerified, session.modelChoice != nil, session.selectionEvidence != nil,
              !session.isDiscovery, !session.isRecoveryProbe, sessions[session.token] === session,
              let binding = session.freshSubmissionBinding,
              session.firstUserFingerprint == binding.outboundFingerprint,
              session.documentGeneration == binding.generation else { return false }
        return true
    }

    private func inspectClaudeFirstReply(_ session: Session,
                                         deadline: ContinuousClock.Instant) async throws -> [String: Any] {
        let readDeadline = min(deadline, ContinuousClock.now + inspectionTimeout)
        let original: ClaudeDetachedFirstUser
        do {
            return try await page(session, action: "inspect", allowPendingClaudeModelObservation: true,
                                  claudeFirstUserObservation: .initial, maximumWait: readDeadline - .now)
        } catch let detached as ClaudeDetachedFirstUser {
            original = detached
        }

        session.claudeFirstUserSettlementSpent = true
        logFirstUserStructure([original.diagnostic], sequence: session.sequence, isFailure: true,
                              action: "inspect", allowsBlockedProvider: false)
        let settleDeadline = min(readDeadline, ContinuousClock.now + .milliseconds(450))
        var revision = original.revision
        // The removal and unrelated streaming updates can wake the same channel.
        // A repeated detached observation still grants only another bounded wait.
        for _ in 0..<2 {
            guard ContinuousClock.now < settleDeadline else { break }
            let next = try await browser.waitForModelChange(tabID: session.tabID, after: revision, until: settleDeadline)
            try Task.checkCancellation()
            try checkProviderGate(session)
            guard canSettleClaudeFirstUser(session), browser.webView(for: session.tabID) === session.view else {
                throw Failure.staleSession
            }
            guard session.documentGeneration == original.generation,
                  browser.documentGeneration(for: session.tabID) == original.generation else {
                throw Failure.ownershipFailure(.documentGenerationAfter)
            }
            guard session.view.url == original.url else { throw Failure.ownershipFailure(.routeAfter) }
            guard next != revision, ContinuousClock.now < settleDeadline else { break }
            do {
                // Reuse ordinary ownership, full first body, model and response
                // checks. Neither the failed read nor the DOM event is evidence.
                return try await page(session, action: "inspect", refreshChangedRoute: false,
                                      claudeFirstUserObservation: .settlement, maximumWait: readDeadline - .now)
            } catch let detached as ClaudeDetachedFirstUser {
                guard detached.generation == original.generation, detached.url == original.url else {
                    throw Failure.ownershipFailure(.routeAfter)
                }
                revision = detached.revision
            }
        }
        throw Failure.ownershipFailure(.javaScriptUserCount)
    }

    private func poll(_ session: Session) async throws -> Data {
        try Task.checkCancellation()
        guard ["loading", "running"].contains(session.state) else { return try snapshot(session) }
        guard browser.webView(for: session.tabID) === session.view else { throw Failure.staleSession }
        if session.provider == .qwen, session.state == "running", session.submitted {
            session.qwenProgress.polls = min(65_535, session.qwenProgress.polls + 1)
        }
        if try waitForInitialCheckpointSettlement(session) {
            session.initialReadRetry = nil
            return try snapshot(session)
        }
        if try await prepareGrokFreshStart(session) { return try snapshot(session) }
        try rejectWebsiteBlocker(session, action: "inspect", phase: "before")
        // The site consumes the model link via history.replaceState. WebKit
        // can finish loading before that, with no adapter observer installed.
        // Wait only on this exact empty entry within the original start budget.
        if session.state == "loading", session.provider == .chatgpt, !session.providerAdapterEverDispatched,
           session.view.url == EmbeddedBrowserSession.chatGPTInferenceEntryURL {
            guard ContinuousClock.now - session.created < preparationTimeout else { throw preparationFailure(session) }
            session.initialReadRetry = .now + .milliseconds(250)
            return try snapshot(session)
        }
        if session.state == "loading", session.view.isLoading {
            session.initialReadRetry = nil
            guard ContinuousClock.now - session.created < preparationTimeout else { throw preparationFailure(session) }
            return try snapshot(session)
        }
        let timeoutFailure: Failure = session.state == "loading" ? .preparationDeadline : .deadline
        let deadline = session.state == "loading" ? session.created + preparationTimeout : session.responseDeadline(idleTimeout: responseTimeout)
        guard ContinuousClock.now < deadline else { throw session.state == "loading" ? preparationFailure(session) : timeoutFailure }
        let observed: [String: Any]
        let kimiRouteWaitWasSpent = session.kimiProvisionalRouteWaitSpent
        let readTimeoutCount = session.readTimeoutCount
        let terminalCandidate = terminalCompletionReceipt(session)
        let failureCandidate = terminalFailureReceipt(session)
        let inspectsQuietCompletion = canInspectQuietChatGPTCompletion(session)
        let quietCandidateResponse = inspectsQuietCompletion ? session.response : nil
        let quietCandidateResponseCount = inspectsQuietCompletion ? session.observedResponseCount : nil
        var groqRejectedAttributeName: String?
        // WebKit may queue an inspection while the provider renders its reply.
        // The adapter's own waits remain bounded; allow queue time without
        // extending the inference's preparation or response deadline.
        do {
            if failureCandidate != nil {
                // A terminal stream observation can only abort after the same
                // fresh model/product/submission proof used for ordinary output.
                observed = try await page(session, action: "inspect",
                    recheckModelAfterAwait: false, recheckProductAfterAwait: false,
                    allowPendingChatGPTModelVerification: false,
                    maximumWait: min(inspectionTimeout, deadline - .now))
            } else if inspectsQuietCompletion {
                session.responseProfile?.mark(.quietDeadlineReady)
                session.responseProfile?.mark(.finalFullInspectStart)
                defer { session.responseProfile?.mark(.finalFullInspectEnd) }
                observed = try await page(session, action: "inspect",
                    recheckModelAfterAwait: false, recheckProductAfterAwait: false,
                    preferQuietChatGPTCompletion: true,
                    maximumWait: min(inspectionTimeout, deadline - .now))
            } else if canSettleClaudeFirstUser(session), !session.claudeFirstUserSettlementSpent {
                observed = try await inspectClaudeFirstReply(session, deadline: deadline)
            } else {
                observed = try await page(session, action: "inspect", allowPendingClaudeModelObservation: true,
                    grokRenderingWaitContext: .acknowledgedRead,
                    allowPendingDeepSeekComposerHandoff: true,
                    allowPendingQwenProvisionalRoute: true,
                    allowPendingQwenInitialResponseIdentity: true, allowQwenFirstBodyExpansion: true,
                    allowPendingSavedResponseChoice: true,
                    groqRejectedAttributeNameSink: session.provider == .groq ? { groqRejectedAttributeName = $0 } : nil,
                    maximumWait: min(inspectionTimeout, deadline - .now))
            }
        }
        catch {
            if error is GrokFreshStartReadDiscarded { return try snapshot(session) }
            if let failure = error as? Failure, failure.diagnosticCode != nil { throw failure }
            if !Task.isCancelled, ContinuousClock.now >= deadline { throw session.state == "loading" ? preparationFailure(session) : timeoutFailure }
            if (error as? Failure) == .submissionObservationPending {
                try Task.checkCancellation()
                // The fixed adapter discarded a read crossed only by the
                // already-claimed submission's pending render. No
                // observation is admitted; the versioned DOM signal wakes a
                // fresh read which recomputes every ownership proof.
                return try snapshot(session)
            }
            if (error as? Failure) == .pageUnavailable,
               session.readTimeoutCount > readTimeoutCount, !session.responseReadRetryUsed,
               session.state == "running", session.submitted, session.temporary,
               session.firstUserFingerprint != nil, !session.pendingSubmission {
                // A route promotion or queued context read can consume one
                // inspection budget after owned lineage is already bound.
                // Discard that observation and make one fresh read within the
                // unchanged response deadline. No insertion, Send, model
                // selection or expansion action may be replayed here.
                session.responseReadRetryUsed = true
                Self.inspectionLog.info("inspectionReadRecovery provider=\(session.provider.rawValue, privacy: .public) sequence=\(session.sequence) retry=1 reason=bound_read_timeout")
                return try await poll(session)
            }
            if (error as? Failure) == .pageUnavailable,
               session.readTimeoutCount > readTimeoutCount, !session.responseReadRetryUsed,
               canRecoverPendingFirstBodyRead(session) {
                // Observe once more after an acknowledged first Send. The new
                // invocation cannot acquire a fresh display-expansion claim;
                // every body, owner, model and route proof is still recomputed.
                session.responseReadRetryUsed = true
                session.firstBodyReadRecoveryActive = true
                defer { session.firstBodyReadRecoveryActive = false }
                Self.inspectionLog.info("inspectionReadRecovery provider=chatgpt sequence=1 retry=1 reason=pending_first_body_timeout")
                return try await poll(session)
            }
            // Retry only the initial read, before any mode toggle or submission.
            if session.state == "loading", !session.temporaryRequested, !session.modelSelectionRequested,
               !session.submitted, ContinuousClock.now - session.created < preparationTimeout,
               (error as? Failure) == .pageUnavailable, session.initialReadFailures < 3 {
                // Before the first observer exists, an inspection failure may
                // have no subsequent event. Only that failure gets a bounded retry.
                session.initialReadFailures += 1
                session.initialReadRetry = .now + .milliseconds(250)
                return try snapshot(session)
            }
            throw error
        }
        if !kimiRouteWaitWasSpent, session.kimiProvisionalRouteWaitSpent {
            try Task.checkCancellation()
            guard isCurrentKimiProvisionalRouteInspection(session) else { throw Failure.staleSession }
        }
        session.geminiRecoveryPreparation?.observeReadiness(observed)
        guard ContinuousClock.now < deadline else { throw session.state == "loading" ? preparationFailure(session) : timeoutFailure }
        if observed["grokTranscriptRenderingPending"] != nil {
            guard Self.isGrokTranscriptRenderingPendingObservation(observed),
                  canObservePendingGrokTranscript(session, context: .acknowledgedRead) else {
                throw Failure.ownershipFailure(.javaScriptFirstUser)
            }
            return try snapshot(session)
        }
        if observed["claudeModelObservationPending"] != nil {
            guard session.claudeModelObservationPending else { throw Failure.modelUnverified }
            return try snapshot(session)
        }
        if observed["deepSeekComposerHandoffPending"] != nil {
            guard session.deepSeekComposerHandoffPending else { throw Failure.modelUnverified }
            return try snapshot(session)
        }
        if observed["savedResponseChoice"] != nil {
            if let choice = Self.savedResponseChoiceObservation(observed["savedResponseChoice"]), choice.state != "acknowledged" {
                return try await pollSavedResponseChoice(session, observed: observed, deadline: deadline)
            }
        }
        if observed["qwenProvisionalRoutePending"] != nil || observed["qwenFirstBodyExpansionPending"] != nil
            || observed["qwenInitialResponseIdentityPending"] != nil {
            // page validated the exact four-field receipt and retained its phase.
            guard session.qwenPendingFirstBody != nil else {
                throw qwenModelUnverified(session, stage: .pendingBodyObservation)
            }
            return try snapshot(session)
        }
        session.initialReadRetry = nil
        logInspection(observed, session: session)
        if session.state == "loading" {
            if session.provider == .grok, observed["grokInitialHydrationPending"] != nil {
                guard Self.isGrokInitialHydrationObservation(observed), canObserveGrokInitialHydration(session) else {
                    logGrokNativeModelFailure(observed, session: session, action: "inspect", stage: "initial_hydration", failure: .modelUnverified)
                    throw Failure.modelUnverified
                }
                return try snapshot(session)
            }
            if session.provider.savedConversationPolicy != nil, observed["pending"] as? Bool == true, observed["url"] == nil {
                // This negative pre-binding observation carries no model,
                // response, document or conversation authority. Existing DOM
                // wakeups and the fixed preparation deadline bound the wait.
                guard Self.isSavedInitialHydrationObservation(observed, provider: session.provider), canObserveSavedInitialHydration(session) else { throw Failure.notFresh }
                return try snapshot(session)
            }
            if session.provider == .groq, observed["pending"] as? Bool == true,
               observed["composer"] as? Bool == false, observed["url"] == nil {
                // No URL, count or model evidence is admitted while the fresh
                // page hydrates. Existing DOM/navigation wakeups and the fixed
                // preparation deadline bound this read-only phase.
                guard Self.isGroqHydrationObservation(observed), session.documentGeneration == nil,
                      !session.modelSelectionRequested, !session.explicitClearReady,
                      !session.submitted, !session.pendingSubmission, session.sequence == 0 else { throw Failure.notFresh }
                return try snapshot(session)
            }
            guard count(observed, "responseCount") == 0, count(observed, "userCount") == 0,
                  session.provider.conversationURL(observed["url"] as? String) == nil else { throw Failure.notFresh }
            if observed["signIn"] as? Bool == true { throw Failure.signInRequired }
            if session.provider == .chatgpt, observed["chatModeReady"] as? Bool != true {
                guard !session.temporaryRequested, !session.temporary else { throw Failure.productModeUnverified }
                // A recognized complementary pair may hydrate disabled on a
                // fresh root. Only the adapter's fixed pre-proof signal can
                // wait for enabling; it authorizes no action or readiness.
                if observed["chatModeHydrating"] as? Bool == true {
                    guard observed["pending"] as? Bool == true, observed["chatModeActionAvailable"] as? Bool == false,
                          !session.chatModeRequested, session.productModeEvidence == nil, !session.modelSelectionRequested,
                          !session.submitted, session.sequence == 0 else { throw Failure.productModeUnverified }
                    return try snapshot(session)
                }
                if observed["chatModeActionAvailable"] as? Bool == true {
                    if !session.chatModeRequested {
                        session.chatModeRequested = true
                        _ = try await page(session, action: "ensureChatMode", maximumWait: min(.seconds(10), deadline - .now))
                    }
                } else if observed["composer"] as? Bool == true,
                          !(session.chatModeRequested && observed["pending"] as? Bool == true) { throw Failure.productModeUnverified }
                return try snapshot(session)
            }
            if session.modelSelectionRequested, !session.modelSelectionVerified {
                // An owned model popup can make the already-verified temporary
                // controls or composer aria-hidden. Advance this claimed phase
                // so its adapter can close the popup. Only fresh checked model
                // proof and restored temporary mode can finish preparation.
                guard session.lifecycleVerified, session.selectionIntent != nil else {
                    logGrokNativeModelFailure(observed, session: session, action: "selectModel", stage: "loading_selection_state", failure: .modelUnverified)
                    throw Failure.modelUnverified
                }
                let selected = try await page(session, action: "selectModel", maximumWait: min(.seconds(10), deadline - .now))
                if selected["pending"] as? Bool != true {
                    session.selectionEvidence = try validatedSelectionEvidence(selected, session: session, action: "selectModel")
                    session.modelSelectionVerified = true
                    _ = try await page(session, action: "verifyModel", allowFirstChatVerificationOpening: true,
                        maximumWait: min(.seconds(10), deadline - .now))
                    session.state = "ready"
                }
            } else if observed["composer"] as? Bool == true {
                if observesLifecycle(observed, session: session) {
                    switch session.provider.lifecycle {
                    case .temporary: session.temporary = true
                    case .visibleTranscriptClear: session.explicitClearReady = true
                    case .savedConversationDelete: session.savedDeleteReady = true
                    }
                    if session.selectionIntent != nil {
                        if let evidence = try? WebsiteSelectionEvidence.parse(snapshot: observed, provider: session.provider.rawValue,
                            expectedModel: session.modelChoice, expectedMode: session.modeChoice) {
                            session.selectionEvidence = evidence
                            session.modelSelectionVerified = true
                            _ = try await page(session, action: "verifyModel", maximumWait: min(.seconds(10), deadline - .now))
                            session.state = "ready"
                        } else {
                            session.modelSelectionRequested = true
                            let selected = try await page(session, action: "selectModel", maximumWait: min(.seconds(10), deadline - .now))
                            if selected["pending"] as? Bool != true {
                                session.selectionEvidence = try validatedSelectionEvidence(selected, session: session, action: "selectModel")
                                session.modelSelectionVerified = true
                                _ = try await page(session, action: "verifyModel", allowFirstChatVerificationOpening: true,
                                    maximumWait: min(.seconds(10), deadline - .now))
                                session.state = "ready"
                            }
                        }
                    } else if session.provider == .gemini, !session.isDiscovery {
                        // Website default still needs a concrete observed model
                        // pin before a retained turn can receive its first Send.
                        var defaultObservation = observed
                        if defaultObservation["modelEvidence"] == nil || defaultObservation["modelEvidence"] is NSNull {
                            // Read the checked option on this same empty owned
                            // page. Discovery never selects a different model.
                            while ContinuousClock.now < deadline {
                                let revision = try browser.modelChangeRevision(for: session.tabID)
                                let current = try await page(session, action: "discoverModels",
                                    maximumWait: min(.seconds(10), deadline - .now))
                                if current["pending"] as? Bool != true { defaultObservation = current; break }
                                _ = try await waitForChange(sessionToken: session.token, after: revision, until: deadline)
                            }
                            guard ContinuousClock.now < deadline else { throw preparationFailure(session) }
                        }
                        session.selectionEvidence = try validatedSelectionEvidence(defaultObservation, session: session, action: "discoverModels")
                        session.modelSelectionVerified = true
                        _ = try await page(session, action: "verifyModel", maximumWait: min(.seconds(10), deadline - .now))
                        session.state = "ready"
                    } else { session.state = "ready" }
                } else if session.provider.lifecycle == .temporary, !session.temporaryRequested, observed["temporaryActionAvailable"] as? Bool == true {
                    session.temporaryRequested = true
                    _ = try await page(session, action: "enableTemporary")
                }
            }
            guard session.state == "ready" || ContinuousClock.now - session.created < preparationTimeout else {
                throw preparationFailure(session)
            }
            grantGroqFixtureInspectorIfReady(session)
        } else {
            let previouslyCandidate = session.completionCandidate
            session.completionCandidate = false
            try requireLifecycle(observed, session: session)
            guard observed["interrupted"] as? Bool != true else { throw Failure.responseInterrupted }
            if let failureCandidate, failureCandidate == terminalFailureReceipt(session),
               session.currentSubmissionVerified, !session.pendingSubmission,
               session.confirmedUsers == session.sequence,
               observed["modelVerificationPending"] == nil, observed["busy"] as? Bool == false,
               count(observed, "userCount") == session.sequence,
               (session.baseline...session.baseline + 1).contains(count(observed, "responseCount")),
               (observed["text"] as? String)?.isEmpty == true,
               (try? validatedSelectionEvidence(observed, session: session, action: "inspect", logGrokRejection: false)) != nil {
                throw Failure.responseStreamFailed(failureCandidate.reason)
            }
            if session.provider == .chatgpt, observed["responseLoadFailed"] as? Bool == true {
                guard session.submitted, session.firstUserFingerprint != nil, !session.pendingSubmission else {
                    throw Failure.ownershipFailure(.promotionFirstUser)
                }
                // Preserve finite timing from this same admitted inspection.
                // A terminal website error must not discard its observations or
                // require another page read, wait, or Send to diagnose it.
                logResourceTimingDiagnostic(observed["resourceTimingDiagnostic"], session: session, phase: "failure")
                // A completed inline renderer failure can use the server's
                // existing single correction allowance. Require fresh proof
                // for this exact submitted response; diagnostic projections
                // and pending model continuity never authorize recovery.
                func completedRendererFailure(_ value: [String: Any]) -> Bool {
                    value["responseLoadFailed"] as? Bool == true
                        && value["responseFailureKind"] as? String == "renderer"
                        && value["temporary"] as? Bool == true
                        && session.currentSubmissionVerified && !session.pendingSubmission
                        && session.currentSubmission?.sequence == session.sequence
                        && count(value, "userCount") == session.sequence
                        && count(value, "responseCount") == session.baseline + 1
                        && value["busy"] as? Bool == false && value["answerComplete"] as? Bool == true
                }
                if completedRendererFailure(observed), session.modelChoice != nil {
                    var proven = observed
                    if observed["modelVerificationPending"] as? Bool == true {
                        // Completion normally performs this final positive
                        // picker proof. The error bypasses completion, so do
                        // it once here before granting recovery, with the same
                        // absolute deadline and exact failed body recheck.
                        proven = try await page(session, action: "inspect",
                            recheckModelAfterAwait: false, recheckProductAfterAwait: false,
                            allowPendingChatGPTModelVerification: false,
                            maximumWait: min(inspectionTimeout, deadline - .now))
                    }
                    if completedRendererFailure(proven), proven["modelVerificationPending"] == nil,
                       let original = observed["text"] as? String, let current = proven["text"] as? String,
                       original.utf8.elementsEqual(current.utf8),
                       (try? validatedSelectionEvidence(proven, session: session, action: "inspect", logGrokRejection: false)) != nil {
                        await captureArmedRendererFailureDiagnostic(session, deadline: deadline)
                        throw Failure.responseRenderingFailed
                    }
                }
                throw Failure.responseFailed(.chatgpt)
            }
            if observed["qwenCodePayload"] != nil || session.qwenCodePayload != nil {
                return try await pollQwenCodePayload(session,observed:observed,deadline:deadline)
            }
            let response = observed["text"] as? String ?? ""
            guard response.utf8.count <= 220_000 else { throw Failure.responseTooLarge }
            // Renew the idle watchdog only after inspecting the acknowledged submission.
            // A visible generation control also covers reasoning with no new text.
            let growingAnswer = count(observed, "responseCount") > session.baseline
                && response.utf8.count > session.response.utf8.count
            let verifiedGeneration = session.acknowledgedSendSequence == session.sequence
                && session.submitted && session.firstUserFingerprint != nil && !session.pendingSubmission
                && session.confirmedUsers == session.sequence && count(observed, "userCount") == session.sequence
                && (!session.usesSubmissionOwnership || (session.currentSubmissionVerified
                    && session.currentSubmission?.sequence == session.sequence))
                && (Self.firstUserDiagnosticBool(observed["busy"]) == true
                    || (growingAnswer && Self.firstUserDiagnosticBool(observed["answerComplete"]) == false))
            if verifiedGeneration { session.lastVerifiedGeneration = .now }
            if count(observed, "responseCount") > session.baseline,
               count(observed, "userCount") == session.sequence, !session.pendingSubmission, !response.isEmpty {
                if session.usesSubmissionOwnership {
                    guard session.currentSubmissionVerified,
                          session.currentSubmission?.sequence == session.sequence else {
                        logSubmissionFailure(session, action: "inspect", stage: .currentProofMissing, observed: observed)
                        throw Failure.ownershipFailure(.javaScriptSubmission)
                    }
                }
                let isComplete = observed["busy"] as? Bool == false && observed["answerComplete"] as? Bool == true
                let groqSource: GroqCompletionSource?
                if session.provider == .groq, isComplete {
                    guard let source = Self.groqCompletionSource(observed, text: response) else {
                        logGroqResponseFormatFailure(session, observed: observed, stage: .initialCandidate)
                        captureGroqRejectedLiteralCandidate(session, observed: observed, stage: .initialCandidate, deadline: deadline,
                            rejectedAttributeName: groqRejectedAttributeName)
                        throw Failure.responseFormatUnavailable
                    }
                    groqSource = source
                } else { groqSource = nil }
                if !session.profiledFirstPositive {
                    session.profiledFirstPositive = true
                    session.responseProfile?.mark(.firstPositive)
                    logModelNativeLifecycle(session, phase: .firstPositive)
                    // Refill only after the current owned page has produced
                    // text; standby bootstrap can overlap the remaining turn.
                    if session.provider == .chatgpt, chatGPTPrewarmingEnabled {
                        browser.prepareChatGPTInferencePrewarmIfNeeded()
                    }
                }
                let responseChanged = (session.modelVerificationPending || session.provider == .groq
                    ? !session.response.utf8.elementsEqual(response.utf8) : session.response != response)
                    || quietCandidateResponseCount.map { count(observed, "responseCount") != $0 } == true
                    || (groqSource != nil && session.groqCompletionSource != groqSource)
                if responseChanged {
                    if session.profiledFirstCompletionCandidate { session.profileCompletionTransition(.candidateResponseChanged) }
                    session.response = response; session.lastChanged = .now; session.candidateSince = nil
                    if session.provider == .qwen {
                        session.qwenBufferedResponseIsPartial = Self.firstUserDiagnosticBool(observed["busy"]) == true
                            && Self.firstUserDiagnosticBool(observed["answerComplete"]) == false
                    }
                }
                if isComplete {
                    session.groqCompletionSource = groqSource
                    if !session.profiledFirstCompletionCandidate {
                        session.profiledFirstCompletionCandidate = true
                        session.responseProfile?.mark(.firstCompletionCandidate)
                    }
                    // Retain only the finite projection from this owned answer,
                    // alongside the exact response selected for strict parsing.
                    session.responseCodeStructure = nil
                    if let completion = observed["completionEvidence"] as? [String: Any],
                       let structure = completion["codeStructure"] as? [String: Any],
                       let safe = Self.sanitizedCodeStructure(structure),
                       let projected = try? JSONSerialization.jsonObject(with: Data(safe.utf8)) as? [String: Any] {
                        session.responseCodeStructure = projected
                    }
                    if !previouslyCandidate || session.candidateSince == nil {
                        session.candidateSince = .now
                        session.profileCompletionTransition(.completionCandidateArmed)
                    }
                    session.completionCandidate = true
                    let initialCompletionDiagnostic = session.completionMatchDiagnostic
                    let terminalReady = terminalCandidate != nil
                        && terminalCandidate == terminalCompletionReceipt(session)
                        && observed["terminalCompletionMatched"] as? Bool == true
                    let quietReady = session.candidateSince.map {
                        ContinuousClock.now - max($0, session.lastChanged) >= Self.completionQuietInterval
                    } == true
                    if terminalReady || quietReady {
                        if quietReady && !inspectsQuietCompletion { session.responseProfile?.mark(.quietDeadlineReady) }
                        var completionObservation = observed
                        var currentAnswerVerified = true
                        if session.modelVerificationPending {
                            // One full picker proof is permitted only for this
                            // owned completed-answer candidate. The adapter
                            // rechecks the exact answer after its last await;
                            // native generation/route/lineage checks still run.
                            let final: [String: Any]
                            if inspectsQuietCompletion {
                                final = observed
                            } else {
                                session.responseProfile?.mark(.finalFullInspectStart)
                                defer { session.responseProfile?.mark(.finalFullInspectEnd) }
                                final = try await page(session, action: "inspect",
                                    recheckModelAfterAwait: false, recheckProductAfterAwait: false,
                                    allowPendingChatGPTModelVerification: false,
                                    maximumWait: min(inspectionTimeout, session.responseDeadline(idleTimeout: responseTimeout) - .now))
                            }
                            currentAnswerVerified = final["modelVerificationPending"] == nil
                                && (!inspectsQuietCompletion || quietCandidateResponse.map { $0.utf8.elementsEqual(response.utf8) } == true
                                    && quietCandidateResponseCount == count(final, "responseCount"))
                                && final["temporary"] as? Bool == true
                                && final["interrupted"] as? Bool != true
                                && final["responseLoadFailed"] as? Bool != true
                                && final["busy"] as? Bool == false && final["answerComplete"] as? Bool == true
                                && (final["text"] as? String).map({ $0.utf8.elementsEqual(response.utf8) }) == true
                                && count(final, "responseCount") == count(observed, "responseCount")
                                && count(final, "userCount") == session.sequence
                                && session.currentSubmissionVerified && !session.pendingSubmission
                                && (!terminalReady || final["terminalCompletionMatched"] as? Bool == true
                                    && terminalCandidate == terminalCompletionReceipt(session))
                            completionObservation = final
                            if currentAnswerVerified {
                                session.modelVerificationPending = false
                                Self.inspectionLog.info("modelVerification provider=chatgpt sequence=\(session.sequence) phase=final_verified")
                                session.responseCodeStructure = nil
                                if let completion = final["completionEvidence"] as? [String: Any],
                                   let structure = completion["codeStructure"] as? [String: Any],
                                   let safe = Self.sanitizedCodeStructure(structure),
                                   let projected = try? JSONSerialization.jsonObject(with: Data(safe.utf8)) as? [String: Any] {
                                    session.responseCodeStructure = projected
                                }
                            } else {
                                session.completionCandidate = false
                                session.candidateSince = nil
                            }
                        }
                        if currentAnswerVerified, (session.supportsFreshSessionSubmission && session.sequence == 1 || session.retainsClaudeTurn),
                           session.modelChoice != nil {
                            // The adapter's final model await rechecks the same
                            // answer and first user synchronously. Do not reuse
                            // an older answer across native model-only awaits.
                            let final = try await page(session, action: "inspect",
                                recheckModelAfterAwait: false, recheckProductAfterAwait: false,
                                maximumWait: min(inspectionTimeout, session.responseDeadline(idleTimeout: responseTimeout) - .now))
                            currentAnswerVerified = final["temporary"] as? Bool == true
                                && final["interrupted"] as? Bool == false
                                && final["busy"] as? Bool == false && final["answerComplete"] as? Bool == true
                                && (final["text"] as? String).map { $0.utf8.elementsEqual(response.utf8) } == true
                                && count(final, "responseCount") == count(observed, "responseCount")
                                && count(final, "userCount") == session.sequence
                                && !session.pendingSubmission
                            completionObservation = final
                            if !currentAnswerVerified {
                                session.completionCandidate = false
                                session.candidateSince = nil
                            }
                        }
                        var finalGroqRejectedAttributeName: String?
                        if currentAnswerVerified, session.requiresExplicitClear || session.requiresSavedDelete {
                            // Make the optional page-world comparison before the already-required final independent DOM
                            // read. Never stage a result across changed ordinary selection, answer bytes or message IDs.
                            var wireTag: String?
                            if session.qwenMarkerWire?.isCurrent == true, session.responseDeadline(idleTimeout: responseTimeout) - .now > .seconds(2) {
                                wireTag = await compareQwenMarker(session, observed:observed, response:response)
                            }
                            // Saved/cleared sessions' native model recheck also yields. Its model
                            // identity alone cannot preserve an older completed
                            // answer across changed text or resumed streaming.
                            let final = try await page(session, action: "inspect",
                                recheckModelAfterAwait: false, recheckProductAfterAwait: false,
                                groqRejectedAttributeNameSink: session.provider == .groq ? { finalGroqRejectedAttributeName = $0 } : nil,
                                maximumWait: min(inspectionTimeout, session.responseDeadline(idleTimeout: responseTimeout) - .now))
                            currentAnswerVerified = session.lifecycleVerified && observesLifecycle(final, session: session)
                                && final["interrupted"] as? Bool == false
                                && final["busy"] as? Bool == false && final["answerComplete"] as? Bool == true
                                && (final["text"] as? String).map { $0.utf8.elementsEqual(response.utf8) } == true
                                && count(final, "responseCount") == 1
                                && count(final, "responseCount") == count(observed, "responseCount")
                                && count(final, "userCount") == 1 && session.sequence == 1
                                && session.submitted && session.acknowledgedSendSequence == 1 && !session.pendingSubmission
                                && final["firstUserVerified"] as? Bool == true
                                && final["firstUserMarkerVerified"] as? Bool == true
                                && session.firstUserFingerprint != nil
                                && final["firstUserFingerprint"] as? String == session.firstUserFingerprint
                                && (session.requiresSavedDelete
                                    ? session.savedDeleteSubmission?.outboundFingerprint == session.firstUserFingerprint
                                        && session.conversation != nil
                                    : session.explicitClearSubmission?.outboundFingerprint == session.firstUserFingerprint)
                            if currentAnswerVerified, let wireTag, let before = qwenMarkerForm(session,observed),
                               let after = qwenMarkerForm(session,final), before == after, let generation = session.documentGeneration {
                                _ = session.qwenMarkerWire?.stage(wireTag, view:ObjectIdentifier(session.view), ownerToken:session.token, generation:generation)
                            }
                            completionObservation = final
                            if !currentAnswerVerified {
                                session.completionCandidate = false
                                session.candidateSince = nil
                            }
                        }
                        if currentAnswerVerified {
                            if session.provider == .groq {
                                // The final read must keep the same literal
                                // source or the same attached rendered leaf.
                                let finalSource = Self.groqCompletionSource(completionObservation, text: response)
                                guard let groqSource, finalSource == groqSource else {
                                    logGroqResponseFormatFailure(session, observed: completionObservation, stage: .finalReread,
                                        currentSource: finalSource, expectedSource: groqSource)
                                    captureGroqRejectedLiteralCandidate(session, observed: completionObservation, stage: .finalReread, deadline: deadline,
                                        rejectedAttributeName: finalGroqRejectedAttributeName)
                                    throw Failure.responseFormatUnavailable
                                }
                            }
                            // A revoked/changed receipt cannot survive the last
                            // await and publish through the early-completion path.
                            guard !terminalReady || terminalCandidate == terminalCompletionReceipt(session) else {
                                session.completionCandidate = false; session.candidateSince = nil
                                return try snapshot(session)
                            }
                            guard ContinuousClock.now < session.responseDeadline(idleTimeout: responseTimeout) else { throw Failure.deadline }
                            logResourceTimingDiagnostic(completionObservation["resourceTimingDiagnostic"], session: session, phase: "completion")
                            if session.provider == .chatgpt {
                                // A session-bound notice survives the ordinary log level and
                                // distinguishes an actual quiet fallback from missing telemetry.
                                // Diagnostics have no admission authority and contain no page text.
                                let method = terminalReady ? "decoded_terminal" : "quiet_fallback"
                                let initialReason = initialCompletionDiagnostic?.reason ?? "unavailable"
                                let finalReason = session.completionMatchDiagnostic?.reason ?? "unavailable"
                                let route = session.completionMatchDiagnostic?.routeKind ?? "unavailable"
                                let receiptPresent = terminalCompletionReceipt(session) != nil
                                Self.inspectionLog.notice("completionDecision version=1 provider=chatgpt session=\(session.token, privacy: .public) sequence=\(session.sequence) method=\(method, privacy: .public) quietReady=\(quietReady) observerArmed=\(session.completionObserverArmed) initialReceiptPresent=\(terminalCandidate != nil) finalReceiptPresent=\(receiptPresent) initialMatch=\(initialReason, privacy: .public) finalMatch=\(finalReason, privacy: .public) routeKind=\(route, privacy: .public)")
                            }
                            session.freshSubmissionCompletion = freshSubmissionCompletion(session, observation: completionObservation)
                            if session.provider == .claude, let proof = session.freshSubmissionCompletion,
                               let evidence = completionObservation["completionEvidence"] as? [String: Any],
                               let structure = evidence["codeStructure"] as? [String: Any],
                               let diagnostic = Self.claudeUnknownLiteralEnvelopeFields(structure) {
                                Self.inspectionLog.notice("claudeUnknownLiteralEnvelope version=1 session=\(session.token.lowercased(), privacy: .public) generation=\(proof.binding.generation.uuidString.lowercased(), privacy: .public) sequence=\(session.sequence) \(diagnostic, privacy: .public)")
                            }
                            if let groqSource {
                                let proof = completedGroqReplyProof(session, observation: completionObservation, source: groqSource)
                                if case .renderedMessage = groqSource, proof == nil {
                                    logGroqResponseFormatFailure(session, observed: completionObservation, stage: .nativeProof)
                                    throw Failure.responseFormatUnavailable
                                }
                                session.groqCompletedReplyProof = proof
                            }
                            session.state = "complete"
                            browser.revokeChatGPTResponseCompletion(tabID: session.tabID, ownerToken: session.token)
                            session.responseProfile?.mark(.transportComplete)
                            logModelNativeLifecycle(session, phase: .completion)
                            // Freeze the ordinary accepted response before an
                            // optional diagnostic read can yield. The read has
                            // no authority to amend this completed snapshot.
                            let completedResponse = try snapshot(session)
                            let diagnosticGeneration = session.documentGeneration
                            let diagnosticURL = session.view.url
                            let diagnosticSequence = session.sequence
                            if await captureArmedRendererSuccessDiagnostic(session, deadline: deadline) {
                                // The optional read cannot make a proof survive
                                // cancellation or a changed native owner/document.
                                try Task.checkCancellation()
                                try checkProviderGate(session)
                                guard sessions[session.token] === session,
                                      browser.webView(for: session.tabID) === session.view else { throw Failure.staleSession }
                                guard browser.documentGeneration(for: session.tabID) == diagnosticGeneration else {
                                    throw Failure.ownershipFailure(.documentGenerationAfter)
                                }
                                guard session.view.url == diagnosticURL else { throw Failure.ownershipFailure(.routeAfter) }
                                guard session.state == "complete", session.sequence == diagnosticSequence,
                                      session.currentSubmissionVerified, !session.pendingSubmission,
                                      session.currentSubmission?.sequence == diagnosticSequence else {
                                    throw Failure.ownershipFailure(.javaScriptSubmission)
                                }
                            }
                            return completedResponse
                        }
                    }
                }
            }
            if !session.completionCandidate {
                if previouslyCandidate { session.profileCompletionTransition(.completionCandidateLost) }
                session.candidateSince = nil
                if case .renderedMessage? = session.groqCompletionSource { session.response = "" }
                session.groqCompletionSource = nil
            }
            guard session.state == "complete" || ContinuousClock.now < session.responseDeadline(idleTimeout: responseTimeout) else {
                throw Failure.deadline
            }
            return try snapshot(session, verifiedGeneration: verifiedGeneration)
        }
        return try snapshot(session)
    }

    private func logInspection(_ observed: [String: Any], session: Session) {
        if session.provider == .chatgpt, session.state == "running",
           browser.webView(for: session.tabID) === session.view,
           let generation = browser.documentGeneration(for: session.tabID),
           generation == (session.documentGeneration ?? session.initialDocumentGeneration) {
            // Cache only finite facts from an already completed native inspect.
            // No page text, URLs or IDs enter this diagnostic-only record.
            session.responseProgressInspection = Self.sanitizedResponseProgressInspection(observed).map {
                .init(sequence: session.sequence, generation: generation, fields: $0,
                      responseNotice: Self.sanitizedResponseNoticeDiagnostic(observed["responseNoticeDiagnostic"]),
                      answerScope: Self.sanitizedAnswerScopeDiagnostic(observed["answerScopeDiagnostic"]),
                      rendererGuard: Self.responseRendererGuardDiagnostic(observed))
            }
        }
        if let raw = observed["quotaDiagnostic"] as? String {
            logQuotaDiagnostic(raw, session: session, action: "inspect")
        }
        let evidence = observed["completionEvidence"] as? [String: Any] ?? [:]
        let responseCount = count(observed, "responseCount")
        if session.provider == .claude, !session.isDiscovery, session.submitted,
           session.state == "running", session.acknowledgedSendSequence == session.sequence,
           sessions[session.token] === session, browser.webView(for: session.tabID) === session.view,
           browser.documentGeneration(for: session.tabID) == (session.documentGeneration ?? session.initialDocumentGeneration),
           responseCount > session.baseline,
           let records = Self.sanitizedClaudeCompletionStructure(evidence["claudeCompletionStructure"], provider: session.provider),
           session.claudeCompletionDiagnosticLog.admit(records.joined(separator: "\n"), sequence: session.sequence,
               busy: Self.firstUserDiagnosticBool(observed["busy"]), complete: Self.firstUserDiagnosticBool(observed["answerComplete"]) == true) {
            let busy = Self.firstUserDiagnosticBool(observed["busy"]).map { $0 ? "true" : "false" } ?? "unknown"
            for record in records {
                Self.inspectionLog.info("claudeCompletionShape sequence=\(session.sequence) responses=\(responseCount) busy=\(busy, privacy: .public) \(record, privacy: .public)")
                #if DEBUG
                claudeCompletionDiagnosticsObserverForTesting?(record)
                #endif
            }
        }
        if observed["answerComplete"] as? Bool == true,
           !(observed["text"] as? String ?? "").isEmpty,
           session.loggedCodeSequence != session.sequence || session.loggedCodeResponseCount != responseCount,
           let structure = evidence["codeStructure"] as? [String: Any],
           let safe = Self.sanitizedCodeStructure(structure) {
            session.loggedCodeSequence = session.sequence
            session.loggedCodeResponseCount = responseCount
            Self.inspectionLog.info("codeStructure sequence=\(session.sequence) responses=\(responseCount) \(safe, privacy: .public)")
        }
        if let raw = observed["debugStructure"] as? String, raw.utf8.count <= 8_192,
           !session.loggedReadinessStages.contains(session.temporaryRequested),
           let safe = Self.sanitizedReadinessStructure(raw, provider: session.provider) {
            session.loggedReadinessStages.insert(session.temporaryRequested)
            Self.inspectionLog.info("readiness \(safe, privacy: .public)")
        }
        if !session.loggedStructure, count(observed, "responseCount") == 0 || count(observed, "userCount") == 0,
           let structure = observed["debugStructure"] as? String, !structure.isEmpty, structure.utf8.count <= 8_192,
           let metadata = try? JSONSerialization.jsonObject(with: Data(structure.utf8)) as? [String: Any],
           let copies = metadata["copies"] as? [[String: Any]], !copies.isEmpty {
            session.loggedStructure = true
            Self.inspectionLog.info("structure \(structure, privacy: .public)")
        }
        let signature = InspectionSignature(responses: count(observed, "responseCount"), users: count(observed, "userCount"),
            sequence: session.sequence, textBytes: (observed["text"] as? String ?? "").utf8.count,
            pending: session.pendingSubmission, busy: observed["busy"] as? Bool ?? false,
            answerComplete: observed["answerComplete"] as? Bool ?? false, ownershipPending: observed["ownershipPending"] as? Bool ?? false,
            composer: observed["composer"] as? Bool ?? false, temporary: observed["temporary"] as? Bool ?? false,
            temporaryActionAvailable: observed["temporaryActionAvailable"] as? Bool ?? false,
            modernMarkers: count(evidence, "modernMarkers"), logicalAnswers: count(evidence, "logicalAnswers"),
            scopedCopies: count(evidence, "scopedCopies"), enabledCopies: count(evidence, "enabledCopies"), depth: count(evidence, "depth"))
        guard signature != session.lastInspection else { return }
        session.lastInspection = signature
        Self.inspectionLog.info("inspection responses=\(signature.responses) users=\(signature.users) sequence=\(signature.sequence) pending=\(signature.pending) busy=\(signature.busy) answerComplete=\(signature.answerComplete) textBytes=\(signature.textBytes) ownershipPending=\(signature.ownershipPending) composer=\(signature.composer) temporary=\(signature.temporary) temporaryActionAvailable=\(signature.temporaryActionAvailable) modernMarkers=\(signature.modernMarkers) logicalAnswers=\(signature.logicalAnswers) scopedCopies=\(signature.scopedCopies) enabledCopies=\(signature.enabledCopies) depth=\(signature.depth)")
    }

    /// Closed completion-landmark metadata only. It cannot authorize a response
    /// and intentionally distinguishes an absent scope from observed zero counts.
    static func sanitizedClaudeCompletionStructure(_ raw: Any?, provider: Provider) -> [String]? {
        let flags = ["answerPresent", "messagePresent", "articlePresent"]
        let counts = ["articleAssistantDescendants", "articleReplyBodies", "articleActionBars",
            "articleCopyTestIDButtons", "articleCopyLabelButtons", "articleExactCopyButtons",
            "articleVisibleCopies", "articleEnabledCopies"]
        let keys = Set(flags + counts + ["kind", "messageStreamingState", "articleIsMessage", "ancestors"])
        guard provider == .claude, let source = raw as? [String: Any], Set(source.keys) == keys,
              source["kind"] as? String == "claude_completion_shape_v1" else { return nil }
        var safe: [String: Any] = ["kind": "claude_completion_shape_v1"]
        for key in flags {
            guard let value = firstUserDiagnosticBool(source[key]) else { return nil }
            safe[key] = value
        }
        let answer = safe["answerPresent"] as? Bool == true
        let message = safe["messagePresent"] as? Bool == true
        let article = safe["articlePresent"] as? Bool == true
        guard answer || (!message && !article) else { return nil }
        if message {
            guard let value = source["messageStreamingState"] as? String,
                  ["absent", "true", "false", "other"].contains(value) else { return nil }
            safe["messageStreamingState"] = value
        } else {
            guard source["messageStreamingState"] is NSNull else { return nil }
            safe["messageStreamingState"] = NSNull()
        }
        if article {
            guard let same = firstUserDiagnosticBool(source["articleIsMessage"]), !same || message else { return nil }
            safe["articleIsMessage"] = same
            var values: [String: Int64] = [:]
            for key in counts {
                guard let value = ComputerToolArgumentContract.exactInt64(source[key]), (0...1_000).contains(value) else { return nil }
                values[key] = value
                safe[key] = value
            }
            guard let enabled = values["articleEnabledCopies"], let visible = values["articleVisibleCopies"],
                  let exact = values["articleExactCopyButtons"], let testID = values["articleCopyTestIDButtons"],
                  let label = values["articleCopyLabelButtons"], enabled <= visible, visible <= exact,
                  exact <= testID, exact <= label else { return nil }
        } else {
            for key in counts + ["articleIsMessage"] {
                guard source[key] is NSNull else { return nil }
                safe[key] = NSNull()
            }
        }
        guard let ancestors = source["ancestors"] as? [[String: Any]], ancestors.count <= 4,
              answer || ancestors.isEmpty else { return nil }
        let ancestorCounts = ["assistantDescendants", "replyBodyDescendants", "actionBars",
            "copyTestIDButtons", "copyLabelButtons", "exactCopyButtons"]
        let ancestorKeys = Set(ancestorCounts + ["depth", "tag", "role", "isAssistantMessage"])
        var shapes = [safe]
        for (index, ancestor) in ancestors.enumerated() {
            guard Set(ancestor.keys) == ancestorKeys,
                  ComputerToolArgumentContract.exactInt64(ancestor["depth"]) == Int64(index + 1),
                  let tag = ancestor["tag"] as? String,
                  ["div", "section", "article", "main", "form", "body", "html", "other"].contains(tag),
                  let role = ancestor["role"] as? String,
                  ["none", "article", "group", "main", "log", "feed", "region", "presentation", "other"].contains(role),
                  let isMessage = firstUserDiagnosticBool(ancestor["isAssistantMessage"]),
                  !["body", "html"].contains(tag) || index == ancestors.count - 1 else { return nil }
            var row: [String: Any] = ["kind": "claude_completion_ancestor_v1", "depth": index + 1,
                "tag": tag, "role": role, "isAssistantMessage": isMessage]
            var values: [String: Int64] = [:]
            for key in ancestorCounts {
                guard let value = ComputerToolArgumentContract.exactInt64(ancestor[key]), (0...1_000).contains(value) else { return nil }
                values[key] = value
                row[key] = value
            }
            guard let exact = values["exactCopyButtons"], let testID = values["copyTestIDButtons"],
                  let label = values["copyLabelButtons"], exact <= testID, exact <= label else { return nil }
            shapes.append(row)
        }
        // Separate short records avoid Unified Logging truncation. The budget
        // applies to the whole observation, never separately to each ancestor.
        var records: [String] = []
        for shape in shapes {
            guard let data = try? JSONSerialization.data(withJSONObject: shape, options: .sortedKeys), data.count <= 960 else { return nil }
            records.append(String(decoding: data, as: UTF8.self))
        }
        return records
    }

    /// Missing optional observations remain unknown. Malformed values cannot
    /// become false/zero, and oversized text is represented only by a sentinel.
    static func sanitizedResponseProgressInspection(_ observed: [String: Any]) -> [String: Any]? {
        var safe: [String: Any] = [:]
        for key in ["responseCount", "userCount"] {
            guard let value = ComputerToolArgumentContract.exactInt64(observed[key]),
                  (0...10_000).contains(value) else { return nil }
            safe[key] = value
        }
        for key in ["busy", "answerComplete", "responseLoadFailed"] {
            guard let raw = observed[key] else { safe[key] = NSNull(); continue }
            guard let value = firstUserDiagnosticBool(raw) else { return nil }
            safe[key] = value
        }
        if let raw = observed["text"] {
            guard let text = raw as? String else { return nil }
            let bytes = text.utf8.prefix(220_001).count
            safe["textBytes"] = bytes
            safe["textBytesLimitExceeded"] = bytes > 220_000
        } else {
            safe["textBytes"] = NSNull()
            safe["textBytesLimitExceeded"] = NSNull()
        }
        return safe
    }

    /// Synchronous terminal diagnostics only: never evaluate the page, wait,
    /// authorize a response or influence the original failure/cleanup path.
    private func logResponseProgressFailure(_ session: Session, cause: String) {
        guard session.provider == .chatgpt, !session.isDiscovery,
              session.state == "running", session.submitted,
              sessions[session.token] === session, !session.responseProgressEmitted,
              (1...10_000).contains(session.sequence), (0...10_000).contains(session.confirmedUsers),
              ["response_deadline", "cancelled", "request_error"].contains(cause) else { return }
        session.responseProgressEmitted = true
        let viewCurrent = browser.webView(for: session.tabID) === session.view
        let generation = browser.documentGeneration(for: session.tabID)
        let documentCurrent = viewCurrent && generation == (session.documentGeneration ?? session.initialDocumentGeneration)
        let cached = session.responseProgressInspection
        let inspectionCurrent = documentCurrent && cached?.sequence == session.sequence && cached?.generation == generation
        let lastInspection: Any
        if inspectionCurrent, let cached { lastInspection = cached.fields } else { lastInspection = NSNull() }
        let record: [String: Any] = ["kind": "chatgpt_response_progress_v1", "phase": "failure", "cause": cause,
            "sequence": session.sequence, "confirmedUsers": session.confirmedUsers,
            "pendingSubmission": session.pendingSubmission, "currentSubmissionVerified": session.currentSubmissionVerified,
            "modelSelectionVerified": session.modelSelectionVerified, "modelEvidencePresent": session.selectionEvidence != nil,
            "ownedViewCurrent": viewCurrent, "ownedDocumentCurrent": documentCurrent,
            "lastInspectionAvailable": inspectionCurrent,
            "lastInspection": lastInspection]
        guard let bytes = try? JSONSerialization.data(withJSONObject: record, options: .sortedKeys),
              bytes.count <= 768 else { return }
        let safe = String(decoding: bytes, as: UTF8.self)
        #if DEBUG
        responseProgressDiagnosticObserverForTesting?(safe)
        #endif
        Self.inspectionLog.error("responseProgressDiagnostic provider=chatgpt sequence=\(session.sequence) phase=failure \(safe, privacy: .public)")
        let observer: Any
        if documentCurrent, let generation {
            observer = browser.chatGPTResponseObserverDiagnostic(tabID: session.tabID, view: session.view,
                ownerToken: session.token, generation: generation, sequence: session.sequence).map { $0 as Any } ?? NSNull()
        } else { observer = NSNull() }
        let completionRecord: [String: Any] = ["kind": "chatgpt_completion_observer_v1",
            "sequence": session.sequence, "armed": session.completionObserverArmed, "observation": observer]
        if let bytes = try? JSONSerialization.data(withJSONObject: completionRecord, options: .sortedKeys), bytes.count <= 512 {
            let safe = String(decoding: bytes, as: UTF8.self)
            #if DEBUG
            completionObserverDiagnosticObserverForTesting?(safe)
            #endif
            Self.inspectionLog.error("completionObserverDiagnostic provider=chatgpt sequence=\(session.sequence) phase=failure \(safe, privacy: .public)")
        }
        // Same admitted read and exact current generation as the progress cache.
        // Separate metadata keeps response-progress-v1 and error policy unchanged.
        if inspectionCurrent, let notice = cached?.responseNotice {
            Self.inspectionLog.error("responseNoticeDiagnostic provider=chatgpt sequence=\(session.sequence) phase=failure \(notice, privacy: .public)")
        }
        if inspectionCurrent, let scope = cached?.answerScope {
            Self.inspectionLog.error("answerScopeDiagnostic provider=chatgpt sequence=\(session.sequence) phase=failure \(scope, privacy: .public)")
        }
        if inspectionCurrent, let renderer = cached?.rendererGuard {
            #if DEBUG
            rendererGuardDiagnosticObserverForTesting?(renderer)
            #endif
            Self.inspectionLog.error("rendererGuardDiagnostic provider=chatgpt sequence=\(session.sequence) phase=failure \(renderer, privacy: .public)")
        }
    }

    /// Only the existing finite renderer projection from the admitted read;
    /// response bodies, class names and other code-structure fields stay out.
    private static func responseRendererGuardDiagnostic(_ observed: [String: Any]) -> String? {
        guard let completion = observed["completionEvidence"] as? [String: Any],
              let structure = completion["codeStructure"] as? [String: Any],
              let raw = structure["rendererGuard"], let safe = sanitizedRendererGuardDiagnostic(raw),
              let bytes = try? JSONSerialization.data(withJSONObject: safe, options: .sortedKeys) else { return nil }
        return String(decoding: bytes, as: UTF8.self)
    }

    /// The fixed adapter's fresh quota receipt can pin an empty initial
    /// document for cleanup, without accepting readiness or message lineage.
    static func validFreshQuotaAbort(_ value: [String: Any], provider: Provider, expectedURL: URL, currentURL: URL) -> Bool {
        guard provider == .claude,
              Set(value.keys) == ["error", "freshQuotaAbort", "url", "userCount", "responseCount"],
              value["error"] as? String == "website_usage_limit",
              let receipt = value["freshQuotaAbort"] as? NSNumber,
              CFGetTypeID(receipt) == CFBooleanGetTypeID(), receipt.boolValue,
              let rawURL = value["url"] as? String, rawURL == expectedURL.absoluteString, rawURL == currentURL.absoluteString,
              provider.acceptsUnboundStart(currentURL) else { return false }
        for key in ["userCount", "responseCount"] {
            guard let number = value[key] as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID(),
                  number.doubleValue == 0 else { return false }
        }
        return true
    }

    /// Diagnostic metadata has no authority. Project only bounded counts,
    /// booleans and selector names; never log arbitrary text, IDs or URLs.
    static func sanitizedQuotaStructure(_ raw: String, provider: Provider) -> String? {
        guard provider == .claude, raw.utf8.count <= 8_192,
              let value = try? JSONSerialization.jsonObject(with: Data(raw.utf8)) as? [String: Any],
              value["kind"] as? String == "quota_structure", value["provider"] as? String == "claude" else { return nil }
        func boundedCount(_ source: [String: Any], _ key: String, limit: Int = 1_000) -> Int? {
            guard let number = source[key] as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID(),
                  number.doubleValue.isFinite, number.doubleValue >= 0, number.doubleValue <= Double(limit),
                  number.doubleValue.rounded() == number.doubleValue else { return nil }
            return number.intValue
        }
        func flag(_ source: [String: Any], _ key: String) -> Bool? {
            guard let number = source[key] as? NSNumber, CFGetTypeID(number) == CFBooleanGetTypeID() else { return nil }
            return number.boolValue
        }
        func shape(_ source: [String: Any]) -> [String: Any]? {
            let tags = ["a", "button", "div", "span", "h1", "h2", "h3", "h4", "h5", "h6", "p", "section", "main", "body", "html", "dialog", "other"]
            guard let tag = source["tag"] as? String,
                  let rectCount = boundedCount(source, "rectCount"),
                  let display = source["display"] as? String, ["none", "contents", "other"].contains(display),
                  let visibility = source["visibility"] as? String, ["visible", "hidden", "collapse", "other"].contains(visibility) else { return nil }
            var result: [String: Any] = ["tag": tags.contains(tag) ? tag : "other", "rectCount": rectCount,
                                         "display": display, "visibility": visibility]
            for key in ["strictVisible", "physicalVisible", "inertAncestor", "ariaHiddenAncestor"] {
                guard let boolean = flag(source, key) else { return nil }
                result[key] = boolean
            }
            return result
        }
        var safe: [String: Any] = ["kind": "quota_structure", "provider": "claude"]
        let sections: [(String, Int, [String], [String])] = [
            ("headings", 4, ["spacedClock", "joinedClock"], []),
            ("controls", 8, ["roleButton", "ariaLabelPresent", "ariaUpgradeExact", "ariaDismissExact",
                              "textUpgradeExact", "textDismissExact", "upgradeEdgePrivateUse", "dismissEdgePrivateUse", "hasUnknownLabelText"], ["privateUseCount"]),
            ("popupAncestors", 8, ["containsMessages"], ["depth", "buttonCount", "roleButtonCount", "anchorCount", "upgradeExactCount", "dismissExactCount"]),
            ("support", 4, ["labelExact", "labelKnownSuffix"], []),
            ("bannerParents", 4, ["spacedClock", "joinedClock", "supportDirect"], []),
        ]
        for (key, limit, flags, counts) in sections {
            guard let nodes = value[key] as? [[String: Any]], nodes.count <= limit else { return nil }
            var projected: [[String: Any]] = []
            for node in nodes {
                guard var result = shape(node) else { return nil }
                for name in flags {
                    guard let boolean = flag(node, name) else { return nil }
                    result[name] = boolean
                }
                for name in counts {
                    guard let count = boundedCount(node, name, limit: name == "depth" ? 7 : 1_000) else { return nil }
                    result[name] = count
                }
                if key == "bannerParents" {
                    guard let children = node["children"] as? [String], children.count <= 8,
                          children.allSatisfy({ ["text", "support", "element", "other"].contains($0) }) else { return nil }
                    result["children"] = children
                }
                projected.append(result)
            }
            safe[key] = projected
        }
        guard let mode = value["mode"] as? [String: Any] else { return nil }
        var counts: [String: Int] = [:]
        for key in ["headerTotal", "headerVisible", "headerPhysical", "exitTotal", "exitVisible", "exitPhysical"] {
            guard let count = boundedCount(mode, key) else { return nil }
            counts[key] = count
        }
        safe["mode"] = counts
        if let rawOutcome = value["resetCardOutcome"] {
            let outcomes: Set<String> = ["route_ineligible", "button_scan_limit", "authored_content", "picker_guard",
                "send_guard", "editor_guard", "editor_nonempty", "offer_missing_or_ambiguous", "about_missing_or_ambiguous",
                "offer_absent", "offer_disabled", "offer_hidden", "offer_ambiguous", "offer_alternate_role",
                "offer_alternate_label_source", "matched_after_menu",
                "about_not_closed_popup", "card_scope", "card_controls", "card_links", "copy_unavailable", "copy_mismatch"]
            guard let outcome = rawOutcome as? String, outcomes.contains(outcome) else { return nil }
            safe["resetCardOutcome"] = outcome
        }
        if let rawReason = value["resetCardControlReason"] {
            guard safe["resetCardOutcome"] as? String == "card_controls", let reason = rawReason as? String,
                  ["no_canonical_scope", "control_count", "active_control", "accessory"].contains(reason) else { return nil }
            safe["resetCardControlReason"] = reason
        }
        if let rawProof = value["temporaryProof"] {
            if rawProof is NSNull {
                safe["temporaryProof"] = NSNull()
            } else {
                let keys: Set<String> = ["kind", "action", "quotaObservationSource", "quotaPopupCount", "quotaBannerCount", "quotaSurfaceCount",
                    "bannerUpgradeLinkCount", "physicalMode", "separatePhysicalDialog", "eligibleExitCount",
                    "eligibleHeaderCount", "incognitoQuery", "verified", "reason"]
                guard let proof = rawProof as? [String: Any], Set(proof.keys) == keys,
                      proof["kind"] as? String == "claude_temporary_proof_v1",
                      let rawAction = proof["action"] as? String, let action = quotaDiagnosticAction(rawAction),
                      let observationSource = proof["quotaObservationSource"] as? String,
                      ["stop_check", "preceding_check", "not_evaluated"].contains(observationSource),
                      let reason = proof["reason"] as? String,
                      ["multiple_quota_surfaces", "separate_dialog", "incognito_query", "exit_count", "header_count", "verified"].contains(reason)
                else { return nil }
                var projected: [String: Any] = ["kind": "claude_temporary_proof_v1", "action": action,
                                              "quotaObservationSource": observationSource, "reason": reason]
                for (key, limit) in [("quotaPopupCount", 1), ("quotaBannerCount", 1), ("quotaSurfaceCount", 2),
                                     ("bannerUpgradeLinkCount", 1_000), ("eligibleExitCount", 1_000), ("eligibleHeaderCount", 1_000)] {
                    if proof[key] is NSNull { projected[key] = NSNull() }
                    else {
                        guard let count = boundedCount(proof, key, limit: limit) else { return nil }
                        projected[key] = count
                    }
                }
                for key in ["physicalMode", "verified", "separatePhysicalDialog", "incognitoQuery"] {
                    if ["separatePhysicalDialog", "incognitoQuery"].contains(key), proof[key] is NSNull { projected[key] = NSNull() }
                    else {
                        guard let boolean = flag(proof, key) else { return nil }
                        projected[key] = boolean
                    }
                }
                safe["temporaryProof"] = projected
            }
        }
        guard let bytes = try? JSONSerialization.data(withJSONObject: safe, options: .sortedKeys), bytes.count <= 8_192 else { return nil }
        return String(decoding: bytes, as: UTF8.self)
    }

    static func quotaStructureDiagnosticRecords(_ raw: String, provider: Provider) -> [String]? {
        guard let safe = sanitizedQuotaStructure(raw, provider: provider),
              var summary = try? JSONSerialization.jsonObject(with: Data(safe.utf8)) as? [String: Any] else { return nil }
        var records: [[String: Any]] = []
        for section in ["headings", "controls", "popupAncestors", "support", "bannerParents"] {
            let nodes = summary.removeValue(forKey: section) as? [[String: Any]] ?? []
            records += nodes.enumerated().map { ["section": section, "index": $0.offset, "node": $0.element] }
        }
        if let proof = summary.removeValue(forKey: "temporaryProof") {
            records.insert(["section": "temporaryProof", "proof": proof], at: 0)
        }
        var result: [String] = []
        for record in [summary] + records {
            guard let bytes = try? JSONSerialization.data(withJSONObject: record, options: .sortedKeys), bytes.count <= 960 else { return nil }
            result.append(String(decoding: bytes, as: UTF8.self))
        }
        return result
    }

    static func quotaDiagnosticAction(_ action: String) -> String? {
        ["inspect", "enableTemporary", "prepare", "insert", "sendReady", "submit", "stop",
         "discoverModels", "selectModel", "modelDiagnostic", "verifyModel"].contains(action) ? action : nil
    }

    private func logQuotaDiagnostic(_ raw: String, session: Session, action: String, force: Bool = false) {
        guard let safeAction = Self.quotaDiagnosticAction(action),
              let records = Self.quotaStructureDiagnosticRecords(raw, provider: session.provider),
              session.quotaDiagnosticLog.admit(records, action: safeAction, force: force, discovery: session.isDiscovery) else { return }
        for (index, record) in records.enumerated() {
            Self.inspectionLog.error("quotaStructure action=\(safeAction, privacy: .public) sequence=\(session.sequence) index=\(index) discovery=\(session.isDiscovery) \(record, privacy: .public)")
        }
    }

    static func sanitizedReadinessStructure(_ raw: String, provider: Provider) -> String? {
        guard raw.utf8.count <= 8_192,
              let value = try? JSONSerialization.jsonObject(with: Data(raw.utf8)) as? [String: Any],
              value["kind"] as? String == "provider_readiness", value["provider"] as? String == provider.rawValue else { return nil }
        func node(_ source: [String: Any], descendants: Bool) -> [String: Any]? {
            guard let tag = source["tag"] as? String,
                  tag.range(of: #"^[a-z][a-z0-9-]{0,31}$"#, options: .regularExpression) != nil,
                  let classes = source["classes"] as? [String], classes.count <= 6,
                  classes.allSatisfy({ $0.range(of: #"^[A-Za-z0-9_-]{1,48}$"#, options: .regularExpression) != nil }),
                  let length = source["textLength"] as? Int, (0...220_001).contains(length) else { return nil }
            var safe: [String: Any] = ["tag": tag, "classes": classes, "textLength": length]
            for key in ["visible", "excluded", "initialExact", "activeExact", "initialTitle", "initialContained", "activeContained", "supportLink", "noHistory"] {
                if let flag = source[key] as? Bool { safe[key] = flag }
            }
            if descendants, let leaves = source["exactDescendants"] as? [[String: Any]] {
                guard leaves.count <= 4 else { return nil }
                let projected = leaves.compactMap { node($0, descendants: false) }
                guard projected.count == leaves.count else { return nil }
                safe["exactDescendants"] = projected
            }
            return safe
        }
        guard let nodes = value["nodes"] as? [[String: Any]], nodes.count <= 12 else { return nil }
        let projected = nodes.compactMap { node($0, descendants: true) }
        guard projected.count == nodes.count else { return nil }
        var safe: [String: Any] = ["kind": "provider_readiness", "provider": provider.rawValue, "nodes": projected]
        for key in ["composer", "toggle", "exit"] {
            guard let counts = value[key] as? [String: Any] else { return nil }
            var bounded: [String: Int] = [:]
            for name in ["total", "visible", "enabled"] {
                guard let count = counts[name] as? Int, (0...1_000).contains(count) else { return nil }
                bounded[name] = count
            }
            safe[key] = bounded
        }
        guard let bytes = try? JSONSerialization.data(withJSONObject: safe, options: .sortedKeys), bytes.count <= 8_192 else { return nil }
        return String(data: bytes, encoding: .utf8)
    }

    /// Only the finite shape of a valid literal body at Claude's existing fallback boundary.
    nonisolated static func claudeUnknownLiteralEnvelopeFields(_ structure: [String: Any]) -> String? {
        guard ComputerToolArgumentContract.exactInt64(structure["preCount"]) == 1,
              ComputerToolArgumentContract.exactInt64(structure["codeCount"]) == 1,
              firstUserDiagnosticBool(structure["literalCodeValidJSON"]) == true,
              structure["literalCodeKnownEnvelopeType"] as? String == "unknown",
              structure["selectedExtraction"] as? String == "rendered_fallback",
              structure["extractionReason"] as? String == "unknown_envelope_type",
              structure["isolatedJSONCodeBlock"] is NSNull,
              let packet = structure["unknownLiteralEnvelope"] as? [String: Any],
              Set(packet.keys) == ["rootKind", "typeClass", "knownKeys", "unknownKeyCount"],
              let root = packet["rootKind"] as? String, ["object", "array", "null", "string", "number", "bool"].contains(root),
              let type = packet["typeClass"] as? String, let keys = packet["knownKeys"] as? [String],
              let unknown = ComputerToolArgumentContract.exactInt64(packet["unknownKeyCount"]), (0...220_000).contains(unknown)
        else { return nil }
        let keyOrder = ["type", "text", "phase", "calls", "commentary", "tool_calls", "message", "answer", "output", "result", "content"]
        let keySet = Set(keys)
        guard keys == keyOrder.filter(keySet.contains) else { return nil }
        if root == "object" {
            guard ["missing", "non_string", "other_string"].contains(type),
                  keySet.contains("type") == (type != "missing") else { return nil }
        } else {
            guard type == "not_applicable", keys.isEmpty, unknown == 0 else { return nil }
        }
        let labels = keys.isEmpty ? "none" : keys.joined(separator: ",")
        return "root=\(root) type=\(type) knownKeys=\(labels) unknownKeys=\(unknown)"
    }

    nonisolated static func sanitizedCodeStructure(_ source: [String: Any]) -> String? {
        func integer(_ value: Any?, limit: Int) -> Int? {
            guard let number = value as? NSNumber,
                  CFGetTypeID(number) != CFBooleanGetTypeID(),
                  let exact = Int(exactly: number.doubleValue), (0...limit).contains(exact) else { return nil }
            return exact
        }
        // A distinct finite Groq profile variant, diagnostic only. Never treat
        // its reason as literal text, model proof or response/cleanup authority.
        if source["kind"] as? String == "groq_literal_profile_v1" {
            let reasons: Set<String> = ["absent_answer", "pre_count", "code_count", "outer_parent", "wrapper_tag",
                "wrapper_parent", "code_parent", "language_json", "code_hidden", "outer_children", "wrapper_children",
                "inner_children", "chrome_tag", "chrome_classes", "chrome_hidden", "chrome_children", "chrome_icon_tag",
                "chrome_icon_label", "chrome_text", "outside_content", "outside_scan_limit", "accepted_literal_code"]
            guard Set(source.keys) == ["kind", "reason", "preCount", "codeCount", "scanCount"],
                  source["kind"] as? String == "groq_literal_profile_v1",
                  let reason = source["reason"] as? String, reasons.contains(reason),
                  integer(source["preCount"], limit: 64) != nil, integer(source["codeCount"], limit: 64) != nil,
                  integer(source["scanCount"], limit: 10_001) != nil,
                  let bytes = try? JSONSerialization.data(withJSONObject: source, options: [.sortedKeys]), bytes.count <= 512 else { return nil }
            return String(data: bytes, encoding: .utf8)
        }
        var safe: [String: Any] = [:]
        for key in ["preCount", "codeCount", "codeTextLength", "outsideTextLength"] {
            let limit = key.hasSuffix("Length") ? 220_001 : 1_000
            guard let count = integer(source[key], limit: limit) else { return nil }
            safe[key] = count
        }
        guard let truncated = source["outsideTruncated"] as? NSNumber,
              CFGetTypeID(truncated) == CFBooleanGetTypeID(),
              let tags = source["preParentTags"] as? [String], tags.count <= 3,
              tags.allSatisfy({ $0.range(of: #"^[a-z][a-z0-9-]{0,31}$"#, options: .regularExpression) != nil }) else { return nil }
        safe["outsideTruncated"] = truncated.boolValue
        safe["preParentTags"] = tags
        if let valid = source["literalCodeValidJSON"] {
            guard valid is NSNull || CFGetTypeID(valid as CFTypeRef) == CFBooleanGetTypeID() else { return nil }
            safe["literalCodeValidJSON"] = valid
        }
        if let repeated = source["repeatedIdenticalToolCalls"] {
            guard repeated is NSNull || CFGetTypeID(repeated as CFTypeRef) == CFBooleanGetTypeID() else { return nil }
            safe["repeatedIdenticalToolCalls"] = repeated
        }
        if let isolated = source["isolatedJSONCodeBlock"] {
            guard isolated is NSNull || CFGetTypeID(isolated as CFTypeRef) == CFBooleanGetTypeID() else { return nil }
            safe["isolatedJSONCodeBlock"] = isolated
        }
        if let known = source["literalCodeKnownEnvelopeType"] {
            guard known is NSNull || ["message", "tool_calls", "unknown"].contains(known as? String ?? "") else { return nil }
            safe["literalCodeKnownEnvelopeType"] = known
        }
        if let extraction = source["selectedExtraction"] {
            guard ["raw_code", "rendered_fallback", "literal_dil"].contains(extraction as? String ?? "") else { return nil }
            safe["selectedExtraction"] = extraction
        }
        if let reason = source["extractionReason"] {
            guard ["absent_answer", "missing_pre", "multiple_pre", "missing_code", "multiple_code",
                   "oversized_code", "invalid_json", "unknown_envelope_type", "outside_content",
                   "outside_scan_limit", "accepted_literal_code", "accepted_literal_dil"].contains(reason as? String ?? "") else { return nil }
            safe["extractionReason"] = reason
        }
        if let decline = source["literalDILDecline"] {
            guard source["selectedExtraction"] as? String == "rendered_fallback",
                  source["extractionReason"] as? String == "missing_code",
                  integer(source["preCount"], limit: 1_000) == 0,
                  integer(source["codeCount"], limit: 1_000) == 0,
                  ["response_ancestor_limit", "response_ancestor_masking", "response_assistant_limit",
                   "response_assistant_scope", "response_fence", "response_masking",
                   "response_selection_id", "response_selection_scope", "response_source_count",
                   "response_source_id", "text_ancestor_limit", "text_ancestor_visibility",
                   "text_context", "text_dil_shape", "text_hidden_placeholder",
                   "text_dil_missing", "text_dil_tag", "text_dil_children",
                   "text_dil_message_id", "text_dil_marker", "text_dil_direction",
                   "text_dil_dir", "text_dil_attributes", "text_dil_opposite_marker_empty",
                   "text_layout_shape", "text_mismatch", "text_paragraph_shape",
                   "text_physical", "text_portal_shape", "text_renderer_classes",
                   "text_size", "text_source_count", "text_source_shape",
                   "text_span_count", "text_span_shape"].contains(decline as? String ?? "") else { return nil }
            safe["literalDILDecline"] = decline
        }
        if let raw = source["literalDILAncestorMasking"] {
            guard source["literalDILDecline"] as? String == "response_ancestor_masking",
                  let detail = raw as? [String: Any], Set(detail.keys) == ["depth", "tag", "property"],
                  let depth = integer(detail["depth"], limit: 64), depth >= 1,
                  let tag = detail["tag"] as? String,
                  ["div", "span", "article", "section", "main", "body", "html", "form", "aside", "other"].contains(tag),
                  let property = detail["property"] as? String,
                  ["namespace", "text_transform", "text_security", "content_visibility", "filter", "clip_path"].contains(property)
            else { return nil }
            safe["literalDILAncestorMasking"] = ["depth": depth, "tag": tag, "property": property]
        }
        if let raw = source["viewportClipDiagnostic"] {
            func boundedNumber(_ value: Any) -> Bool {
                if value is NSNull { return true }
                guard let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID() else { return false }
                let value = number.doubleValue
                return value.isFinite && abs(value) <= 32_768 && (value * 64).rounded() == value * 64
            }
            func numbers(_ value: Any?, count: Int, nullable: Bool = false) -> Bool {
                if nullable, value is NSNull { return true }
                guard let values = value as? [Any], values.count == count else { return false }
                return values.allSatisfy(boundedNumber)
            }
            guard source["literalDILDecline"] as? String == "response_ancestor_masking",
                  let ancestor = source["literalDILAncestorMasking"] as? [String: Any], ancestor["property"] as? String == "clip_path",
                  let detail = raw as? [String: Any],
                  Set(detail.keys) == ["reason", "clip", "radii", "layout", "visual", "clipRect", "sourceRect", "boxCount", "coverage", "transform"],
                  let reason = detail["reason"] as? String,
                  ["clip_kind", "context", "corner_radius", "layout_viewport", "visual_viewport_missing",
                   "visual_viewport_scale", "visual_viewport_offset", "visual_viewport_size", "ancestor_limit",
                   "ancestor_detached", "ancestor_namespace", "ancestor_transform", "ancestor_zoom", "document_root",
                   "box_count", "box_nonfinite", "box_empty", "coverage_left", "coverage_top", "coverage_right",
                   "coverage_bottom", "exception"].contains(reason),
                  ["border_box", "other"].contains(detail["clip"] as? String ?? ""),
                  numbers(detail["radii"], count: 4), numbers(detail["layout"], count: 2),
                  numbers(detail["visual"], count: 5, nullable: true), numbers(detail["clipRect"], count: 6, nullable: true),
                  numbers(detail["sourceRect"], count: 6, nullable: true),
                  detail["boxCount"] is NSNull || integer(detail["boxCount"], limit: 1_000) != nil,
                  let transform = detail["transform"] as? [String: Any], Set(transform.keys) == ["depth", "property"],
                  let depth = integer(transform["depth"], limit: 64), let property = transform["property"] as? String,
                  ["none", "unavailable", "transform", "translate", "rotate", "scale", "perspective", "offset_path", "zoom"].contains(property),
                  (["none", "unavailable"].contains(property) ? depth == 0 : depth >= 1)
            else { return nil }
            guard (detail["radii"] as? [Any])?.allSatisfy({ $0 is NSNull || (($0 as? NSNumber)?.doubleValue ?? -1) >= 0 }) == true else { return nil }
            if !(detail["coverage"] is NSNull) {
                guard let flags = detail["coverage"] as? [Any], flags.count == 4,
                      flags.allSatisfy({ CFGetTypeID($0 as CFTypeRef) == CFBooleanGetTypeID() }) else { return nil }
            }
            safe["viewportClipDiagnostic"] = detail
        }
        if let raw = source["rendererGuard"] {
            guard let guardDiagnostic = sanitizedRendererGuardDiagnostic(raw) else { return nil }
            safe["rendererGuard"] = guardDiagnostic
        }
        if let nodes = source["outsideNodes"] as? [[String: Any]] {
            guard nodes.count <= 4 else { return nil }
            var projected: [[String: Any]] = []
            for node in nodes {
                guard let kind = node["kind"] as? String, ["json", "private_use", "other"].contains(kind),
                      let length = integer(node["textLength"], limit: 220_001),
                      let ancestors = node["ancestors"] as? [[String: Any]], ancestors.count <= 4 else { return nil }
                var parents: [[String: Any]] = []
                for parent in ancestors {
                    guard let tag = parent["tag"] as? String,
                          tag.range(of: #"^[a-z][a-z0-9-]{0,31}$"#, options: .regularExpression) != nil,
                          let classes = parent["classes"] as? [String], classes.count <= 6,
                          classes.allSatisfy({ $0.range(of: #"^[A-Za-z0-9_-]{1,48}$"#, options: .regularExpression) != nil }),
                          let pres = integer(parent["preDescendants"], limit: 1_000),
                          let copies = integer(parent["copyControls"], limit: 1_000) else { return nil }
                    parents.append(["tag": tag, "classes": classes, "preDescendants": pres, "copyControls": copies])
                }
                projected.append(["kind": kind, "textLength": length, "ancestors": parents])
            }
            safe["outsideNodes"] = projected
        }
        guard let bytes = try? JSONSerialization.data(withJSONObject: safe, options: .sortedKeys), bytes.count <= 8_192 else { return nil }
        return String(data: bytes, encoding: .utf8)
    }

    /// Fixed structural facts from the same already-admitted response read.
    /// This projection has no role in response, error or ownership acceptance.
    nonisolated static func sanitizedRendererGuardDiagnostic(_ raw: Any) -> [String: Any]? {
        let flags = ["rawKnownLabel", "trimmedKnownLabel", "guardBodyIsExtractedAnswer", "bodyIsRoot",
                     "knownScopedCopyOutsideDIL", "rejectedDisplayContents"]
        let keys = Set(flags + ["reason", "subject", "visitedNodeCount"])
        let reasons: Set<String> = ["root_missing", "root_not_visible", "ancestor_budget", "ancestor_excluded",
            "ancestor_foreign_message", "conversation_boundary_missing", "body_missing", "body_not_visible",
            "body_outside_root", "body_ancestor_budget", "body_quote_or_markdown", "body_foreign_message",
            "node_budget", "tree_depth", "text_budget", "multiple_text_leaves", "raw_label_differs", "text_not_visible",
            "non_element", "non_div_element", "node_not_visible", "interactive_metadata", "markdown_content",
            "nested_message", "class_budget", "dil_pair_incomplete", "dil_pair_multiple", "portal_pair_incomplete",
            "portal_pair_multiple", "children_budget", "leaf_classed", "components_missing", "label_missing",
            "portal_not_direct_parent", "leaf_not_direct_child", "leaf_has_elements", "dil_has_other_children",
            "component_scope_changed", "matched"]
        guard let value = raw as? [String: Any], Set(value.keys) == keys,
              let reason = value["reason"] as? String, reasons.contains(reason),
              let subject = value["subject"] as? String,
              ["none", "root", "body", "text_leaf", "dil_pair", "portal_pair", "other"].contains(subject),
              let visited = value["visitedNodeCount"] as? NSNumber, CFGetTypeID(visited) != CFBooleanGetTypeID(),
              let exactVisited = Int(exactly: visited.doubleValue), (0...65).contains(exactVisited) else { return nil }
        var safe: [String: Any] = ["reason": reason, "subject": subject, "visitedNodeCount": exactVisited]
        for flag in flags {
            if value[flag] is NSNull { safe[flag] = NSNull(); continue }
            guard let number = value[flag] as? NSNumber, CFGetTypeID(number) == CFBooleanGetTypeID() else { return nil }
            safe[flag] = number.boolValue
        }
        guard !(safe["rawKnownLabel"] as? Bool == true) || safe["trimmedKnownLabel"] as? Bool == true,
              safe["trimmedKnownLabel"] is NSNull || !(safe["rawKnownLabel"] is NSNull),
              (safe["bodyIsRoot"] is NSNull) == (safe["guardBodyIsExtractedAnswer"] is NSNull),
              safe["knownScopedCopyOutsideDIL"] is NSNull || safe["guardBodyIsExtractedAnswer"] as? Bool == true,
              (exactVisited == 65) == (reason == "node_budget"),
              safe["rejectedDisplayContents"] is NSNull
                || ["root_not_visible", "body_not_visible", "node_not_visible", "text_not_visible"].contains(reason),
              reason != "matched" || (exactVisited > 0 && safe["rawKnownLabel"] as? Bool == true
                && safe["trimmedKnownLabel"] as? Bool == true && !(safe["bodyIsRoot"] is NSNull)) else { return nil }
        guard let data = try? JSONSerialization.data(withJSONObject: safe, options: .sortedKeys), data.count <= 768 else { return nil }
        return safe
    }

    /// A rejection-only projection of the exact Groq count decision. It never
    /// supplies lineage, response, retry or cleanup authority.
    static func sanitizedGroqUserCountDiagnostic(_ raw: Any?, provider: Provider, action: String) -> String? {
        groqCountRejection(raw, provider: provider, action: action)?.diagnostic
    }

    static func groqCountRejection(_ raw: Any?, provider: Provider, action: String) -> (diagnostic: String, rollback: OwnershipReason?)? {
        let keys: Set<String> = ["kind", "action", "branch", "userCount", "answerCount", "visibleUserCount",
            "visibleAnswerCount", "expectedUserCounts", "submitted", "adapterFirstBound", "boundNodes"]
        let actions: Set<String> = ["inspect", "discoverModels", "selectModel", "modelDiagnostic", "verifyModel",
            "prepare", "insert", "sendReady", "submit", "stop", "clearTranscript", "observeClearTranscript"]
        guard provider == .groq, actions.contains(action), let value = raw as? [String: Any],
              (Set(value.keys) == keys || Set(value.keys) == keys.union(["freshNotice"])), value["kind"] as? String == "groq_user_count_v2",
              value["action"] as? String == action, let branch = value["branch"] as? String,
              ["multiple_users", "multiple_answers", "answer_without_user", "expected_count"].contains(branch),
              let users = ComputerToolArgumentContract.exactInt64(value["userCount"]), (0...64).contains(users),
              let answers = ComputerToolArgumentContract.exactInt64(value["answerCount"]), (0...64).contains(answers),
              let submitted = firstUserDiagnosticBool(value["submitted"]),
              let bound = firstUserDiagnosticBool(value["adapterFirstBound"]), !bound || submitted else { return nil }
        var safe: [String: Any] = ["kind": "groq_user_count_v2", "action": action, "branch": branch,
            "userCount": users, "answerCount": answers, "submitted": submitted, "adapterFirstBound": bound]
        for (key, total) in [("visibleUserCount", users), ("visibleAnswerCount", answers)] {
            if value[key] is NSNull { safe[key] = NSNull(); continue }
            guard let visible = ComputerToolArgumentContract.exactInt64(value[key]), (0...total).contains(visible) else { return nil }
            safe[key] = visible
        }
        var expected: [Int64]?
        if value["expectedUserCounts"] is NSNull { safe["expectedUserCounts"] = NSNull() }
        else {
            guard let rawCounts = value["expectedUserCounts"] as? [Any], (1...2).contains(rawCounts.count) else { return nil }
            let counts = rawCounts.compactMap { ComputerToolArgumentContract.exactInt64($0) }
            guard counts.count == rawCounts.count, counts == [0] || counts == [1] || counts == [0, 1] else { return nil }
            expected = counts; safe["expectedUserCounts"] = counts
        }
        switch branch {
        case "multiple_users": guard users > 1 else { return nil }
        case "multiple_answers": guard users <= 1, answers > 1 else { return nil }
        case "answer_without_user": guard users == 0, answers == 1 else { return nil }
        default:
            guard users <= 1, answers <= 1, users != 0 || answers == 0,
                  expected == nil || expected?.contains(users) == false else { return nil }
        }
        let lineageFlags = ["rootConnected", "bodyConnected", "parentConnected", "rootClassMatches",
            "bodyClassMatches", "rootParentMatches", "bodyWithinRoot", "rootInDocument"]
        let nodeFlags = lineageFlags + ["preparedEditorConnected", "preparedEditorDraftRestored"]
        guard let rawNodes = value["boundNodes"] as? [String: Any], Set(rawNodes.keys) == Set(nodeFlags) else { return nil }
        var nodes: [String: Any] = [:]
        for key in nodeFlags {
            if rawNodes[key] is NSNull { nodes[key] = NSNull(); continue }
            guard let flag = firstUserDiagnosticBool(rawNodes[key]) else { return nil }
            nodes[key] = flag
        }
        guard bound || lineageFlags.allSatisfy({ nodes[$0] is NSNull }),
              nodes["preparedEditorDraftRestored"] is NSNull
                || submitted && nodes["preparedEditorConnected"] as? Bool == true else { return nil }
        safe["boundNodes"] = nodes
        let rollback = action == "inspect" && branch == "expected_count" && expected == [1]
            && users == 0 && answers == 0 && submitted && bound
            && nodes["preparedEditorConnected"] as? Bool == true && nodes["preparedEditorDraftRestored"] as? Bool == true
            && ["rootConnected", "bodyConnected", "parentConnected", "rootInDocument"].allSatisfy { nodes[$0] as? Bool == false }
            && ["rootClassMatches", "bodyClassMatches", "rootParentMatches", "bodyWithinRoot"].allSatisfy { nodes[$0] as? Bool == true }
        var reason: OwnershipReason? = rollback ? .groqDraftRestored : nil
        if let notice = value["freshNotice"] {
            guard rollback, notice as? String == "generic_error" else { return nil }
            safe["freshNotice"] = "generic_error"; reason = .groqReportedSubmissionError
        }
        guard let bytes = try? JSONSerialization.data(withJSONObject: safe, options: .sortedKeys), bytes.count <= 1_024,
              let diagnostic = String(data: bytes, encoding: .utf8) else { return nil }
        return (diagnostic, reason)
    }

    static func sanitizedUserCountDiagnostic(_ raw: Any?, action: String) -> String? {
        let flags = ["topFrame", "urlMatches", "originMatches", "ownerMatches", "expectedCountMatches"]
        let baseKeys = Set(flags + ["kind", "stage", "action", "entryUserCount", "currentUserCount", "expectedUserCounts"])
        let gapFlags = ["boundRootPresent", "boundBodyPresent", "boundRootConnected", "boundBodyConnected"]
        let gapKeys = Set(gapFlags + ["gapDisposition"])
        guard let value = raw as? [String: Any],
              Set(value.keys) == baseKeys || Set(value.keys) == baseKeys.union(gapKeys),
              value["kind"] as? String == "chatgpt_user_count_v1",
              value["action"] as? String == action, firstUserDiagnosticActions.contains(action),
              let stage = value["stage"] as? String,
              ["action_precheck", "repeated_submit", "entry", "preparation_final_read", "outer_final_read"].contains(stage) else { return nil }
        var safe: [String: Any] = ["kind": "chatgpt_user_count_v1", "stage": stage, "action": action]
        for key in flags {
            guard let flag = firstUserDiagnosticBool(value[key]) else { return nil }
            safe[key] = flag
        }
        for key in ["entryUserCount", "currentUserCount"] {
            if value[key] is NSNull { safe[key] = NSNull() }
            else {
                guard let count = ComputerToolArgumentContract.exactInt64(value[key]), (0...10_000).contains(count) else { return nil }
                safe[key] = count
            }
        }
        if value["expectedUserCounts"] is NSNull { safe["expectedUserCounts"] = NSNull() }
        else {
            guard let rawCounts = value["expectedUserCounts"] as? [Any], (1...2).contains(rawCounts.count) else { return nil }
            let counts = rawCounts.compactMap { ComputerToolArgumentContract.exactInt64($0) }
            guard counts.count == rawCounts.count, Set(counts).count == counts.count,
                  counts.allSatisfy({ (0...10_000).contains($0) }) else { return nil }
            safe["expectedUserCounts"] = counts
        }
        if value["gapDisposition"] != nil {
            guard let disposition = value["gapDisposition"] as? String,
                  ["not_attempted", "not_eligible", "waiting", "returned", "rejected", "expired", "clock_failed"].contains(disposition) else { return nil }
            for key in gapFlags {
                guard let flag = firstUserDiagnosticBool(value[key]) else { return nil }
                safe[key] = flag
            }
            guard safe["boundRootConnected"] as? Bool != true || safe["boundRootPresent"] as? Bool == true,
                  safe["boundBodyConnected"] as? Bool != true || safe["boundBodyPresent"] as? Bool == true else { return nil }
            safe["gapDisposition"] = disposition
        }
        guard let bytes = try? JSONSerialization.data(withJSONObject: safe, options: .sortedKeys), bytes.count <= 512 else { return nil }
        return String(decoding: bytes, as: UTF8.self)
    }

    private static let firstUserDiagnosticActions: Set<String> = ["inspect", "prepare", "insert", "sendReady", "submit",
        "verifyModel", "verifyProductMode", "ensureChatMode", "enableTemporary", "selectModel", "discoverModels", "modelDiagnostic", "stop", "cleanup"]
    private static let productProofFailures: Set<String> = ["work_selected", "mutation_overflow", "mutation_scan_overflow",
        "mutation_uninspectable", "product_history_ambiguous", "group_overflow", "work_overflow",
        "contradictory_controls", "owner", "document", "frame", "origin", "route", "not_ready", "temporary_unclaimed"]
    private static let productMutationCounts = ["productMutationRelevantCount", "productMutationIgnoredCount"]
    private static let productMutationFailureKeys = ["productMutationFailureRule", "productMutationFailureNodeKind"]
    private static let productProofDiagnosticKeys = ["productProofFailure"] + productMutationCounts
        + ["productMutationHistogram"] + productMutationFailureKeys
    private static let firstUserInitialExpansionFlags = ["initialExpansionSucceeded", "initialExpansionCanonicalMatches",
        "initialExpansionRootSame", "initialExpansionBodySame", "initialExpansionOldRootConnected",
        "initialExpansionOldBodyConnected", "initialExpansionDeadlineLive"]
    private static let firstUserDiagnosticScopes: Set<String> = ["marker_validation", "digest", "model_precheck", "binding", "action_final_guard", "first_insert", "first_submit", "first_missing"]
    private static let firstUserDiagnosticReasons: Set<String> = ["first_bound", "marker_invalid", "submission_unclaimed", "marker_mismatch", "body_limit", "marker_not_final", "marker_duplicate", "body_empty", "snapshot_before_action", "pinned_fingerprint", "native_fingerprint", "binding_not_authorized", "first_missing", "snapshot_after_action", "first_insert", "first_submit"]
    private static let recoveryLifecycleFlags = ["present", "verified", "initialRoute", "remount", "provisional", "urlWitness", "urlDiscard",
        "pendingMatches", "lastVerifiedMatches", "contextStateMatches", "leaseCurrent", "urlChanged"]
    private static let recoveryLifecycleLabels: [String: Set<String>] = [
        "path": ["spent_recovery", "initial_claim", "expansion_rejected", "hash_snapshot", "action_snapshot", "other"],
        "outcome": ["none", "expanded", "other"],
        "finalizationStage": ["not_reached", "entered", "returned", "threw"],
        "finalizationError": ["not_returned", "none", "document_changed", "first_user_message", "submission_message", "other"],
        "recordPhase": ["none", "prepared", "send_claimed", "verified", "other"]]

    static func sanitizedRecoveryLifecycle(_ raw: Any?) -> [String: Any]? {
        guard let value = raw as? [String: Any] else { return nil }
        let ordinaryKeys = Set(recoveryLifecycleFlags + Array(recoveryLifecycleLabels.keys))
        let routeKeys: Set<String> = ["boundRouteStage", "boundRouteEdges", "boundRoutePending"]
        guard Set(value.keys) == ordinaryKeys || Set(value.keys) == ordinaryKeys.union(routeKeys) else { return nil }
        var safe: [String: Any] = [:]
        if value["boundRouteStage"] != nil {
            guard let stage = value["boundRouteStage"] as? String,
                  ["body_hash", "model_read", "replacement_hash", "finalization_hash", "other"].contains(stage),
                  let count = value["boundRouteEdges"] as? NSNumber, CFGetTypeID(count) != CFBooleanGetTypeID(),
                  [0.0, 1.0, 2.0].contains(count.doubleValue),
                  let pending = firstUserDiagnosticBool(value["boundRoutePending"]) else { return nil }
            safe["boundRouteStage"] = stage; safe["boundRouteEdges"] = count.intValue; safe["boundRoutePending"] = pending
        }
        for key in recoveryLifecycleFlags {
            guard let flag = firstUserDiagnosticBool(value[key]) else { return nil }
            safe[key] = flag
        }
        for (key, labels) in recoveryLifecycleLabels {
            guard let label = value[key] as? String, labels.contains(label) else { return nil }
            safe[key] = label
        }
        return safe
    }


    private static let boundCertificateFlags = ["receiptPresent", "receiptNodesMatch", "receiptRetained",
        "awaitingNativeRefresh", "refreshClaimed", "expectedModelPresent", "deferModelVerification"]
    private static let boundCertificateRouteRules: Set<String> = Set([
        "none", "not_attempted", "return_result", "return_remount", "return_awaiting",
        "return_unclaimed", "return_grant", "return_receipt", "return_retained", "return_document",
        "return_owner", "return_root", "return_body", "return_old_root", "return_old_body",
        "body_count", "body_root_connected", "body_connected", "body_identity", "body_canonical",
        "candidate_missing", "candidate_current", "bound", "provisional", "initial_route",
        "pending_private", "recovery_shape", "unconsumed_route", "route_budget", "model_failure",
        "context_failure", "outcome", "clicked", "deadline_finite", "deadline_expired",
        "action", "bound_permission", "refresh_permission", "suppressed", "binding_permission",
        "expansion_permission", "provisional_permission", "frame", "provider", "origin",
        "document", "owner", "global_owner", "lease_missing", "lease_current",
        "from_url", "url_unchanged", "state_missing", "state_current", "state_revoked",
        "state_document", "state_owner", "state_marker", "pending", "last_verified",
        "record_phase", "record_sequence", "record_document", "record_owner", "receipt_claim",
        "receipt_identity", "receipt_missing", "receipt_unexpected", "old_root_pin", "old_body_pin",
        "old_root_connected", "old_body_connected", "new_root_identity", "new_body_identity", "submitted",
        "submission_count", "prompt", "marker", "expanded_text", "record_canonical",
        "record_fingerprint", "candidate_fingerprint", "native_fingerprint", "private_fingerprint", "private_marker",
        "native_marker", "submission_sequence", "submission_marker", "record_marker", "submission_pins",
        "state_model", "expected_model", "expansion_model", "product", "temporary",
        "model_pins", "conversation_identity", "conversation_route", "conversation_url"])
        .union(boundCertificateModelPinRules)
    private static let boundCertificateModelPinRules: Set<String> = [
        "model_pin_missing", "model_pin_owner", "model_pin_document", "model_pin_invalidated",
        "model_selection_missing", "model_selection_key", "model_trigger_identity", "model_trigger_missing", "model_trigger_disabled",
        "model_duplicate", "model_conflicting", "model_indicator", "model_selection_ambiguous", "model_navigation_ambiguous",
        "model_header_power", "model_slider_power", "model_checked_family",
        "model_remount_previous_missing", "model_remount_previous_connected", "model_remount_trigger_count",
        "model_remount_trigger_missing", "model_remount_trigger_disabled", "model_remount_closed_presentation",
        "model_remount_header_power", "model_remount_product", "model_remount_temporary", "model_remount_pending_completed",
        "model_remount_pending_header", "model_remount_pin_changed", "model_remount_pending_replaced"]
    private static let boundPinDiagnosticRules: Set<String> = [
        "not_checked", "action", "suppressed", "provisional_permission",
        "bound_permission_disabled", "binding_permission", "expansion_permission", "native_pin_absent",
        "provisional_remount", "native_pin_unadopted", "refresh_permission_disabled", "bound_permission",
        "provisional_permission_disabled", "binding_disabled", "expansion_disabled", "state_current",
        "submission_context", "record_sequence", "pending_identity", "last_verified_absent",
        "record_pending_phase", "pending_root_absent", "pending_body_absent", "private_marker",
        "private_fingerprint", "private_pin_absent", "predecessor_present", "predecessor_current",
        "predecessor_expanded", "predecessor_context", "predecessor_clicked", "predecessor_canonical",
        "predecessor_document", "predecessor_owner", "predecessor_prompt", "predecessor_marker",
        "predecessor_root", "predecessor_body", "deadline_same", "deadline_finite",
        "deadline_live", "predecessor_route", "pending_absent", "verified_identity",
        "verified_phase", "record_document", "record_owner", "receipt_remount",
        "receipt_retained", "receipt_present", "receipt_absent", "submission_sequence",
        "submission_marker", "old_record_nodes", "old_root_detached", "old_body_detached",
        "root_replaced", "body_replaced", "initial_root_same", "initial_body_same",
        "record_root_same", "record_body_same", "record_marker", "record_canonical",
        "record_fingerprint_format", "record_fingerprint", "native_fingerprint", "first_pin",
        "submission_pins", "state_model", "expansion_model"]
    private static let pendingRouteDiagnosticRules: Set<String> = [
        "not_checked", "candidate_absent", "candidate_current", "candidate_bound",
        "candidate_verified", "route_discard_present", "route_edges_present", "context_failure_present",
        "model_failure_present", "candidate_outcome", "candidate_clicked", "action",
        "binding_permission", "expansion_permission", "provisional_permission", "bound_permission",
        "refresh_permission", "suppressed", "native_first_pin", "state_absent",
        "context_state", "context_url", "context_non_url", "url_unchanged",
        "from_url", "document", "owner", "pending_record",
        "last_verified", "pending_phase", "record_sequence", "native_adopted",
        "record_root", "record_body", "record_replacement", "record_document",
        "record_owner", "state_marker", "submission_sequence", "submission_marker",
        "record_marker", "expected_marker", "private_marker", "submitted",
        "submission_count", "prompt", "record_canonical", "expanded_canonical",
        "candidate_fingerprint", "record_fingerprint", "submission_pins", "predecessor_absent",
        "predecessor_current", "predecessor_context", "predecessor_model", "predecessor_outcome",
        "predecessor_clicked", "predecessor_expanded_canonical", "predecessor_canonical", "predecessor_prompt",
        "predecessor_marker", "predecessor_document", "predecessor_owner", "old_root",
        "old_body", "deadline_same", "deadline_finite", "deadline_expired",
        "edges_array", "edges_count", "edges_keys", "edge_absent",
        "edge_array", "edge_keys", "edge_from", "edge_to",
        "edge_unchanged", "conversation_identity", "conversation_route", "state_model",
        "predecessor_model_choice", "expected_model", "expansion_model", "product",
        "temporary", "model_pins", "user_count", "current_root",
        "current_body", "root_connected", "body_connected", "body_canonical",
        "old_root_detached", "old_body_detached", "root_replaced", "body_replaced",
        "root_same", "body_same", "initial_candidate", "initial_flag",
        "initial_provisional", "initial_pending_private", "initial_private_pin", "pending_flag",
        "pending_provisional", "pending_initial_route", "pending_remount", "pending_private_marker",
        "pending_private_fingerprint"]
    private static let submissionContextDiagnosticRules: Set<String> = [
        "not_checked", "invocationClaimed", "invocationCurrent", "statePresent", "stateNotRevoked",
        "stateDocumentMatches", "stateOwnerMatches", "stateCurrent", "globalOwnerMatches", "topFrame",
        "providerMatches", "originMatches", "urlMatches", "firstMarkerMatches", "productProofVerified",
        "temporaryVerified", "modelChoiceMatches"]
    private static let boundCertificateLabels: [String: Set<String>] = [
        "stage": ["model_read", "model_context", "replacement_observation", "receipt_context", "body_hash", "replacement_hash", "finalization_hash"],
        "rule": ["model_error", "context", "body", "replacement_result", "receipt_absent", "receipt_root",
                 "receipt_body", "receipt_old_root", "receipt_old_body", "rendered", "fingerprint", "route_guard"],
        "contextFailure": ["not_checked", "none", "frame", "provider", "origin", "owner", "user_count", "submission",
            "submission_count", "marker", "prompt", "private_pin", "product", "temporary", "root", "body",
            "conversation_route", "conversation_identity", "url"],
        "observedError": ["none", "document_changed", "conversation_changed", "first_user_observation_replaced",
            "model_selection_unverified", "product_mode_unverified", "temporary_mode_unverified", "other"],
        "phase": ["absent", "prepared", "send_claimed", "verified", "other"]]

    /// Closed finite first-failure facts, never model or ownership authority.
    static func sanitizedBoundCertificateDiagnostic(_ raw: Any?, provider: Provider) -> [String: Any]? {
        let ordinaryKeys = Set(boundCertificateFlags + Array(boundCertificateLabels.keys) + ["kind", "routeRule"])
        guard provider == .chatgpt, let value = raw as? [String: Any],
              value["kind"] as? String == "chatgpt_bound_certificate_v1",
              ordinaryKeys.isSubset(of: Set(value.keys)),
              Set(value.keys).isSubset(of: ordinaryKeys.union(["modelPinInvalidation", "modelPinState", "pendingRouteGuard"])),
              let routeRule = value["routeRule"] as? String, boundCertificateRouteRules.contains(routeRule) else { return nil }
        var safe: [String: Any] = ["kind": "chatgpt_bound_certificate_v1", "routeRule": routeRule]
        if let invalidation = value["modelPinInvalidation"] {
            guard routeRule == "model_pin_invalidated", let projected = sanitizedModelPinInvalidation(invalidation) else { return nil }
            safe["modelPinInvalidation"] = projected
        }
        if let state = value["modelPinState"] {
            guard boundCertificateModelPinRules.contains(routeRule), let projected = sanitizedModelPinState(state) else { return nil }
            safe["modelPinState"] = projected
        }
        if let pending = value["pendingRouteGuard"] {
            guard let projected = sanitizedPendingRouteGuard(pending) else { return nil }
            safe["pendingRouteGuard"] = projected
        }
        for key in boundCertificateFlags {
            guard let flag = firstUserDiagnosticBool(value[key]) else { return nil }
            safe[key] = flag
        }
        for (key, labels) in boundCertificateLabels {
            guard let label = value[key] as? String, labels.contains(label) else { return nil }
            safe[key] = label
        }
        guard let bytes = try? JSONSerialization.data(withJSONObject: safe, options: .sortedKeys),
              bytes.count <= 960 else { return nil }
        return safe
    }

    private static func sanitizedPendingRouteGuard(_ raw: Any) -> [String: Any]? {
        let flags = ["pendingPrivate", "initialRoute", "provisional", "currentNodesObserved",
                     "currentRootMatches", "currentBodyMatches"]
        let labels: [String: Set<String>] = [
            "rule": pendingRouteDiagnosticRules, "boundPinsRule": boundPinDiagnosticRules,
            "submissionContextRule": submissionContextDiagnosticRules,
            "modelPinsRule": boundCertificateModelPinRules.union(["not_checked", "none"])]
        guard let value = raw as? [String: Any], Set(value.keys) == Set(flags + Array(labels.keys)) else { return nil }
        var safe: [String: Any] = [:]
        for key in flags {
            guard let flag = firstUserDiagnosticBool(value[key]) else { return nil }
            safe[key] = flag
        }
        for (key, allowed) in labels {
            guard let label = value[key] as? String, allowed.contains(label) else { return nil }
            safe[key] = label
        }
        // Unreached physical checks are unknown, not evidence of a mismatch.
        guard safe["currentNodesObserved"] as? Bool == true
            || (safe["currentRootMatches"] as? Bool == false && safe["currentBodyMatches"] as? Bool == false) else { return nil }
        return safe
    }

    private static func sanitizedModelPinState(_ raw: Any) -> [String: Any]? {
        let flags = ["triggerPresent", "pinHeaderPresent"]
        let counts = ["triggerCount", "triggerCandidateCount"]
        guard let value = raw as? [String: Any], Set(value.keys) == Set(flags + counts) else { return nil }
        var safe: [String: Any] = [:]
        for key in flags {
            guard let flag = firstUserDiagnosticBool(value[key]) else { return nil }
            safe[key] = flag
        }
        for key in counts {
            guard let number = value[key] as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID(),
                  number.doubleValue.isFinite, number.doubleValue.rounded() == number.doubleValue,
                  (0...256).contains(number.doubleValue) else { return nil }
            safe[key] = number.intValue
        }
        return safe
    }

    private static func sanitizedModelPinInvalidation(_ raw: Any) -> [String: Any]? {
        let sources: [String: Set<String>] = [
            "header_replaced": ["header_tracking", "remount_context", "provisional_context", "unknown"],
            "header_mutation": ["pinned_header", "remount_header", "provisional_header", "unknown"],
            "semantic_mutation": ["semantic_observer", "deferred_model", "unknown"], "other": ["unknown"]]
        guard let value = raw as? [String: Any], let reason = value["reason"] as? String,
              let allowedSources = sources[reason] else { return nil }
        var safe: [String: Any] = ["reason": reason]
        if let rawSource = value["source"] {
            guard let source = rawSource as? String, allowedSources.contains(source) else { return nil }
            safe["source"] = source
        }
        let source = safe["source"] as? String
        let baseKeys = Set(safe.keys)
        if Set(value.keys) == baseKeys { return safe }
        if reason == "header_mutation" {
            guard Set(value.keys) == baseKeys.union(["stage", "rule"]), let stage = value["stage"] as? String,
                  ["current", "records", "reconstruction", "character_data", "removed", "added", "child_list"].contains(stage),
                  let rule = value["rule"] as? String,
                  ["current_power", "record_limit", "child_nodes_limit", "reconstruction_limit", "ancestry_limit",
                   "old_text_limit", "new_text_limit", "old_power", "new_power", "node_missing", "node_limit", "depth_limit", "text_limit",
                   "children_limit", "candidate_limit", "aggregate_limit", "power", "provisional_old", "provisional_current", "provisional_child"].contains(rule) else { return nil }
            safe["stage"] = stage; safe["rule"] = rule; return safe
        }
        if reason == "header_replaced" || reason == "semantic_mutation" && value["stage"] != nil {
            let rules: [String: Set<String>] = reason == "header_replaced" ? [
                "header_tracking": ["trigger_identity"], "remount_context": ["previous_connected", "trigger_identity"],
                "provisional_context": ["pin_current", "pin_owner", "pin_document", "global_owner", "document", "frame", "origin",
                    "selection_identity", "selection_family", "selection_power", "previous_connected", "header_identity", "trigger_count",
                    "trigger_identity", "trigger_enabled", "closed_presentation", "header_power", "header_presentation", "duplicate",
                    "conflicting", "indicator", "selection_ambiguous", "navigation_ambiguous", "slider_power", "checked_family"]]
                : ["deferred_model": ["header_power", "slider_power", "checked_family"]]
            guard Set(value.keys) == baseKeys.union(["stage", "rule"]), let stage = value["stage"] as? String,
                  let rule = value["rule"] as? String, rules[stage]?.contains(rule) == true,
                  source == nil || source == "unknown" || source == stage else { return nil }
            safe["stage"] = stage; safe["rule"] = rule; return safe
        }
        let flags = ["nodeConnected", "attributePresent", "currentMatches", "oldMatches"]
        guard reason == "semantic_mutation", Set(value.keys) == baseKeys.union(flags + ["attribute"]),
              source == nil || source == "unknown" || source == "semantic_observer",
              let attribute = value["attribute"] as? String, ["aria-valuenow", "aria-checked"].contains(attribute) else { return nil }
        safe["attribute"] = attribute
        for key in flags {
            guard let flag = firstUserDiagnosticBool(value[key]) else { return nil }
            safe[key] = flag
        }
        return safe
    }

    /// Project independent finite records so additional guard facts cannot
    /// displace the original model-pin cause at the unchanged per-record cap.
    private static func boundCertificateDiagnosticRecords(_ raw: Any?, provider: Provider) -> [[String: Any]] {
        guard var value = raw as? [String: Any] else { return [] }
        let pending = value.removeValue(forKey: "pendingRouteGuard")
        guard let certificate = sanitizedBoundCertificateDiagnostic(value, provider: provider) else { return [] }
        var records = [certificate]
        if let pending {
            guard let guardFacts = sanitizedPendingRouteGuard(pending) else { return [] }
            let record: [String: Any] = ["kind": "chatgpt_pending_route_guard_v1",
                "stage": certificate["stage"]!, "phase": certificate["phase"]!,
                "routeRule": certificate["routeRule"]!, "pendingRouteGuard": guardFacts]
            guard let bytes = try? JSONSerialization.data(withJSONObject: record, options: .sortedKeys),
                  bytes.count <= 960 else { return [] }
            records.append(record)
        }
        return records
    }

    /// Remove even malformed/foreign diagnostics before observation processing.
    static func removeBoundCertificateDiagnosticRecords(from observed: inout [String: Any], provider: Provider) -> [String] {
        let raw = observed.removeValue(forKey: "boundCertificateDiagnostic")
        return boundCertificateDiagnosticRecords(raw, provider: provider).compactMap { record in
            guard let bytes = try? JSONSerialization.data(withJSONObject: record, options: .sortedKeys),
                  bytes.count <= 960 else { return nil }
            return String(decoding: bytes, as: UTF8.self)
        }
    }

    /// Primary-certificate convenience for callers that do not log guard facts.
    static func removeBoundCertificateDiagnostic(from observed: inout [String: Any], provider: Provider) -> String? {
        removeBoundCertificateDiagnosticRecords(from: &observed, provider: provider).first
    }

    // A certified route transition discards the adapter result before ordinary
    // validation. Preserve only finite diagnostic categories from that result;
    // these records never participate in route or response acceptance.
    static func routeDiscardDiagnosticRecords(_ bytes: Data, provider: Provider) -> [String] {
        guard provider == .chatgpt, bytes.count <= 1_048_576,
              let value = try? JSONSerialization.jsonObject(with: bytes) as? [String: Any] else { return [] }
        let errors: Set<String> = ["document_changed", "conversation_changed", "first_user_observation_replaced",
            "product_mode_unverified", "temporary_mode_unverified", "model_mismatch"]
        let details: Set<String> = ["model_read_context", "first_user_message", "submission_message", "response_changed"]
        let error = value["error"] as? String
        let detail = value["detail"] as? String
        var records: [[String: Any]] = [["kind": "route_discard_result", "provider": provider.rawValue,
            "error": error.map { errors.contains($0) ? $0 : "other" } ?? (value["error"] == nil ? "none" : "other"),
            "detail": detail.map { details.contains($0) ? $0 : "other" } ?? (value["detail"] == nil ? "none" : "other")]]
        if var recovery = sanitizedRecoveryLifecycle(value["recoveryLifecycleDiagnostic"]) {
            recovery["kind"] = "route_discard_recovery"; recovery["provider"] = provider.rawValue
            records.append(recovery)
        }
        records.append(contentsOf: boundCertificateDiagnosticRecords(value["boundCertificateDiagnostic"], provider: provider))
        if let raw = value["debugStructure"] as? String, raw.utf8.count <= 8_192,
           let diagnostic = try? JSONSerialization.jsonObject(with: Data(raw.utf8)) as? [String: Any],
           diagnostic["kind"] as? String == "first_user_structure", diagnostic["provider"] as? String == provider.rawValue,
           let reason = diagnostic["reason"] as? String, firstUserDiagnosticReasons.contains(reason),
           let scope = diagnostic["scope"] as? String, firstUserDiagnosticScopes.contains(scope) {
            var rejection: [String: Any] = ["kind": "route_discard_first_user", "provider": provider.rawValue,
                                            "reason": reason, "scope": scope]
            if let recovery = sanitizedRecoveryLifecycle(diagnostic["recoveryLifecycle"]) {
                rejection["recoveryPath"] = recovery["path"]
            }
            records.append(rejection)
        }
        return records.compactMap {
            guard let data = try? JSONSerialization.data(withJSONObject: $0, options: .sortedKeys), data.count <= 960 else { return nil }
            return String(data: data, encoding: .utf8)
        }
    }
    private static let firstUserBodyLengths = ["bodyInnerTextLength", "bodyTextContentLength", "rootRenderedTextLength", "rootTextContentLength", "firstPromptLength"]
    private static let firstUserBodyCounts = ["bodyTextContentMarkerOccurrences", "rootRenderedMarkerOccurrences", "rootTextContentMarkerOccurrences", "scopedExpandControlCount"]
    private static let firstUserBodyFlags = ["bodyTextContentAnalyzed", "rootRenderedAnalyzed", "rootTextContentAnalyzed", "firstPromptAnalyzed",
        "bodyTextContentMarkerFinalLine", "rootRenderedMarkerFinalLine", "rootTextContentMarkerFinalLine", "renderedPrefixOfFirstPrompt"]
    private static let firstUserTextFlags = ["expansionTextAnalyzed", "expansionClicked", "expansionExactPrefixMatches",
        "expansionASCIIPrefixMatches", "expansionASCIIPromptMatches"]
    private static let firstUserTextLengths = ["expansionASCIIRenderedLength", "expansionASCIIPrefixLength",
        "expansionASCIIPromptLength", "expansionFirstMismatchOffset"]
    private static let firstUserTextCounts = ["expansionUnicodeSpaceCount", "expansionExpectedUnicodeSpaceCount",
        "expansionFormatCount", "expansionExpectedFormatCount"]
    private static let firstUserTextCharacters = ["expansionFirstActualCharacter", "expansionFirstExpectedCharacter"]
    private static let firstUserCharacterLabels: Set<String> = ["end", "other", "ascii_space", "exclamation", "double_quote",
        "hash", "dollar", "ampersand", "apostrophe", "left_parenthesis", "right_parenthesis", "asterisk", "hyphen", "period",
        "slash", "colon", "less_than", "greater_than", "left_bracket", "backslash", "right_bracket", "underscore", "backtick",
        "left_brace", "right_brace", "tilde", "no_break_space", "zero_width_space", "word_joiner", "byte_order_mark"]
    private static let firstUserTextKeys = firstUserTextFlags + firstUserTextLengths + firstUserTextCounts + firstUserTextCharacters + ["expansionFirstMismatchClass"]
    private static let firstUserPayloadFlags = ["payloadExpectedFrameUnique", "payloadRenderedFrameUnique", "payloadExpectedParsed",
        "payloadRenderedParsed", "payloadOutsideFrameMatches", "payloadCompared", "payloadParsedJSONEqual", "payloadObjectKeyOrderChanged"]
    private static let firstUserPayloadKeys = firstUserPayloadFlags + ["payloadMismatchField", "payloadMismatchKind", "payloadExpectedType", "payloadRenderedType", "payloadUnavailableReason"]
    private static let firstUserLiteralDOMFlags = ["literalDOMAvailable", "literalDOMMatchesPrompt", "literalDOMMatchesRendered",
        "literalDOMFrameUnique", "literalDOMFrameParsed", "literalDOMPayloadCompared", "literalDOMParsedJSONEqual"]
    private static let firstUserLiteralDOMCounts = ["literalDOMLength", "literalDOMNodeCount", "literalDOMMaxDepth", "literalDOMParagraphCount", "literalDOMBRCount"]
    private static let firstUserLiteralDOMFailureKeys = ["literalDOMFailureNodeKind", "literalDOMFailureTag", "literalDOMFailureParentTag", "literalDOMFailureRule"]
    private static let firstUserLiteralDOMKeys = firstUserLiteralDOMFlags + firstUserLiteralDOMCounts + ["literalDOMLinkCount", "literalDOMUnavailableReason", "literalDOMPayloadUnavailableReason"] + firstUserLiteralDOMFailureKeys

    nonisolated private static func firstUserDiagnosticBool(_ value: Any?) -> Bool? {
        guard let number = value as? NSNumber, CFGetTypeID(number) == CFBooleanGetTypeID() else { return nil }
        return number.boolValue
    }

    /// The first invalidating mutation batch's examined prefix, not a full DOM
    /// history or ownership proof. No page-authored names or values are logged.
    private static func sanitizedProductMutationHistogram(_ raw: Any) -> [String: Any]? {
        guard let value = raw as? [String: Any],
              Set(value.keys) == ["version", "phase", "capped", "types", "scopes", "composerAttributes"],
              ComputerToolArgumentContract.exactInt64(value["version"]) == 1,
              let phase = value["phase"] as? String,
              ["none", "prepared", "send_claimed", "verified", "unknown"].contains(phase),
              let capped = firstUserDiagnosticBool(value["capped"]) else { return nil }
        var safe: [String: Any] = ["version": 1, "phase": phase, "capped": capped]
        let buckets = [
            "types": ["attributes", "childList", "characterData", "other"],
            "scopes": ["trackedProduct", "message", "composer", "other"],
            "composerAttributes": ["class", "style", "other"],
        ]
        for (key, names) in buckets {
            guard let counts = value[key] as? [String: Any], Set(counts.keys) == Set(names) else { return nil }
            var projected: [String: Int64] = [:]
            for name in names {
                guard let count = ComputerToolArgumentContract.exactInt64(counts[name]), (0...1_000).contains(count) else { return nil }
                projected[name] = count
            }
            safe[key] = projected
        }
        return safe
    }

    /// Shared projection for product-mode and first-user failure diagnostics.
    /// Invalid diagnostics suppress logging; they never change admission.
    private static func sanitizedProductProofDiagnostic(_ value: [String: Any]) -> [String: Any]? {
        var safe: [String: Any] = [:]
        if let rawFailure = value["productProofFailure"] {
            guard let failure = rawFailure as? String, productProofFailures.contains(failure) else { return nil }
            safe["productProofFailure"] = failure
        }
        for key in productMutationCounts {
            if let rawCount = value[key] {
                guard let count = ComputerToolArgumentContract.exactInt64(rawCount), (0...1_000).contains(count) else { return nil }
                safe[key] = count
            }
        }
        if let rawHistogram = value["productMutationHistogram"] {
            guard safe["productProofFailure"] != nil, productMutationCounts.allSatisfy({ safe[$0] != nil }),
                  let histogram = sanitizedProductMutationHistogram(rawHistogram) else { return nil }
            safe["productMutationHistogram"] = histogram
        }
        if productMutationFailureKeys.contains(where: { value[$0] != nil }) {
            guard safe["productProofFailure"] as? String == "mutation_uninspectable",
                  productMutationCounts.allSatisfy({ safe[$0] != nil }),
                  let rule = value["productMutationFailureRule"] as? String,
                  ["record_shape", "node_shape", "children_shape", "ancestry_cycle", "label_bounds", "read_exception"].contains(rule),
                  let nodeKind = value["productMutationFailureNodeKind"] as? String,
                  ["element", "text", "comment", "document", "fragment", "other", "missing"].contains(nodeKind) else { return nil }
            safe["productMutationFailureRule"] = rule
            safe["productMutationFailureNodeKind"] = nodeKind
        }
        return safe
    }

    /// Finite rendering measurements only. These fields never grant ownership.
    static func sanitizedQueryTemplateDiagnostic(_ raw: Any) -> [String: Any]? {
        let flags = ["expectedAvailable", "allTextRowsSingleFrame", "rawWholeMatches", "singleFrameWholeMatches"]
        let counts = ["rowCount", "brRowCount", "textRowCount", "directTextNodeMin", "directTextNodeMax",
                      "rawRowMatches", "singleFrameRowMatches", "leadingSpaceRows", "trailingSpaceRows"]
        let keys = Set(flags + counts + ["kind", "selectedMode"])
        guard let value = raw as? [String: Any], Set(value.keys) == keys,
              value["kind"] as? String == "gemini_query_template_v1",
              let mode = value["selectedMode"] as? String,
              ["literal", "ascii_space_frame_v1", "unverified"].contains(mode) else { return nil }
        var safe: [String: Any] = ["kind": "gemini_query_template_v1", "selectedMode": mode]
        var measured: [String: Int64] = [:], observed: [String: Bool] = [:]
        for key in counts {
            guard let count = ComputerToolArgumentContract.exactInt64(value[key]), (0...8_192).contains(count) else { return nil }
            measured[key] = count; safe[key] = count
        }
        for key in flags {
            guard let flag = firstUserDiagnosticBool(value[key]) else { return nil }
            observed[key] = flag; safe[key] = flag
        }
        let rows = measured["rowCount"]!, textRows = measured["textRowCount"]!
        guard rows > 0, measured["brRowCount"]! + textRows == rows,
              measured["directTextNodeMin"]! <= measured["directTextNodeMax"]!,
              ["rawRowMatches", "singleFrameRowMatches"].allSatisfy({ measured[$0]! <= rows }),
              ["leadingSpaceRows", "trailingSpaceRows"].allSatisfy({ measured[$0]! <= textRows }),
              textRows != 0 || measured["directTextNodeMax"]! == 0 else { return nil }
        let expected = observed["expectedAvailable"]!, framed = observed["allTextRowsSingleFrame"]!
        let rawMatch = observed["rawWholeMatches"]!, frameMatch = observed["singleFrameWholeMatches"]!
        guard expected || (!rawMatch && !frameMatch && measured["rawRowMatches"] == 0 && measured["singleFrameRowMatches"] == 0),
              !frameMatch || framed,
              framed || measured["singleFrameRowMatches"] == 0,
              !framed || measured["leadingSpaceRows"] == textRows && measured["trailingSpaceRows"] == textRows else { return nil }
        switch mode {
        case "literal": guard rawMatch else { return nil }
        case "ascii_space_frame_v1": guard !rawMatch, frameMatch else { return nil }
        default: guard !rawMatch, !frameMatch else { return nil }
        }
        return safe
    }

    /// Claude's early count guard precedes body/proof initialization for this
    /// read. Preserve only its captured count decision, never authority.
    static func sanitizedClaudeUserCountDiagnostic(_ raw: String, provider: Provider) -> String? {
        claudeUserCountDiagnostic(raw, provider: provider)?.text
    }

    private static func claudeUserCountDiagnostic(_ raw: String, provider: Provider)
        -> (text: String, count: Int64, detachedWithoutWarning: Bool)? {
        guard provider == .claude, raw.utf8.count <= 512,
              let value = try? JSONSerialization.jsonObject(with: Data(raw.utf8)) as? [String: Any],
              let kind = value["kind"] as? String, value["provider"] as? String == "claude",
              let count = ComputerToolArgumentContract.exactInt64(value["userCount"]), (0...1_000).contains(count),
              let saturated = firstUserDiagnosticBool(value["userCountSaturated"]), !saturated || count == 1_000 else { return nil }
        let baseKeys: Set<String> = ["kind", "provider", "userCount", "userCountSaturated", "expectedCounts"]
        var safe: [String: Any] = ["kind": kind, "provider": "claude", "userCount": count, "userCountSaturated": saturated]
        var detachedWithoutWarning = false
        if kind == "claude_missing_user_v1" {
            guard count == 0, !saturated, Set(value.keys) == baseKeys.union(["priorRoot", "warningHook"]),
                  let expected = value["expectedCounts"] as? [Any], expected.count == 1,
                  ComputerToolArgumentContract.exactInt64(expected[0]) == 1,
                  let root = value["priorRoot"] as? String,
                  ["unavailable", "detached", "outside_tree", "marker_lost", "indeterminate"].contains(root),
                  let warning = value["warningHook"] as? String, ["none", "single_visible", "ambiguous", "unverified"].contains(warning),
                  root != "unavailable" || warning == "unverified" else { return nil }
            safe["priorRoot"] = root
            safe["warningHook"] = warning
            detachedWithoutWarning = root == "detached" && warning == "none"
        } else {
            guard kind == "claude_user_count_v1", Set(value.keys) == baseKeys else { return nil }
        }
        if value["expectedCounts"] is NSNull { safe["expectedCounts"] = NSNull() }
        else {
            guard let rawCounts = value["expectedCounts"] as? [Any], rawCounts.count <= 3 else { return nil }
            let counts = rawCounts.compactMap { ComputerToolArgumentContract.exactInt64($0) }
            guard counts.count == rawCounts.count, counts.allSatisfy({ (0...1_000).contains($0) }) else { return nil }
            safe["expectedCounts"] = counts
        }
        guard let bytes = try? JSONSerialization.data(withJSONObject: safe, options: .sortedKeys), bytes.count <= 512 else { return nil }
        return (String(decoding: bytes, as: UTF8.self), count, detachedWithoutWarning)
    }

    static func sanitizedFirstUserStructure(_ raw: String, provider: Provider) -> String? {
        guard raw.utf8.count <= 8_192,
              let value = try? JSONSerialization.jsonObject(with: Data(raw.utf8)) as? [String: Any],
              value["kind"] as? String == "first_user_structure", value["provider"] as? String == provider.rawValue else { return nil }
        let tags: Set<String> = ["none", "div", "span", "p", "pre", "code", "button", "section", "article", "user-query", "a", "strong", "em", "ol", "ul", "li", "br", "input", "textarea", "mat-icon", "h1", "h2", "h3", "h4", "h5", "h6"]
        let utilityClasses: Set<String> = ["ng-star-inserted", "cdk-visually-hidden", "hidden", "invisible", "truncate", "overflow-hidden", "whitespace-pre-wrap"]
        let sitePrefixes = ["query-", "user-query-", "gds-", "mat-", "cdk-", "ng-"]
        func shape(_ source: [String: Any], discovery: Bool = false) -> [String: Any]? {
            guard let tag = source["tag"] as? String,
                  tag.range(of: #"^[a-z][a-z0-9-]{0,31}$"#, options: .regularExpression) != nil,
                  let classes = source["classes"] as? [String], classes.count <= 6,
                  classes.allSatisfy({ $0.range(of: #"^[A-Za-z0-9_-]{1,48}$"#, options: .regularExpression) != nil }) else { return nil }
            let safeClasses = classes.filter { token in
                utilityClasses.contains(token) || discovery && sitePrefixes.contains { token.hasPrefix($0) }
            }
            return ["tag": tags.contains(tag) ? tag : "other", "classes": safeClasses]
        }
        guard let root = value["root"] as? [String: Any], let safeRoot = shape(root),
              let body = value["body"] as? [String: Any], let safeBody = shape(body) else { return nil }
        var safe: [String: Any] = ["kind": "first_user_structure", "provider": provider.rawValue, "root": safeRoot, "body": safeBody]
        for key in ["userCount", "textLength", "lineCount", "markerOccurrences", "controlDescendants"] {
            let limit = key == "textLength" || key == "lineCount" ? 220_001 : 1_000
            guard let count = value[key] as? Int, (0...limit).contains(count) else { return nil }
            safe[key] = count
        }
        for key in ["markerFinalLine", "submitted", "markerMatches"] {
            guard let flag = firstUserDiagnosticBool(value[key]) else { return nil }
            safe[key] = flag
        }
        if let action = value["action"] {
            guard let action = action as? String, firstUserDiagnosticActions.contains(action) else { return nil }
            safe["action"] = action
        }
        if let scope = value["scope"] {
            guard let scope = scope as? String, firstUserDiagnosticScopes.contains(scope) else { return nil }
            safe["scope"] = scope
        }
        if let rawReason = value["reason"] {
            guard let reason = rawReason as? String,
                  firstUserDiagnosticReasons.contains(reason) || provider == .gemini && reason == "submission_text" else { return nil }
            safe["reason"] = reason
        }
        if let rawScope = value["descendantScope"] {
            guard provider == .gemini,
                  rawScope as? String == "selected_body" else { return nil }
            safe["descendantScope"] = "selected_body"
        }
        if let query = value["queryTemplate"] {
            guard provider == .gemini, safe["descendantScope"] as? String == "selected_body",
                  let projected = sanitizedQueryTemplateDiagnostic(query) else { return nil }
            safe["queryTemplate"] = projected
        }
        for key in ["pinnedFingerprintMatch", "nativeFingerprintMatch", "allowFirstUserBinding", "allowFirstUserExpansion",
                    "allowBoundFirstUserExpansion", "allowProvisionalFirstUserExpansion", "boundRootSame", "boundBodySame", "boundNativePinMatches",
                    "boundOldRootConnected", "boundOldBodyConnected", "privatePinPresent", "expectedFingerprintPresent",
                    "markerValid", "firstPromptPresent", "firstPromptMatches"] {
            if let rawFlag = value[key] {
                guard let flag = firstUserDiagnosticBool(rawFlag) else { return nil }
                safe[key] = flag
            }
        }
        if firstUserInitialExpansionFlags.contains(where: { value[$0] != nil }) {
            guard provider == .chatgpt else { return nil }
            for key in firstUserInitialExpansionFlags {
                guard let flag = firstUserDiagnosticBool(value[key]) else { return nil }
                safe[key] = flag
            }
        }
        if let lifecycle = value["recoveryLifecycle"] {
            guard provider == .chatgpt, let projected = sanitizedRecoveryLifecycle(lifecycle) else { return nil }
            safe["recoveryLifecycle"] = projected
        }
        if let rawSelection = value["bodySelection"] {
            let selections: Set<String> = ["markdown_user_message", "whitespace_pre_wrap", "author_user", "root_fallback", "none", "unmatched"]
            guard let selection = rawSelection as? String, selections.contains(selection) else { return nil }
            safe["bodySelection"] = selection
        }
        if let rawOutcome = value["expansionOutcome"] {
            let outcomes: Set<String> = ["not_requested", "ineligible", "unavailable", "ambiguous", "disabled", "obstructed", "claimed",
                "model_unverified", "timeout", "context_changed", "node_changed", "text_mismatch", "expanded", "failed"]
            guard let outcome = rawOutcome as? String, outcomes.contains(outcome) else { return nil }
            safe["expansionOutcome"] = outcome
        }
        if let rawExposure = value["expansionExposure"] {
            guard provider == .chatgpt, let exposure = rawExposure as? [String: Any] else { return nil }
            let hits: Set<String> = ["unavailable", "invalid_rect", "outside_viewport", "pointer_events",
                "self", "descendant", "ancestor", "other", "none"]
            var projected: [String: Any] = [:]
            for key in ["beforeScroll", "afterScroll", "final"] {
                guard let hit = exposure[key] as? String,
                      hits.contains(hit) || key == "afterScroll" && hit == "not_scrolled" else { return nil }
                projected[key] = hit
            }
            for key in ["scrolled", "waited"] {
                guard let flag = firstUserDiagnosticBool(exposure[key]) else { return nil }
                projected[key] = flag
            }
            guard let outcome = exposure["waitOutcome"] as? String,
                  ["not_needed", "ready", "expired", "context_changed", "control_changed", "model_changed", "failed"].contains(outcome),
                  let milliseconds = ComputerToolArgumentContract.exactInt64(exposure["waitMilliseconds"]),
                  (0...1_800).contains(milliseconds) else { return nil }
            projected["waitOutcome"] = outcome; projected["waitMilliseconds"] = milliseconds
            safe["expansionExposure"] = projected
        }
        if let rawFailure = value["expansionContextFailure"] {
            let failures: Set<String> = ["frame", "provider", "origin", "owner", "user_count", "submission", "submission_count",
                "marker", "prompt", "private_pin", "product", "temporary", "root", "body", "conversation_route",
                "conversation_identity", "url", "continuation", "deadline"]
            guard let failure = rawFailure as? String, failures.contains(failure) else { return nil }
            safe["expansionContextFailure"] = failure
        }
        if let rawFailure = value["expansionAdmissionFailure"] {
            let failures: Set<String> = ["suppressed", "action", "binding", "native_pin", "private_pin", "claim_spent",
                "user_count", "submission", "submission_count", "marker", "prompt", "model_choice", "text_prefix",
                "frame", "provider", "origin", "owner", "product", "temporary", "root", "body",
                "conversation_route", "conversation_identity", "url"]
            guard let failure = rawFailure as? String, failures.contains(failure) else { return nil }
            safe["expansionAdmissionFailure"] = failure
        }
        if let rawError = value["expansionModelError"] {
            let errors: Set<String> = ["model_unverified", "model_unavailable", "model_mismatch", "document_changed",
                "conversation_changed", "product_mode_unverified", "temporary_mode_unverified"]
            guard let error = rawError as? String, errors.contains(error) else { return nil }
            safe["expansionModelError"] = error
        }
        guard let productDiagnostic = sanitizedProductProofDiagnostic(value) else { return nil }
        safe.merge(productDiagnostic) { _, projected in projected }
        for key in firstUserBodyLengths + firstUserBodyCounts {
            if let rawCount = value[key] {
                let limit: Int64 = firstUserBodyLengths.contains(key) ? 220_001 : 1_000
                guard let count = ComputerToolArgumentContract.exactInt64(rawCount), (0...limit).contains(count) else { return nil }
                safe[key] = count
            }
        }
        for key in firstUserBodyFlags {
            if let rawFlag = value[key] {
                guard let flag = firstUserDiagnosticBool(rawFlag) else { return nil }
                safe[key] = flag
            }
        }
        if firstUserPayloadKeys.contains(where: { value[$0] != nil }) {
            guard provider == .chatgpt else { return nil }
            var flags: [String: Bool] = [:]
            for key in firstUserPayloadFlags {
                guard let flag = firstUserDiagnosticBool(value[key]) else { return nil }
                flags[key] = flag; safe[key] = flag
            }
            let fields: [String: Set<String>] = [
                "payloadMismatchField": ["none", "instructions", "input", "tools", "metadata", "other"],
                "payloadMismatchKind": ["none", "container_type", "leaf_type", "leaf_value", "array_length", "object_keys"],
                "payloadExpectedType": ["none", "missing", "object", "array", "string", "number", "boolean", "null"],
                "payloadRenderedType": ["none", "missing", "object", "array", "string", "number", "boolean", "null"],
                "payloadUnavailableReason": ["none", "missing_frame", "parse_failure", "bounds", "number_precision"],
            ]
            for (key, allowed) in fields {
                guard let text = value[key] as? String, allowed.contains(text) else { return nil }
                safe[key] = text
            }
            let frames = flags["payloadExpectedFrameUnique"] == true && flags["payloadRenderedFrameUnique"] == true
            let parsed = flags["payloadExpectedParsed"] == true && flags["payloadRenderedParsed"] == true
            guard flags["payloadExpectedParsed"] != true || flags["payloadExpectedFrameUnique"] == true,
                  flags["payloadRenderedParsed"] != true || flags["payloadRenderedFrameUnique"] == true,
                  flags["payloadOutsideFrameMatches"] != true || frames else { return nil }
            let compared = flags["payloadCompared"] == true, equal = flags["payloadParsedJSONEqual"] == true
            let noMismatch = value["payloadMismatchField"] as? String == "none" && value["payloadMismatchKind"] as? String == "none"
                && value["payloadExpectedType"] as? String == "none" && value["payloadRenderedType"] as? String == "none"
            if !compared {
                guard !equal, flags["payloadObjectKeyOrderChanged"] != true, noMismatch,
                      let reason = value["payloadUnavailableReason"] as? String, reason != "none" else { return nil }
                if reason == "missing_frame" { guard !frames else { return nil } }
                if reason == "parse_failure" { guard frames, !parsed else { return nil } }
                if reason == "number_precision" { guard frames, parsed else { return nil } }
            } else {
                guard frames, parsed, value["payloadUnavailableReason"] as? String == "none" else { return nil }
                if equal { guard noMismatch else { return nil } }
                else {
                    guard value["payloadMismatchField"] as? String != "none", value["payloadMismatchKind"] as? String != "none",
                          let expected = value["payloadExpectedType"] as? String, expected != "none",
                          let rendered = value["payloadRenderedType"] as? String, rendered != "none" else { return nil }
                    let containers: Set<String> = ["object", "array"]
                    switch value["payloadMismatchKind"] as? String {
                    case "container_type": guard expected != rendered, expected != "missing", rendered != "missing",
                        containers.contains(expected) || containers.contains(rendered) else { return nil }
                    case "leaf_type": guard expected != rendered, !containers.contains(expected), !containers.contains(rendered), expected != "missing", rendered != "missing" else { return nil }
                    case "leaf_value": guard expected == rendered, ["string", "number", "boolean"].contains(expected) else { return nil }
                    case "array_length": guard expected == "array", rendered == "array" else { return nil }
                    case "object_keys": guard (expected == "missing") != (rendered == "missing") else { return nil }
                    default: return nil
                    }
                }
            }
        }
        if firstUserLiteralDOMKeys.contains(where: { value[$0] != nil }) {
            guard provider == .chatgpt else { return nil }
            for key in firstUserLiteralDOMFlags {
                guard let flag = firstUserDiagnosticBool(value[key]) else { return nil }
                safe[key] = flag
            }
            for key in firstUserLiteralDOMCounts {
                let limit: Int64 = key == "literalDOMLength" ? 180_201 : key == "literalDOMMaxDepth" ? 65 : key == "literalDOMNodeCount" ? 8_193 : 8_192
                guard let count = ComputerToolArgumentContract.exactInt64(value[key]), (0...limit).contains(count) else { return nil }
                safe[key] = count
            }
            if let rawLinks = value["literalDOMLinkCount"] {
                guard let links = ComputerToolArgumentContract.exactInt64(rawLinks), (0...8_192).contains(links) else { return nil }
                safe["literalDOMLinkCount"] = links
            }
            guard let reason = value["literalDOMUnavailableReason"] as? String,
                  ["none", "read_failure", "hidden_markup", "inert_markup", "control_markup", "unsupported_markup", "node_budget", "depth_budget", "character_budget"].contains(reason),
                  let payloadReason = value["literalDOMPayloadUnavailableReason"] as? String,
                  ["unavailable", "none", "missing_frame", "parse_failure", "bounds", "number_precision"].contains(payloadReason) else { return nil }
            safe["literalDOMUnavailableReason"] = reason; safe["literalDOMPayloadUnavailableReason"] = payloadReason
            let available = safe["literalDOMAvailable"] as? Bool == true
            if firstUserLiteralDOMFailureKeys.contains(where: { value[$0] != nil }) {
                let tags: Set<String> = ["none", "other", "div", "span", "p", "pre", "code", "button", "section", "article", "a", "strong", "em", "ol", "ul", "li", "br", "input", "textarea"]
                guard !available, ["unsupported_markup", "control_markup"].contains(reason),
                      let kind = value["literalDOMFailureNodeKind"] as? String, ["element", "comment", "other"].contains(kind),
                      let tag = value["literalDOMFailureTag"] as? String, tags.contains(tag),
                      let parent = value["literalDOMFailureParentTag"] as? String, tags.contains(parent),
                      let rule = value["literalDOMFailureRule"] as? String else { return nil }
                switch rule {
                case "node_type": guard reason == "unsupported_markup", kind != "element", tag == "none" else { return nil }
                case "tag": guard reason == "unsupported_markup", kind == "element", !["none", "div", "span", "p", "br"].contains(tag) else { return nil }
                case "nested_div": guard reason == "unsupported_markup", kind == "element", tag == "div", parent != "none" else { return nil }
                case "paragraph_parent": guard reason == "unsupported_markup", kind == "element", tag == "p", parent != "none" else { return nil }
                case "control": guard reason == "control_markup", kind == "element", tag != "none" else { return nil }
                default: return nil
                }
                for key in firstUserLiteralDOMFailureKeys { safe[key] = value[key] }
            }
            let frame = safe["literalDOMFrameUnique"] as? Bool == true, parsed = safe["literalDOMFrameParsed"] as? Bool == true
            let compared = safe["literalDOMPayloadCompared"] as? Bool == true, equal = safe["literalDOMParsedJSONEqual"] as? Bool == true
            let nodes = safe["literalDOMNodeCount"] as? Int64 ?? 0
            let links = safe["literalDOMLinkCount"] as? Int64 ?? 0
            guard (safe["literalDOMParagraphCount"] as? Int64 ?? 0) + (safe["literalDOMBRCount"] as? Int64 ?? 0) + links <= nodes,
                  links == 0 || (safe["literalDOMParagraphCount"] as? Int64 ?? 0) > 0 && (safe["literalDOMMaxDepth"] as? Int64 ?? 0) >= 2,
                  (safe["literalDOMMaxDepth"] as? Int64 ?? 0) <= max(0, nodes - 1) else { return nil }
            if available {
                guard reason == "none", payloadReason != "unavailable",
                      (safe["literalDOMLength"] as? Int64 ?? 0) <= 180_200,
                      nodes > 0, nodes <= 8_192,
                      (safe["literalDOMMaxDepth"] as? Int64 ?? 0) <= 64,
                      !parsed || frame, !equal || compared, !compared || parsed && payloadReason == "none",
                      payloadReason != "none" || compared else { return nil }
                if payloadReason == "missing_frame" { guard !parsed else { return nil } }
                if ["bounds", "number_precision"].contains(payloadReason) { guard parsed else { return nil } }
            } else {
                guard reason != "none", payloadReason == "unavailable",
                      firstUserLiteralDOMFlags.filter({ $0 != "literalDOMAvailable" }).allSatisfy({ safe[$0] as? Bool == false }) else { return nil }
                if reason == "node_budget" { guard safe["literalDOMNodeCount"] as? Int64 == 8_193 else { return nil } }
                if reason == "depth_budget" { guard safe["literalDOMMaxDepth"] as? Int64 == 65 else { return nil } }
                if reason == "character_budget" { guard safe["literalDOMLength"] as? Int64 == 180_201 else { return nil } }
            }
        }
        for key in firstUserTextFlags {
            if let rawFlag = value[key] {
                guard let flag = firstUserDiagnosticBool(rawFlag) else { return nil }
                safe[key] = flag
            }
        }
        for key in firstUserTextLengths + firstUserTextCounts {
            if let rawCount = value[key] {
                let limit: Int64 = firstUserTextLengths.contains(key) ? 180_200 : 1_000
                guard let count = ComputerToolArgumentContract.exactInt64(rawCount), (0...limit).contains(count) else { return nil }
                safe[key] = count
            }
        }
        if let rawClass = value["expansionFirstMismatchClass"] {
            guard let mismatch = rawClass as? String,
                  ["none", "end", "ascii_space", "unicode_space", "format", "punctuation", "content"].contains(mismatch) else { return nil }
            safe["expansionFirstMismatchClass"] = mismatch
        }
        let analyzedTextKeys = firstUserTextKeys.filter { !["expansionTextAnalyzed", "expansionClicked"].contains($0) }
        if analyzedTextKeys.contains(where: { safe[$0] != nil }), safe["expansionTextAnalyzed"] as? Bool != true { return nil }
        if safe["expansionFirstMismatchOffset"] != nil {
            guard let mismatch = safe["expansionFirstMismatchClass"] as? String, mismatch != "none" else { return nil }
        }
        if firstUserTextCharacters.contains(where: { value[$0] != nil }) {
            guard safe["expansionFirstMismatchOffset"] != nil,
                  safe["expansionASCIIPromptMatches"] as? Bool == false,
                  safe["expansionTextAnalyzed"] as? Bool == true else { return nil }
            for key in firstUserTextCharacters {
                guard let label = value[key] as? String, firstUserCharacterLabels.contains(label) else { return nil }
                if label == "end" {
                    guard safe["expansionFirstMismatchClass"] as? String == "end" else { return nil }
                }
                safe[key] = label
            }
            // Distinct letters/digits deliberately collapse to "other".
            let actual = safe[firstUserTextCharacters[0]] as? String
            let expected = safe[firstUserTextCharacters[1]] as? String
            guard actual != expected || actual == "other" else { return nil }
        }
        // An unavailable alternate observation must not look like a verified
        // absence of the marker. The adapter omits these fields over its limit.
        for prefix in ["bodyTextContent", "rootRendered", "rootTextContent"] {
            if safe[prefix + "MarkerOccurrences"] != nil || safe[prefix + "MarkerFinalLine"] != nil {
                guard safe[prefix + "Analyzed"] as? Bool == true else { return nil }
            }
        }
        if safe["renderedPrefixOfFirstPrompt"] != nil, safe["firstPromptAnalyzed"] as? Bool != true { return nil }
        if let rawSnapshot = value["snapshot"] {
            guard let snapshot = rawSnapshot as? [String: Any] else { return nil }
            var projected: [String: Bool] = [:]
            for key in ["rootSame", "bodySame", "bodyConnected", "textSame", "countSame", "urlSame", "originSame", "ownerSame"] {
                guard let flag = firstUserDiagnosticBool(snapshot[key]) else { return nil }
                projected[key] = flag
            }
            safe["snapshot"] = projected
        }
        if let rawDescendants = value["descendants"] {
            guard let descendants = rawDescendants as? [[String: Any]], descendants.count <= 16 else { return nil }
            var projected: [[String: Any]] = []
            for node in descendants {
                guard var child = shape(node, discovery: true), let path = node["path"] as? [Int],
                      path.count <= 16, path.allSatisfy({ (0...1_000).contains($0) }) else { return nil }
                child["path"] = path
                for key in ["childElements", "controls", "textLength"] {
                    guard let count = node[key] as? Int, (0...(key == "textLength" ? 220_001 : 1_000)).contains(count) else { return nil }
                    child[key] = count
                }
                for key in ["markerExact", "markerContained", "visible", "editable"] {
                    guard let flag = firstUserDiagnosticBool(node[key]) else { return nil }
                    child[key] = flag
                }
                if node["outboundInnerTextMatches"] != nil || node["outboundTextContentMatches"] != nil {
                    guard provider == .gemini, safe["descendantScope"] as? String == "selected_body",
                          let inner = firstUserDiagnosticBool(node["outboundInnerTextMatches"]),
                          let content = firstUserDiagnosticBool(node["outboundTextContentMatches"]) else { return nil }
                    child["outboundInnerTextMatches"] = inner
                    child["outboundTextContentMatches"] = content
                }
                let headingFlags = ["headingSemantic", "absolutePosition", "onePixelBox", "overflowHidden", "rectClipped", "insetClipped"]
                if headingFlags.contains(where: { node[$0] != nil }) {
                    guard provider == .gemini else { return nil }
                    for key in headingFlags {
                        guard let flag = firstUserDiagnosticBool(node[key]) else { return nil }
                        child[key] = flag
                    }
                }
                projected.append(child)
            }
            safe["descendants"] = projected
        }
        guard let bytes = try? JSONSerialization.data(withJSONObject: safe, options: .sortedKeys), bytes.count <= 8_192 else { return nil }
        return String(data: bytes, encoding: .utf8)
    }

    /// Keep each already-sanitized record below unified logging's message cap.
    static func firstUserStructureDiagnosticRecords(_ raw: String, provider: Provider, expectedReason: String? = nil) -> [String]? {
        guard let safe = sanitizedFirstUserStructure(raw, provider: provider),
              var summary = try? JSONSerialization.jsonObject(with: Data(safe.utf8)) as? [String: Any] else { return nil }
        if let expectedReason, summary["reason"] as? String != expectedReason { return nil }
        let children = summary.removeValue(forKey: "descendants") as? [[String: Any]] ?? []
        var queryObservation = summary.removeValue(forKey: "queryTemplate") as? [String: Any] ?? [:]
        if !queryObservation.isEmpty { queryObservation["provider"] = provider.rawValue }
        var payloadObservation: [String: Any] = [:]
        for key in firstUserPayloadKeys {
            if let value = summary.removeValue(forKey: key) { payloadObservation[key] = value }
        }
        if !payloadObservation.isEmpty {
            payloadObservation["kind"] = "first_user_payload"; payloadObservation["provider"] = provider.rawValue
            for key in ["action", "scope"] { payloadObservation[key] = summary[key] }
        }
        var literalDOMObservation: [String: Any] = [:]
        for key in firstUserLiteralDOMKeys {
            if let value = summary.removeValue(forKey: key) { literalDOMObservation[key] = value }
        }
        if !literalDOMObservation.isEmpty {
            literalDOMObservation["kind"] = "first_user_literal_dom"; literalDOMObservation["provider"] = provider.rawValue
            for key in ["action", "scope"] { literalDOMObservation[key] = summary[key] }
        }
        var textObservation: [String: Any] = [:]
        for key in firstUserTextKeys {
            if let value = summary.removeValue(forKey: key) { textObservation[key] = value }
        }
        if !textObservation.isEmpty {
            textObservation["kind"] = "first_user_text"; textObservation["provider"] = provider.rawValue
            for key in ["action", "scope"] { textObservation[key] = summary[key] }
        }
        // Product-control provenance has its own bounded record so diagnosing
        // message rendering cannot push the body observation past the log cap.
        var productObservation: [String: Any] = [:]
        for key in productProofDiagnosticKeys {
            if let value = summary.removeValue(forKey: key) { productObservation[key] = value }
        }
        if !productObservation.isEmpty {
            productObservation["kind"] = "first_user_product_proof"; productObservation["provider"] = provider.rawValue
            for key in ["action", "scope"] { productObservation[key] = summary[key] }
        }
        var bodyObservation: [String: Any] = [:]
        for key in ["bodySelection", "expansionOutcome", "expansionContextFailure", "expansionAdmissionFailure", "expansionModelError"] + firstUserBodyLengths + firstUserBodyCounts + firstUserBodyFlags {
            if let value = summary.removeValue(forKey: key) { bodyObservation[key] = value }
        }
        if !bodyObservation.isEmpty {
            bodyObservation["kind"] = "first_user_body"; bodyObservation["provider"] = provider.rawValue
            for key in ["action", "scope"] { bodyObservation[key] = summary[key] }
        }
        // Retain the original claim's finite facts separately from a later
        // generic continuation rejection. No text, route or proof is exported.
        var initialExpansion: [String: Any] = [:]
        for key in firstUserInitialExpansionFlags {
            if let value = summary.removeValue(forKey: key) { initialExpansion[key] = value }
        }
        if !initialExpansion.isEmpty {
            initialExpansion["kind"] = "first_user_initial_expansion"; initialExpansion["provider"] = provider.rawValue
            for key in ["action", "scope"] { initialExpansion[key] = summary[key] }
        }
        var exposure = summary.removeValue(forKey: "expansionExposure") as? [String: Any] ?? [:]
        if !exposure.isEmpty {
            exposure["kind"] = "first_user_expansion_exposure"; exposure["provider"] = provider.rawValue
            for key in ["action", "scope"] { exposure[key] = summary[key] }
        }
        var recovery = summary.removeValue(forKey: "recoveryLifecycle") as? [String: Any] ?? [:]
        if !recovery.isEmpty {
            recovery["kind"] = "first_user_recovery_lifecycle"; recovery["provider"] = provider.rawValue
            for key in ["action", "scope"] { recovery[key] = summary[key] }
        }
        // Keep optional context separate if the full summary exceeds the same
        // existing log cap. Adding diagnostics must not discard the branch.
        var context: [String: Any] = [:]
        if let bytes = try? JSONSerialization.data(withJSONObject: summary), bytes.count > 960 {
            context = ["kind": "first_user_context", "provider": provider.rawValue]
            for key in ["scope", "action", "allowFirstUserBinding", "allowFirstUserExpansion",
                        "allowBoundFirstUserExpansion", "allowProvisionalFirstUserExpansion", "boundRootSame", "boundBodySame", "boundNativePinMatches",
                        "boundOldRootConnected", "boundOldBodyConnected", "privatePinPresent", "expectedFingerprintPresent",
                        "markerValid", "firstPromptPresent", "firstPromptMatches", "snapshot"] {
                if let value = summary.removeValue(forKey: key) { context[key] = value }
            }
        }
        var records: [String] = []
        for value in [summary] + (context.isEmpty ? [] : [context]) + (bodyObservation.isEmpty ? [] : [bodyObservation])
            + (initialExpansion.isEmpty ? [] : [initialExpansion])
            + (exposure.isEmpty ? [] : [exposure])
            + (recovery.isEmpty ? [] : [recovery])
            + (productObservation.isEmpty ? [] : [productObservation]) + (textObservation.isEmpty ? [] : [textObservation])
            + (payloadObservation.isEmpty ? [] : [payloadObservation]) + (literalDOMObservation.isEmpty ? [] : [literalDOMObservation])
            + (queryObservation.isEmpty ? [] : [queryObservation]) + children {
            guard let bytes = try? JSONSerialization.data(withJSONObject: value, options: .sortedKeys), bytes.count <= 960 else { return nil }
            records.append(String(decoding: bytes, as: UTF8.self))
        }
        return records
    }

    private func logFirstUserStructure(_ records: [String], sequence: Int, isFailure: Bool = false,
                                       action: String? = nil, allowsBlockedProvider: Bool = false) {
        // Optional native call context distinguishes the initial early-count
        // failure from cleanup's later inspect without trusting page metadata.
        let context = action.flatMap { Self.firstUserDiagnosticActions.contains($0)
            ? "action=\($0) allowBlockedProvider=\(allowsBlockedProvider) " : nil } ?? ""
        var childIndex = 0
        for (index, safe) in records.enumerated() {
            let event: String
            if index == 0 { event = "firstUserStructure" }
            else if safe.contains("\"kind\":\"first_user_context\"") {
                event = "firstUserContext"
            }
            else if safe.contains("\"kind\":\"first_user_body\"") {
                event = "firstUserBody"
            }
            else if safe.contains("\"kind\":\"first_user_initial_expansion\"") {
                event = "firstUserInitialExpansion"
            }
            else if safe.contains("\"kind\":\"first_user_expansion_exposure\"") {
                event = "firstUserExpansionExposure"
            }
            else if safe.contains("\"kind\":\"first_user_recovery_lifecycle\"") {
                event = "firstUserRecoveryLifecycle"
            }
            else if safe.contains("\"kind\":\"first_user_text\"") {
                event = "firstUserText"
            }
            else if safe.contains("\"kind\":\"first_user_payload\"") {
                event = "firstUserPayload"
            }
            else if safe.contains("\"kind\":\"first_user_literal_dom\"") {
                event = "firstUserLiteralDOM"
            }
            else if safe.contains("\"kind\":\"gemini_query_template_v1\"") {
                event = "firstUserQueryTemplate"
            }
            else {
                event = "firstUserChild"
            }
            let child = event == "firstUserChild" ? "index=\(childIndex) " : ""
            // Both paths receive only the existing validated finite projection.
            // Retain rejection causes without persisting healthy-read noise.
            if isFailure {
                Self.inspectionLog.error("\(event, privacy: .public) sequence=\(sequence) \(context, privacy: .public)\(child, privacy: .public)\(safe, privacy: .public)")
            } else {
                Self.inspectionLog.info("\(event, privacy: .public) sequence=\(sequence) \(context, privacy: .public)\(child, privacy: .public)\(safe, privacy: .public)")
            }
            if event == "firstUserChild" { childIndex += 1 }
            #if DEBUG
            firstUserStructureEmissionObserverForTesting?(isFailure, safe)
            #endif
        }
        #if DEBUG
        firstUserDiagnosticsObserverForTesting?(records)
        #endif
    }

    enum FirstUserNativeStage: String {
        case adapterRejected = "adapter_rejected"
        case replacementRefreshRejected = "replacement_refresh_rejected"
        case proofFlagsMissing = "proof_flags_missing"
        case fingerprintInvalid = "fingerprint_invalid"
        case fingerprintMismatch = "fingerprint_mismatch"
        case bindingNotAuthorized = "binding_not_authorized"
    }

    /// Native state only: never retain an owner, marker, URL, fingerprint or text.
    struct FirstUserNativeState {
        let sequence: Int, confirmedUsers: Int
        let pendingSubmission: Bool, submitted: Bool, temporary: Bool, fingerprintPresent: Bool
    }

    private func firstUserNativeState(_ session: Session) -> FirstUserNativeState {
        .init(sequence: session.sequence, confirmedUsers: session.confirmedUsers,
              pendingSubmission: session.pendingSubmission, submitted: session.submitted,
              temporary: session.temporary, fingerprintPresent: session.firstUserFingerprint != nil)
    }

    static func firstUserNativeDiagnosticRecords(provider: Provider, action: String, stage: FirstUserNativeStage,
                                                entry: FirstUserNativeState, current: FirstUserNativeState,
                                                observed: [String: Any], refresh: Bool, modelRecheck: Bool, productRecheck: Bool) -> [String]? {
        guard firstUserDiagnosticActions.contains(action) else { return nil }
        var summary: [String: Any] = ["kind": "first_user_native", "provider": provider.rawValue, "action": action,
            "stage": stage.rawValue, "refresh": refresh, "modelRecheck": modelRecheck, "productRecheck": productRecheck,
            "adapterDiagnosticPresent": observed["debugStructure"] != nil,
            "adapterDiagnosticAccepted": (observed["debugStructure"] as? String).flatMap {
                firstUserStructureDiagnosticRecords($0, provider: provider)
            } != nil]
        for key in ["temporary", "firstUserVerified", "firstUserMarkerVerified"] {
            summary[key] = observed[key] == nil ? "absent"
                : firstUserDiagnosticBool(observed[key]).map { $0 ? "true" : "false" } ?? "invalid"
        }
        if let number = ComputerToolArgumentContract.exactInt64(observed["userCount"]), (0...10_000).contains(number) {
            summary["userCountState"] = "valid"; summary["userCount"] = number
        } else { summary["userCountState"] = observed["userCount"] == nil ? "absent" : "invalid" }
        if let fingerprint = observed["firstUserFingerprint"] as? String,
           fingerprint.count == 64, fingerprint.allSatisfy({ $0.isHexDigit && !$0.isUppercase }) {
            summary["fingerprintState"] = "valid"
        } else { summary["fingerprintState"] = observed["firstUserFingerprint"] == nil ? "absent" : "invalid" }
        var values = [summary]
        for (phase, state) in [("entry", entry), ("current", current)] {
            guard (0...10_000).contains(state.sequence), (0...10_000).contains(state.confirmedUsers) else { return nil }
            values.append(["kind": "first_user_native_state", "phase": phase, "sequence": state.sequence,
                "confirmedUsers": state.confirmedUsers, "pendingSubmission": state.pendingSubmission,
                "submitted": state.submitted, "temporary": state.temporary, "fingerprintPresent": state.fingerprintPresent,
                "bindingAllowed": action == "inspect" && state.sequence == 1 && state.pendingSubmission && !state.fingerprintPresent])
        }
        var records: [String] = []
        for value in values {
            guard let bytes = try? JSONSerialization.data(withJSONObject: value, options: .sortedKeys),
                  bytes.count <= 960 else { return nil }
            records.append(String(decoding: bytes, as: UTF8.self))
        }
        return records
    }

    /// Only the fixed Claude adapter's exact pause category is a typed block.
    /// This negative result cannot establish ownership or release a response.
    static func websiteResponseBlockFailure(provider: Provider, detail: Any?) -> Failure? {
        guard provider == .claude, detail as? String == "reasoning_extraction" else { return nil }
        return .responseBlocked(.claude)
    }

    /// Finite evaluated-branch metadata only. Unknown page details never enter
    /// errors or logs; this diagnostic has no action or recovery authority.
    static func groqComposerFailureDiagnostic(action: String, detail: Any?) -> String? {
        let actions: Set<String> = ["inspect", "discoverModels", "selectModel", "modelDiagnostic", "verifyModel",
            "prepare", "insert", "sendReady", "submit", "stop", "clearTranscript", "observeClearTranscript"]
        let reasons: Set<String> = ["editor_missing", "editor_ambiguous", "form_missing", "form_hidden",
            "form_editor_count", "editor_disabled", "editor_hit_test", "editor_not_fresh"]
        guard actions.contains(action) else { return nil }
        let reason = (detail as? String).flatMap { reasons.contains($0) ? $0 : nil } ?? "unknown"
        return "composer_unavailable; action=\(action); detail=\(reason)"
    }

    /// Closed Grok control-branch names only; page text, labels, URLs and other
    /// arbitrary details never enter logs or acquire readiness/retry authority.
    nonisolated static func grokComposerFailureDiagnostic(action: String, detail: Any?) -> String? {
        let actions: Set<String> = ["inspect", "discoverModels", "selectModel", "verifyModel", "enableTemporary",
            "prepare", "insert", "sendReady", "submit", "stop"]
        let reasons: Set<String> = ["initial_editor_ambiguous", "initial_editor_invalid", "initial_action_ambiguous",
            "initial_action_invalid", "editor_missing", "editor_ambiguous", "editor_authored", "action_missing",
            "action_ambiguous", "action_authored", "action_invalid", "editor_not_fresh", "editor_hit_test",
            "initial_editor_tag_textarea", "initial_editor_tag_other", "initial_editor_contenteditable", "initial_editor_role",
            "initial_editor_label", "initial_editor_disconnected", "initial_editor_no_rects", "initial_editor_display_none",
            "initial_editor_visibility_hidden", "initial_editor_hidden_ancestor", "initial_editor_inert_ancestor",
            "initial_editor_aria_hidden_ancestor", "initial_editor_disabled", "initial_editor_aria_disabled"]
        guard actions.contains(action) else { return nil }
        let reason = (detail as? String).flatMap { reasons.contains($0) ? $0 : nil } ?? "unknown"
        return "composer_unavailable; action=\(action); detail=\(reason)"
    }

    /// This is failure metadata only. It distinguishes a missing/malformed
    /// Private control from a failed hit test without admitting any action.
    static func grokPrivateFailureDiagnostic(_ observed: [String: Any], provider: Provider, action: String) -> String? {
        let actions: Set<String> = ["inspect", "discoverModels", "selectModel", "verifyModel", "enableTemporary",
            "prepare", "insert", "sendReady", "submit", "stop"]
        let errors: Set<String> = ["temporary_mode_unavailable", "temporary_mode_unverified"]
        let details: Set<String> = ["private_control_missing", "private_control_shape", "private_control_hit_disabled",
            "private_control_hit_invalid_geometry", "private_control_hit_outside_viewport", "private_control_hit_occluded"]
        guard provider == .grok, actions.contains(action), let error = observed["error"] as? String,
              errors.contains(error) else { return nil }
        let detail = observed["detail"].map { ($0 as? String).flatMap { details.contains($0) ? $0 : nil } ?? "unknown" } ?? "absent"
        return "action=\(action) error=\(error) detail=\(detail)"
    }

    /// Fixed adapter branches only. This projection cannot supply selection
    /// evidence, preserve page content, or change a model rejection.
    static func grokModelFailureDiagnostic(_ observed: [String: Any], provider: Provider, action: String) -> String? {
        let actions: Set<String> = ["inspect", "discoverModels", "selectModel", "verifyModel", "enableTemporary",
            "prepare", "insert", "sendReady", "submit", "stop"]
        let errors: Set<String> = ["model_unverified", "model_mismatch", "model_unavailable", "unknown_action"]
        let details: Set<String> = ["model_trigger_missing", "model_trigger_hidden", "model_trigger_ambiguous",
            "model_trigger_shape", "model_trigger_label", "model_trigger_choice", "model_menu_ambiguous",
            "model_menu_authored", "model_expansion_invalid", "model_collapsed_menu_present", "model_rows_unavailable",
            "model_rows_empty", "model_row_choice", "model_row_checked", "model_row_authored", "model_rows_duplicate",
            "model_checked_count", "model_checked_disabled", "model_checked_label", "model_enabled_count",
            "model_pinned_changed", "model_action_unknown", "model_intent_invalid", "model_operation_changed",
            "model_open_not_closed", "model_trigger_replaced", "model_target_count", "model_selection_changed",
            "model_guard_contradiction", "model_observed_changed", "model_pilot_unavailable", "model_choices_empty",
            "model_verify_missing", "model_required_missing", "model_initial_trigger_ambiguous",
            "model_initial_trigger_invalid", "model_initial_menu_present", "model_closing_trigger_replaced",
            "model_closing_menu_replaced", "model_closing_selection_changed", "model_closing_shape",
            "model_open_hit_disabled", "model_open_hit_invalid_geometry", "model_open_hit_outside_viewport", "model_open_hit_occluded",
            "model_option_hit_disabled", "model_option_hit_invalid_geometry", "model_option_hit_outside_viewport", "model_option_hit_occluded"]
        guard provider == .grok, actions.contains(action), let error = observed["error"] as? String,
              errors.contains(error) else { return nil }
        let detail = observed["detail"].map { ($0 as? String).flatMap { details.contains($0) ? $0 : nil } ?? "unknown" } ?? "absent"
        return "action=\(action) error=\(error) detail=\(detail)"
    }

    /// Native failed-proof location and JSON shape only; no raw model names,
    /// proof strings, page text or URL enter the diagnostic.
    static func grokNativeModelFailureDiagnostic(_ observed: [String: Any], provider: Provider, action: String,
                                                stage: String, failure: Failure) -> String? {
        let actions: Set<String> = ["inspect", "discoverModels", "selectModel", "verifyModel", "enableTemporary",
            "prepare", "insert", "sendReady", "submit", "stop", "cleanup", "other"]
        let stages: Set<String> = ["initial_hydration", "loading_selection_state", "invalid_pending",
            "selection_parse", "evidence_mismatch", "pinned_selection", "after_await"]
        guard provider == .grok, actions.contains(action), stages.contains(stage),
              failure == .modelUnverified || failure == .modelMismatch else { return nil }
        func shape(_ value: Any?) -> String {
            guard let value else { return "absent" }
            if value is NSNull { return "null" }
            return value is [String: Any] ? "object" : "other"
        }
        let evidence = observed["modelEvidence"] as? [String: Any]
        let error = failure == .modelUnverified ? "model_unverified" : "model_mismatch"
        return "action=\(action) error=\(error) stage=\(stage) evidence=\(shape(observed["modelEvidence"]))"
            + " selected=\(shape(evidence?["selected"])) modePresent=\(observed["modeEvidence"] != nil) responsePresent=\(evidence?["response"] != nil)"
    }

    private func logGrokNativeModelFailure(_ observed: [String: Any], session: Session, action: String,
                                           stage: String, failure: Failure) {
        guard !session.loggedGrokModelFailure,
              let diagnostic = Self.grokNativeModelFailureDiagnostic(observed, provider: session.provider,
                action: action, stage: stage, failure: failure) else { return }
        session.loggedGrokModelFailure = true
        Self.inspectionLog.notice("modelFailure provider=grok origin=native \(diagnostic, privacy: .public) sequence=\(session.sequence) temporary=\(session.temporary) modelSelectionRequested=\(session.modelSelectionRequested) modelSelectionVerified=\(session.modelSelectionVerified)")
    }

    /// Failure-only branch and shape metadata. The exact finite packet excludes
    /// page strings and cannot grant first-message binding, output or cleanup.
    nonisolated static func grokFirstUserFailureDiagnostic(_ observed: [String: Any], provider: Provider, action: String) -> String? {
        let actions: Set<String> = ["inspect", "discoverModels", "selectModel", "verifyModel", "enableTemporary",
            "prepare", "insert", "sendReady", "submit", "stop"]
        let countKeys = ["users", "answers", "bodies"]
        let sizeKeys = ["observedUTF16", "expectedUTF16", "observedLines", "expectedLines"]
        let flagKeys = ["bodyVisible", "textContentMatches", "innerTextMatches"]
        let categories: [String: Set<String>] = [
            "stage": ["entry", "before_hash", "after_hash", "recheck"],
            "reason": ["body_count", "body_visibility", "body_owner", "submission_state", "marker_state", "payload_text",
                "marker_suffix", "marker_count", "node_identity", "bound_identity", "fingerprint", "bound_missing", "model_after_hash"],
            "textDifference": ["unavailable", "none", "blank_lines", "whitespace", "other"],
            "identity": ["not_checked", "stable", "root_changed", "body_changed", "parent_changed", "text_changed"],
        ]
        let keys = Set(["version"] + countKeys + sizeKeys + flagKeys + Array(categories.keys))
        guard provider == .grok, actions.contains(action),
              observed["error"] as? String == "conversation_changed", observed["detail"] as? String == "first_user_message",
              let value = observed["grokFirstUserFailureDiagnostic"] as? [String: Any],
              Set(value.keys) == (value["mismatch"] == nil ? keys : keys.union(["mismatch"])),
              ComputerToolArgumentContract.exactInt64(value["version"]) == 1 else { return nil }
        var safe: [String: Any] = ["version": 1, "action": action]
        for (key, choices) in categories {
            guard let label = value[key] as? String, choices.contains(label) else { return nil }
            safe[key] = label
        }
        for key in countKeys {
            guard let count = ComputerToolArgumentContract.exactInt64(value[key]), (0...4).contains(count) else { return nil }
            safe[key] = count
        }
        for key in sizeKeys {
            if value[key] is NSNull { safe[key] = NSNull(); continue }
            // 220001 is the adapter's bounded overflow sentinel, not exact size.
            guard let count = ComputerToolArgumentContract.exactInt64(value[key]), (0...220_001).contains(count) else { return nil }
            safe[key] = count
        }
        for key in flagKeys {
            if value[key] is NSNull { safe[key] = NSNull(); continue }
            guard let flag = firstUserDiagnosticBool(value[key]) else { return nil }
            safe[key] = flag
        }
        if let rawMismatch = value["mismatch"] {
            let integers = ["offset", "line", "column", "lastExpectedLine", "lastObservedLine",
                "expectedFirstLineLength", "observedFirstLineLength", "expectedLastLineLength", "observedLastLineLength"]
            let nearCounts = ["nearBackticksExpected", "nearBackticksObserved", "nearBackslashesExpected", "nearBackslashesObserved"]
            let kinds = ["expectedFirstKind", "observedFirstKind", "expectedLastKind", "observedLastKind"]
            guard firstUserDiagnosticBool(value["innerTextMatches"]) == false,
                  let difference = value["textDifference"] as? String, ["blank_lines", "whitespace", "other"].contains(difference),
                  let mismatch = rawMismatch as? [String: Any], Set(mismatch.keys) == Set(integers + nearCounts + kinds + ["component"]),
                  let component = mismatch["component"] as? String,
                  ["runtime", "request", "current_user", "response", "marker", "unknown"].contains(component),
                  let expectedLength = ComputerToolArgumentContract.exactInt64(value["expectedUTF16"]), expectedLength < 220_001,
                  let observedLength = ComputerToolArgumentContract.exactInt64(value["observedUTF16"]), observedLength < 220_001,
                  let expectedLines = ComputerToolArgumentContract.exactInt64(value["expectedLines"]), expectedLines >= 1,
                  let observedLines = ComputerToolArgumentContract.exactInt64(value["observedLines"]), observedLines >= 1 else { return nil }
            var numbers: [String: Int64] = [:]
            var location: [String: Any] = ["component": component]
            for key in integers + nearCounts {
                let maximum: Int64 = nearCounts.contains(key) ? 64 : 220_001
                guard let number = ComputerToolArgumentContract.exactInt64(mismatch[key]), (0...maximum).contains(number) else { return nil }
                numbers[key] = number; location[key] = number
            }
            // Coordinates describe only a bounded rejected comparison. They
            // cannot identify or replace an owned DOM node or body fingerprint.
            guard numbers["offset"]! <= min(expectedLength, observedLength),
                  (1...min(expectedLines, observedLines)).contains(numbers["line"]!),
                  (1...(min(numbers["expectedFirstLineLength"]!, numbers["observedFirstLineLength"]!) + 1)).contains(numbers["column"]!),
                  (numbers["line"]!...expectedLines).contains(numbers["lastExpectedLine"]!),
                  (numbers["line"]!...observedLines).contains(numbers["lastObservedLine"]!),
                  numbers["expectedFirstLineLength"]! <= expectedLength, numbers["expectedLastLineLength"]! <= expectedLength,
                  numbers["observedFirstLineLength"]! <= observedLength, numbers["observedLastLineLength"]! <= observedLength else { return nil }
            for key in kinds {
                guard let kind = mismatch[key] as? String, ["blank", "prose", "json_like", "fence", "marker", "other"].contains(kind) else { return nil }
                location[key] = kind
            }
            safe["mismatch"] = location
        }
        guard let bytes = try? JSONSerialization.data(withJSONObject: safe, options: .sortedKeys), bytes.count <= 960 else { return nil }
        return String(decoding: bytes, as: UTF8.self)
    }

    /// Captures overlapping initial-render defects in a single failed attempt.
    /// Exact keys, fixed tag classes and real JSON booleans exclude DOM content.
    static func grokInitialEditorFailureDiagnostic(_ raw: Any?, action: String, detail: Any?) -> String? {
        let flags = ["editable", "role", "label", "connected", "rects", "displayNone", "visibilityHidden",
            "hiddenAncestor", "inertAncestor", "ariaHiddenAncestor", "disabled", "ariaDisabled"]
        guard action == "inspect", let value = raw as? [String: Any],
              Set(value.keys) == Set(flags + ["version", "tag"]),
              ComputerToolArgumentContract.exactInt64(value["version"]) == 1,
              let tag = value["tag"] as? String, ["div", "textarea", "other"].contains(tag) else { return nil }
        var observed: [String: Bool] = [:]
        for key in flags {
            guard let flag = value[key] as? NSNumber, CFGetTypeID(flag) == CFBooleanGetTypeID() else { return nil }
            observed[key] = flag.boolValue
        }
        let reasons: [(String, Bool, String)] = [("editable", false, "contenteditable"), ("role", false, "role"),
            ("label", false, "label"), ("connected", false, "disconnected"), ("rects", false, "no_rects"),
            ("displayNone", true, "display_none"), ("visibilityHidden", true, "visibility_hidden"),
            ("hiddenAncestor", true, "hidden_ancestor"), ("inertAncestor", true, "inert_ancestor"),
            ("ariaHiddenAncestor", true, "aria_hidden_ancestor"), ("disabled", true, "disabled"), ("ariaDisabled", true, "aria_disabled")]
        let reason = tag != "div" ? "tag_" + tag : reasons.first { observed[$0.0] == $0.1 }?.2
        guard let reason, detail as? String == "initial_editor_" + reason else { return nil }
        return "version=1 tag=\(tag) " + flags.map { "\($0)=\(observed[$0] == true)" }.joined(separator: " ")
    }

    /// Only fixed adapter categories may survive page cleanup. This describes
    /// the evaluated failure, never current geometry or permission to act.
    static func groqSendFailureDiagnostic(action: String, stage: String, detail: Any?) -> String? {
        let actions: Set<String> = ["inspect", "discoverModels", "selectModel", "modelDiagnostic", "verifyModel",
            "prepare", "insert", "sendReady", "submit", "stop", "clearTranscript", "observeClearTranscript"]
        let readinessReasons: Set<String> = ["disabled", "invalid_geometry", "outside_viewport", "occluded"]
        guard actions.contains(action), stage == "current" || stage == "last_observation" && action == "sendReady" else { return nil }
        let reasons = stage == "current" ? readinessReasons.union(["send_missing", "send_ambiguous", "reveal_unconfirmed"]) : readinessReasons
        let reason = (detail as? String).flatMap { reasons.contains($0) ? $0 : nil } ?? "unknown"
        return "send_unavailable; action=\(action); stage=\(stage); detail=\(reason)"
    }

    static func groqSendRevealDiagnostic(_ raw: Any?, provider: Provider, action: String) -> String? {
        guard provider == .groq, action == "sendReady", let raw = raw as? [String: Any],
              Set(raw.keys) == ["before", "after", "attempted"], raw["before"] as? String == "outside_viewport",
              let attempted = raw["attempted"] as? NSNumber,
              CFGetTypeID(attempted) == CFBooleanGetTypeID(), attempted.boolValue else { return nil }
        let after: Any
        if raw["after"] is NSNull { after = NSNull() }
        else if let reason = raw["after"] as? String,
                ["disabled", "invalid_geometry", "outside_viewport", "occluded"].contains(reason) { after = reason }
        else { return nil }
        let value: [String: Any] = ["before": "outside_viewport", "after": after, "attempted": true]
        guard let data = try? JSONSerialization.data(withJSONObject: value, options: [.sortedKeys]), data.count <= 160 else { return nil }
        return String(decoding: data, as: UTF8.self)
    }

    static func insertionDifferenceDiagnostic(_ observed: [String: Any]) -> String? {
        guard let index = observed["firstDifference"] as? Int, (0...360_000).contains(index) else { return nil }
        func scalar(_ key: String) -> String? {
            if observed[key] is NSNull { return "end" }
            guard let value = observed[key] as? Int, (0...0x10FFFF).contains(value), !(0xD800...0xDFFF).contains(value) else { return nil }
            return String(value)
        }
        guard let actual = scalar("actualScalar"), let expected = scalar("expectedScalar") else { return nil }
        return "; first difference \(index); actual/expected scalars \(actual)/\(expected)"
    }

    /// Diagnostic classification only. Never retains a URL, identifier, query
    /// value or unknown key, and never affects provider route admission.
    static func unexpectedQwenRouteDiagnostic(_ url: URL?) -> String {
        let components = url.flatMap { URLComponents(url: $0, resolvingAgainstBaseURL: false) }
        let scheme = (url?.scheme).map { ["https", "http"].contains($0) ? $0 : "other" } ?? "absent"
        let host = (url?.host).map { $0 == Provider.qwen.host ? "expected" : "other" } ?? "absent"
        let port = (url?.port).map { $0 == 443 ? "https_default" : "other" } ?? "absent"
        let path = components?.percentEncodedPath ?? ""
        let pathShape: String
        if path.isEmpty { pathShape = "absent" }
        else if path == "/" { pathShape = "root" }
        else if path.hasPrefix("/c/") {
            let identifier = String(path.dropFirst(3))
            pathShape = UUID(uuidString: identifier)?.uuidString.lowercased() == identifier ? "conversation_uuid" : "conversation_other"
        } else { pathShape = "other" }
        let pathEncoded = path.contains("%"), trailingSlash = path.count > 1 && path.hasSuffix("/")
        let rawToken = path.hasPrefix("/c/") ? path.dropFirst(3).split(separator: "/", maxSplits: 1, omittingEmptySubsequences: false).first : nil
        let token = rawToken.flatMap { $0.utf8.count <= 128 ? String($0).removingPercentEncoding : nil }
        let uuidShape: String
        if rawToken == nil || rawToken?.isEmpty == true { uuidShape = "absent" }
        else if let token, let uuid = UUID(uuidString: token) {
            uuidShape = token == uuid.uuidString.lowercased() ? "lower" : token == uuid.uuidString ? "upper" : "mixed"
        } else { uuidShape = "other" }
        // Fixed shape metadata only. Reserved words are a diagnostic vocabulary,
        // not evidence that Qwen supports these routes and never an allowlist.
        let segments = path.split(separator: "/", maxSplits: 3).count
        let segmentCount = segments > 2 ? "3plus" : String(segments)
        let tokenBytes = rawToken.map { $0.utf8.count > 128 ? "over128" : String($0.utf8.count) } ?? "absent"
        let tokenChars: String
        if rawToken == nil || rawToken?.isEmpty == true { tokenChars = "absent" }
        else if rawToken!.utf8.count > 128 { tokenChars = "oversized" }
        else if let token, !token.isEmpty {
            let bytes = Array(token.utf8)
            if bytes.allSatisfy({ (48...57).contains($0) }) { tokenChars = "digits" }
            else if bytes.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }) { tokenChars = "lower_hex" }
            else if bytes.allSatisfy({ (48...57).contains($0) || (65...70).contains($0) }) { tokenChars = "upper_hex" }
            else if bytes.allSatisfy({ (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) }) { tokenChars = "ascii_alnum" }
            else if bytes.allSatisfy({ (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) || $0 == 45 || $0 == 95 }) { tokenChars = "ascii_slug" }
            else { tokenChars = "other" }
        } else { tokenChars = "other" }
        let tokenPrefix: String
        if rawToken == nil || rawToken?.isEmpty == true { tokenPrefix = "absent" }
        else if let token,
                let prefix = ["new", "temp", "temporary", "local", "pending", "undefined", "null"].first(where: {
                    token == $0 || token.hasPrefix($0 + "-") || token.hasPrefix($0 + "_") || token.hasPrefix($0 + ":")
                }) { tokenPrefix = prefix }
        else { tokenPrefix = "other" }
        let query = components?.percentEncodedQuery
        let queryShape = query.map { $0.isEmpty ? "empty" : "present" } ?? "absent"
        let queryKey: String
        if let query, !query.isEmpty {
            let parts = query.split(separator: "&", maxSplits: 1, omittingEmptySubsequences: false)
            let rawName = parts.first?.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false).first ?? ""
            let name = rawName.utf8.count <= 128 ? String(rawName).removingPercentEncoding : nil
            let known = ["model", "model_id", "chat_id", "conversation_id", "chat_enter_method"]
            queryKey = parts.count > 1 ? "multiple" : name.map { known.contains($0) ? $0 : "other" } ?? "other"
        } else { queryKey = query == nil ? "absent" : "empty" }
        let userInfo = url?.user != nil || url?.password != nil
        let fragment = components?.percentEncodedFragment != nil
        return "scheme=\(scheme) host=\(host) port=\(port) userInfo=\(userInfo) path=\(pathShape) pathEncoded=\(pathEncoded) trailingSlash=\(trailingSlash) uuid=\(uuidShape) segments=\(segmentCount) tokenBytes=\(tokenBytes) tokenChars=\(tokenChars) tokenPrefix=\(tokenPrefix) query=\(queryShape) queryKey=\(queryKey) fragment=\(fragment)"
    }

    /// Classifies a rejected native URL without recording its text. These
    /// finite shapes are diagnostic only and never admit an additional route.
    static func unexpectedGrokRouteDiagnostic(_ url: URL?) -> String {
        let components = url.flatMap { URLComponents(url: $0, resolvingAgainstBaseURL: false) }
        let scheme = url?.scheme.map { ["https", "http"].contains($0) ? $0 : "other" } ?? "absent"
        let host = url?.host.map { $0 == Provider.grok.host ? "expected" : "other" } ?? "absent"
        let port = url?.port.map { $0 == 443 ? "https_default" : "other" } ?? "absent"
        let literal: String
        switch url?.absoluteString {
        case "https://grok.com/": literal = "root_with_slash"
        case "https://grok.com": literal = "implicit_slash"
        case nil: literal = "absent"
        default: literal = "other"
        }
        let path = components?.percentEncodedPath
        let saved = path?.hasPrefix("/c/") == true || path == "/c"
        let pathShape = path.map { $0.isEmpty || $0 == "/" ? "root" : saved ? "saved_c" : "other" } ?? "absent"
        let segments = path?.split(separator: "/", maxSplits: 3).count ?? 0
        let segmentCount = segments > 2 ? "3plus" : String(segments)
        let rawToken = path.flatMap { $0.hasPrefix("/c/")
            ? $0.dropFirst(3).split(separator: "/", maxSplits: 1, omittingEmptySubsequences: false).first : nil }
        let uuidShape: String
        if rawToken == nil || rawToken?.isEmpty == true { uuidShape = "absent" }
        else if rawToken!.utf8.count > 128 { uuidShape = "oversized" }
        else if let token = String(rawToken!).removingPercentEncoding, let uuid = UUID(uuidString: token) {
            uuidShape = token == uuid.uuidString.lowercased() ? "lower" : token == uuid.uuidString ? "upper" : "mixed"
        } else { uuidShape = "other" }
        let query = components?.percentEncodedQuery.map { $0.isEmpty ? "empty" : "present" } ?? "absent"
        let fragment = components?.percentEncodedFragment != nil
        let userInfo = url?.user != nil || url?.password != nil
        return "scheme=\(scheme) host=\(host) port=\(port) literal=\(literal) userInfo=\(userInfo) path=\(pathShape) segments=\(segmentCount) tokenUUID=\(uuidShape) query=\(query) fragment=\(fragment)"
    }

    private func rejectWebsiteBlocker(_ session: Session, action: String, phase: String) throws {
        let url = session.view.url
        let initialBlank = session.documentGeneration == nil && url?.absoluteString == "about:blank"
        let unexpected = url.map { !initialBlank && !session.provider.accepts($0.absoluteString) } ?? false
        guard let failure = session.provider.blockingFailure(for: url) ?? (unexpected ? .unexpectedPage(session.provider) : nil) else { return }
        if failure == .humanVerificationRequired(.gemini), session.terminalFailure == nil,
           session.untouchedGoogleCheckpoint == nil,
           isUntouchedInference(session), sessions[session.token] === session,
           browser.webView(for: session.tabID) === session.view,
           let generation = browser.documentGeneration(for: session.tabID), let url {
            // This receipt grants only disposal of this exact private view.
            // It never authorizes JavaScript on Google's checkpoint document.
            session.untouchedGoogleCheckpoint = .init(documentGeneration: generation, url: url)
        }
        if failure == .signInRequired, session.provider == .chatgpt, session.terminalFailure == nil,
           session.untouchedChatGPTSignIn == nil, hasUntouchedInferenceState(session),
           sessions[session.token] === session, browser.webView(for: session.tabID) === session.view,
           let generation = browser.documentGeneration(for: session.tabID), let url,
           session.provider.acceptsUntouchedSignIn(url),
           browser.modelNavigationDiagnostic(tabID: session.tabID, view: session.view) != nil {
            // Native identity only; do not evaluate the adapter on an auth page.
            // A later document or URL cannot replace this first receipt.
            session.untouchedChatGPTSignIn = .init(documentGeneration: generation, url: url)
        }
        let navigation = browser.modelNavigationDiagnostic(tabID: session.tabID, view: session.view)?.logDescription
            ?? EmbeddedBrowserSession.ModelNavigationDiagnostic.unknownLogDescription
        Self.inspectionLog.error("websiteBlocked provider=\(session.provider.rawValue, privacy: .public) action=\(action, privacy: .public) phase=\(phase, privacy: .public) sequence=\(session.sequence) code=\(failure.diagnosticCode ?? "unknown", privacy: .public) firstFailure=\(session.terminalFailure == nil) navigation={\(navigation, privacy: .public)}")
        if failure == .unexpectedPage(.qwen) {
            let route = Self.unexpectedQwenRouteDiagnostic(url)
            Self.inspectionLog.error("unexpectedRouteDiagnostic version=2 provider=qwen action=\(action, privacy: .public) phase=\(phase, privacy: .public) sequence=\(session.sequence) \(route, privacy: .public)")
        }
        if failure == .unexpectedPage(.grok), !session.loggedGrokUnexpectedRoute {
            session.loggedGrokUnexpectedRoute = true
            let route = Self.unexpectedGrokRouteDiagnostic(url)
            Self.inspectionLog.error("unexpectedRouteDiagnostic version=1 provider=grok action=\(action, privacy: .public) phase=\(phase, privacy: .public) sequence=\(session.sequence) temporaryRequested=\(session.temporaryRequested) modelSelectionRequested=\(session.modelSelectionRequested) \(route, privacy: .public)")
        }
        let firstFailure = session.terminalFailure == nil
        let recorded = recordedWebsiteBlocker(failure, session: session)
        if failure == .humanVerificationRequired(.gemini) {
            browser.captureGeminiCAPTCHA(tabID: session.tabID, view: session.view, trigger: .transport)
        }
        if action == "inspect", phase == "before", failure == .humanVerificationRequired(.gemini) {
            enrollGeminiPostBlockDiagnostic(session, firstFailure: firstFailure)
        }
        throw recorded
    }


    /// Instrumentation only, after the original failure and saved gate exist.
    private func enrollGeminiPostBlockDiagnostic(_ session: Session, firstFailure: Bool) {
        guard geminiPostBlockDiagnosticEnabled, firstFailure, session.postBlockDiagnostic == nil,
              isUntouchedInference(session), sessions[session.token] === session,
              session.terminalFailure == .humanVerificationRequired(.gemini), session.state == "failed",
              providerGates[.gemini]?.failure == .humanVerificationRequired(.gemini),
              canDisposeUntouchedGoogleCheckpoint(session),
              let checkpointID = browser.savedHumanVerificationCheckpointIDs["gemini"],
              let facts = browser.modelNavigationDiagnostic(tabID: session.tabID, view: session.view),
              facts.settled, !facts.geminiDocumentCommitObserved else { return }
        let capture = GeminiPostBlockDiagnostic(duration: geminiPostBlockDiagnosticDuration, checkpointID: checkpointID)
        guard let lease = browser.beginGeminiPostBlockNativeObservation(tabID: session.tabID, view: session.view,
            ownerToken: session.token, callback: { [weak self, weak session, weak capture] event in
                guard let self, let session, let capture, session.postBlockDiagnostic === capture,
                      !capture.completed else { return }
                self.recordGeminiPostBlockDiagnostic(session, capture: capture, event: event.rawValue)
                if event == .closed || event == .terminated {
                    if event == .closed, capture.lease?.exactViewClosed == true,
                       self.browser.webView(for: session.tabID) == nil { capture.physicallyClosed = true }
                    capture.interruption = event.rawValue
                    capture.task?.cancel()
                } else if self.browser.savedHumanVerificationCheckpointIDs["gemini"] != capture.checkpointID {
                    capture.interruption = "gate_changed"
                    capture.task?.cancel()
                }
            }) else { return }
        capture.lease = lease
        session.postBlockDiagnostic = capture
        recordGeminiPostBlockDiagnostic(session, capture: capture, event: "enrolled")
        // The timer starts at the saved block, not at Finish, and is never
        // replaced or renewed by a callback, poll or concurrent cleanup.
        capture.task = Task { @MainActor [self, session, capture] in
            do {
                let snapshot = capture.started + .seconds(1)
                if snapshot < capture.deadline {
                    try await ContinuousClock().sleep(until: snapshot)
                    recordGeminiPostBlockDiagnostic(session, capture: capture, event: "snapshot")
                }
                try await ContinuousClock().sleep(until: capture.deadline)
            } catch {
                if capture.interruption == nil { capture.interruption = "cancelled" }
            }
            return completeGeminiPostBlockDiagnostic(session, capture: capture)
        }
    }

    private func recordGeminiPostBlockDiagnostic(_ session: Session, capture: GeminiPostBlockDiagnostic,
                                                event: String, terminal: Bool = false,
                                                ordinaryCleanupVerified: Bool = false) {
        guard session.postBlockDiagnostic === capture, terminal || !capture.completed else { return }
        guard capture.records < (terminal ? 32 : 31) else {
            if !terminal { capture.truncated = true }
            return
        }
        if !terminal, ContinuousClock.now >= capture.deadline {
            capture.interruption = capture.interruption ?? "deadline"
            capture.task?.cancel()
            return
        }
        let present = browser.webView(for: session.tabID) === session.view
        let facts = browser.modelNavigationDiagnostic(tabID: session.tabID, view: session.view)
        var ordinal: Any = NSNull()
        if present, let generation = browser.documentGeneration(for: session.tabID) {
            if capture.generations[generation] == nil, capture.generations.count < 32 {
                capture.generations[generation] = capture.generations.count + 1
            }
            if let value = capture.generations[generation] { ordinal = value }
        }
        let route: String
        if !present { route = "unknown" }
        else if session.provider.blockingFailure(for: session.view.url) == .humanVerificationRequired(.gemini) { route = "google_verification" }
        else if session.provider.blockingFailure(for: session.view.url) == .signInRequired { route = "signin" }
        else if session.view.url.map({ session.provider.accepts($0.absoluteString) }) == true { route = "provider" }
        else { route = session.view.url == nil ? "unknown" : "other" }
        let elapsed = ContinuousClock.now - capture.started
        let milliseconds = max(0, min(60_000, elapsed.components.seconds * 1_000 + elapsed.components.attoseconds / 1_000_000_000_000_000))
        var record: [String: Any] = [
            "kind": "gemini_post_block_native_v1", "captureID": capture.id.uuidString.lowercased(),
            "event": event, "elapsedMs": milliseconds, "maximumMs": 5_000,
            "exactViewPresent": present, "generationOrdinal": ordinal, "routeClass": route,
            "known": facts != nil, "loading": facts.map { $0.viewLoading as Any } ?? NSNull(),
            "pending": facts.map { $0.navigationPending as Any } ?? NSNull(),
            "committed": facts.map { $0.generationCommitted as Any } ?? NSNull(),
            "finished": facts.map { $0.generationFinished as Any } ?? NSNull(),
            "navigationError": facts.map { $0.navigationError as Any } ?? NSNull(),
            "checkpointUnchanged": browser.savedHumanVerificationCheckpointIDs["gemini"] == capture.checkpointID,
            "adapterDispatched": session.providerAdapterEverDispatched, "sequence": session.sequence,
            "taskFailed": session.terminalFailure == .humanVerificationRequired(.gemini),
            "physicallyClosed": capture.physicallyClosed, "ordinaryCleanupVerified": ordinaryCleanupVerified,
            "eventsTruncated": capture.truncated,
        ]
        // Ignore identical adjacent callbacks; truncation never prolongs life.
        let signature = record.filter { !["captureID", "elapsedMs"].contains($0.key) }
        guard let signatureData = try? JSONSerialization.data(withJSONObject: signature, options: .sortedKeys) else { return }
        let signatureString = String(decoding: signatureData, as: UTF8.self)
        guard terminal || signatureString != capture.lastSignature else { return }
        capture.lastSignature = signatureString
        capture.records += 1
        record["record"] = capture.records
        if terminal { record["disposalCause"] = capture.interruption ?? "deadline" }
        guard let data = try? JSONSerialization.data(withJSONObject: record, options: .sortedKeys), data.count <= 960 else { return }
        #if DEBUG
        geminiPostBlockObserverForTesting?(record)
        #endif
        Self.inspectionLog.error("geminiPostBlockDiagnostic \(String(decoding: data, as: UTF8.self), privacy: .public)")
    }

    private func completeGeminiPostBlockDiagnostic(_ session: Session, capture: GeminiPostBlockDiagnostic) -> Data {
        capture.completed = true
        let ordinary = canDisposeUntouchedGoogleCheckpoint(session)
        let authority = sessions[session.token] === session && isUntouchedInference(session)
        if let lease = capture.lease {
            if lease.exactViewClosed, browser.webView(for: session.tabID) == nil {
                capture.physicallyClosed = true
            } else if authority {
                // The diagnostic lease is separately scoped to this never-used
                // private view, not to the now-possibly-stale checkpoint route.
                capture.physicallyClosed = browser.disposeGeminiPostBlockDiagnosticView(lease)
            }
            browser.endGeminiPostBlockNativeObservation(lease)
        }
        if !authority { capture.interruption = "authority_lost" }
        else if !capture.physicallyClosed { capture.interruption = "identity_lost" }
        recordGeminiPostBlockDiagnostic(session, capture: capture, event: "disposed", terminal: true,
                                       ordinaryCleanupVerified: ordinary && capture.physicallyClosed)
        // Preserve the original failed task and saved gate. A changed-generation
        // diagnostic close cannot forge the ordinary not_created receipt.
        session.state = "failed"
        return (try? snapshot(session, cleanup: ordinary && capture.physicallyClosed ? "not_created" : "failed")) ?? Data("{}".utf8)
    }

    private func isUntouchedInference(_ session: Session) -> Bool {
        session.provider == .gemini && hasUntouchedInferenceState(session)
    }

    static func permitsInitialChatRootRead(_ choice: WebsiteModelChoice?, warm: Bool, diagnostics: Bool) -> Bool {
        // Pro's versioned picker label maps to the canonical "Pro" request.
        // Eligibility uses the named Chat request policy; the ordinary picker still proves the family.
        !warm && !diagnostics && choice?.chatGPTPower != nil && choice?.isSelectable == true
    }

    private func onlyInitialChatReads(_ session: Session) -> Bool {
        session.coldNamedChatRootRead && !session.initialRootActionDispatched && session.state == "loading"
            && !session.isDiscovery && !session.isRecoveryProbe && session.sequence == 0 && session.baseline == 0
            && !session.submitted && !session.pendingSubmission && session.confirmedUsers == 0 && session.observedResponseCount == 0
            && session.acknowledgedSendSequence == 0 && !session.temporaryRequested && !session.temporary && !session.chatModeRequested
            && !session.modelSelectionRequested && !session.modelSelectionVerified && session.selectionEvidence == nil
            && session.productModeEvidence == nil && session.preparedSubmission == nil
            && session.firstUserFingerprint == nil && session.conversation == nil && session.terminalFailure == nil
    }

    private func hasUntouchedInferenceState(_ session: Session) -> Bool {
        !session.isDiscovery && !session.isRecoveryProbe
            && !session.providerAdapterEverDispatched && session.sequence == 0
            && !session.submitted && !session.pendingSubmission && session.confirmedUsers == 0
            && !session.temporaryRequested && !session.temporary && !session.chatModeRequested
            && !session.modelSelectionRequested && !session.modelSelectionVerified
            && session.preparedSubmission == nil && session.currentSubmission == nil && session.previousSubmission == nil
            && !session.currentSubmissionVerified && session.firstUserFingerprint == nil
            && session.documentGeneration == nil && session.routeContext == nil && session.conversation == nil
            && session.selectionEvidence == nil && session.productModeEvidence == nil
            && session.baseline == 0 && session.observedResponseCount == 0
    }

    private func canDisposeUntouchedGoogleCheckpoint(_ session: Session) -> Bool {
        guard isUntouchedInference(session), sessions[session.token] === session,
              browser.webView(for: session.tabID) === session.view,
              let checkpoint = session.untouchedGoogleCheckpoint,
              browser.documentGeneration(for: session.tabID) == checkpoint.documentGeneration,
              session.view.url == checkpoint.url else { return false }
        return session.provider.blockingFailure(for: checkpoint.url) == .humanVerificationRequired(.gemini)
    }

    private func canDisposeUntouchedChatGPTSignIn(_ session: Session) -> Bool {
        guard session.provider == .chatgpt, hasUntouchedInferenceState(session), sessions[session.token] === session,
              browser.webView(for: session.tabID) === session.view,
              let checkpoint = session.untouchedChatGPTSignIn,
              browser.documentGeneration(for: session.tabID) == checkpoint.documentGeneration,
              session.view.url == checkpoint.url, session.provider.acceptsUntouchedSignIn(checkpoint.url),
              browser.modelNavigationDiagnostic(tabID: session.tabID, view: session.view)?.settled == true else { return false }
        return true
    }

    private struct FirstUserExpansionRouteEdge {
        let fromURL: URL
        let toURL: URL
    }

    /// Ephemeral receipts for the existing first-route allowance, never a new
    /// navigation or a session-wide permission. Only root/local/public order
    /// is possible, even when JavaScript has not consumed the first receipt.
    private static func appendingFirstUserExpansionRoute(_ edges: [FirstUserExpansionRouteEdge],
                                                        from: URL, to: URL) throws -> [FirstUserExpansionRouteEdge] {
        let provider = Provider.chatgpt
        let source = provider.conversationURL(from.absoluteString)
        let destination = provider.conversationURL(to.absoluteString)
        guard edges.count < 2, from != to, provider.accepts(from.absoluteString), provider.accepts(to.absoluteString),
              provider.routeContext(from.absoluteString) == provider.routeContext(to.absoluteString),
              destination != nil else { throw Failure.ownershipFailure(.routeAfter) }
        let rootToFirst = source == nil && edges.isEmpty
        let localToPublic = provider.isLocalConversation(source) && !provider.isLocalConversation(destination)
        guard rootToFirst || localToPublic else { throw Failure.ownershipFailure(.routeAfter) }
        if let preceding = edges.last {
            guard edges.count == 1, preceding.toURL == from,
                  provider.conversationURL(preceding.fromURL.absoluteString) == nil,
                  provider.isLocalConversation(provider.conversationURL(preceding.toURL.absoluteString)),
                  localToPublic else { throw Failure.ownershipFailure(.routeAfter) }
        }
        return edges + [FirstUserExpansionRouteEdge(fromURL: from, toURL: to)]
    }

    struct MatchedBenchmarkChunkedLog {
        let structure: String
        let records: [String]
    }

    /// Synthetic diagnostics only: revalidate the finite projection, then use
    /// the established 512-byte/base64 pattern to stay below OSLog truncation.
    /// No chunk, hash or logging result participates in inference authority.
    static func matchedBenchmarkChunkedLog(_ benchmark: [String: Any],
        binding: WebsiteBenchmarkCaptureLease.ObservationBinding,
        sessionToken: String, sequence: Int, snapshot: Int) -> MatchedBenchmarkChunkedLog? {
        guard sessionToken.count == 36, let session = UUID(uuidString: sessionToken),
              session.uuidString.lowercased() == sessionToken.lowercased(),
              (1...16).contains(sequence), (1...32).contains(snapshot) else { return nil }
        var observation: [String: Any] = ["benchmarkMilestones": benchmark]
        guard let safe = removeMatchedBenchmarkMilestones(from: &observation, binding: binding),
              let data = try? JSONSerialization.data(withJSONObject: safe, options: .sortedKeys),
              !data.isEmpty, data.count <= 4_096,
              data.allSatisfy({ (0x20...0x7e).contains($0) }),
              let structure = String(data: data, encoding: .utf8) else { return nil }
        let chunks = stride(from: 0, to: data.count, by: 512).map { offset in
            data.subdata(in: offset..<min(offset + 512, data.count)).base64EncodedString()
        }
        guard (1...8).contains(chunks.count) else { return nil }
        let nonce = binding.nonce.uuidString.lowercased(), sessionID = session.uuidString.lowercased()
        let wholeSHA256 = promptFingerprint(structure)
        let records = chunks.enumerated().map { index, chunk in
            "matchedBenchmarkChunk version=1 nonce=\(nonce) sessionID=\(sessionID) sequence=\(sequence) snapshot=\(snapshot) part=\(index + 1) parts=\(chunks.count) sha256=\(wholeSHA256) base64=\(chunk)"
        }
        guard records.allSatisfy({ $0.utf8.count <= 960 }) else { return nil }
        return MatchedBenchmarkChunkedLog(structure: structure, records: records)
    }

    /// Passive synthetic measurements are always removed before observation
    /// validation. Invalid/missing/foreign values are unknown, never authority.
    static func removeMatchedBenchmarkMilestones(from observed: inout [String: Any],
        binding: WebsiteBenchmarkCaptureLease.ObservationBinding?) -> [String: Any]? {
        let raw = observed.removeValue(forKey: "benchmarkMilestones")
        let hashes = ["editorSHA256", "editorCanonicalSHA256", "editorRenderedSHA256", "userSHA256", "responseSHA256"]
        let counts = ["editorUTF8Bytes", "editorRenderedUTF8Bytes", "userUTF8Bytes", "responseUTF8Bytes"]
        let durations = ["sendSinceInstallMs", "firstTextAfterSendMs", "firstCompleteAfterSendMs", "lastTextChangeAfterSendMs"]
        let flags = ["editorMatchesExpected", "userMatchesExpected"]
        let keys = ["schemaVersion", "nonce", "expectedSHA256", "expectedCanonicalSHA256", "expectedUTF8Bytes", "invalidReason",
                    "sendClickCount", "userCount", "assistantCount", "payloadMatched", "currentComplete", "installedUnixMs", "sendUnixMs", "completionScope", "responseKind", "editorRepresentation"]
            + hashes + counts + durations + flags
        guard let binding, let value = raw as? [String: Any], Set(value.keys) == Set(keys),
              value["nonce"] as? String == binding.nonce.uuidString.lowercased(),
              value["expectedSHA256"] as? String == binding.rawOutboundSHA,
              value["expectedCanonicalSHA256"] as? String == binding.canonicalOutboundSHA,
              let reason = value["invalidReason"] as? String,
              ["none", "not_fresh", "document_changed", "extra_user", "extra_answer", "user_root_changed", "answer_root_changed", "user_body_changed",
               "multiple_sends", "editor_unavailable", "editor_mismatch", "hash_failed", "expired", "overflow"].contains(reason),
              let scope = value["completionScope"] as? String, ["none", "assistant_ancestor", "paired_turn"].contains(scope),
              let kind = value["responseKind"] as? String, ["none", "code", "rendered"].contains(kind) else { return nil }
        guard let representation = value["editorRepresentation"] as? String,
              ["unknown", "exact", "single_terminal_newline"].contains(representation) else { return nil }
        func number(_ key: String, upper: Double) -> Double? {
            guard let n = value[key] as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID(),
                  n.doubleValue.isFinite, (0...upper).contains(n.doubleValue) else { return nil }
            return n.doubleValue
        }
        guard number("schemaVersion", upper: 1) == 1,
              number("expectedUTF8Bytes", upper: 180_200) == Double(binding.utf8Bytes) else { return nil }
        var safe: [String: Any] = ["schemaVersion": 1, "nonce": binding.nonce.uuidString.lowercased(),
            "expectedSHA256": binding.rawOutboundSHA, "expectedCanonicalSHA256": binding.canonicalOutboundSHA,
            "expectedUTF8Bytes": binding.utf8Bytes, "invalidReason": reason, "completionScope": scope, "responseKind": kind,
            "editorRepresentation": representation]
        for key in ["sendClickCount", "userCount", "assistantCount"] {
            guard let n = number(key, upper: 2), n.rounded() == n else { return nil }; safe[key] = Int(n)
        }
        for key in counts {
            if value[key] is NSNull { safe[key] = NSNull(); continue }
            guard let n = number(key, upper: key == "responseUTF8Bytes" ? 220_000 : 180_200), n.rounded() == n else { return nil }; safe[key] = Int(n)
        }
        for key in hashes {
            if value[key] is NSNull { safe[key] = NSNull(); continue }
            guard let h = value[key] as? String, h.range(of: "^[0-9a-f]{64}$", options: .regularExpression) != nil else { return nil }; safe[key] = h
        }
        for key in durations {
            if value[key] is NSNull { safe[key] = NSNull(); continue }
            guard let n = number(key, upper: 600_000) else { return nil }; safe[key] = n
        }
        for key in ["installedUnixMs", "sendUnixMs"] {
            if key == "sendUnixMs", value[key] is NSNull { safe[key] = NSNull(); continue }
            guard let n = number(key, upper: 4_102_444_800_000), n >= 946_684_800_000, n.rounded() == n else { return nil }; safe[key] = n
        }
        for key in flags + ["payloadMatched", "currentComplete"] {
            if flags.contains(key), value[key] is NSNull { safe[key] = NSNull(); continue }
            guard let n = value[key] as? NSNumber, CFGetTypeID(n) == CFBooleanGetTypeID() else { return nil }; safe[key] = n.boolValue
        }
        if safe["editorMatchesExpected"] as? Bool == true {
            guard representation != "unknown", safe["editorSHA256"] as? String == binding.rawOutboundSHA,
                  safe["editorUTF8Bytes"] as? Int == binding.utf8Bytes else { return nil }
            // Hash callbacks can finish in either order. A pending rendered hash
            // is unknown; a populated one must describe the explicit extraction.
            if let renderedBytes = safe["editorRenderedUTF8Bytes"] as? Int,
               let renderedHash = safe["editorRenderedSHA256"] as? String {
                guard representation == "exact" && renderedBytes == binding.utf8Bytes && renderedHash == binding.rawOutboundSHA
                    || representation == "single_terminal_newline" && renderedBytes == binding.utf8Bytes + 1
                        && renderedHash != binding.rawOutboundSHA else { return nil }
            }
        }
        if safe["userMatchesExpected"] as? Bool == true {
            guard safe["userSHA256"] as? String == binding.canonicalOutboundSHA else { return nil }
        }
        if safe["payloadMatched"] as? Bool == true {
            guard reason == "none", safe["sendClickCount"] as? Int == 1, safe["userCount"] as? Int == 1,
                  safe["assistantCount"] as? Int == 1, safe["editorMatchesExpected"] as? Bool == true,
                  safe["userMatchesExpected"] as? Bool == true else { return nil }
        }
        return safe
    }

    /// Diagnostic metadata is removed before any observation shape or authority
    /// checks. Invalid/missing timings are unknown, never an inference failure.
    static func removePreparationTiming(from observed: inout [String: Any]) -> [String: Any]? {
        let raw = observed.removeValue(forKey: "preparationTiming")
        let durations = ["totalMs", "beginSubmissionMs", "beginSubmissionHashMs", "modelPrecheckMs",
                         "finalGuardMs", "editorFocusMs", "editorMutationMs", "inputDispatchMs", "editorReadinessMs",
                         "outerSetupMs", "guardedSetupMs", "providerEntryMs", "providerSetupMs", "insertPreFocusMs",
                         "insertPostFocusMs", "providerReturnMs", "guardedFinalizationMs", "outerFinalizationMs"]
        guard let value = raw as? [String: Any], Set(value.keys) == Set(durations + ["openingRecoveryUsed", "editorReadyAtEntry"]),
              let flag = value["openingRecoveryUsed"] as? NSNumber,
              CFGetTypeID(flag) == CFBooleanGetTypeID() else { return nil }
        var safe: [String: Any] = ["openingRecoveryUsed": flag.boolValue]
        if value["editorReadyAtEntry"] is NSNull { safe["editorReadyAtEntry"] = NSNull() }
        else {
            guard let ready = value["editorReadyAtEntry"] as? NSNumber, CFGetTypeID(ready) == CFBooleanGetTypeID() else { return nil }
            safe["editorReadyAtEntry"] = ready.boolValue
        }
        for key in durations {
            if value[key] is NSNull { safe[key] = NSNull(); continue }
            guard let number = value[key] as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID(),
                  number.doubleValue.isFinite, (0...45_000).contains(number.doubleValue) else { return nil }
            safe[key] = number.doubleValue
        }
        return safe
    }

    private static func preparationMilliseconds(_ duration: Duration) -> Int {
        let parts = duration.components
        return Int(max(0, min(600_000, Double(parts.seconds) * 1_000 + Double(parts.attoseconds) / 1e15)))
    }

    private func canShareFirstChatGPTEditorContextRecheck(_ session: Session) -> Bool {
        session.provider == .chatgpt && session.state == "ready" && !session.submitted && !session.pendingSubmission
            && session.sequence == 0 && session.confirmedUsers == 0 && session.firstUserFingerprint == nil
            && session.currentSubmission == nil && session.previousSubmission == nil
            && session.temporary && session.temporaryRequested && session.modelChoice != nil
            && session.modelSelectionVerified && !session.modelVerificationPending
    }

    private func canConsolidateFirstInstantReadinessProof(_ session: Session) -> Bool {
        canShareFirstChatGPTEditorContextRecheck(session)
            && !session.isDiscovery && !session.isRecoveryProbe && session.usesSubmissionOwnership
            && session.modelChoice?.key == "chat/latest/instant"
            && session.preparedSubmission?.sequence == 1 && session.preparedSubmission?.marker == session.firstUserMarker
            && session.baseline == 0 && session.observedResponseCount == 0 && session.conversation == nil
            && session.documentGeneration != nil && session.routeContext != nil && session.productModeEvidence != nil
    }

    private func canConsolidateFirstChatReadinessProof(_ session: Session) -> Bool {
        guard let choice = session.modelChoice else { return false }
        switch (choice.key, choice.label) {
        case ("chat/latest/medium", "Medium"), ("chat/latest/high", "High"),
             ("chat/latest/extra-high", "Extra High"), ("chat/latest/pro", "Pro"): break
        default: return false
        }
        return canShareFirstChatGPTEditorContextRecheck(session)
            && !session.isDiscovery && !session.isRecoveryProbe && session.usesSubmissionOwnership
            && session.preparedSubmission?.sequence == 1 && session.preparedSubmission?.marker == session.firstUserMarker
            && session.baseline == 0 && session.observedResponseCount == 0 && session.conversation == nil
            && session.documentGeneration != nil && session.routeContext != nil && session.productModeEvidence != nil
    }

    /// A call-local readiness observation. Submit still proves and claims every actual Send.
    private struct PreparedEditorReadinessRequest {
        let id = UUID()
        let token: String
        let view: ObjectIdentifier
        let generation: UUID
        let url: URL
        let choice: WebsiteModelChoice
        let binding: Session.SubmissionBinding
        var dictionary: [String: Any] {
            ["sequence": binding.sequence, "marker": binding.marker, "fingerprint": binding.outboundFingerprint]
        }
    }
    private struct PreparedEditorReadinessReceipt { let requestID: UUID }

    private func firstInstantReadinessRequest(_ session: Session) -> PreparedEditorReadinessRequest? {
        guard canConsolidateFirstInstantReadinessProof(session), let generation = session.documentGeneration,
              let url = session.view.url, let choice = session.modelChoice, let binding = session.preparedSubmission else { return nil }
        return .init(token: session.token, view: ObjectIdentifier(session.view), generation: generation,
                     url: url, choice: choice, binding: binding)
    }

    private func isCurrent(_ request: PreparedEditorReadinessRequest, session: Session) -> Bool {
        canConsolidateFirstInstantReadinessProof(session) && sessions[request.token] === session
            && session.token == request.token && ObjectIdentifier(session.view) == request.view
            && browser.webView(for: session.tabID) === session.view
            && browser.documentGeneration(for: session.tabID) == request.generation
            && session.documentGeneration == request.generation && session.view.url == request.url
            && session.modelChoice == request.choice
            && session.preparedSubmission?.sequence == request.binding.sequence
            && session.preparedSubmission?.marker == request.binding.marker
            && session.preparedSubmission?.promptFingerprint == request.binding.promptFingerprint
            && session.preparedSubmission?.outboundFingerprint == request.binding.outboundFingerprint
    }

    private func readinessReceipt(_ raw: Any?, request: PreparedEditorReadinessRequest) -> PreparedEditorReadinessReceipt? {
        guard let value = raw as? [String: Any], Set(value.keys) == ["sequence", "marker", "fingerprint", "ready"],
              ComputerToolArgumentContract.exactInt64(value["sequence"]) == Int64(request.binding.sequence),
              value["marker"] as? String == request.binding.marker,
              value["fingerprint"] as? String == request.binding.outboundFingerprint,
              let ready = value["ready"] as? NSNumber, CFGetTypeID(ready) == CFBooleanGetTypeID(), ready.boolValue else { return nil }
        return .init(requestID: request.id)
    }

    private func canPrepareFirstInstantInInsert(_ session: Session) -> Bool {
        canShareFirstChatGPTEditorContextRecheck(session)
            && !session.isDiscovery && !session.isRecoveryProbe && session.usesSubmissionOwnership
            && session.modelChoice?.key == "chat/latest/instant" && session.preparedSubmission == nil
            && session.baseline == 0 && session.observedResponseCount == 0 && session.conversation == nil
            && session.documentGeneration != nil && session.routeContext != nil && session.productModeEvidence != nil
    }

    private func canInspectUnsubmittedChatGPTDraft(_ session: Session) -> Bool {
        guard session.provider == .chatgpt, !session.isDiscovery, !session.isRecoveryProbe,
              sessions[session.token] === session, session.usesSubmissionOwnership,
              session.submitted, session.pendingSubmission, session.sequence == 1,
              session.acknowledgedSendSequence == 0, session.confirmedUsers == 0,
              session.baseline == 0, session.observedResponseCount == 0,
              session.firstUserFingerprint == nil, session.conversation == nil, !session.promoted,
              session.previousSubmission == nil, !session.currentSubmissionVerified,
              session.temporary, session.temporaryRequested, session.productModeEvidence != nil,
              let binding = session.currentSubmission, let prepared = session.preparedSubmission,
              binding.sequence == 1, binding.marker == session.firstUserMarker,
              prepared.sequence == binding.sequence, prepared.marker == binding.marker,
              prepared.promptFingerprint == binding.promptFingerprint, prepared.outboundFingerprint == binding.outboundFingerprint,
              let generation = session.documentGeneration,
              browser.documentGeneration(for: session.tabID) == generation,
              browser.webView(for: session.tabID) === session.view, let url = session.view.url,
              session.provider.acceptsUnboundStart(url),
              session.routeContext == session.provider.routeContext(url.absoluteString) else { return false }
        return true
    }

    private func page(_ session: Session, action: String, prompt: String? = nil, enforceModel: Bool = true,
                      refreshChangedRoute: Bool = true, recheckModelAfterAwait: Bool = true, recheckProductAfterAwait: Bool = true,
                      refreshReadOnlyObservation: Bool = true,
                      allowBoundFirstUserRemountRefresh: Bool = false,
                      allowBlockedProvider: Bool = false, allowPendingModelTemporary: Bool = false,
                      allowUnsubmittedDraftCleanup: Bool = false,
                      requireClaudeSafeguardPause: Bool = false,
                      allowFreshClaudeQuotaCleanup: Bool = false,
                      allowPendingChatGPTModelVerification: Bool = true,
                      allowPendingClaudeModelObservation: Bool = false,
                      grokRenderingWaitContext: GrokRenderingWaitContext? = nil,
                      allowPendingDeepSeekComposerHandoff: Bool = false,
                      allowPendingQwenProvisionalRoute: Bool = false,
                      allowPendingQwenInitialResponseIdentity: Bool = false,
                      allowQwenFirstBodyExpansion: Bool = false,
                      allowPendingSavedResponseChoice: Bool = false,
                      allowFirstChatVerificationOpening: Bool = false,
                      preferQuietChatGPTCompletion: Bool = false,
                      pendingSubmissionProductRecheck: Bool = false,
                      firstUserExpansionRouteContinuation: [FirstUserExpansionRouteEdge] = [],
                      prepareFirstInstantInInsert: Bool = false,
                      preparedReadinessRequest: PreparedEditorReadinessRequest? = nil,
                      preparedReadinessSink: ((PreparedEditorReadinessReceipt) -> Void)? = nil,
                      explicitClearOperation: Session.ExplicitClearOperation? = nil,
                      savedDeleteOperation: Session.SavedDeleteOperation? = nil,
                      allowSavedCleanupInspection: Bool = false,
                      replacingInitialRootFrom: UUID? = nil,
                      qwenCodePayloadSample: String? = nil, savedResponseChoiceGrant: String? = nil,
                      groqRejectedAttributeNameSink: ((String) -> Void)? = nil,
                      claudeFirstUserObservation: ClaudeFirstUserObservation? = nil,
                      maximumWait: Duration = .seconds(10)) async throws -> [String: Any] {
        if session.provider == .grok, session.grokPrivateRouteChanged.withLock({ $0 }) {
            throw Failure.ownershipFailure(.routeBefore)
        }
        if allowUnsubmittedDraftCleanup {
            guard action == "inspect", !enforceModel, allowBlockedProvider,
                  canInspectUnsubmittedChatGPTDraft(session) else { throw Failure.invalidRequest }
        }
        if allowSavedCleanupInspection, session.savedResponseChoice != nil, !session.savedResponseChoiceAcknowledged {
            // No independent pre-preference deletion capability is granted by
            // this optional action. Even JS-local acknowledgement is insufficient
            // until native has accepted the exact choice receipt and body proof.
            throw Failure.savedDeleteUnverified
        }
        if allowSavedCleanupInspection {
            guard session.provider.savedConversationPolicy != nil, action == "inspect", allowBlockedProvider, enforceModel,
                  !recheckModelAfterAwait, !recheckProductAfterAwait, savedDeleteOperation == nil else { throw Failure.invalidRequest }
        }
        let savedDeleteAction = SavedConversationDeletionProgress.Action(rawValue: action)
        guard (savedDeleteAction != nil) == (savedDeleteOperation != nil) else { throw Failure.invalidRequest }
        if let operation = savedDeleteOperation {
            guard isCurrent(operation, session: session), enforceModel,
                  !recheckModelAfterAwait, !recheckProductAfterAwait else { throw Failure.staleSession }
        }
        let explicitClearAction = ["clearTranscript", "observeClearTranscript"].contains(action)
        guard explicitClearAction == (explicitClearOperation != nil) else { throw Failure.invalidRequest }
        if requireClaudeSafeguardPause {
            guard session.provider == .claude, action == "stop", allowBlockedProvider, !enforceModel,
                  session.submitted, session.firstUserFingerprint != nil else { throw Failure.invalidRequest }
        }
        if allowFreshClaudeQuotaCleanup {
            guard session.provider == .claude, action == "inspect", allowBlockedProvider, !enforceModel else {
                throw Failure.invalidRequest
            }
        }
        if let explicitClearOperation {
            guard isCurrent(explicitClearOperation, session: session), enforceModel,
                  !recheckModelAfterAwait, !recheckProductAfterAwait else { throw Failure.staleSession }
        }
        let preparationActionStarted = ContinuousClock.now
        let logPreparationAction = session.provider == .chatgpt
            && (session.state == "loading" || !session.submitted || action == "submit")
            && ["inspect", "ensureChatMode", "verifyProductMode", "enableTemporary", "selectModel",
                "verifyModel", "prepare", "insert", "sendReady", "submit"].contains(action)
        let profilePreparation = session.provider == .chatgpt && !session.isDiscovery
            && session.confirmedUsers == 0 && session.sequence <= 1
            && ["prepare", "insert", "sendReady", "submit", "verifyModel", "verifyProductMode"].contains(action)
            && (session.state == "loading" || !session.submitted || action == "submit")
        var preparationSpans: [String: Int] = [:]
        defer {
            if profilePreparation {
                let total = Self.preparationMilliseconds(.now - preparationActionStarted)
                let setup = preparationSpans["nativeSetupMs"] ?? -1
                let evaluation = preparationSpans["evaluationMs"] ?? -1
                let validation = preparationSpans["callbackValidationMs"] ?? -1
                let product = preparationSpans["postProductMs"] ?? -1
                let between = preparationSpans["betweenChecksMs"] ?? -1
                let model = preparationSpans["postModelMs"] ?? -1
                let final = preparationSpans["finalValidationMs"] ?? -1
                Self.inspectionLog.notice("preparationSpans provider=chatgpt action=\(action, privacy: .public) nativeSetupMs=\(setup) evaluationMs=\(evaluation) callbackValidationMs=\(validation) postProductMs=\(product) betweenChecksMs=\(between) postModelMs=\(model) finalValidationMs=\(final) totalMs=\(total)")
            }
            if logPreparationAction {
                let elapsed = (ContinuousClock.now - preparationActionStarted).components
                let milliseconds = Int(max(0, min(600_000,
                    Double(elapsed.seconds) * 1_000 + Double(elapsed.attoseconds) / 1e15)))
                Self.inspectionLog.info("preparationAction provider=chatgpt action=\(action, privacy: .public) elapsedMs=\(milliseconds)")
            }
        }
        guard maximumWait > .zero else { throw Failure.pageUnavailable }
        let evaluationDeadline = ContinuousClock.now + maximumWait
        let budgetParts = maximumWait.components
        let allocatedBudgetMilliseconds = Int(max(0, min(45_000,
            Double(budgetParts.seconds) * 1_000 + Double(budgetParts.attoseconds) / 1e15)))
        if !allowBlockedProvider {
            try checkProviderGate(session, allowGroqFormatCleanupModelRead: action == "verifyModel")
        }
        guard browser.webView(for: session.tabID) === session.view else { throw Failure.staleSession }
        if action == "inspect", shouldPrepareGrokFreshStart(session) { throw GrokFreshStartReadDiscarded() }
        let freshStartURLBefore = session.view.url?.absoluteString
        if let lease = session.grokFreshStart,
           !lease.withLock({ $0.verified && !$0.failed && $0.observe(freshStartURLBefore) }) {
            throw Failure.ownershipFailure(.routeBefore)
        }
        try rejectWebsiteBlocker(session, action: action, phase: "before")
        func mayInspectReplacement(_ generation: UUID) -> Bool {
            guard let from = replacingInitialRootFrom, session.documentGeneration == from, action == "inspect",
                  onlyInitialChatReads(session), session.initialRootReplacementSpent else { return false }
            return browser.initialChatRootTransition(tabID: session.tabID, view: session.view, owner: session.token,
                                                     from: from, to: generation) == .settled
        }
        guard let generation = browser.documentGeneration(for: session.tabID),
              session.documentGeneration == nil || session.documentGeneration == generation || mayInspectReplacement(generation) else {
            throw Failure.ownershipFailure(.documentGenerationBefore)
        }
        let provider = session.provider
        guard var script = script(for: provider) else { throw Failure.pageUnavailable }
        guard let initialURL = session.view.url, provider.accepts(initialURL.absoluteString) else {
            // This can precede JavaScript execution after a failed navigation.
            // Record classifications only, without publishing the page URL.
            let candidate = session.view.url
            Self.inspectionLog.error("adapterContextUnavailable provider=\(provider.rawValue, privacy: .public) action=\(action, privacy: .public) sequence=\(session.sequence) urlPresent=\(candidate != nil) https=\(candidate?.scheme == "https") hostMatches=\(candidate?.host == provider.host) loading=\(session.view.isLoading)")
            if candidate != nil, candidate?.absoluteString != "about:blank" { throw Failure.unexpectedPage(provider) }
            throw Failure.pageUnavailable
        }
        if provider == .groq {
            guard provider.acceptsGroqModelQuery(initialURL, expectedKey: session.modelChoice?.key) else { throw Failure.modelMismatch }
        }
        let previousSavedRouteURL = provider == .kimi ? session.savedRoutes?.last : nil
        func routeBefore(_ reason: SavedConversationRoutes.Rejection, attempted: URL) -> Failure {
            logKimiSavedRouteRejection(session, generation: generation, action: action,
                cleanupInspection: allowSavedCleanupInspection, stage: .before, reason: reason,
                previous: previousSavedRouteURL, attempted: attempted)
            return .ownershipFailure(.routeBefore)
        }
        var admittedURL = initialURL
        var resumedKimiProvisionalRoute = false
        if provider.savedConversationPolicy != nil, savedDeleteOperation == nil {
            let decision = session.savedRoutes?.observation(of: initialURL, submitted: session.submitted) ?? .rejected(.trackerMissing)
            if case .rejected(let reason) = decision {
                guard reason == .regressedToFresh, action == "inspect", enforceModel,
                      !allowBlockedProvider, !allowSavedCleanupInspection, let previous = previousSavedRouteURL,
                      try await awaitKimiProvisionalRouteReturn(session, from: initialURL, to: previous,
                          generation: generation, deadline: evaluationDeadline) else {
                    throw routeBefore(reason, attempted: initialURL)
                }
                try Task.checkCancellation()
                guard isCurrentKimiProvisionalRouteInspection(session), ContinuousClock.now < evaluationDeadline,
                      session.view.url?.absoluteString == previous.absoluteString else { throw routeBefore(reason, attempted: initialURL) }
                try checkProviderGate(session)
                try rejectWebsiteBlocker(session, action: action, phase: "before")
                if case .rejected(let resumedReason) = session.savedRoutes?.observation(of: previous, submitted: session.submitted)
                    ?? .rejected(.trackerMissing) { throw routeBefore(resumedReason, attempted: previous) }
                admittedURL = previous
                resumedKimiProvisionalRoute = true
            }
        }
        let url = admittedURL
        if let pinned = session.qwenPendingFirstBody?.canonicalURL, pinned != url {
            throw Failure.ownershipFailure(.routeBefore)
        }
        let context = provider.routeContext(url.absoluteString)
        if let pinned = session.routeContext, context != pinned { throw routeBefore(.pinnedContextChanged, attempted: url) }
        let current = provider.conversationURL(url.absoluteString)
        let promotion = provider.isLocalConversation(session.conversation) && current != nil
            && current != session.conversation && !provider.isLocalConversation(current) && !session.promoted
        if let owned = session.conversation, current != owned, !promotion, savedDeleteOperation == nil {
            throw routeBefore(current == nil ? .ownedConversationMissing : .ownedConversationChanged, attempted: url)
        }
        if current != nil, !session.submitted { throw Failure.notFresh }
        let expectedCounts: [Int] = action == "submit" ? [session.confirmedUsers]
            : session.pendingSubmission ? [session.confirmedUsers, session.sequence] : [session.confirmedUsers]
        let qwenCountDispatch = provider == .qwen && action == "inspect" && !allowBlockedProvider
            && session.state == "running" && session.sequence == 1 && session.acknowledgedSendSequence == 1
            ? (confirmed: session.confirmedUsers, pending: session.pendingSubmission) : nil
        // Intermediate DOM diagnostics only; this is never a tool/action grant.
        let capturesQwenReplyUI = qwenCountDispatch != nil && savedDeleteOperation == nil && !allowSavedCleanupInspection
        // Cleanup also inspects pending lineage. It may verify an already
        // rendered message, but must never acquire expansion-click authority.
        let allowFirstUserExpansion = provider == .chatgpt && action == "inspect" && !allowBlockedProvider
            && !session.isDiscovery && session.state == "running" && session.submitted
            && session.sequence == 1 && session.confirmedUsers == 0 && session.pendingSubmission
            && session.temporary && session.firstUserFingerprint == nil
            && session.modelSelectionVerified && session.modelChoice != nil
        // JavaScript may have privately verified a first message before a
        // route refresh lets native adopt it. A remount recovery still requires
        // this already-dispatched native outbound binding, never a new Send.
        let allowProvisionalFirstUserExpansion = allowFirstUserExpansion && !session.currentSubmissionVerified
            && session.currentSubmission.map { $0.sequence == 1 && $0.outboundFingerprint.utf8.count == 64 } == true
        // A verified first message can collapse again while its reply is still
        // running. This separate grant permits one local display recovery; JS
        // must retain physical-node lineage and re-prove the complete digest.
        // Cleanup and other actions never inherit this inspection capability.
        let allowBoundFirstUserExpansion = provider == .chatgpt && action == "inspect" && !allowBlockedProvider
            && !session.isDiscovery && session.state == "running" && session.submitted
            && session.sequence == 1 && session.confirmedUsers == 1 && !session.pendingSubmission
            && session.currentSubmissionVerified && session.temporary && session.firstUserFingerprint != nil
            && session.currentSubmission.map { $0.sequence == 1 && $0.outboundFingerprint == session.firstUserFingerprint } == true
            && session.modelSelectionVerified && session.modelChoice != nil
        var routeContinuation = firstUserExpansionRouteContinuation
        var routeRefreshAvailable = refreshChangedRoute
        if let preceding = routeContinuation.last {
            guard allowFirstUserExpansion || allowBoundFirstUserExpansion else { throw Failure.ownershipFailure(.routeBefore) }
            if preceding.toURL != url {
                // The allowed public promotion can arrive after native accepts
                // the local edge but before this recursive inspect starts.
                guard routeRefreshAvailable, !session.promoted,
                      session.conversation == nil || session.conversation == provider.conversationURL(preceding.toURL.absoluteString),
                      provider.isLocalConversation(provider.conversationURL(preceding.toURL.absoluteString)),
                      current != nil, !provider.isLocalConversation(current) else {
                    throw Failure.ownershipFailure(.routeBefore)
                }
                routeContinuation = try Self.appendingFirstUserExpansionRoute(routeContinuation, from: preceding.toURL, to: url)
                routeRefreshAvailable = false
            }
        }
        var input: [String: Any] = [
            "provider": provider.rawValue, "action": provider.selectionAdapterAction(action), "expectedURL": url.absoluteString,
            "ownerToken": session.token, "bindOwner": session.state == "loading" && !session.submitted,
            "expectedUserCounts": expectedCounts,
            "expectedFirstUserMarker": session.firstUserMarker,
            "allowFirstUserBinding": action == "inspect" && session.sequence == 1
                && session.pendingSubmission && session.firstUserFingerprint == nil,
            "allowFirstUserExpansion": allowFirstUserExpansion,
            "allowBoundFirstUserExpansion": allowBoundFirstUserExpansion,
            "allowProvisionalFirstUserExpansion": allowProvisionalFirstUserExpansion,
            // This is the accepted replacement-discard continuation, never a
            // general retry or another permission to click a display control.
            "allowBoundFirstUserRemountRefresh": allowBoundFirstUserExpansion
                && allowBoundFirstUserRemountRefresh && !refreshReadOnlyObservation,
            "allowSubmissionExpansion": provider == .chatgpt && ["inspect", "verifyModel"].contains(action)
                && session.pendingSubmission && session.sequence > 1,
        ]
        let allowGrokInitialHydration = action == "inspect" && !allowBlockedProvider && canObserveGrokInitialHydration(session)
        if allowGrokInitialHydration { input["allowGrokInitialHydration"] = true }
        if capturesQwenReplyUI { input["qwenProgressUI"] = true }
        let groqProgress = action == "inspect" && enforceModel && !allowBlockedProvider
            && savedDeleteOperation == nil && !allowSavedCleanupInspection ? groqFailureProgressLease(session, allowingPending: true) : nil
        if groqProgress != nil { input["groqFailureProgress"] = true }
        let requestsGroqRejectedAttributeName = groqRejectedAttributeNameSink != nil && provider == .groq
            && action == "inspect" && enforceModel && !allowBlockedProvider && session.state == "running"
            && session.submitted && session.acknowledgedSendSequence == 1
            && session.groqRejectedAttributeNameDiagnostic
        if requestsGroqRejectedAttributeName { input["groqRejectedAttributeNameDiagnostic"] = true }
        if provider == .qwen, let channel = browser.qwenCodePayloadChannel(tabID:session.tabID,view:session.view,
            owner:session.token,generation:generation) { input["qwenCodePayloadChannel"] = channel }
        if let grant = qwenCodePayloadSample {
            guard provider == .qwen, action == "inspect", enforceModel, !allowBlockedProvider,
                  !recheckModelAfterAwait, !recheckProductAfterAwait, !allowSavedCleanupInspection,
                  !refreshReadOnlyObservation, savedDeleteOperation == nil,
                  session.qwenCodePayloadGrant == grant, let held = session.qwenCodePayload,
                  session.state == "running", !session.pendingSubmission, session.firstUserFingerprint != nil,
                  input["qwenCodePayloadChannel"] != nil else { throw Failure.responseFormatUnavailable }
            var sample: [String: Any] = ["version":held.identity.version,"grant":grant,"candidate":held.identity.candidate,
                "responseID":held.identity.responseID,"sequence":1]
            if held.identity.rawAnswer { sample["sourceKind"] = "raw_answer_v1" }
            input["qwenCodePayloadSample"] = sample
        }
        if let grant = savedResponseChoiceGrant {
            guard provider == .qwen, action == "inspect", enforceModel, !allowBlockedProvider,
                  !recheckModelAfterAwait, !recheckProductAfterAwait, !refreshReadOnlyObservation, !refreshChangedRoute,
                  !allowSavedCleanupInspection, savedDeleteOperation == nil, qwenCodePayloadSample == nil,
                  session.savedResponseChoiceGrant == grant, let held = session.savedResponseChoice,
                  !session.savedResponseChoiceAcknowledged, canObservePendingQwenProvisionalRoute(session) else { throw Failure.modelUnverified }
            input["savedResponseChoiceGrant"] = ["version": 1, "kind": "qwen_smrm", "policy": "first_observed_card_v1",
                "grant": grant, "candidate": held.candidate, "responseIDs": held.responseIDs,
                "selectedResponseID": held.responseIDs[0], "sequence": 1]
        }
        if action == "inspect", onlyInitialChatReads(session), !allowBlockedProvider {
            input["checkUntouchedChatRoot"] = true
        }
        if session.qwenMarkerWire?.isCurrent == true, provider == .qwen, action == "inspect", !allowSavedCleanupInspection,
           savedDeleteOperation == nil, session.firstUserFingerprint != nil, !session.pendingSubmission {
            input["qwenSyntheticMarkerComparison"] = true
        }
        if requireClaudeSafeguardPause { input["requireClaudeSafeguardPause"] = true }
        if allowSavedCleanupInspection {
            guard let policy = provider.savedConversationPolicy else { throw Failure.invalidRequest }
            input[policy.cleanupInspectionKey] = true
        }
        if provider == .groq || provider == .grok || provider.savedConversationPolicy != nil { input["documentGeneration"] = generation.uuidString }
        if provider.savedConversationPolicy != nil,
           action == "submit" || provider == .kimi && action == "insert" {
            let phaseMatches = action == "insert"
                ? session.sequence == 0 && !session.submitted && !session.pendingSubmission
                : session.sequence == 1 && session.submitted && session.pendingSubmission
            guard let binding = session.savedDeleteSubmission, binding.generation == generation,
                  phaseMatches else { throw Failure.invalidRequest }
            input["savedSubmissionFingerprint"] = binding.outboundFingerprint
        }
        if let operation = savedDeleteOperation {
            input["deleteOperation"] = operation.dictionary
            input["expectedUserCounts"] = [0, 1]
        }
        if let explicitClearOperation { input["clearOperation"] = explicitClearOperation.dictionary }
        if pendingSubmissionProductRecheck {
            guard action == "verifyProductMode", !enforceModel, !recheckModelAfterAwait, !recheckProductAfterAwait,
                  !allowBlockedProvider, canRecheckUnacknowledgedChatGPTProduct(session),
                  let binding = session.currentSubmission else { throw Failure.ownershipFailure(.javaScriptSubmission) }
            input["pendingSubmissionProductRecheck"] = ["sequence": binding.sequence, "fingerprint": binding.outboundFingerprint]
        }
        // Normal owned replies do not consume the generic page anatomy log.
        // The adapter still collects it for an actually empty user/answer side;
        // first-user failures retain their independent diagnostic path.
        if provider == .chatgpt, action == "inspect", session.submitted, session.confirmedUsers >= 1 {
            input["requestDebugStructure"] = false
        }
        if action == "inspect", !allowBlockedProvider, let terminal = terminalCompletionReceipt(session) {
            input["terminalCompletionCandidate"] = ["correlationID": terminal.correlationID.uuidString.lowercased(),
                "sequence": terminal.sequence, "inputSHA256": terminal.inputSHA256,
                "inputMessageID": terminal.inputMessageID, "conversationID": terminal.conversationID,
                "messageID": terminal.assistantMessageID, "text": terminal.text]
        }
        // A saved, separately leased synthetic capture only requests passive
        // measurement; it cannot change readiness, waits or inference authority.
        let benchmarkFirstInsert = action == "insert" && session.sequence == 0 && !session.submitted
            && session.confirmedUsers == 0 && session.baseline == 0 && session.observedResponseCount == 0
            && session.preparedSubmission?.sequence == 1
        let benchmarkFirstInspect = action == "inspect" && session.sequence == 1
        if provider == .chatgpt, session.modelChoice?.key == "chat/latest/instant",
           benchmarkFirstInsert || benchmarkFirstInspect, let binding = session.benchmarkObservationBinding {
            input["matchedBenchmarkProbe"] = ["schemaVersion": 1, "nonce": binding.nonce.uuidString.lowercased(),
                "expectedSHA256": binding.rawOutboundSHA, "expectedCanonicalSHA256": binding.canonicalOutboundSHA,
                "expectedUTF8Bytes": binding.utf8Bytes]
            // Only the already armed fresh first Instant capture loads this
            // optional resource. It shares the existing invocation, not an RPC.
            if benchmarkFirstInsert, let source = observationDiagnosticScript() {
                script = source + "\n" + script
            }
            if observationDiagnosticSource != nil {
                input["matchedObservationDiagnostic"] = input["matchedBenchmarkProbe"]
                if benchmarkFirstInspect && allowBlockedProvider { input["stopObservationDiagnostic"] = true }
            }
        }
        // Only a claimed current Send may defer positive model proof. The
        // adapter still performs submit's full precheck before the actual click.
        let deferModelVerification = allowPendingChatGPTModelVerification && !preferQuietChatGPTCompletion
            && !allowBlockedProvider && provider == .chatgpt
            && session.state == "running" && session.submitted && session.modelVerificationPending
            && ["inspect", "submit", "verifyModel", "verifyProductMode"].contains(action)
        if provider == .chatgpt { input["deferModelVerification"] = deferModelVerification }
        let allowClaudeModelObservationPending = allowPendingClaudeModelObservation
            && action == "inspect" && enforceModel && !allowBlockedProvider
            && canObservePendingClaudeModel(session)
        if allowClaudeModelObservationPending { input["allowClaudeModelObservationPending"] = true }
        let allowGrokTranscriptRenderingPending = grokRenderingWaitContext.map {
            action == "inspect" && enforceModel && !allowBlockedProvider && !allowSavedCleanupInspection
                && canObservePendingGrokTranscript(session, context: $0)
        } ?? false
        if allowGrokTranscriptRenderingPending { input["allowGrokTranscriptRenderingPending"] = true }
        let allowDeepSeekComposerHandoff = allowPendingDeepSeekComposerHandoff
            && action == "inspect" && enforceModel && !allowBlockedProvider && !allowSavedCleanupInspection
            && canObservePendingDeepSeekComposerHandoff(session)
        if allowDeepSeekComposerHandoff { input["allowDeepSeekComposerHandoff"] = true }
        let allowQwenProvisionalRoute = allowPendingQwenProvisionalRoute
            && action == "inspect" && enforceModel && !allowBlockedProvider && !allowSavedCleanupInspection
            && canObservePendingQwenProvisionalRoute(session)
        if allowQwenProvisionalRoute {
            input["allowQwenProvisionalRoute"] = true
            input["savedSubmissionFingerprint"] = session.savedDeleteSubmission?.outboundFingerprint
        }
        let allowQwenInitialResponseIdentity = allowPendingQwenInitialResponseIdentity
            && action == "inspect" && enforceModel && !allowBlockedProvider && !allowSavedCleanupInspection
            && canObservePendingQwenProvisionalRoute(session)
        if allowQwenInitialResponseIdentity {
            input["allowQwenInitialResponseIdentity"] = true
            input["savedSubmissionFingerprint"] = session.savedDeleteSubmission?.outboundFingerprint
        }
        let allowSavedResponseChoice = allowPendingSavedResponseChoice && allowQwenInitialResponseIdentity
            && ["Qwen3.7-Plus", "Qwen3.8-Max"].contains(session.modelChoice?.label ?? "")
            && session.modelChoice?.key == session.modelChoice?.label
        if allowSavedResponseChoice { input["allowSavedResponseChoice"] = true }
        // Only a normal first-poll read may inspect the exact local disclosure.
        // ID-only pending has already proved the full display; it cannot reopen it.
        let mayExpandQwenFirstBody = allowQwenFirstBodyExpansion && allowQwenInitialResponseIdentity
            && (session.outboundUTF16Count ?? 0) > 10_240
            && provider.conversationURL(url.absoluteString) == url.absoluteString
            && session.qwenPendingFirstBody != .responseIdentity(url)
        if allowFirstChatVerificationOpening, provider == .chatgpt, action == "verifyModel", session.state == "loading",
           session.temporary, session.modelSelectionRequested, session.modelSelectionVerified, session.selectionEvidence != nil,
           session.sequence == 0, !session.submitted, !session.pendingSubmission, session.preparedSubmission == nil,
           session.confirmedUsers == 0, session.baseline == 0, session.observedResponseCount == 0 {
            input["allowFirstChatVerificationOpening"] = true
        }
        if mayExpandQwenFirstBody { input["allowQwenFirstBodyExpansion"] = true }
        if preferQuietChatGPTCompletion {
            guard action == "inspect", !allowBlockedProvider, allowPendingChatGPTModelVerification,
                  !recheckModelAfterAwait, !recheckProductAfterAwait,
                  canInspectQuietChatGPTCompletion(session) else { throw Failure.invalidRequest }
            // This is only an invocation-local negative precondition for opening
            // the picker. A mismatch returns the ordinary pending observation;
            // no candidate metadata grants completion or positive model proof.
            input["quietCompletionCandidate"] = ["text": session.response,
                "responseCount": session.observedResponseCount, "userCount": session.sequence]
        }
        if action == "sendReady", canConsolidateFirstInstantReadinessProof(session) {
            // This removes only the read-only action's duplicate model precheck.
            // Its full final proof, native model/product callbacks, original
            // readiness wait/deadline and eventual submit all remain unchanged.
            input["firstInstantReadinessFinalGuardOnly"] = true
        } else if action == "sendReady", canConsolidateFirstChatReadinessProof(session) {
            // Other current Chat powers use only the read-only final-proof path.
            // The Instant-only insert/verification/readiness receipt stays unchanged.
            input["firstChatReadinessFinalGuardOnly"] = true
            if let binding = session.preparedSubmission {
                input["preparedChatReadinessOpening"] = ["sequence": binding.sequence, "marker": binding.marker,
                                                         "fingerprint": binding.outboundFingerprint]
            }
        }
        if prepareFirstInstantInInsert {
            guard action == "insert", canShareFirstChatGPTEditorContextRecheck(session),
                  session.modelChoice?.key == "chat/latest/instant", session.conversation == nil,
                  session.baseline == 0, session.observedResponseCount == 0,
                  session.preparedSubmission?.sequence == 1 else { throw Failure.invalidRequest }
            input["prepareFirstInstantInInsert"] = true
        }
        if profilePreparation { input["preparationTiming"] = true }
        let preparedOpening = action == "verifyModel" && preparedReadinessSink != nil
            ? preparedReadinessRequest.flatMap { isCurrent($0, session: session) ? $0 : nil } : nil
        if let preparedOpening {
            // Only insert's nested post-await verification carries this call-local
            // request. An ordinary verification cannot borrow a prepared draft.
            input["preparedInstantVerificationOpening"] = preparedOpening.dictionary
        }
        let requestsPreparedReadiness = action == "verifyProductMode" && preparedReadinessSink != nil
            && preparedReadinessRequest.map({ isCurrent($0, session: session) }) == true
        if requestsPreparedReadiness, let preparedReadinessRequest {
            // Separate metadata: an unsent prepared body never becomes dispatched lineage proof.
            input["firstInstantPreparedEditorReadiness"] = preparedReadinessRequest.dictionary
        }
        if provider == .chatgpt, session.firstBodyReadRecoveryActive {
            input["suppressFirstUserExpansionClaim"] = true
        }
        if session.retainsClaudeTurn {
            input["claudeRetainedTurn"] = true
            if allowBlockedProvider, ["inspect", "stop"].contains(action) { input["claudeRetainedCleanup"] = true }
        }
        if session.usesSubmissionOwnership {
            // Only already-dispatched bindings authorize a detached-message
            // inspection. A prepared, unsent body cannot supply this pin.
            input["expectedSubmissionProofs"] = [session.previousSubmission, session.currentSubmission]
                .compactMap { $0 }.map { ["sequence": $0.sequence, "fingerprint": $0.outboundFingerprint] as [String: Any] }
            let editorAction = ["insert", "sendReady", "submit"].contains(action)
            if let binding = editorAction ? session.preparedSubmission : session.currentSubmission {
                input["submissionMarker"] = binding.marker
                input["submissionSequence"] = binding.sequence
            }
        }
        if allowUnsubmittedDraftCleanup { input["allowUnsubmittedDraftCleanup"] = true }
        if allowFirstUserExpansion || allowBoundFirstUserExpansion, !routeContinuation.isEmpty {
            // A bounded contiguous chain survives an unconsumed intermediate
            // read. Cleanup and unrelated read refreshes receive no receipts.
            input["firstUserExpansionRouteContinuation"] = routeContinuation.map {
                ["fromURL": $0.fromURL.absoluteString, "toURL": $0.toURL.absoluteString]
            }
        }
        if let mode = session.modeChoice {
            if action == "selectModel" { input["modeChoice"] = mode.dictionary }
            if enforceModel || deferModelVerification, session.modelSelectionVerified,
               !["stop", "cleanup", "discoverModels"].contains(action) {
                input["expectedModeChoice"] = mode.dictionary
            }
        } else if let choice = session.modelChoice {
            if allowFirstUserExpansion || allowBoundFirstUserExpansion {
                input["firstUserExpansionModelChoice"] = ["key": choice.key, "label": choice.label]
            }
            if action == "selectModel" { input["modelChoice"] = ["key": choice.key, "label": choice.label] }
            if enforceModel || deferModelVerification, session.modelSelectionVerified, !["stop", "cleanup", "discoverModels"].contains(action) {
                input["expectedModelChoice"] = ["key": choice.key, "label": choice.label]
            }
        } else if provider == .gemini, session.modelSelectionVerified, let evidence = session.selectionEvidence?.namedModel,
                  !["stop", "cleanup", "discoverModels"].contains(action) {
            input["expectedModelChoice"] = ["key": evidence.selected.key, "label": evidence.selected.label]
        }
        if let fingerprint = session.firstUserFingerprint { input["expectedFirstUserFingerprint"] = fingerprint }
        if let conversation = session.conversation, !promotion { input["expectedConversation"] = conversation }
        // Website selection IDs can change during ordinary re-rendering.
        // Authority comes from generation, private owner, pinned route, counts
        // and pinned first-message lineage; an auxiliary ID cannot veto it.
        if let prompt { input["prompt"] = prompt }
        let operationID = UUID()
        input["operationID"] = operationID.uuidString
        let rendererWorkExpiry = provider == .chatgpt && !session.isDiscovery ? rendererDiagnosticExpiry() : nil
        if let rendererWorkExpiry { input["rendererWorkDiagnosticExpiresAtUnixSeconds"] = rendererWorkExpiry }
        else { session.rendererWorkDiagnostic = nil }
        try browser.beginModelDiagnostic(tabID: session.tabID, ownerToken: session.token, operationID: operationID)
        defer { browser.endModelDiagnostic(tabID: session.tabID, operationID: operationID) }
        let firstUserEntry = firstUserNativeState(session)
        let claudeFirstUserRevision = claudeFirstUserObservation != nil
            ? try browser.modelChangeRevision(for: session.tabID) : nil
        func recordFirstUserFailure(_ stage: FirstUserNativeStage, observed: [String: Any]) {
            guard let records = Self.firstUserNativeDiagnosticRecords(provider: provider, action: action, stage: stage,
                entry: firstUserEntry, current: firstUserNativeState(session), observed: observed,
                refresh: refreshReadOnlyObservation, modelRecheck: recheckModelAfterAwait, productRecheck: recheckProductAfterAwait) else { return }
            for record in records { Self.inspectionLog.error("firstUserNative \(record, privacy: .public)") }
            #if DEBUG
            firstUserDiagnosticsObserverForTesting?(records)
            #endif
        }
        #if DEBUG
        if !routeContinuation.isEmpty { await firstUserExpansionRouteCheckpointForTesting?(.continuationInput) }
        #endif
        browser.captureModelNativeFocus(tabID: session.tabID)
        defer { browser.restoreModelNativeFocus(tabID: session.tabID) }
        let result = EmbeddedScriptResult()
        let groqAttempt: GroqOwnedStatusLease.ReadAttempt?
        if groqProgress != nil {
            session.groqFailureProgress.readStarted()
            groqAttempt = session.groqFailureProgress.beginAttempt()
        } else { groqAttempt = nil }
        // Bookkeeping for an already-started native read also records cancellation
        // or a failed return. It grants no dispatch/admission/publication; those
        // retain their full original native checks, including cancellation.
        func groqAttemptIsCurrent() -> Bool {
            guard let groqProgress else { return false }
            return sessions[session.token] === session && session.groqOwnedStatus === groqProgress
                && session.groqFailureProgressOwner === groqProgress && groqProgress.capturesFailureProgress
        }
        defer {
            if let groqAttempt, groqAttemptIsCurrent() { session.groqFailureProgress.attemptReturned(groqAttempt) }
            if let groqProgress, groqFailureProgressLease(session, allowingPending: true) === groqProgress { session.groqFailureProgress.readReturned() }
        }
        // Keep the existing body in place. Only observe its original thrown error
        // before the caller's deadline masking; rethrow the same value unchanged.
        do {
        let bytes: Data
        do {
            let evaluationStarted = ContinuousClock.now
            if profilePreparation { preparationSpans["nativeSetupMs"] = Self.preparationMilliseconds(evaluationStarted - preparationActionStarted) }
            defer {
                if profilePreparation {
                    preparationSpans["evaluationMs"] = Self.preparationMilliseconds(.now - evaluationStarted)
                }
                if let rendererWorkExpiry, Date().timeIntervalSince1970 < rendererWorkExpiry {
                    let elapsed = Self.preparationMilliseconds(.now - evaluationStarted)
                    if elapsed >= 200 {
                        let diagnostic = browser.modelDiagnosticSnapshot(tabID: session.tabID, operationID: operationID)
                        Self.inspectionLog.notice("rendererWorkNative version=1 action=\(action, privacy: .public) operationID=\(operationID.uuidString, privacy: .public) sequence=\(session.sequence) evaluationMs=\(elapsed) \(diagnostic, privacy: .public)")
                    }
                }
            }
            bytes = try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { continuation in
                    result.install(continuation)
                    let timeout = Task {
                        do {
                            try await Task.sleep(until: evaluationDeadline, clock: .continuous)
                            guard result.isPending else { return }
                            let diagnostic = browser.modelDiagnosticSnapshot(tabID: session.tabID, operationID: operationID)
                            Self.inspectionLog.error("adapterTimeout provider=\(provider.rawValue, privacy: .public) action=\(action, privacy: .public) sequence=\(session.sequence) budgetMs=\(allocatedBudgetMilliseconds) \(diagnostic, privacy: .public)")
                            if ["inspect", "verifyModel", "verifyProductMode"].contains(action) {
                                session.readTimeoutCount += 1
                            }
                            #if DEBUG
                            adapterTimeoutObserverForTesting?(diagnostic)
                            #endif
                            result.complete(.failure(Failure.pageUnavailable))
                        } catch { }
                    }
                    result.setTimeout(timeout)
                    guard result.isPending else { return }
                    var pageInput = input
                    let initialChatHeaderReadiness = provider == .chatgpt && action == "selectModel"
                        && session.state == "loading" && !session.isDiscovery && session.lifecycleVerified
                        && session.modelChoice != nil && !session.modelSelectionVerified
                        && session.confirmedUsers == 0 && !session.submitted && !session.pendingSubmission
                        && session.firstUserFingerprint == nil
                    let claudeDiscovery = provider == .claude && session.isDiscovery && action == "discoverModels"
                    if (provider == .chatgpt && (action == "inspect" || initialChatHeaderReadiness)) || claudeDiscovery
                        || qwenCodePayloadSample != nil || savedResponseChoiceGrant != nil {
                        // A negative-only wall-clock fence for an adapter wait.
                        // Sample wall time first and round down so dispatch
                        // overhead cannot extend the existing native deadline.
                        // ContinuousClock timeout/cancellation remain authoritative.
                        let epochMilliseconds = Date().timeIntervalSince1970 * 1_000
                        let initialReadinessDeadline = initialChatHeaderReadiness
                            ? min(evaluationDeadline, session.created + preparationTimeout) : evaluationDeadline
                        let remaining = (initialReadinessDeadline - .now).components
                        let remainingMilliseconds = max(0, min(30_000,
                            Double(remaining.seconds) * 1_000 + Double(remaining.attoseconds) / 1e15))
                        let key = initialChatHeaderReadiness ? "initialModelReadinessDeadlineEpochMilliseconds"
                            : "evaluationDeadlineEpochMilliseconds"
                        pageInput[key] = Int64((epochMilliseconds + remainingMilliseconds).rounded(.down))
                    }
                    if session.coldNamedChatRootRead, action != "inspect" { session.initialRootActionDispatched = true }
                    session.providerAdapterEverDispatched = true
                    // WebKit's callback can outlive native timeout or cancellation.
                    // Retaining Session just for logging would keep its closed view alive.
                    let dispatchedSequence = session.sequence
                    session.view.callAsyncJavaScript(script, arguments: ["input": pageInput], in: nil, in: world) { reply in
                        switch reply {
                        case .success(let value):
                            do { result.complete(.success(try JSONSerialization.data(withJSONObject: value))) }
                            catch {
                                Self.inspectionLog.error("adapterResultInvalid provider=\(provider.rawValue, privacy: .public) action=\(action, privacy: .public) sequence=\(dispatchedSequence)")
                                result.complete(.failure(Failure.pageUnavailable))
                            }
                        case .failure(let error):
                            let native = error as NSError
                            let message = native.userInfo["WKJavaScriptExceptionMessage"] as? String ?? ""
                            let kind = ["TypeError", "ReferenceError", "SyntaxError", "RangeError"].first {
                                message.hasPrefix($0 + ":")
                            } ?? "unknown"
                            let rawLine = native.userInfo["WKJavaScriptExceptionLineNumber"] as? Int ?? -1
                            let rawColumn = native.userInfo["WKJavaScriptExceptionColumnNumber"] as? Int ?? -1
                            let line = (0...999_999).contains(rawLine) ? rawLine : -1
                            let column = (0...99_999).contains(rawColumn) ? rawColumn : -1
                            // Log finite categories and source positions only.
                            // Exception messages can contain page or prompt data.
                            Self.inspectionLog.error("adapterFailure provider=\(provider.rawValue, privacy: .public) action=\(action, privacy: .public) code=\(native.code) kind=\(kind, privacy: .public) line=\(line) column=\(column)")
                            result.complete(.failure(Failure.pageUnavailable))
                        }
                    }
                }
            } onCancel: { result.complete(.failure(CancellationError())) }
        } catch {
            if action == "inspect", shouldPrepareGrokFreshStart(session) { throw GrokFreshStartReadDiscarded() }
            if !Task.isCancelled, browser.webView(for: session.tabID) === session.view {
                // A challenge redirect can destroy the JavaScript context. Use
                // only its native URL classification; never execute on it.
                try rejectWebsiteBlocker(session, action: action, phase: "callback_failure")
            }
            throw error
        }
        if let groqAttempt, groqAttemptIsCurrent() {
            session.groqFailureProgress.attemptReached(.evaluationReturned, for: groqAttempt)
        }
        let callbackValidationStarted = ContinuousClock.now
        // A callback and its timeout can become runnable together. A late
        // result must not win that scheduling race and gain page authority.
        guard ContinuousClock.now < evaluationDeadline else { throw Failure.pageUnavailable }
        browser.endModelDiagnostic(tabID: session.tabID, operationID: operationID)
        #if DEBUG
        await beforePageResultValidationForTesting?(action)
        await beforePageResultValidationDetailedForTesting?(action, enforceModel)
        #endif
        if resumedKimiProvisionalRoute {
            try Task.checkCancellation()
            guard isCurrentKimiProvisionalRouteInspection(session) else { throw Failure.staleSession }
        }
        if !allowBlockedProvider {
            try checkProviderGate(session, allowGroqFormatCleanupModelRead: action == "verifyModel")
        }
        guard browser.webView(for: session.tabID) === session.view else { throw Failure.staleSession }
        if action == "inspect", shouldPrepareGrokFreshStart(session) { throw GrokFreshStartReadDiscarded() }
        let freshStartURLAfter = session.view.url?.absoluteString
        if let lease = session.grokFreshStart,
           !lease.withLock({ $0.verified && !$0.failed && $0.observe(freshStartURLAfter) }) {
            throw Failure.ownershipFailure(.routeAfter)
        }
        try rejectWebsiteBlocker(session, action: action, phase: "after")
        guard browser.documentGeneration(for: session.tabID) == generation else {
            if action == "inspect", !allowBlockedProvider, onlyInitialChatReads(session),
               !session.initialRootReplacementSpent, url.absoluteString == "https://chatgpt.com/",
               session.documentGeneration == generation, session.priorEmptyRootGeneration == generation,
               let next = browser.documentGeneration(for: session.tabID),
               browser.initialChatRootTransition(tabID: session.tabID, view: session.view, owner: session.token, from: generation, to: next) == .provisional {
                session.initialRootReplacementSpent = true
                let limit = min(evaluationDeadline, session.created + preparationTimeout, ContinuousClock.now + .seconds(3))
                while ContinuousClock.now < limit {
                    try Task.checkCancellation()
                    guard sessions[session.token] === session, onlyInitialChatReads(session) else { break }
                    let revision = try browser.modelChangeRevision(for: session.tabID)
                    guard let state = browser.initialChatRootTransition(tabID: session.tabID, view: session.view, owner: session.token,
                                                                        from: generation, to: next) else { break }
                    if state == .settled {
                        // The earlier document remains bound until the entire new, read-only observation succeeds.
                        let fresh = try await page(session, action: "inspect", enforceModel: enforceModel,
                                                   replacingInitialRootFrom: generation, maximumWait: limit - .now)
                        guard ContinuousClock.now < limit, sessions[session.token] === session, session.documentGeneration == generation,
                              onlyInitialChatReads(session), fresh["untouchedInitialRoot"] as? Bool == true,
                              session.priorEmptyRootGeneration == next,
                              browser.initialChatRootTransition(tabID: session.tabID, view: session.view, owner: session.token,
                                                                from: generation, to: next) == .settled else { break }
                        session.documentGeneration = next
                        return fresh
                    }
                    _ = try await browser.waitForModelChange(tabID: session.tabID, after: revision, until: limit)
                }
                throw Failure.ownershipFailure(.documentGenerationAfter)
            }
            // Readiness may redirect before any document has been bound. Discard
            // this obsolete read; subsequent reads may bind the final ready page.
            if session.documentGeneration == nil, session.state == "loading",
               !session.temporaryRequested, !session.submitted { throw Failure.pageUnavailable }
            throw Failure.ownershipFailure(.documentGenerationAfter)
        }
        guard let currentURL = session.view.url, provider.accepts(currentURL.absoluteString) else {
            throw Failure.ownershipFailure(.routeAfter)
        }
        if let pinned = session.qwenPendingFirstBody?.canonicalURL, pinned != currentURL {
            throw Failure.ownershipFailure(.routeAfter)
        }
        let currentContext = provider.routeContext(currentURL.absoluteString)
        if currentContext != context || session.routeContext != nil && session.routeContext != currentContext {
            if session.documentGeneration == nil, session.state == "loading", action == "inspect",
               !session.temporaryRequested, !session.submitted { throw Failure.pageUnavailable }
            throw Failure.ownershipFailure(.routeAfter)
        }
        if provider.savedConversationPolicy != nil, savedDeleteOperation == nil {
            let previous = provider == .kimi ? session.savedRoutes?.last : nil
            let decision = session.savedRoutes?.observation(of: currentURL, submitted: session.submitted) ?? .rejected(.trackerMissing)
            if case .rejected(let reason) = decision {
                logKimiSavedRouteRejection(session, generation: generation, action: action,
                    cleanupInspection: allowSavedCleanupInspection, stage: .after, reason: reason,
                    previous: previous, attempted: currentURL)
                throw Failure.ownershipFailure(.routeAfter)
            }
        }
        if qwenCodePayloadSample != nil, currentURL != url { throw Failure.ownershipFailure(.routeAfter) }
        if savedResponseChoiceGrant != nil, currentURL != url { throw Failure.ownershipFailure(.routeAfter) }
        if currentURL != url, provider.savedConversationPolicy != nil {
            if let operation = savedDeleteOperation {
                guard operation.progress.claimed.contains(.confirmDelete),
                      (savedDeleteAction == .confirmDelete || savedDeleteAction == .observe),
                      url == operation.url, currentURL == provider.startURL else { throw Failure.ownershipFailure(.routeAfter) }
            } else if session.submitted, session.sequence == 1, session.conversation == nil {
                guard provider.savedConversationRoute(url) != provider.savedConversationRoute(currentURL) else { throw Failure.ownershipFailure(.routeAfter) }
                if ["inspect", "verifyModel"].contains(action), refreshChangedRoute {
                    return try await page(session, action: "inspect", enforceModel: enforceModel,
                        refreshChangedRoute: provider.savedConversationRoute(currentURL)?.conversation == nil,
                        recheckModelAfterAwait: recheckModelAfterAwait, recheckProductAfterAwait: recheckProductAfterAwait,
                        allowBlockedProvider: allowBlockedProvider,
                        allowPendingDeepSeekComposerHandoff: allowPendingDeepSeekComposerHandoff,
                        allowPendingQwenProvisionalRoute: allowPendingQwenProvisionalRoute,
                        allowPendingQwenInitialResponseIdentity: allowPendingQwenInitialResponseIdentity,
                        allowQwenFirstBodyExpansion: allowQwenFirstBodyExpansion,
                        allowSavedCleanupInspection: allowSavedCleanupInspection,
                        maximumWait: evaluationDeadline - .now)
                }
                guard action == "submit" else { throw Failure.ownershipFailure(.routeAfter) }
            } else { throw Failure.ownershipFailure(.routeAfter) }
        }
        if currentURL != url, provider.savedConversationPolicy == nil {
            if provider == .groq, session.isDiscovery, action == "inspect", session.state == "loading",
               session.documentGeneration == nil, !session.modelSelectionRequested, !session.explicitClearReady,
               !session.submitted, !session.pendingSubmission, session.sequence == 0,
               URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.isEmpty != false,
               provider.acceptsGroqModelQuery(url), provider.acceptsGroqModelQuery(currentURL),
               URLComponents(url: currentURL, resolvingAgainstBaseURL: false)?.queryItems?.count == 1 {
                // Discard the obsolete initial read. Only a new read of the
                // website's canonical model query may bind discovery context.
                throw Failure.pageUnavailable
            }
            let nextConversation = provider.conversationURL(currentURL.absoluteString)
            let firstConversation = session.submitted && session.sequence == 1 && session.conversation == nil
                && nextConversation != nil && (current == nil || provider.isLocalConversation(current)
                    && !provider.isLocalConversation(nextConversation))
            let promotedConversation = provider.isLocalConversation(session.conversation)
                && nextConversation != nil && nextConversation != session.conversation
                && !provider.isLocalConversation(nextConversation) && !session.promoted
            Self.inspectionLog.info("routeTransition provider=\(provider.rawValue, privacy: .public) action=\(action, privacy: .public) sequence=\(session.sequence) submitted=\(session.submitted) oldConversation=\(current != nil) newConversation=\(nextConversation != nil) oldLocal=\(provider.isLocalConversation(current)) newLocal=\(provider.isLocalConversation(nextConversation)) refresh=\(routeRefreshAvailable) first=\(firstConversation) promotion=\(promotedConversation)")
            if ["inspect", "verifyModel", "verifyProductMode"].contains(action), routeRefreshAvailable, firstConversation || promotedConversation {
                // Discard every crossed read. ChatGPT can create a local route
                // and promote it during the next read before either result can
                // bind the conversation. Only that first empty-to-local edge
                // leaves one refresh for its monotonic public promotion. The
                // predicates above reject another local or public conversation.
                let awaitingLocalPromotion = firstConversation && current == nil
                    && provider.isLocalConversation(nextConversation)
                let nextContinuation = allowFirstUserExpansion || allowBoundFirstUserExpansion
                    ? try Self.appendingFirstUserExpansionRoute(routeContinuation, from: url, to: currentURL) : []
                if provider == .chatgpt, !nextContinuation.isEmpty {
                    for edge in nextContinuation {
                        session.temporaryCookieRoutes.observe(edge.fromURL)
                        session.temporaryCookieRoutes.observe(edge.toURL)
                    }
                }
                #if DEBUG
                if !nextContinuation.isEmpty { await firstUserExpansionRouteCheckpointForTesting?(.routeAccepted) }
                #endif
                // A completed replacement certificate may arrive just before
                // this same native-certified route edge. Preserve its existing
                // one-read handoff while discarding every result field. The
                // fresh read must still prove the exact replacement in full.
                let crossedRead = try? JSONSerialization.jsonObject(with: bytes) as? [String: Any]
                let crossedBoundReplacement = provider == .chatgpt && allowBoundFirstUserExpansion
                    && refreshReadOnlyObservation
                    && crossedRead?["error"] as? String == "first_user_observation_replaced"
                    && crossedRead?["detail"] as? String == "readonly_model_observation"
                let routeDiagnostics = Self.routeDiscardDiagnosticRecords(bytes, provider: provider)
                #if DEBUG
                routeDiscardDiagnosticsObserverForTesting?(routeDiagnostics)
                #endif
                for diagnostic in routeDiagnostics {
                    Self.inspectionLog.info("routeDiscardDiagnostic provider=\(provider.rawValue, privacy: .public) sequence=\(session.sequence) \(diagnostic, privacy: .public)")
                }
                return try await page(session, action: pendingSubmissionProductRecheck ? "verifyProductMode" : "inspect", enforceModel: enforceModel,
                                      refreshChangedRoute: awaitingLocalPromotion, recheckModelAfterAwait: recheckModelAfterAwait, recheckProductAfterAwait: recheckProductAfterAwait,
                                      refreshReadOnlyObservation: refreshReadOnlyObservation && !crossedBoundReplacement,
                                      allowBoundFirstUserRemountRefresh: allowBoundFirstUserRemountRefresh || crossedBoundReplacement,
                                      allowBlockedProvider: allowBlockedProvider,
                                      allowPendingChatGPTModelVerification: allowPendingChatGPTModelVerification,
                                      preferQuietChatGPTCompletion: preferQuietChatGPTCompletion,
                                      pendingSubmissionProductRecheck: pendingSubmissionProductRecheck,
                                      firstUserExpansionRouteContinuation: nextContinuation,
                                      maximumWait: evaluationDeadline - .now)
            }
            let temporaryToggle = action == "enableTemporary" && session.state == "loading"
                && !session.submitted && current == nil && nextConversation == nil
                && provider.acceptsTemporaryToggle(currentURL)
            // Send can synchronously create the first SPA route before its
            // acknowledgment returns. The next poll verifies its conversation.
            guard action == "submit" && firstConversation || temporaryToggle else { throw Failure.ownershipFailure(.routeAfter) }
        }
        try Task.checkCancellation()
        guard var observed = try JSONSerialization.jsonObject(with: bytes) as? [String: Any] else { throw Failure.pageUnavailable }
        if let groqAttempt, groqAttemptIsCurrent() {
            session.groqFailureProgress.attemptReached(.decoded, for: groqAttempt)
        }
        // Remove diagnostic-only data before any response/ownership validation.
        // Retain it only if the entire ordinary read subsequently passes.
        let groqProgressRaw = groqProgress != nil ? observed.removeValue(forKey: "groqFailureProgress") : nil
        // Strip this one private DOM-protocol field before existing closed
        // pending/response validation. It never enters the model reply decoder.
        let qwenReplyUI = capturesQwenReplyUI
            ? QwenResponseProgressStatus.sanitizedReplyUI(observed.removeValue(forKey: "qwenReplyUI")) : nil
        #if DEBUG
        if provider == .qwen, action == "inspect", let transform = qwenQuotaObservationTransformForTesting {
            observed = transform(observed)
        }
        #endif
        let adapterFailureStructure = WebsiteAdapterFailureDiagnostic.remove(from: &observed,
            provider: provider.rawValue, action: action)
        let kimiComposerGuard = WebsiteAdapterFailureDiagnostic.removeComposerGuard(from: &observed,
            provider: provider.rawValue, action: action)
        let kimiRootID = observed.removeValue(forKey: "kimiFirstRootIDDiagnostic")
        let groqRejectedAttributeName = observed.removeValue(forKey: "groqRejectedAttributeName")
        let kimiProgress = Self.removeKimiDiscoveryProgressDiagnostic(from: &observed, provider: provider, action: action)
        logKimiDiscoveryProgress(kimiProgress, session: session)
        // This immutable attempt diagnostic is stripped before response or
        // readiness validation; logging cannot grant scroll/Send authority.
        let sendReveal = Self.groqSendRevealDiagnostic(observed.removeValue(forKey: "sendRevealDiagnostic"),
            provider: provider, action: action)
        if let sendReveal, !session.loggedGroqSendReveal {
            session.loggedGroqSendReveal = true
            Self.inspectionLog.notice("sendReveal provider=groq \(sendReveal, privacy: .public)")
            #if DEBUG
            groqSendRevealObserverForTesting?(sendReveal)
            #endif
        }
        for (index, certificate) in Self.removeBoundCertificateDiagnosticRecords(from: &observed, provider: provider).enumerated() {
            // This existing finite diagnostic channel also covers later spent
            // reads and cleanup. The record cannot enter response validation.
            Self.inspectionLog.error("firstUserRecoveryLifecycle sequence=\(session.sequence) \(certificate, privacy: .public)")
            #if DEBUG
            if index == 0 { boundCertificateDiagnosticsObserverForTesting?(certificate) }
            #endif
        }
        let rendererWork = observed.removeValue(forKey: "rendererWorkDiagnostic")
        if let rendererWorkExpiry, Date().timeIntervalSince1970 < rendererWorkExpiry {
            session.rendererWorkDiagnostic = Self.sanitizedRendererWorkDiagnostic(rendererWork).map {
                (generation, session.sequence, rendererWorkExpiry, $0)
            }
        }
        // Strip this content-free diagnostic before any observation can contribute
        // to inference state. Unknown fields/values cannot become log content.
        let completionDiagnostic = Self.completionMatchDiagnostic(observed.removeValue(forKey: "terminalCompletionDiagnostic"))
        let userCountDiagnostic = Self.sanitizedUserCountDiagnostic(observed.removeValue(forKey: "userCountDiagnostic"), action: action)
        let qwenCountFailure = observed.removeValue(forKey: "qwenCountFailure")
        let groqCountRejection = Self.groqCountRejection(
            observed.removeValue(forKey: "groqUserCountDiagnostic"), provider: provider, action: action)
        if provider == .chatgpt, action == "inspect" {
            session.completionMatchDiagnostic = completionDiagnostic
        }
        let observationDiagnostic = ChatGPTObservationDiagnostic.remove(from: &observed,
            binding: provider == .chatgpt ? session.benchmarkObservationBinding : nil)
        logObservationDiagnostic(observationDiagnostic, session: session)
        var preparedReadiness = observed.removeValue(forKey: "firstInstantPreparedEditorReadiness")
        // Only the native validation below may emit this cleanup-only result.
        observed.removeValue(forKey: "unsubmittedDraftVerified")
        let unsubmittedDraftProof = observed.removeValue(forKey: "unsubmittedDraftProof")
        #if DEBUG
        if requestsPreparedReadiness, let transform = preparedEditorReadinessTransformForTesting {
            preparedReadiness = transform(preparedReadiness)
        }
        #endif
        if provider == .chatgpt {
            let timing = Self.removePreparationTiming(from: &observed)
            if profilePreparation, let timing,
               let data = try? JSONSerialization.data(withJSONObject: timing, options: .sortedKeys),
               let structure = String(data: data, encoding: .utf8) {
                Self.inspectionLog.notice("preparationJavaScript provider=chatgpt action=\(action, privacy: .public) structure=\(structure, privacy: .public)")
            }
        }
        let benchmark = Self.removeMatchedBenchmarkMilestones(from: &observed,
            binding: provider == .chatgpt ? session.benchmarkObservationBinding : nil)
        if action == "inspect", let benchmark, let binding = session.benchmarkObservationBinding,
           session.benchmarkObservationLogCount < 32,
           let log = Self.matchedBenchmarkChunkedLog(benchmark, binding: binding, sessionToken: session.token,
               sequence: session.sequence, snapshot: session.benchmarkObservationLogCount + 1),
           log.structure != session.lastBenchmarkObservationLog {
            session.lastBenchmarkObservationLog = log.structure; session.benchmarkObservationLogCount += 1
            for record in log.records { Self.inspectionLog.notice("\(record, privacy: .public)") }
        }
        logModelDiagnostic(observed, session: session)
        if session.requiresSavedDelete, session.cleanupFailureStage != nil, session.cleanupAdapterFailure == nil,
           allowSavedCleanupInspection || savedDeleteOperation != nil,
           let error = observed["error"] as? String,
           WebsiteCleanupFailureDiagnostic.Adapter.Code(rawValue: error) != nil, error != "other" {
            session.cleanupAdapterFailure = .init(error: error, detail: observed["detail"] as? String)
        }
        if let safe = Self.sanitizedProductModeDiagnostic(observed["productModeDiagnostic"]),
           safe != session.lastProductModeDiagnostic {
            session.lastProductModeDiagnostic = safe
            Self.inspectionLog.error("productModeDiagnostic provider=\(provider.rawValue, privacy: .public) action=\(action, privacy: .public) sequence=\(session.sequence) structure=\(safe, privacy: .public)")
        }
        if let error = observed["error"] as? String {
            if !session.loggedGrokFirstUserFailure,
               let diagnostic = Self.grokFirstUserFailureDiagnostic(observed, provider: provider, action: action) {
                session.loggedGrokFirstUserFailure = true
                Self.inspectionLog.error("grokFirstUserFailure provider=grok origin=adapter structure=\(diagnostic, privacy: .public) sequence=\(session.sequence) pendingSubmission=\(session.pendingSubmission) fingerprintPresent=\(session.firstUserFingerprint != nil)")
            }
            if !session.loggedGrokModelFailure,
               let diagnostic = Self.grokModelFailureDiagnostic(observed, provider: provider, action: action) {
                session.loggedGrokModelFailure = true
                Self.inspectionLog.notice("modelFailure provider=grok origin=adapter \(diagnostic, privacy: .public) sequence=\(session.sequence) temporary=\(session.temporary) modelSelectionRequested=\(session.modelSelectionRequested) modelSelectionVerified=\(session.modelSelectionVerified)")
            }
            if !session.loggedGrokPrivateFailure,
               let diagnostic = Self.grokPrivateFailureDiagnostic(observed, provider: provider, action: action) {
                session.loggedGrokPrivateFailure = true
                Self.inspectionLog.notice("privateModeFailure provider=grok origin=adapter \(diagnostic, privacy: .public) sequence=\(session.sequence) temporaryRequested=\(session.temporaryRequested) modelSelectionRequested=\(session.modelSelectionRequested)")
            }
            if !allowBlockedProvider, !session.loggedSavedAdapterFailure, let packet = kimiComposerGuard,
               let token = UUID(uuidString: session.token),
               let record = WebsiteAdapterFailureDiagnostic.composerGuardLog(packet, context: session.adapterFailureContext,
                   sessionToken: token, documentGeneration: generation, sequence: session.sequence) {
                Self.inspectionLog.error("kimiComposerGuard version=1 structure=\(record, privacy: .public)")
            }
            if !allowBlockedProvider, let packet = adapterFailureStructure,
               let detail = observed["detail"] as? String {
                if provider == .qwen, !session.loggedSavedAdapterFailure,
                   let structure = WebsiteAdapterFailureDiagnostic.qwenAuthoredLogFields(packet)
                    ?? WebsiteAdapterFailureDiagnostic.qwenResponseContainerLogFields(packet) {
                    let context = session.adapterFailureContext
                    let task = context?.taskID.uuidString.lowercased() ?? "none"
                    let turn = context?.turnID.uuidString.lowercased() ?? "none"
                    let inference = context?.inferenceID.uuidString.lowercased() ?? "none"
                    Self.inspectionLog.error("adapterFailureStructure version=1 provider=qwen task=\(task, privacy: .public) turn=\(turn, privacy: .public) inference=\(inference, privacy: .public) session=\(session.token, privacy: .public) generation=\(generation.uuidString.lowercased(), privacy: .public) sequence=\(session.sequence) structure=\(structure, privacy: .public)")
                }
                await captureAdapterFailureStructure(session, packet: packet, error: error, detail: detail,
                    generation: generation)
            }
            if !session.loggedSavedAdapterFailure,
               let diagnostic = Self.savedAdapterFailureDiagnostic(observed, provider: provider, action: provider.selectionAdapterAction(action)) {
                session.loggedSavedAdapterFailure = true
                if let dispatch = qwenCountDispatch, error == "conversation_changed", observed["detail"] as? String == "user_count",
                   let counts = Self.qwenCountFailureFields(qwenCountFailure, expected: expectedCounts,
                       confirmed: dispatch.confirmed, pending: dispatch.pending) {
                    Self.inspectionLog.error("qwenCountFailure version=1 \(counts, privacy: .public)")
                }
                if provider == .qwen {
                    let context = session.adapterFailureContext
                    let task = context?.taskID.uuidString.lowercased() ?? "none"
                    let turn = context?.turnID.uuidString.lowercased() ?? "none"
                    let inference = context?.inferenceID.uuidString.lowercased() ?? "none"
                    Self.inspectionLog.error("adapterFailureDiagnostic version=1 provider=qwen \(diagnostic, privacy: .public) generationBound=\(session.documentGeneration != nil) sequence=\(session.sequence) task=\(task, privacy: .public) turn=\(turn, privacy: .public) inference=\(inference, privacy: .public) session=\(session.token, privacy: .public) generation=\(generation.uuidString.lowercased(), privacy: .public)")
                } else {
                    Self.inspectionLog.error("adapterFailureDiagnostic version=1 provider=\(provider.rawValue, privacy: .public) \(diagnostic, privacy: .public) generationBound=\(session.documentGeneration != nil) sequence=\(session.sequence)")
                }
                if let structure = Self.qwenFirstUserDiagnostic(observed, provider: provider) {
                    Self.inspectionLog.error("firstUserDiagnostic version=1 provider=qwen action=\(action == "inspect" ? "inspect" : "other", privacy: .public) sequence=\(session.sequence) structure=\(structure, privacy: .public)")
                }
                if let structure = Self.kimiModelEvidenceDiagnostic(observed, provider: provider) {
                    Self.inspectionLog.error("modelEvidenceDiagnostic version=1 provider=kimi action=\(action == "inspect" ? "inspect" : "other", privacy: .public) sequence=\(session.sequence) structure=\(structure, privacy: .public)")
                }
                if !allowBlockedProvider, session.submitted, session.sequence == 1, session.acknowledgedSendSequence == 1,
                   session.documentGeneration == generation, browser.webView(for: session.tabID) === session.view,
                   browser.documentGeneration(for: session.tabID) == generation,
                   let structure = Self.kimiFirstRootIDDiagnostic(kimiRootID, observed: observed, provider: provider, action: action) {
                    Self.inspectionLog.notice("kimiFirstRootIDFailure version=1 session=\(session.token.lowercased(), privacy: .public) generation=\(generation.uuidString.lowercased(), privacy: .public) pending=\(session.pendingSubmission) \(structure, privacy: .public)")
                }
                if let records = Self.deepSeekFirstContainerDiagnosticRecords(observed, provider: provider) {
                    for record in records {
                        Self.inspectionLog.error("firstContainerDiagnostic version=1 provider=deepseek generationBound=\(session.documentGeneration != nil) sequence=\(session.sequence) structure=\(record, privacy: .public)")
                    }
                }
            }
            logDeepSeekModeObservation(observed, session: session, action: action)
            logClaudeRemountHostFailure(observed, session: session, action: action,
                                       generation: generation, allowsBlockedProvider: allowBlockedProvider)
            if ["temporary_mode_unavailable", "temporary_mode_unverified"].contains(error),
               let raw = observed["quotaDiagnostic"] as? String {
                logQuotaDiagnostic(raw, session: session, action: action, force: true)
            }
            if error == "prompt_not_inserted", let detail = observed["detail"] as? String,
               ["editor_empty", "line_break_expansion", "nonbreaking_spaces", "text_difference"].contains(detail),
               let actual = observed["actualLength"] as? Int, let expected = observed["expectedLength"] as? Int,
               let actualLines = observed["actualLines"] as? Int, let expectedLines = observed["expectedLines"] as? Int,
               [actual, expected, actualLines, expectedLines].allSatisfy({ (0...360_000).contains($0) }) {
                let difference = Self.insertionDifferenceDiagnostic(observed) ?? ""
                throw Failure.editorFailure("\(detail); \(actual)/\(expected) characters; \(actualLines)/\(expectedLines) lines\(difference)")
            }
            switch error {
            case "product_mode_unverified": throw Failure.productModeUnverified
            case "mode_unverified" where provider.usesWebsiteModes: throw Failure.modelUnverified
            case "mode_mismatch" where provider.usesWebsiteModes: throw Failure.modelMismatch
            case "model_unverified": throw qwenModelUnverified(session, stage: .adapter, action: action)
            case "model_mismatch":
                logModelMismatch(observed, session: session, action: action, stage: "adapter_error")
                throw Failure.modelMismatch
            case "model_unavailable": throw Failure.modelUnavailable
            case "unsupported_response_format": throw Failure.responseFormatUnavailable
            case "acknowledged_user_append":
                // A read-only picker observation can cross the DOM append for
                // our already acknowledged Send. Discard that observation and
                // inspect once from the current page, including the exact first
                // marker/fingerprint checks. Never replay an editor operation.
                guard refreshReadOnlyObservation, ["inspect", "verifyModel", "verifyProductMode"].contains(action),
                      observed["detail"] as? String == "readonly_model_observation",
                      session.submitted, session.pendingSubmission,
                      session.confirmedUsers + 1 == session.sequence else {
                    throw Failure.ownershipFailure(.javaScriptUserCount)
                }
                return try await page(session, action: "inspect", enforceModel: enforceModel,
                                      refreshChangedRoute: false, recheckModelAfterAwait: recheckModelAfterAwait, recheckProductAfterAwait: recheckProductAfterAwait,
                                      refreshReadOnlyObservation: false, allowBlockedProvider: allowBlockedProvider,
                                      allowPendingChatGPTModelVerification: allowPendingChatGPTModelVerification,
                                      preferQuietChatGPTCompletion: preferQuietChatGPTCompletion,
                                      maximumWait: evaluationDeadline - .now)
            case "submission_observation_replaced":
                let bindings = [session.currentSubmission, session.previousSubmission].compactMap { $0 }
                guard provider == .gemini, refreshReadOnlyObservation,
                      ["inspect", "verifyModel"].contains(action),
                      observed["detail"] as? String == "readonly_model_observation",
                      session.submitted, session.firstUserFingerprint != nil,
                      let proof = observed["replacementSubmissionProof"],
                      bindings.contains(where: { Self.validSubmissionProof(proof,
                          sequence: $0.sequence, fingerprint: $0.outboundFingerprint) }) else {
                    logSubmissionFailure(session, action: action, stage: .replacementRefreshRejected, observed: observed)
                    throw Failure.ownershipFailure(.javaScriptSubmission)
                }
                return try await page(session, action: "inspect", enforceModel: enforceModel,
                                      refreshChangedRoute: false, recheckModelAfterAwait: recheckModelAfterAwait,
                                      recheckProductAfterAwait: recheckProductAfterAwait,
                                      refreshReadOnlyObservation: false, allowBlockedProvider: allowBlockedProvider,
                                      allowPendingChatGPTModelVerification: allowPendingChatGPTModelVerification,
                                      preferQuietChatGPTCompletion: preferQuietChatGPTCompletion,
                                      maximumWait: evaluationDeadline - .now)
            case "first_user_observation_replaced":
                // Provider frameworks can replace an unchanged message while
                // its model picker is being read. The adapter only signals a
                // discard after checking both pinned hashes and the exact
                // marker on the disconnected node's replacement. Admit nothing
                // from that read; use the same one-inspect budget as an append.
                // Keep the separately bounded, unconsumed first-route budget;
                // a replacement handoff does not consume a navigation edge.
                guard refreshReadOnlyObservation, ["inspect", "verifyModel", "verifyProductMode"].contains(action),
                      observed["detail"] as? String == "readonly_model_observation",
                      session.submitted, session.firstUserFingerprint != nil else {
                    recordFirstUserFailure(.replacementRefreshRejected, observed: observed)
                    throw Failure.ownershipFailure(.javaScriptFirstUser)
                }
                return try await page(session, action: "inspect", enforceModel: enforceModel,
                                      refreshChangedRoute: provider == .chatgpt && allowBoundFirstUserExpansion && routeRefreshAvailable, recheckModelAfterAwait: recheckModelAfterAwait, recheckProductAfterAwait: recheckProductAfterAwait,
                                      refreshReadOnlyObservation: false,
                                      allowBoundFirstUserRemountRefresh: provider == .chatgpt && allowBoundFirstUserExpansion,
                                      allowBlockedProvider: allowBlockedProvider,
                                      allowPendingChatGPTModelVerification: allowPendingChatGPTModelVerification,
                                      preferQuietChatGPTCompletion: preferQuietChatGPTCompletion,
                                      firstUserExpansionRouteContinuation: routeContinuation,
                                      maximumWait: evaluationDeadline - .now)
            case "document_changed", "conversation_changed":
                if provider == .claude, error == "conversation_changed", observed["detail"] as? String == "user_count",
                   let raw = observed["debugStructure"] as? String,
                   let diagnostic = Self.claudeUserCountDiagnostic(raw, provider: provider) {
                    if let revision = claudeFirstUserRevision, diagnostic.detachedWithoutWarning,
                       action == "inspect", enforceModel, !allowBlockedProvider, url == currentURL,
                       session.documentGeneration == generation, canSettleClaudeFirstUser(session) {
                        throw ClaudeDetachedFirstUser(revision: revision, generation: generation,
                                                      url: url, diagnostic: diagnostic.text)
                    }
                    // The original zero-count packet is already recorded.
                    // WeakRef collection during settlement adds no new evidence.
                    if claudeFirstUserObservation != .settlement || diagnostic.count != 0 {
                        logFirstUserStructure([diagnostic.text], sequence: session.sequence, isFailure: true,
                                              action: action, allowsBlockedProvider: allowBlockedProvider)
                    }
                }
                if provider == .groq, error == "conversation_changed", observed["detail"] as? String == "user_count",
                   let groqCountRejection {
                    if !session.loggedGroqUserCountDiagnostic {
                        session.loggedGroqUserCountDiagnostic = true
                        Self.inspectionLog.error("userCountDiagnostic provider=groq \(groqCountRejection.diagnostic, privacy: .public)")
                    }
                    if let reason = groqCountRejection.rollback, !allowBlockedProvider, session.state == "running",
                       session.submitted, session.sequence == 1, session.acknowledgedSendSequence == 1 {
                        // Freeze only this original validated rejection. Cleanup cannot
                        // replace it and no extra page observation is performed.
                        if session.firstGroqCountFailure == nil, sessions[session.token] === session {
                            session.firstGroqCountFailure = GroqCountFailureDiagnostic(
                                sanitizedDiagnostic: groqCountRejection.diagnostic, sessionToken: session.token,
                                documentGeneration: generation, sequence: session.sequence)
                        }
                        throw Failure.ownershipFailure(reason)
                    }
                }
                if provider == .chatgpt, observed["detail"] as? String == "user_count", let userCountDiagnostic {
                    #if DEBUG
                    userCountDiagnosticObserverForTesting?(userCountDiagnostic)
                    #endif
                    Self.inspectionLog.error("userCountDiagnostic provider=chatgpt action=\(action, privacy: .public) sequence=\(session.sequence) \(userCountDiagnostic, privacy: .public)")
                }
                if session.usesSubmissionOwnership, observed["detail"] as? String == "submission_message" {
                    // Freeze only the original returned read after the existing
                    // callback ownership/generation/route checks, before throw.
                    // Cleanup cannot replace it and no extra page read occurs.
                    if provider == .chatgpt, ["inspect", "verifyModel", "verifyProductMode"].contains(action),
                       session.state == "running", session.submitted, session.terminalFailure == nil,
                       session.firstChatSubmissionFailure == nil, sessions[session.token] === session,
                       let diagnostic = observed["submissionDiagnostic"].flatMap({ ChatSubmissionFailureDiagnostic(adapterValue: $0) }) {
                        session.firstChatSubmissionFailure = .init(generation: generation,
                            sequence: session.sequence, diagnostic: diagnostic)
                    }
                    logSubmissionFailure(session, action: action, stage: .adapterRejected, observed: observed)
                }
                let isFirstUserFailure = observed["detail"] as? String == "first_user_message"
                    || Self.isDeepSeekFirstUserFailure(observed, provider: provider)
                    || Self.isKimiFirstUserFailure(observed, provider: provider)
                if isFirstUserFailure {
                    recordFirstUserFailure(.adapterRejected, observed: observed)
                }
                if isFirstUserFailure,
                   let raw = observed["debugStructure"] as? String,
                   let records = Self.firstUserStructureDiagnosticRecords(raw, provider: provider) {
                    logFirstUserStructure(records, sequence: session.sequence, isFailure: true)
                }
                throw Failure.ownershipFailure(Self.savedAdapterOwnershipReason(error: error,
                    detail: observed["detail"] as? String, provider: provider, isFirstUserFailure: isFirstUserFailure))
            case "sign_in_required":
                if action == "inspect", !allowBlockedProvider, !session.isDiscovery, !session.isRecoveryProbe,
                   canObserveKimiInitialHydration(session), url == currentURL, url == Provider.kimi.startURL,
                   Set(observed.keys) == ["error", "freshKimiSignInAbort", "url", "userCount", "responseCount"],
                   Self.firstUserDiagnosticBool(observed["freshKimiSignInAbort"]) == true,
                   observed["url"] as? String == url.absoluteString,
                   ComputerToolArgumentContract.exactInt64(observed["userCount"]) == 0,
                   ComputerToolArgumentContract.exactInt64(observed["responseCount"]) == 0 {
                    // Only this app-created zero-message guest view may close.
                    // This negative observation never binds a document or chat.
                    session.untouchedKimiSignIn = .init(documentGeneration: generation, url: url)
                }
                throw recordedWebsiteBlocker(.signInRequired, session: session)
            case "website_verification_required":
                let failure = recordedWebsiteBlocker(.humanVerificationRequired(provider), session: session)
                if provider == .gemini {
                    browser.captureGeminiCAPTCHA(tabID: session.tabID, view: session.view, trigger: .transport)
                }
                throw failure
            case "website_usage_limit":
                if provider == .claude, action == "discoverModels", session.isDiscovery,
                   let raw = observed["quotaDiagnostic"] as? String {
                    logQuotaDiagnostic(raw, session: session, action: action, force: true)
                }
                if provider == .qwen, observed.keys.contains("qwenQuotaScope") {
                    guard let choice = session.modelChoice, session.modelSelectionVerified,
                          let modelID = Self.qwenModelQuotaModelID(observed["qwenQuotaScope"], expected: choice),
                          session.qwenModelQuotaScope == modelID || session.submitted && session.acknowledgedSendSequence == 1 && session.sequence == 1,
                          let evidence = observed["modelEvidence"] as? [String: Any], evidence["source"] as? String == "model_picker_label" else {
                        throw qwenModelUnverified(session, stage: .quotaScope, action: action)
                    }
                    _ = try validatedSelectionEvidence(observed, session: session, action: action, rejectionStage: .quotaScope)
                    session.qwenModelQuotaScope = modelID
                    recordQwenModelUsageGate(modelID)
                }
                if action == "inspect", session.sequence == 0, session.confirmedUsers == 0,
                   !session.submitted, !session.pendingSubmission, !session.temporaryRequested,
                   session.firstUserFingerprint == nil,
                   Self.validFreshQuotaAbort(observed, provider: provider, expectedURL: url, currentURL: currentURL) {
                    if session.state == "loading", session.documentGeneration == nil, !session.temporary {
                        // An untouched initial page can be pinned only for cleanup.
                        session.documentGeneration = generation
                        session.routeContext = currentContext
                    } else if allowFreshClaudeQuotaCleanup, session.temporary,
                              session.documentGeneration == generation, session.routeContext == currentContext,
                              session.preparedSubmission == nil, session.acknowledgedSendSequence == 0 {
                        // A quota banner may replace the normal inspect result
                        // after model selection. Only this cleanup call can use
                        // the fresh zero-message receipt from the same owned view.
                        _ = recordedWebsiteBlocker(.usageLimited(provider), session: session)
                        return observed
                    }
                }
                throw recordedWebsiteBlocker(.usageLimited(provider), session: session)
            case "website_response_blocked":
                guard let failure = Self.websiteResponseBlockFailure(provider: provider, detail: observed["detail"]) else {
                    throw Failure.composerUnavailable
                }
                throw failure
            case "submission_observation_pending":
                if provider == .chatgpt {
                    // The acknowledged Send's optimistic SPAN is not a durable
                    // message. Discard only this exact negative observation;
                    // never bind its body, publish output or replay an action.
                    guard ["inspect", "verifyModel", "verifyProductMode"].contains(action),
                          !Task.isCancelled, !session.isDiscovery, !session.isRecoveryProbe,
                          sessions[session.token] === session, session.terminalFailure == nil,
                          session.state == "running", session.submitted, session.usesSubmissionOwnership,
                          session.pendingSubmission, !session.currentSubmissionVerified,
                          session.acknowledgedSendSequence == session.sequence,
                          session.sequence == session.confirmedUsers + 1,
                          (session.sequence == 1 ? session.firstUserFingerprint == nil : session.firstUserFingerprint != nil),
                          let current = session.currentSubmission, let prepared = session.preparedSubmission,
                          current.sequence == session.sequence, prepared.sequence == current.sequence,
                          prepared.marker == current.marker, prepared.promptFingerprint == current.promptFingerprint,
                          prepared.outboundFingerprint == current.outboundFingerprint,
                          Self.isChatGPTOptimisticSubmissionPending(observed, sequence: current.sequence,
                              fingerprint: current.outboundFingerprint) else {
                        throw Failure.ownershipFailure(.javaScriptSubmission)
                    }
                } else {
                    // Preserve Gemini's existing pending-append contract.
                    guard provider == .gemini, action == "inspect", session.state == "running",
                          session.submitted, session.pendingSubmission, session.firstUserFingerprint != nil,
                          session.confirmedUsers + 1 == session.sequence else {
                        throw Failure.ownershipFailure(.javaScriptUserCount)
                    }
                }
                throw Failure.submissionObservationPending
            case "not_fresh": throw Failure.notFresh
            case "temporary_mode_unavailable", "temporary_mode_unverified": throw Failure.temporaryUnverified
            case "composer_unavailable":
                if provider == .grok, let diagnostic = Self.grokComposerFailureDiagnostic(action: action, detail: observed["detail"]) {
                    if !session.loggedGrokComposerFailure {
                        session.loggedGrokComposerFailure = true
                        Self.inspectionLog.notice("composerFailure provider=grok \(diagnostic, privacy: .public)")
                        if let shape = Self.grokInitialEditorFailureDiagnostic(observed["grokInitialEditorDiagnostic"],
                            action: action, detail: observed["detail"]) {
                            Self.inspectionLog.notice("grokInitialEditorFailure \(shape, privacy: .public)")
                        }
                    }
                    throw Failure.editorFailure(diagnostic)
                }
                if provider == .groq, let diagnostic = Self.groqComposerFailureDiagnostic(action: action, detail: observed["detail"]) {
                    if !session.loggedGroqComposerFailure {
                        session.loggedGroqComposerFailure = true
                        Self.inspectionLog.notice("composerFailure provider=groq \(diagnostic, privacy: .public)")
                    }
                    throw Failure.editorFailure(diagnostic)
                }
                throw Failure.editorFailure(error)
            case "send_unavailable":
                if provider == .groq {
                    throw sendReadinessFailure(session, diagnostic: Self.groqSendFailureDiagnostic(action: action,
                        stage: "current", detail: observed["detail"]))
                }
                if provider == .claude, action == "submit" {
                    logClaudeSendFailure(session, stage: .submitGuard,
                        reason: ClaudeSendFailureReason.adapterReason(observed["detail"]),
                        diagnostic: Self.claudeSendDiagnostic(observed["claudeSendDiagnostic"]))
                }
                throw Failure.editorFailure(error)
            case "composer_not_empty", "prompt_not_inserted", "caret_unavailable", "insert_command_rejected": throw Failure.editorFailure(error)
            default: throw Failure.composerUnavailable
            }
        }
        if observed["grokTranscriptRenderingPending"] != nil {
            // No URL, count, model, Private or body claim is adopted. Ordinary
            // proof remains mandatory once the actual rows are visible.
            guard allowGrokTranscriptRenderingPending, let context = grokRenderingWaitContext,
                  canObservePendingGrokTranscript(session, context: context),
                  Self.isGrokTranscriptRenderingPendingObservation(observed),
                  session.documentGeneration == generation, currentURL == url,
                  currentURL.absoluteString == GrokPrivateModeEvidence.root,
                  ContinuousClock.now < evaluationDeadline else { throw Failure.ownershipFailure(.javaScriptFirstUser) }
            return observed
        }
        if observed["claudeModelObservationPending"] != nil {
            // No ordinary field is adopted from this empty negative receipt.
            // The invocation's exact view/generation/route fences have passed;
            // require the original, already acknowledged first Send again.
            guard allowClaudeModelObservationPending, action == "inspect", enforceModel, !allowBlockedProvider,
                  canObservePendingClaudeModel(session), session.documentGeneration == generation,
                  currentURL == url, session.conversationIdentity == nil,
                  Self.isClaudeModelObservationPending(observed, url: currentURL.absoluteString,
                      firstUserFingerprint: session.firstUserFingerprint ?? "") else { throw Failure.modelUnverified }
            guard ContinuousClock.now < evaluationDeadline else { throw Failure.pageUnavailable }
            if !session.claudeModelObservationPending {
                Self.inspectionLog.notice("claudeModelObservation phase=pending sessionID=\(session.token, privacy: .public) generation=\(generation.uuidString, privacy: .public) sequence=\(session.sequence)")
            }
            session.claudeModelObservationPending = true
            cacheQwenResponseProgress(observed, session: session, action: action, cleanup: allowSavedCleanupInspection, replyUI: qwenReplyUI)
            return observed
        }
        if observed["deepSeekComposerHandoffPending"] != nil {
            // A held post-Send replacement is negative evidence only. Existing
            // view/generation/route fences and the absolute turn deadline apply;
            // no first-body, mode, response, or cleanup authority is adopted.
            guard allowDeepSeekComposerHandoff, action == "inspect", enforceModel,
                  canObservePendingDeepSeekComposerHandoff(session), session.documentGeneration == generation,
                  currentURL == url, savedDeleteOperation == nil,
                  Self.isDeepSeekComposerHandoffPendingObservation(observed, url: currentURL.absoluteString),
                  ContinuousClock.now < evaluationDeadline else { throw Failure.modelUnverified }
            session.deepSeekComposerHandoffPending = true
            cacheQwenResponseProgress(observed, session: session, action: action, cleanup: allowSavedCleanupInspection, replyUI: qwenReplyUI)
            return observed
        }
        if observed["savedResponseChoice"] != nil, observed["firstUserVerified"] == nil {
            guard allowSavedResponseChoice, action == "inspect", enforceModel,
                  canObservePendingQwenProvisionalRoute(session), session.documentGeneration == generation,
                  currentURL == url, savedDeleteOperation == nil,
                  let outbound = session.savedDeleteSubmission?.outboundFingerprint,
                  let choice = Self.savedResponseChoicePendingObservation(observed, url: currentURL.absoluteString, fingerprint: outbound),
                  session.savedResponseChoice == nil || session.savedResponseChoice == choice.identity,
                  !session.savedResponseChoiceAcknowledged,
                  (choice.state == "dispatched" ? choice.grant == session.savedResponseChoiceGrant
                    : session.savedResponseChoiceGrant == nil),
                  ContinuousClock.now < evaluationDeadline else {
                throw qwenModelUnverified(session, stage: .responseChoiceObservation, action: action)
            }
            _ = try validatedSelectionEvidence(observed, session: session, action: action, rejectionStage: .responseChoiceObservation)
            session.savedResponseChoice = choice.identity
            session.qwenPendingFirstBody = .responseChoice(currentURL)
            cacheQwenResponseProgress(observed, session: session, action: action, cleanup: allowSavedCleanupInspection, replyUI: qwenReplyUI)
            return observed
        }
        if observed["qwenProvisionalRoutePending"] != nil {
            guard allowQwenProvisionalRoute, action == "inspect", enforceModel,
                  canObservePendingQwenProvisionalRoute(session), session.documentGeneration == generation,
                  currentURL == url, savedDeleteOperation == nil,
                  session.qwenPendingFirstBody?.canonicalURL == nil,
                  Self.isQwenProvisionalRoutePendingObservation(observed, url: currentURL.absoluteString),
                  ContinuousClock.now < evaluationDeadline else {
                throw qwenModelUnverified(session, stage: .provisionalRoute, action: action)
            }
            session.qwenPendingFirstBody = .provisionalRoute
            cacheQwenResponseProgress(observed, session: session, action: action, cleanup: allowSavedCleanupInspection, replyUI: qwenReplyUI)
            return observed
        }
        if observed["qwenFirstBodyExpansionPending"] != nil {
            guard mayExpandQwenFirstBody, canObservePendingQwenProvisionalRoute(session),
                  session.documentGeneration == generation, currentURL == url, savedDeleteOperation == nil,
                  session.qwenPendingFirstBody != .responseIdentity(currentURL),
                  Self.isQwenFirstBodyExpansionPendingObservation(observed, url: currentURL.absoluteString),
                  ContinuousClock.now < evaluationDeadline else {
                throw qwenModelUnverified(session, stage: .firstBodyExpansion, action: action)
            }
            session.qwenPendingFirstBody = .displayExpansion(currentURL)
            cacheQwenResponseProgress(observed, session: session, action: action, cleanup: allowSavedCleanupInspection, replyUI: qwenReplyUI)
            return observed
        }
        if observed["qwenInitialResponseIdentityPending"] != nil {
            // This canonical observation is deliberately separate from generic
            // ownershipPending. It publishes no first body or response proof.
            guard allowQwenInitialResponseIdentity, action == "inspect", enforceModel,
                  canObservePendingQwenProvisionalRoute(session), session.documentGeneration == generation,
                  currentURL == url, savedDeleteOperation == nil,
                  Self.isQwenInitialResponseIdentityPendingObservation(observed, url: currentURL.absoluteString),
                  ContinuousClock.now < evaluationDeadline else {
                throw qwenModelUnverified(session, stage: .initialResponseIdentity, action: action)
            }
            session.qwenPendingFirstBody = .responseIdentity(currentURL)
            cacheQwenResponseProgress(observed, session: session, action: action, cleanup: allowSavedCleanupInspection, replyUI: qwenReplyUI)
            return observed
        }
        if session.provider.lifecycle == .savedConversationDelete, !observesLifecycle(observed, session: session) {
            throw Failure.savedDeleteUnverified
        }
        if provider.savedConversationPolicy != nil, observed["pending"] as? Bool == true, observed["url"] == nil {
            guard Self.isSavedInitialHydrationObservation(observed, provider: provider), action == "inspect",
                  canObserveSavedInitialHydration(session), !allowBlockedProvider, !allowSavedCleanupInspection, savedDeleteOperation == nil,
                  currentURL == url, currentURL == provider.startURL,
                  ContinuousClock.now < evaluationDeadline else { throw Failure.notFresh }
            cacheQwenResponseProgress(observed, session: session, action: action, cleanup: allowSavedCleanupInspection, replyUI: qwenReplyUI)
            return observed
        }
        if provider.savedConversationPolicy != nil, action == "submit" {
            guard enforceModel, !recheckModelAfterAwait, session.requiresSavedDelete, session.savedDeleteReady,
                  session.submitted, session.pendingSubmission, session.sequence == 1, session.acknowledgedSendSequence == 0,
                  session.firstUserFingerprint == nil, session.conversation == nil, url == provider.startURL,
                  let binding = session.savedDeleteSubmission, binding.generation == generation,
                  observed["url"] as? String == url.absoluteString,
                  ComputerToolArgumentContract.exactInt64(observed["userCount"]) == 0,
                  ComputerToolArgumentContract.exactInt64(observed["responseCount"]) == 0,
                  let submitted = observed["submitted"] as? NSNumber, CFGetTypeID(submitted) == CFBooleanGetTypeID(), submitted.boolValue,
                  SavedConversationSubmissionAcknowledgement.matches(observed["submissionAcknowledgement"], owner: session.token,
                    generation: generation, fingerprint: binding.outboundFingerprint),
                  ContinuousClock.now < evaluationDeadline else { throw Failure.ownershipFailure(.javaScriptSubmission) }
            session.selectionEvidence = try validatedSelectionEvidence(observed, session: session, action: action)
            cacheQwenResponseProgress(observed, session: session, action: action, cleanup: allowSavedCleanupInspection, replyUI: qwenReplyUI)
            return observed
        }
        if let operation = savedDeleteOperation {
            guard isCurrent(operation, session: session), generation == operation.generation,
                  observed["url"] as? String == currentURL.absoluteString,
                  observesLifecycle(observed, session: session),
                  operation.progress.accept(observed["deleteProof"], id: operation.id, generation: generation,
                    fingerprint: operation.fingerprint, conversation: operation.conversation),
                  currentURL == operation.url || operation.progress.phase == .observing && currentURL == provider.startURL,
                  ContinuousClock.now < evaluationDeadline else { throw Failure.ownershipFailure(.unboundCleanup) }
            cacheQwenResponseProgress(observed, session: session, action: action, cleanup: allowSavedCleanupInspection, replyUI: qwenReplyUI)
            return observed
        }
        if session.provider.lifecycle == .visibleTranscriptClear, !observesLifecycle(observed, session: session) {
            throw Failure.explicitClearUnverified
        }
        if provider == .grok, observed["grokInitialHydrationPending"] != nil {
            // Absence before the first bound read is not readiness. Preserve
            // the original preparation deadline and wake only on ordinary DOM
            // changes; this receipt carries no private/model/body authority.
            guard allowGrokInitialHydration, canObserveGrokInitialHydration(session),
                  Self.isGrokInitialHydrationObservation(observed), url == currentURL,
                  currentURL.absoluteString == GrokPrivateModeEvidence.root,
                  ContinuousClock.now < evaluationDeadline else { throw Failure.modelUnverified }
            return observed
        }
        if provider == .groq, observed["pending"] as? Bool == true, observed["url"] == nil {
            guard Self.isGroqHydrationObservation(observed), action == "inspect", session.state == "loading",
                  session.documentGeneration == nil, !session.modelSelectionRequested, !session.explicitClearReady,
                  !session.submitted, !session.pendingSubmission, session.sequence == 0 else { throw Failure.notFresh }
            cacheQwenResponseProgress(observed, session: session, action: action, cleanup: allowSavedCleanupInspection, replyUI: qwenReplyUI)
            return observed
        }
        if let operation = explicitClearOperation {
            // Only this exact native-owned cleanup operation may consume its
            // previously proven first body. Ordinary reads still require it.
            guard isCurrent(operation, session: session), generation == operation.generation,
                  currentURL == operation.url, observed["url"] as? String == operation.url.absoluteString,
                  observesLifecycle(observed, session: session),
                  Self.validExplicitClearProof(observed["clearProof"], operation: operation),
                  ContinuousClock.now < evaluationDeadline else { throw Failure.ownershipFailure(.unboundCleanup) }
            _ = try validatedSelectionEvidence(observed, session: session, action: action)
            cacheQwenResponseProgress(observed, session: session, action: action, cleanup: allowSavedCleanupInspection, replyUI: qwenReplyUI)
            return observed
        }
        if pendingSubmissionProductRecheck {
            guard canRecheckUnacknowledgedChatGPTProduct(session),
                  Self.isChatGPTPendingProductReceipt(observed) else { throw Failure.ownershipFailure(.javaScriptSubmission) }
        }
        if provider.savedConversationPolicy != nil, observed["ownershipPending"] as? Bool == true {
            guard action == "inspect", session.submitted, session.sequence == 1, session.pendingSubmission,
                  session.acknowledgedSendSequence == 1, session.conversation == nil, session.firstUserFingerprint == nil,
                  let binding = session.savedDeleteSubmission, binding.generation == generation,
                  provider.savedConversationRoute(currentURL)?.conversation == nil,
                  (0...1).contains(count(observed, "userCount")), observed["text"] as? String == "",
                  observed["answerComplete"] as? Bool == false else { throw Failure.ownershipFailure(.javaScriptFirstUser) }
            session.selectionEvidence = try validatedSelectionEvidence(observed, session: session, action: action,
                                                                         rejectionStage: .selectionEvidence)
            cacheQwenResponseProgress(observed, session: session, action: action, cleanup: allowSavedCleanupInspection, replyUI: qwenReplyUI)
            return ["temporary": false, "sessionLifecycle": "saved_conversation_delete", "userCount": 0,
                "responseCount": session.baseline, "text": "", "busy": true, "answerComplete": false, "ownershipPending": true]
        }
        // Once the first message is bound, the final model read also proves
        // Chat mode and the same owned lineage. Initial binding, pending appends
        // and replacement recovery retain their independent product recheck.
        let combinedContextRecheck = provider == .chatgpt && action == "inspect"
            && session.state == "running" && session.firstUserFingerprint != nil && !session.pendingSubmission
            && refreshReadOnlyObservation && routeContinuation.isEmpty
            && enforceModel && session.modelSelectionVerified && recheckModelAfterAwait && !deferModelVerification
        // Fresh first-request editor actions need the model read below. Its
        // final product read also rechecks Chat/temporary after that callback;
        // do this shared chain before publishing the original observation.
        let editorContextRecheck = ["insert", "sendReady"].contains(action)
            && canShareFirstChatGPTEditorContextRecheck(session)
            && enforceModel && recheckModelAfterAwait && recheckProductAfterAwait
            && refreshReadOnlyObservation && routeContinuation.isEmpty && !allowBlockedProvider && !deferModelVerification
        // A continuation's fixed submit action has already checked product,
        // editor and owned lineage before one Send. Its empty receipt grants no body,
        // answer or fresh model proof. Leave that work to the ordinary poll;
        // a second body read here can consume the remaining click deadline.
        let dispatchOnlyAcknowledgement = provider == .chatgpt && action == "submit"
            && enforceModel && deferModelVerification && session.usesSubmissionOwnership
            && session.state == "running" && session.submitted && session.pendingSubmission
            && session.modelVerificationPending && session.modelSelectionVerified && session.modelChoice != nil
            && session.temporary && session.temporaryRequested
            && session.documentGeneration == generation && currentURL == url
            && session.confirmedUsers > 0 && session.sequence == session.confirmedUsers + 1 && !session.currentSubmissionVerified
            && session.firstUserFingerprint.map { observed["firstUserFingerprint"] as? String == $0 } == true
            && session.currentSubmission.map { current in
                session.preparedSubmission.map { prepared in
                    current.sequence == session.sequence && prepared.sequence == current.sequence
                        && prepared.marker == current.marker && prepared.promptFingerprint == current.promptFingerprint
                        && prepared.outboundFingerprint == current.outboundFingerprint
                } ?? false
            } == true
            && Self.isChatGPTDispatchOnlySubmissionAcknowledgement(observed)
        if profilePreparation {
            preparationSpans["callbackValidationMs"] = Self.preparationMilliseconds(.now - callbackValidationStarted)
        }
        do {
            let started = ContinuousClock.now
            defer { if profilePreparation { preparationSpans["postProductMs"] = Self.preparationMilliseconds(.now - started) } }
            try await verifyProductModeAfterAwait(observed, session: session, action: action,
                                                 recheck: recheckProductAfterAwait && !combinedContextRecheck && !dispatchOnlyAcknowledgement && !editorContextRecheck,
                                                 refreshChangedRoute: routeRefreshAvailable,
                                                 refreshReadOnlyObservation: refreshReadOnlyObservation,
                                                 maximumWait: evaluationDeadline - .now,
                                                 allowBlockedProvider: allowBlockedProvider,
                                                 allowPendingModelTemporary: allowPendingModelTemporary,
                                                 allowPendingChatGPTModelVerification: allowPendingChatGPTModelVerification,
                                                 preparedReadinessRequest: action == "verifyModel" ? preparedReadinessRequest : nil,
                                                 preparedReadinessSink: action == "verifyModel" ? preparedReadinessSink : nil)
        }
        if editorContextRecheck {
            // Both original proofs are parsed before this existing model ->
            // final-product chain. Keep its inclusive model span here; only
            // this first-request branch skips the later duplicate helper.
            do {
                let started = ContinuousClock.now
                defer { if profilePreparation { preparationSpans["postModelMs"] = Self.preparationMilliseconds(.now - started) } }
                try await verifyModelEvidenceAfterAwait(observed, session: session, action: action,
                                                       enforceModel: enforceModel, recheck: recheckModelAfterAwait,
                                                       refreshChangedRoute: routeRefreshAvailable,
                                                       refreshReadOnlyObservation: refreshReadOnlyObservation,
                                                       combinedContextRecheck: combinedContextRecheck,
                                                       allowPendingChatGPTModelVerification: allowPendingChatGPTModelVerification,
                                                       preparedReadinessRequest: action == "insert" ? preparedReadinessRequest : nil,
                                                       preparedReadinessSink: action == "insert" ? preparedReadinessSink : nil,
                                                       maximumWait: evaluationDeadline - .now, grokRecheckDeadline: evaluationDeadline)
            }
        }
        // Validate preference acknowledgement before ordinary first-user or
        // conversation adoption. A malformed/lost acknowledgement cannot create
        // the existing saved-session deletion authority as a side effect.
        if provider == .qwen, action == "inspect", savedDeleteOperation == nil, !allowSavedCleanupInspection,
           let held = session.savedResponseChoice {
            guard let grant = session.savedResponseChoiceGrant,
                  held.fingerprint == session.savedDeleteSubmission?.outboundFingerprint,
                  Self.validSavedResponseChoiceAcknowledgement(observed, identity: held, grant: grant,
                    codeSampleGrant: qwenCodePayloadSample) else {
                throw qwenModelUnverified(session, stage: .responseChoiceAcknowledgement, action: action)
            }
            _ = try validatedSelectionEvidence(observed, session: session, action: action, rejectionStage: .responseChoiceAcknowledgement)
        }
        try validateGrokPrivateEvidence(observed, session: session, generation: generation, action: action)
        let betweenChecksStarted = ContinuousClock.now
        // Submit returns only its acknowledgment; observations carry ownership state.
        if let observedURL = observed["url"] as? String {
            guard provider.accepts(observedURL), provider.routeContext(observedURL) == currentContext else { throw Failure.documentChanged }
            if session.documentGeneration == nil { session.documentGeneration = generation }
            if session.routeContext == nil { session.routeContext = currentContext }
            session.observedResponseCount = count(observed, "responseCount")
            if count(observed, "userCount") > 0 {
                guard observed["firstUserVerified"] as? Bool == true,
                      observed["firstUserMarkerVerified"] as? Bool == true,
                      let fingerprint = observed["firstUserFingerprint"] as? String,
                      fingerprint.count == 64, fingerprint.allSatisfy({ $0.isHexDigit && !$0.isUppercase }) else {
                    recordFirstUserFailure(observed["firstUserVerified"] as? Bool != true || observed["firstUserMarkerVerified"] as? Bool != true
                        ? .proofFlagsMissing : .fingerprintInvalid, observed: observed)
                    throw Failure.ownershipFailure(.javaScriptFirstUser)
                }
                if provider == .grok {
                    guard session.sequence == 1, count(observed, "userCount") == 1,
                          fingerprint == session.grokPrivateSubmission?.outboundFingerprint else {
                        throw Failure.ownershipFailure(.javaScriptFirstUser)
                    }
                }
                if let pinned = session.firstUserFingerprint {
                    guard fingerprint == pinned else {
                        recordFirstUserFailure(.fingerprintMismatch, observed: observed)
                        throw Failure.ownershipFailure(.javaScriptFirstUser)
                    }
                } else {
                    guard action == "inspect", session.sequence == 1, session.pendingSubmission,
                          count(observed, "userCount") == 1,
                          session.lifecycleVerified, observesLifecycle(observed, session: session) else {
                        recordFirstUserFailure(.bindingNotAuthorized, observed: observed)
                        throw Failure.ownershipFailure(.javaScriptFirstUser)
                    }
                    session.firstUserFingerprint = fingerprint
                    if !session.loggedFirstUserStructure,
                       let raw = (observed["firstUserDebugStructure"] ?? observed["debugStructure"]) as? String,
                       let records = Self.firstUserStructureDiagnosticRecords(raw, provider: provider, expectedReason: "first_bound") {
                        session.loggedFirstUserStructure = true
                        logFirstUserStructure(records, sequence: session.sequence)
                    }
                }
                if session.requiresSavedDelete {
                    guard let submitted = session.savedDeleteSubmission, submitted.generation == generation,
                          submitted.outboundFingerprint == fingerprint, session.acknowledgedSendSequence == 1,
                          session.sequence == 1, count(observed, "userCount") == 1,
                          provider.conversationURL(currentURL.absoluteString) != nil else { throw Failure.ownershipFailure(.javaScriptFirstUser) }
                }
                if session.requiresExplicitClear {
                    guard let submitted = session.explicitClearSubmission,
                          submitted.generation == generation, submitted.url == currentURL,
                          submitted.outboundFingerprint == fingerprint,
                          session.sequence == 1, count(observed, "userCount") == 1 else {
                        throw Failure.ownershipFailure(.javaScriptFirstUser)
                    }
                }
            }
            if session.usesSubmissionOwnership, let currentSubmission = session.currentSubmission,
               count(observed, "userCount") > 0 {
                let users = count(observed, "userCount")
                let binding: Session.SubmissionBinding?
                if users == currentSubmission.sequence { binding = currentSubmission }
                else if session.pendingSubmission, users == session.confirmedUsers { binding = session.previousSubmission }
                else { binding = nil }
                guard let binding else {
                    logSubmissionFailure(session, action: action, stage: .bindingMissing, observed: observed)
                    throw Failure.ownershipFailure(.javaScriptSubmission)
                }
                guard let raw = observed["submissionProof"] else {
                    if action == "inspect", session.pendingSubmission, users == currentSubmission.sequence {
                        throw Failure.submissionObservationPending
                    }
                    logSubmissionFailure(session, action: action, stage: .proofMissing, observed: observed)
                    throw Failure.ownershipFailure(.javaScriptSubmission)
                }
                guard observed["submissionOwnershipCapability"] as? String == Self.turnContinuationCapability,
                      Self.validSubmissionProof(raw, sequence: binding.sequence, fingerprint: binding.outboundFingerprint) else {
                    logSubmissionFailure(session, action: action, stage: .proofInvalid, observed: observed)
                    throw Failure.ownershipFailure(.javaScriptSubmission)
                }
                if binding.sequence == currentSubmission.sequence { session.currentSubmissionVerified = true }
            }
            if action == "inspect", session.pendingSubmission, count(observed, "userCount") == 0 {
                if profilePreparation {
                    preparationSpans["betweenChecksMs"] = Self.preparationMilliseconds(.now - betweenChecksStarted)
                }
                do {
                    let started = ContinuousClock.now
                    defer { if profilePreparation { preparationSpans["postModelMs"] = Self.preparationMilliseconds(.now - started) } }
                    try await verifyModelEvidenceAfterAwait(observed, session: session, action: action,
                                                           enforceModel: enforceModel, recheck: recheckModelAfterAwait,
                                                           refreshChangedRoute: routeRefreshAvailable,
                                                           refreshReadOnlyObservation: refreshReadOnlyObservation,
                                                           combinedContextRecheck: combinedContextRecheck,
                                                           allowPendingChatGPTModelVerification: allowPendingChatGPTModelVerification,
                                                           maximumWait: evaluationDeadline - .now, grokRecheckDeadline: evaluationDeadline)
                }
                if allowUnsubmittedDraftCleanup, canInspectUnsubmittedChatGPTDraft(session),
                   !promotion, observedURL == currentURL.absoluteString,
                   ComputerToolArgumentContract.exactInt64(observed["userCount"]) == 0,
                   ComputerToolArgumentContract.exactInt64(observed["responseCount"]) == 0,
                   observed["temporary"] as? Bool == true, observed["busy"] as? Bool == false,
                   observed["text"] as? String == "", observed["answerComplete"] as? Bool == false,
                   let binding = session.currentSubmission, let unsubmittedDraftProof,
                   Self.validSubmissionProof(unsubmittedDraftProof, sequence: binding.sequence,
                                             fingerprint: binding.outboundFingerprint) {
                    // The private page proved an intact, never-claimed draft.
                    // Do not adopt submission ownership or reset Send intent.
                    return ["temporary": true, "userCount": 0, "responseCount": 0, "text": "",
                            "busy": false, "answerComplete": false, "unsubmittedDraftVerified": true]
                }
                if provider.savedConversationPolicy == nil, !promotion, session.conversation == nil, let conversation = provider.conversationURL(observedURL) {
                    // Preserve the initial route pin while waiting for render;
                    // a later promotion still requires the first-message proof.
                    session.conversation = conversation
                    if provider == .chatgpt, session.view.url == currentURL,
                       browser.documentGeneration(for: session.tabID) == generation { session.temporaryCookieRoutes.observe(currentURL) }
                }
                // Neither answers nor cleanup can be admitted before the
                // submitted first message has established owned lineage.
                var pending: [String: Any] = ["temporary": observed["temporary"] as? Bool ?? false,
                        "userCount": 0, "responseCount": session.baseline, "text": "", "busy": true,
                        "answerComplete": false, "ownershipPending": true,
                        "debugStructure": observed["debugStructure"] as? String ?? ""]
                if session.requiresExplicitClear { pending["sessionLifecycle"] = "explicit_clear" }
                if session.requiresSavedDelete { pending["sessionLifecycle"] = "saved_conversation_delete" }
                if observed["modelVerificationPending"] as? Bool == true { pending["modelVerificationPending"] = true }
                else if let evidence = session.selectionEvidence { pending[evidence.snapshotField] = evidence.dictionary }
                if let evidence = session.productModeEvidence { pending["productModeEvidence"] = evidence.dictionary }
                cacheQwenResponseProgress(observed, session: session, action: action, cleanup: allowSavedCleanupInspection, replyUI: qwenReplyUI)
                return pending
            }
            if promotion {
                guard session.temporary, observed["temporary"] as? Bool == true else {
                    throw Failure.ownershipFailure(.promotionTemporary)
                }
                guard observed["firstUserVerified"] as? Bool == true else {
                    throw Failure.ownershipFailure(.promotionFirstUser)
                }
                session.conversation = provider.conversationURL(observedURL)
                // Selection IDs are auxiliary rendering metadata. The private
                // world, pinned first-message lineage, generation and one-time route
                // promotion carry authority even while these IDs are absent.
                if let identity = observed["conversationIdentity"] as? String,
                   !identity.isEmpty, identity.utf8.count <= 256 {
                    session.conversationIdentity = identity
                } else {
                    session.conversationIdentity = nil
                }
                session.promoted = true
            } else if session.conversation == nil, let conversation = provider.conversationURL(observedURL) {
                guard session.submitted else { throw Failure.notFresh }
                if provider.savedConversationPolicy != nil {
                    guard session.firstUserFingerprint != nil, count(observed, "userCount") == 1 else { throw Failure.ownershipFailure(.javaScriptFirstUser) }
                }
                session.conversation = conversation
            }
            if count(observed, "userCount") > 0, session.conversationIdentity == nil,
               let identity = observed["conversationIdentity"] as? String,
               !identity.isEmpty, identity.utf8.count <= 256 { session.conversationIdentity = identity }
            if session.pendingSubmission, count(observed, "userCount") == session.sequence {
                session.confirmedUsers = session.sequence
                session.pendingSubmission = false
            }
        }
        if profilePreparation {
            preparationSpans["betweenChecksMs"] = Self.preparationMilliseconds(.now - betweenChecksStarted)
        }
        if !editorContextRecheck {
            do {
                let started = ContinuousClock.now
                defer { if profilePreparation { preparationSpans["postModelMs"] = Self.preparationMilliseconds(.now - started) } }
                try await verifyModelEvidenceAfterAwait(observed, session: session, action: action,
                                                       enforceModel: enforceModel, recheck: recheckModelAfterAwait,
                                                       refreshChangedRoute: routeRefreshAvailable,
                                                       refreshReadOnlyObservation: refreshReadOnlyObservation,
                                                       combinedContextRecheck: combinedContextRecheck,
                                                       allowPendingChatGPTModelVerification: allowPendingChatGPTModelVerification,
                                                       maximumWait: evaluationDeadline - .now, grokRecheckDeadline: evaluationDeadline)
            }
        }
        let finalValidationStarted = ContinuousClock.now
        defer { if profilePreparation { preparationSpans["finalValidationMs"] = Self.preparationMilliseconds(.now - finalValidationStarted) } }
        if session.usesSubmissionOwnership, ["insert", "sendReady", "submit"].contains(action) {
            guard observed["submissionOwnershipCapability"] as? String == Self.turnContinuationCapability else {
                logSubmissionFailure(session, action: action, stage: .capabilityMissing, observed: observed)
                throw Failure.ownershipFailure(.javaScriptSubmission)
            }
        }
        guard ContinuousClock.now < evaluationDeadline else { throw Failure.pageUnavailable }
        if provider == .chatgpt, action == "submit" {
            logResourceTimingDiagnostic(observed["resourceTimingDiagnostic"], session: session, phase: "send")
        }
        if provider == .chatgpt, session.submitted, session.temporary,
           browser.webView(for: session.tabID) === session.view, session.view.url == currentURL,
           browser.documentGeneration(for: session.tabID) == generation {
            session.temporaryCookieRoutes.observe(currentURL)
            if let generation = session.documentGeneration, let fingerprint = session.firstUserFingerprint,
               session.confirmedUsers > 0, session.currentSubmissionVerified,
               observed["temporary"] as? Bool == true, observed["ownershipPending"] as? Bool != true {
                browser.recordOwnedTemporaryChatGPTRoutes(session.temporaryCookieRoutes.candidates,
                    tabID: session.tabID, view: session.view, ownerToken: session.token,
                    generation: generation, firstUserFingerprint: fingerprint)
            }
        }
        if let preparedOpening, !isCurrent(preparedOpening, session: session) {
            if browser.webView(for: session.tabID) === session.view,
               browser.documentGeneration(for: session.tabID) != preparedOpening.generation {
                throw Failure.ownershipFailure(.documentGenerationBefore)
            }
            throw Failure.modelUnverified
        }
        if requestsPreparedReadiness, let request = preparedReadinessRequest,
           isCurrent(request, session: session), let receipt = readinessReceipt(preparedReadiness, request: request) {
            preparedReadinessSink?(receipt)
        }
        if session.claudeModelObservationPending, provider == .claude, action == "inspect", enforceModel,
           !allowBlockedProvider {
            // Only an ordinary, fully validated read restores positive proof.
            // A model-only callback or a cleanup read cannot clear this state.
            _ = try validatedSelectionEvidence(observed, session: session, action: action)
            session.claudeModelObservationPending = false
            Self.inspectionLog.notice("claudeModelObservation phase=restored sessionID=\(session.token, privacy: .public) generation=\(generation.uuidString, privacy: .public) sequence=\(session.sequence)")
        }
        if provider == .qwen, action == "inspect", savedDeleteOperation == nil, !allowSavedCleanupInspection,
           session.savedResponseChoice != nil {
            if !session.savedResponseChoiceAcknowledged {
                Self.inspectionLog.notice("savedResponseChoice version=1 provider=qwen phase=acknowledged policy=first_observed_card_v1 sequence=1")
            }
            session.savedResponseChoiceAcknowledged = true
        }
        if (session.deepSeekComposerHandoffPending && provider == .deepseek
            || session.qwenPendingFirstBody != nil && provider == .qwen), action == "inspect", enforceModel,
           !allowBlockedProvider, !allowSavedCleanupInspection {
            guard session.firstUserFingerprint == session.savedDeleteSubmission?.outboundFingerprint,
                  session.confirmedUsers == 1, !session.pendingSubmission,
                  observed["firstUserVerified"] as? Bool == true,
                  observed["firstUserMarkerVerified"] as? Bool == true else {
                throw qwenModelUnverified(session, stage: .pendingBodyBinding, action: action)
            }
            _ = try validatedSelectionEvidence(observed, session: session, action: action, rejectionStage: .pendingBodyBinding)
            session.deepSeekComposerHandoffPending = false
            session.qwenPendingFirstBody = nil
        }
        if action == "inspect", onlyInitialChatReads(session) {
            session.priorEmptyRootGeneration = observed["untouchedInitialRoot"] as? Bool == true ? generation : nil
        }
        if let groqAttempt, groqAttemptIsCurrent() {
            session.groqFailureProgress.attemptReached(.validated, for: groqAttempt)
        }
        if let groqProgress, groqFailureProgressLease(session) === groqProgress,
           let progress = GroqOwnedStatusLease.ProgressInspection.parse(groqProgressRaw, observed: observed),
           observed["firstUserVerified"] as? Bool == true, observed["firstUserMarkerVerified"] as? Bool == true,
           observed["firstUserFingerprint"] as? String == session.firstUserFingerprint {
            session.groqFailureProgress.admit(progress)
            if let groqAttempt { session.groqFailureProgress.attemptAdmitted(groqAttempt) }
        }
        if requestsGroqRejectedAttributeName, let groqRejectedAttributeNameSink,
           observed["groqRenderedMessageShape"] as? String == "attribute_name",
           Self.firstUserDiagnosticBool(observed["answerComplete"]) == true,
           Self.firstUserDiagnosticBool(observed["busy"]) == false,
           Self.firstUserDiagnosticBool(observed["firstUserVerified"]) == true,
           Self.firstUserDiagnosticBool(observed["firstUserMarkerVerified"]) == true,
           let first = session.firstUserFingerprint, observed["firstUserFingerprint"] as? String == first,
           let name = Self.sanitizedGroqRejectedAttributeName(groqRejectedAttributeName) {
            groqRejectedAttributeNameSink(name)
        }
        cacheQwenResponseProgress(observed, session: session, action: action, cleanup: allowSavedCleanupInspection, replyUI: qwenReplyUI)
        return observed
        } catch {
            if let groqAttempt, groqAttemptIsCurrent() {
                session.groqFailureProgress.attemptFailed(groqAttempt, error: Self.groqFailureProgressAttemptError(error))
            }
            throw error
        }
    }

    private func canObservePendingDeepSeekComposerHandoff(_ session: Session) -> Bool {
        session.provider == .deepseek && canObservePendingSavedFirstBody(session)
    }

    private func canObservePendingQwenProvisionalRoute(_ session: Session) -> Bool {
        session.provider == .qwen && canObservePendingSavedFirstBody(session)
    }

    private func canObservePendingSavedFirstBody(_ session: Session) -> Bool {
        let selectionMatches = session.provider == .deepseek
            ? session.modeChoice != nil && session.modelChoice == nil
            : session.provider == .qwen && session.modeChoice == nil && session.modelChoice != nil
        guard !Task.isCancelled, selectionMatches, !session.isDiscovery, !session.isRecoveryProbe,
              session.state == "running", session.terminalFailure == nil, session.submitted,
              session.requiresSavedDelete, session.savedDeleteReady, session.lifecycleVerified,
              session.sequence == 1, session.acknowledgedSendSequence == 1,
              session.confirmedUsers == 0, session.pendingSubmission, session.baseline == 0,
              session.firstUserFingerprint == nil, session.conversation == nil, session.conversationIdentity == nil,
              session.observedResponseCount == 0, session.response.isEmpty, !session.profiledFirstPositive,
              !session.completionCandidate, session.responseCodeStructure == nil, session.savedDeleteOperation == nil,
              session.modelSelectionVerified,
              session.selectionEvidence != nil, let binding = session.savedDeleteSubmission,
              session.documentGeneration == binding.generation,
              sessions[session.token] === session, browser.webView(for: session.tabID) === session.view,
              browser.documentGeneration(for: session.tabID) == binding.generation else { return false }
        return true
    }

    static func isQwenProvisionalRoutePendingObservation(_ value: [String: Any], url: String) -> Bool {
        Set(value.keys) == ["qwenProvisionalRoutePending", "url", "sessionLifecycle", "temporary"]
            && firstUserDiagnosticBool(value["qwenProvisionalRoutePending"]) == true
            && firstUserDiagnosticBool(value["temporary"]) == false
            && value["sessionLifecycle"] as? String == "saved_conversation_delete"
            && value["url"] as? String == url
            && url == "https://chat.qwen.ai/c/new-chat"
    }

    static func savedResponseChoicePendingObservation(_ value: [String: Any], url: String, fingerprint: String) -> SavedResponseChoiceObservation? {
        guard Set(value.keys) == ["savedResponseChoice", "modelEvidence", "url", "sessionLifecycle", "temporary"],
              firstUserDiagnosticBool(value["temporary"]) == false,
              value["sessionLifecycle"] as? String == "saved_conversation_delete",
              value["url"] as? String == url, Provider.qwen.conversationURL(url) == url,
              let choice = savedResponseChoiceObservation(value["savedResponseChoice"]),
              ["waiting", "ready", "dispatched"].contains(choice.state), choice.identity.fingerprint == fingerprint else { return nil }
        return choice
    }

    static func isQwenInitialResponseIdentityPendingObservation(_ value: [String: Any], url: String) -> Bool {
        isCanonicalQwenPendingObservation(value, flag: "qwenInitialResponseIdentityPending", url: url)
    }

    static func isQwenFirstBodyExpansionPendingObservation(_ value: [String: Any], url: String) -> Bool {
        isCanonicalQwenPendingObservation(value, flag: "qwenFirstBodyExpansionPending", url: url)
    }

    private static func isCanonicalQwenPendingObservation(_ value: [String: Any], flag: String, url: String) -> Bool {
        Set(value.keys) == [flag, "url", "sessionLifecycle", "temporary"]
            && firstUserDiagnosticBool(value[flag]) == true
            && firstUserDiagnosticBool(value["temporary"]) == false
            && value["sessionLifecycle"] as? String == "saved_conversation_delete"
            && value["url"] as? String == url
            && Provider.qwen.conversationURL(url) == url
    }

    static func isDeepSeekComposerHandoffPendingObservation(_ value: [String: Any], url: String) -> Bool {
        Set(value.keys) == ["deepSeekComposerHandoffPending", "url", "sessionLifecycle", "temporary"]
            && firstUserDiagnosticBool(value["deepSeekComposerHandoffPending"]) == true
            && firstUserDiagnosticBool(value["temporary"]) == false
            && value["sessionLifecycle"] as? String == "saved_conversation_delete"
            && value["url"] as? String == url
            && Provider.deepseek.conversationURL(url) != nil
    }

    private func canObservePendingClaudeModel(_ session: Session) -> Bool {
        guard !Task.isCancelled, session.provider == .claude, !session.isDiscovery, !session.isRecoveryProbe,
              session.state == "running", session.terminalFailure == nil, session.submitted,
              session.sequence == 1, session.acknowledgedSendSequence == 1,
              session.confirmedUsers == 1, !session.pendingSubmission, session.baseline == 0,
              session.conversationIdentity == nil,
              session.observedResponseCount == 0, session.response.isEmpty, !session.profiledFirstPositive,
              !session.completionCandidate, session.responseCodeStructure == nil,
              session.freshSubmissionCompletion == nil, session.temporary, session.lifecycleVerified,
              session.modelChoice != nil, session.modelSelectionVerified, session.selectionEvidence != nil,
              let binding = session.freshSubmissionBinding,
              session.firstUserFingerprint == binding.outboundFingerprint,
              session.documentGeneration == binding.generation,
              sessions[session.token] === session, browser.webView(for: session.tabID) === session.view,
              browser.documentGeneration(for: session.tabID) == binding.generation else { return false }
        return true
    }

    /// Exact shipped negative receipt, with no response, model or completion
    /// fields. This shape alone grants nothing; page() applies the native pins.
    static func isClaudeModelObservationPending(_ observed: [String: Any], url: String,
                                               firstUserFingerprint: String) -> Bool {
        let keys: Set<String> = ["claudeModelObservationPending", "url", "temporary", "conversationIdentity",
            "userCount", "firstUserIdentity", "firstUserFingerprint", "firstUserVerified", "firstUserMarkerVerified",
            "responseCount", "text", "answerComplete", "busy", "interrupted"]
        guard Set(observed.keys) == keys,
              firstUserDiagnosticBool(observed["claudeModelObservationPending"]) == true,
              observed["url"] as? String == url, firstUserDiagnosticBool(observed["temporary"]) == true,
              observed["conversationIdentity"] is NSNull,
              ComputerToolArgumentContract.exactInt64(observed["userCount"]) == 1,
              let identity = observed["firstUserIdentity"] as? String, !identity.isEmpty, identity.utf16.count <= 256,
              firstUserFingerprint.count == 64,
              firstUserFingerprint.allSatisfy({ $0.isHexDigit && !$0.isUppercase }),
              observed["firstUserFingerprint"] as? String == firstUserFingerprint,
              firstUserDiagnosticBool(observed["firstUserVerified"]) == true,
              firstUserDiagnosticBool(observed["firstUserMarkerVerified"]) == true,
              ComputerToolArgumentContract.exactInt64(observed["responseCount"]) == 0,
              observed["text"] as? String == "", firstUserDiagnosticBool(observed["answerComplete"]) == false,
              firstUserDiagnosticBool(observed["busy"]) != nil,
              firstUserDiagnosticBool(observed["interrupted"]) == false else { return false }
        return true
    }

    /// Recognize only the shipped adapter's empty dispatch receipt. This does
    /// not validate product evidence or authorize a response; page() still
    /// parses product proof and applies every native post-await fence. Unknown
    /// future fields fall back to the complete recheck until reviewed here.
    static func isChatGPTDispatchOnlySubmissionAcknowledgement(_ observed: [String: Any]) -> Bool {
        let required: Set<String> = ["submitted", "submissionPending", "modelVerificationPending", "temporary",
            "chatModeReady", "chatModeActionAvailable", "productModeEvidence", "submissionOwnershipCapability",
            "text", "answerComplete", "firstUserVerified", "firstUserFingerprint", "firstUserMarkerVerified"]
        let optional: Set<String> = ["resourceTimingDiagnostic"]
        guard required.isSubset(of: Set(observed.keys)), Set(observed.keys).isSubset(of: required.union(optional)),
              observed["submissionOwnershipCapability"] as? String == turnContinuationCapability,
              observed["text"] as? String == "", observed["productModeEvidence"] is [String: Any] else { return false }
        func boolean(_ key: String, _ expected: Bool) -> Bool {
            guard let number = observed[key] as? NSNumber, CFGetTypeID(number) == CFBooleanGetTypeID() else { return false }
            return number.boolValue == expected
        }
        guard ["submitted", "submissionPending", "modelVerificationPending", "temporary", "chatModeReady",
               "firstUserVerified", "firstUserMarkerVerified"]
                .allSatisfy({ boolean($0, true) }),
              boolean("answerComplete", false), boolean("chatModeActionAvailable", false),
              let fingerprint = observed["firstUserFingerprint"] as? String, fingerprint.utf8.count == 64,
              fingerprint.allSatisfy({ $0.isHexDigit && !$0.isUppercase }) else { return false }
        return true
    }

    private func verifyProductModeAfterAwait(_ observed: [String: Any], session: Session, action: String,
                                            recheck: Bool, refreshChangedRoute: Bool,
                                            refreshReadOnlyObservation: Bool, maximumWait: Duration,
                                            allowBlockedProvider: Bool, allowPendingModelTemporary: Bool,
                                            allowPendingChatGPTModelVerification: Bool,
                                            preparedReadinessRequest: PreparedEditorReadinessRequest? = nil,
                                            preparedReadinessSink: ((PreparedEditorReadinessReceipt) -> Void)? = nil) async throws {
        guard session.provider == .chatgpt else { return }
        // Before hydration or the explicitly claimed Chat click, an untouched
        // root can report pending readiness. That never authorizes temporary
        // mode, model discovery, insertion or Send.
        let initialPending = session.state == "loading" && !session.temporaryRequested && !session.submitted
            && session.productModeEvidence == nil && ["inspect", "ensureChatMode"].contains(action)
        if observed["productModeEvidence"] == nil, initialPending {
            guard observed["chatModeReady"] as? Bool != true else { throw Failure.productModeUnverified }
            return
        }
        // The owned picker can hide the already verified temporary control.
        // Permit only its claimed pending phase to finish closing; readiness
        // and every editor/Send/response admission still require physical mode.
        let pendingPicker = session.temporary && session.modelSelectionRequested
            && session.productModeEvidence?.temporaryTransition == .acknowledged
            && (allowPendingModelTemporary
                || ["selectModel", "discoverModels"].contains(action) && observed["pending"] as? Bool == true
                || session.state == "loading" && !session.modelSelectionVerified && ["inspect", "verifyProductMode"].contains(action))
        let evidence: WebsiteProductModeEvidence
        do { evidence = try WebsiteProductModeEvidence.parse(observed["productModeEvidence"],
                    requireTemporary: session.temporary || observed["temporary"] as? Bool == true) }
        catch { throw Failure.productModeUnverified }
        if evidence.temporaryTransition == .acknowledged {
            guard session.temporaryRequested, observed["temporary"] as? Bool == true || pendingPicker else { throw Failure.productModeUnverified }
        }
        if session.productModeEvidence?.temporaryTransition == .acknowledged,
           evidence.temporaryTransition != .acknowledged { throw Failure.productModeUnverified }
        session.productModeEvidence = evidence
        // Native awaits can cross a Work-mode change without a navigation.
        // Re-read only the fixed product controls; never replay a click or Send.
        if recheck, !["verifyProductMode", "ensureChatMode", "stop", "cleanup"].contains(action) {
            let productOnlyPending = action == "submit" && canRecheckUnacknowledgedChatGPTProduct(session)
            let freshAction = productOnlyPending ? "verifyProductMode"
                : session.pendingSubmission && session.firstUserFingerprint == nil ? "inspect" : "verifyProductMode"
            let fresh = try await page(session, action: freshAction, enforceModel: false,
                                       refreshChangedRoute: refreshChangedRoute,
                                       recheckModelAfterAwait: false, recheckProductAfterAwait: false,
                                       refreshReadOnlyObservation: refreshReadOnlyObservation,
                                       allowBlockedProvider: allowBlockedProvider, allowPendingModelTemporary: pendingPicker,
                                       allowPendingChatGPTModelVerification: allowPendingChatGPTModelVerification,
                                       pendingSubmissionProductRecheck: productOnlyPending,
                                       preparedReadinessRequest: preparedReadinessRequest,
                                       preparedReadinessSink: preparedReadinessSink,
                                       maximumWait: maximumWait)
            let current: WebsiteProductModeEvidence
            do { current = try WebsiteProductModeEvidence.parse(fresh["productModeEvidence"],
                    requireTemporary: session.temporary || fresh["temporary"] as? Bool == true) }
            catch { throw Failure.productModeUnverified }
            guard evidence.temporaryTransition != .acknowledged || current.temporaryTransition == .acknowledged else {
                throw Failure.productModeUnverified
            }
            session.productModeEvidence = current
        }
    }

    private func verifyModelEvidenceAfterAwait(_ observed: [String: Any], session: Session, action: String,
                                              enforceModel: Bool, recheck: Bool, refreshChangedRoute: Bool,
                                              refreshReadOnlyObservation: Bool,
                                              combinedContextRecheck: Bool,
                                              allowPendingChatGPTModelVerification: Bool,
                                              preparedReadinessRequest: PreparedEditorReadinessRequest? = nil,
                                              preparedReadinessSink: ((PreparedEditorReadinessReceipt) -> Void)? = nil,
                                              maximumWait: Duration, grokRecheckDeadline: ContinuousClock.Instant? = nil) async throws {
        #if DEBUG
        modelValidationObserverForTesting?(.init(action: .init(rawValue: action) ?? .other,
            enforceModel: enforceModel, allowPending: allowPendingChatGPTModelVerification, recheck: recheck,
            pending: observed["modelVerificationPending"] as? Bool == true, evidencePresent: observed["modelEvidence"] != nil))
        #endif
        if observed["modelVerificationPending"] != nil {
            guard observed["modelVerificationPending"] as? Bool == true,
                  allowPendingChatGPTModelVerification, session.provider == .chatgpt,
                  session.state == "running", session.submitted, session.modelVerificationPending,
                  ["inspect", "submit", "verifyModel", "verifyProductMode"].contains(action),
                  observed["modelEvidence"] == nil else {
                logGrokNativeModelFailure(observed, session: session, action: action, stage: "invalid_pending", failure: .modelUnverified)
                throw Failure.modelUnverified
            }
            // These are negative continuity checks, not fresh selection evidence.
            if action == "inspect", !session.loggedPendingModelVerification {
                session.loggedPendingModelVerification = true
                Self.inspectionLog.info("modelVerification provider=chatgpt sequence=\(session.sequence) phase=pending_read")
            }
            return
        }
        if enforceModel, session.modelSelectionVerified, !["stop", "cleanup", "discoverModels"].contains(action) {
            let evidence = try validatedSelectionEvidence(observed, session: session, action: action, rejectionStage: .selectionEvidence)
            // A native await can cross a model change without navigation. Read
            // the fixed proof again, rather than accepting the earlier result.
            if recheck, action != "verifyModel" {
                // A Send can render its user before native returns its acknowledgment.
                // Only inspection can bind that exact message. On a retained Haiku
                // turn the first user's proof does not cover a later submitted user.
                let unboundHaikuSubmission = session.retainsClaudeTurn && session.sequence > 1
                    && session.currentSubmission?.sequence == session.sequence && !session.currentSubmissionVerified
                    && (action != "submit" || observed["submitted"] as? Bool == true)
                let needsUserInspection = session.pendingSubmission && (session.firstUserFingerprint == nil || unboundHaikuSubmission)
                let freshAction = needsUserInspection ? "inspect" : "verifyModel"
                // This branch requires fresh positive evidence below; a deferred
                // continuity read cannot satisfy that contract. The ordinary
                // pending branch above remains available for running responses.
                let renderingContext: GrokRenderingWaitContext?
                if needsUserInspection, action == "submit",
                   Self.firstUserDiagnosticBool(observed["submitted"]) == true,
                   canObservePendingGrokTranscript(session, context: .submitRecheck) {
                    // page(submit) has already validated its pre-click Private
                    // receipt and this exact selection. Do not acknowledge it
                    // until the original positive post-await check succeeds.
                    renderingContext = .submitRecheck
                } else if needsUserInspection,
                          canObservePendingGrokTranscript(session, context: .acknowledgedRead) {
                    renderingContext = .acknowledgedRead
                } else { renderingContext = nil }
                let renderingDeadline = grokRecheckDeadline.map { min($0, session.responseDeadline(idleTimeout: responseTimeout)) }
                var fresh: [String: Any]
                while true {
                    try Task.checkCancellation()
                    let revision: UInt64?
                    let remaining: Duration
                    if let context = renderingContext {
                        guard canObservePendingGrokTranscript(session, context: context) else {
                            throw Failure.ownershipFailure(.javaScriptFirstUser)
                        }
                        guard let deadline = renderingDeadline, ContinuousClock.now < deadline else {
                            throw ContinuousClock.now >= session.responseDeadline(idleTimeout: responseTimeout) ? Failure.deadline : Failure.pageUnavailable
                        }
                        // Take the revision before the read, so a reveal that
                        // races its callback cannot be lost before the wait.
                        revision = try browser.modelChangeRevision(for: session.tabID)
                        remaining = deadline - .now
                    } else { revision = nil; remaining = maximumWait }
                    fresh = try await page(session, action: freshAction, enforceModel: enforceModel,
                                           refreshChangedRoute: refreshChangedRoute, recheckModelAfterAwait: false,
                                           recheckProductAfterAwait: !combinedContextRecheck,
                                           refreshReadOnlyObservation: refreshReadOnlyObservation,
                                           allowPendingChatGPTModelVerification: false,
                                           grokRenderingWaitContext: renderingContext,
                                           preparedReadinessRequest: preparedReadinessRequest,
                                           preparedReadinessSink: preparedReadinessSink,
                                           maximumWait: remaining)
                    if fresh["grokTranscriptRenderingPending"] == nil { break }
                    guard let context = renderingContext, let revision, let deadline = renderingDeadline,
                          Self.isGrokTranscriptRenderingPendingObservation(fresh),
                          canObservePendingGrokTranscript(session, context: context) else {
                        throw Failure.ownershipFailure(.javaScriptFirstUser)
                    }
                    if context == .acknowledgedRead { throw Failure.submissionObservationPending }
                    guard ContinuousClock.now < deadline else {
                        throw ContinuousClock.now >= session.responseDeadline(idleTimeout: responseTimeout) ? Failure.deadline : Failure.pageUnavailable
                    }
                    _ = try await browser.waitForModelChange(tabID: session.tabID, after: revision, until: deadline)
                }
                let currentEvidence = try validatedSelectionEvidence(fresh, session: session, action: freshAction, rejectionStage: .selectionRecheck)
                guard evidence.isSameResolvedSelection(as: currentEvidence) else {
                    logModelMismatch(fresh, session: session, action: freshAction, stage: "after_await")
                    logGrokNativeModelFailure(fresh, session: session, action: freshAction, stage: "after_await", failure: .modelMismatch)
                    throw Failure.modelMismatch
                }
            }
            session.selectionEvidence = evidence
        }
    }

    private func validatedSelectionEvidence(_ observation: [String: Any], session: Session, action: String = "other",
                                            rejectionStage: QwenModelRejection.Stage? = nil,
                                            logGrokRejection: Bool = true) throws -> WebsiteSelectionEvidence {
        let current: WebsiteSelectionEvidence
        do { current = try WebsiteSelectionEvidence.parse(snapshot: observation, provider: session.provider.rawValue,
            expectedModel: session.modelChoice, expectedMode: session.modeChoice) }
        catch WebsiteSelectionEvidence.Failure.mismatch {
            logModelMismatch(observation, session: session, action: action, stage: "evidence_validation")
            if logGrokRejection { logGrokNativeModelFailure(observation, session: session, action: action, stage: "evidence_mismatch", failure: .modelMismatch) }
            throw Failure.modelMismatch
        }
        catch {
            logDeepSeekModeObservation(observation, session: session, action: action)
            if logGrokRejection { logGrokNativeModelFailure(observation, session: session, action: action, stage: "selection_parse", failure: .modelUnverified) }
            if let rejectionStage { throw qwenModelUnverified(session, stage: rejectionStage, action: action) }
            throw Failure.modelUnverified
        }
        guard session.selectionEvidence.map({ $0.isSameResolvedSelection(as: current) }) ?? true else {
            logModelMismatch(observation, session: session, action: action, stage: "pinned_selection")
            if logGrokRejection { logGrokNativeModelFailure(observation, session: session, action: action, stage: "pinned_selection", failure: .modelMismatch) }
            throw Failure.modelMismatch
        }
        return current
    }

    /// Diagnostic-only projection. Unknown strings never become log content;
    /// these fields cannot supply model evidence or alter the rejection path.
    static func sanitizedGeminiModelMismatchDiagnostic(stage: String, action: String, sequence: Int,
                                                       expected: Any?, pinned: Any?, observed: Any?) -> [String: Any]? {
        guard ["adapter_error", "evidence_validation", "pinned_selection", "after_await"].contains(stage),
              (0...1_000).contains(sequence) else { return nil }
        func identity(_ raw: Any?) -> [String: String]? {
            guard let value = raw as? [String: Any], Set(value.keys) == ["key", "label"],
                  let key = value["key"] as? String, let label = value["label"] as? String,
                  key == label, key.utf8.count <= 120,
                  key.range(of: #"^[0-9]+(?:\.[0-9]+)? (?:Flash-Lite|Flash|Pro|Argon|Hydrogen|Carbon)$"#, options: .regularExpression) != nil,
                  WebsiteModelChoice(provider: "gemini", key: key, label: label).isValid else { return nil }
            return ["key": key, "label": label]
        }
        let value = observed as? [String: Any]
        let rawSelected = value?["selected"]
        let rawResponse = value?["response"] as? [String: Any]
        let responseIdentity = rawResponse.map { ["key": $0["key"] ?? NSNull(), "label": $0["label"] ?? NSNull()] }
        let actions = ["inspect", "verifyModel", "selectModel", "discoverModels", "enableTemporary", "prepare", "insert", "sendReady", "submit", "stop", "cleanup"]
        let result: [String: Any] = [
            "kind": "gemini_model_mismatch", "stage": stage, "action": actions.contains(action) ? action : "other",
            "sequence": sequence, "expectedPresent": expected != nil, "pinnedPresent": pinned != nil,
            "evidencePresent": observed != nil, "selectedPresent": rawSelected != nil,
            "responsePresent": value?["response"] != nil,
            "expected": identity(expected) as Any? ?? NSNull(), "pinned": identity(pinned) as Any? ?? NSNull(),
            "observedSelected": identity(rawSelected) as Any? ?? NSNull(),
            "observedResponse": identity(responseIdentity) as Any? ?? NSNull(),
        ]
        guard let bytes = try? JSONSerialization.data(withJSONObject: result), bytes.count <= 2_048 else { return nil }
        return result
    }

    private func logModelMismatch(_ observation: [String: Any], session: Session, action: String, stage: String) {
        guard session.provider == .gemini, !session.loggedModelMismatch else { return }
        let expected = session.modelChoice.map { ["key": $0.key, "label": $0.label] }
        let pinned = session.selectionEvidence?.namedModel.map { ["key": $0.selected.key, "label": $0.selected.label] }
        guard let diagnostic = Self.sanitizedGeminiModelMismatchDiagnostic(stage: stage, action: action,
            sequence: session.sequence, expected: expected, pinned: pinned, observed: observation["modelEvidence"]) else { return }
        session.loggedModelMismatch = true
        logModelDiagnostic(["modelDiagnostic": diagnostic], session: session)
    }

    static func sanitizedProductModeDiagnostic(_ raw: Any?) -> String? {
        let required: Set<String> = ["kind", "groupCount", "groupVisible", "recognized", "contradictory", "chat", "work",
                                     "proofPresent", "proofInvalidated", "chatClickClaimed"]
        let optional = Set(productProofDiagnosticKeys).union(["markerDiagnostic", "markerInputs"])
        guard let value = raw as? [String: Any],
              required.isSubset(of: Set(value.keys)), Set(value.keys).isSubset(of: required.union(optional)),
              value["kind"] as? String == "chatgpt_product_mode_structure",
              let count = value["groupCount"] as? NSNumber,
              CFGetTypeID(count) != CFBooleanGetTypeID(), (0...16).contains(count.intValue),
              count.doubleValue == Double(count.intValue) else { return nil }
        func boolean(_ raw: Any?) -> Bool? {
            guard let number = raw as? NSNumber, CFGetTypeID(number) == CFBooleanGetTypeID() else { return nil }
            return number.boolValue
        }
        var safe: [String: Any] = ["kind": "chatgpt_product_mode_structure", "groupCount": count.intValue]
        for key in ["groupVisible", "recognized", "contradictory", "proofPresent", "proofInvalidated", "chatClickClaimed"] {
            guard let flag = boolean(value[key]) else { return nil }; safe[key] = flag
        }
        if let rawMarker = value["markerDiagnostic"] {
            guard let marker = rawMarker as? [String: Any],
                  Set(marker.keys) == ["version", "activeForms", "candidateOverflow", "recognized", "enabled", "proofSource"],
                  let version = marker["version"] as? NSNumber, CFGetTypeID(version) != CFBooleanGetTypeID(),
                  version.doubleValue == 1,
                  let active = marker["activeForms"] as? NSNumber, CFGetTypeID(active) != CFBooleanGetTypeID(),
                  (0...16).contains(active.intValue), active.doubleValue == Double(active.intValue) else { return nil }
            var projected: [String: Any] = ["version": 1, "activeForms": active.intValue]
            for key in ["candidateOverflow", "recognized", "enabled"] {
                guard let flag = boolean(marker[key]) else { return nil }; projected[key] = flag
            }
            if marker["proofSource"] is NSNull { projected["proofSource"] = NSNull() }
            else {
                guard let source = marker["proofSource"] as? String,
                      WebsiteProductModeEvidence.Source(rawValue: source) != nil else { return nil }
                projected["proofSource"] = source
            }
            safe["markerDiagnostic"] = projected
        }
        if let rawInputs = value["markerInputs"] {
            let controlStates = ["no_exact_match", "no_physical_match", "multiple", "overflow", "owned", "outside_form"]
            guard count.intValue == 0, let marker = safe["markerDiagnostic"] as? [String: Any],
                  marker["activeForms"] as? Int == 1, marker["recognized"] as? Bool == false,
                  let inputs = rawInputs as? [String: String], Set(inputs.keys) == ["form", "editor", "picker"],
                  let form = inputs["form"], ["form", "chat_marker", "thread_marker", "placement", "matches"].contains(form),
                  let editor = inputs["editor"], controlStates.contains(editor),
                  let picker = inputs["picker"], controlStates.contains(picker) else { return nil }
            safe["markerInputs"] = inputs
        }
        guard let productDiagnostic = sanitizedProductProofDiagnostic(value) else { return nil }
        safe.merge(productDiagnostic) { _, projected in projected }
        for key in ["chat", "work"] {
            if value[key] is NSNull { safe[key] = NSNull(); continue }
            guard let control = value[key] as? [String: Any],
                  Set(control.keys) == ["tag", "role", "pressed", "checked", "visible", "enabled"],
                  let tag = control["tag"] as? String, ["button", "other"].contains(tag),
                  let visible = boolean(control["visible"]), let enabled = boolean(control["enabled"]) else { return nil }
            var item: [String: Any] = ["tag": tag, "visible": visible, "enabled": enabled]
            for field in ["role", "pressed", "checked"] {
                if control[field] is NSNull { item[field] = NSNull(); continue }
                let allowed = field == "role" ? ["button", "radio", "switch", "checkbox"] : ["true", "false", "mixed"]
                guard let state = control[field] as? String, allowed.contains(state) else { return nil }; item[field] = state
            }
            safe[key] = item
        }
        guard let data = try? JSONSerialization.data(withJSONObject: safe, options: [.sortedKeys]), data.count <= 2_048 else { return nil }
        return String(decoding: data, as: UTF8.self)
    }

    private func logClaudeRemountHostFailure(_ observation: [String: Any], session: Session,
                                            action: String, generation: UUID, allowsBlockedProvider: Bool) {
        // The callback's view, generation and route guards have already passed.
        // This synchronous native-only snapshot neither rereads nor retains the
        // failing page. Cleanup and repeated failure reads cannot emit again.
        guard session.provider == .claude, !session.isDiscovery, !session.isRecoveryProbe,
              !allowsBlockedProvider, !Task.isCancelled, !session.loggedClaudeRemountHostFailure,
              session.state == "running", session.submitted,
              (1...Self.maximumTurnSubmissions).contains(session.sequence),
              sessions[session.token] === session, browser.webView(for: session.tabID) === session.view,
              browser.documentGeneration(for: session.tabID) == generation,
              session.documentGeneration == generation,
              let record = ClaudeRemountHostDiagnostic.record(observation: observation,
                  action: action, sequence: session.sequence, sessionID: session.token,
                  tabID: session.tabID, generation: generation,
                  snapshot: { browser.modelDiagnosticSnapshot(tabID: session.tabID) }) else { return }
        session.loggedClaudeRemountHostFailure = true
        #if DEBUG
        claudeRemountHostObserverForTesting?(record)
        #endif
        Self.inspectionLog.error("claudeRemountHost structure=\(record, privacy: .public)")
    }

    private func logModelDiagnostic(_ observation: [String: Any], session: Session) {
        guard let value = observation["modelDiagnostic"], JSONSerialization.isValidJSONObject(value),
              let bytes = try? JSONSerialization.data(withJSONObject: value, options: [.sortedKeys]), bytes.count <= 16_384 else { return }
        let line = String(decoding: bytes, as: UTF8.self)
        guard line != session.lastModelDiagnostic else { return }
        session.lastModelDiagnostic = line
        #if DEBUG
        modelDiagnosticsObserverForTesting?(line)
        #endif
        // Unified Logging truncates long interpolated strings. Small numbered
        // byte chunks preserve the bounded sanitized JSON without publishing
        // page, prompt or response text.
        let identifier = UUID().uuidString
        let chunks = stride(from: 0, to: bytes.count, by: 512).map { offset in
            bytes.subdata(in: offset..<min(offset + 512, bytes.count)).base64EncodedString()
        }
        for (index, chunk) in chunks.enumerated() {
            Self.inspectionLog.info("modelDiagnostic provider=\(session.provider.rawValue, privacy: .public) id=\(identifier, privacy: .public) part=\(index + 1)/\(chunks.count) base64=\(chunk, privacy: .public)")
        }
    }

    func interruptPostBlockObservation(sessionToken: String) async {
        sessions[sessionToken]?.postBlockDiagnostic?.task?.cancel()
    }

    private func isCurrent(_ operation: Session.SavedDeleteOperation, session: Session) -> Bool {
        session.requiresSavedDelete && session.savedDeleteReady && !session.temporary
            && sessions[session.token] === session && browser.webView(for: session.tabID) === session.view
            && session.documentGeneration == operation.generation
            && browser.documentGeneration(for: session.tabID) == operation.generation
            && session.selectionIntent == operation.selection && session.modelSelectionVerified
            && session.selectionEvidence?.isSameResolvedSelection(as: operation.evidence) == true
            && session.conversation == operation.conversation
            && session.submitted && !session.pendingSubmission && session.sequence == 1
            && session.acknowledgedSendSequence == 1 && session.confirmedUsers == 1
            && session.firstUserFingerprint == operation.fingerprint
            && session.savedDeleteSubmission.map {
                $0.generation == operation.generation && $0.outboundFingerprint == operation.fingerprint
            } == true
            && session.savedDeleteOperation === operation
            && (session.view.url == operation.url || operation.progress.claimed.contains(.confirmDelete)
                && session.view.url == session.provider.startURL)
    }

    /// Deletion owns one canonical chat. Each UI stage is claimed once; delayed
    /// menus, dialogs and removal are observed without replaying any mutation.
    private func deleteOwnedConversation(_ session: Session) async throws -> String {
        guard session.requiresSavedDelete, session.savedDeleteReady, !session.temporary else {
            throw Failure.ownershipFailure(.unboundCleanup)
        }
        if !session.submitted {
            guard session.sequence == 0, !session.pendingSubmission, session.acknowledgedSendSequence == 0,
                  session.firstUserFingerprint == nil, session.savedDeleteOperation == nil,
                  session.view.url == session.provider.startURL else { throw Failure.ownershipFailure(.unboundCleanup) }
            let observed = try await page(session, action: "inspect", recheckModelAfterAwait: false,
                recheckProductAfterAwait: false, allowBlockedProvider: true, allowSavedCleanupInspection: true)
            try requireLifecycle(observed, session: session)
            guard count(observed, "userCount") == 0, count(observed, "responseCount") == 0,
                  observed["busy"] as? Bool == false, observed["composer"] as? Bool == true else { throw Failure.notFresh }
            return "not_created"
        }
        let operation: Session.SavedDeleteOperation
        if let existing = session.savedDeleteOperation { operation = existing }
        else {
            let observed = try await page(session, action: "inspect", recheckModelAfterAwait: false,
                recheckProductAfterAwait: false, allowBlockedProvider: true, allowSavedCleanupInspection: true)
            try requireLifecycle(observed, session: session)
            guard observed["ownershipPending"] as? Bool != true, session.sequence == 1, session.confirmedUsers == 1,
                  !session.pendingSubmission, session.acknowledgedSendSequence == 1, count(observed, "userCount") == 1,
                  let fingerprint = session.firstUserFingerprint, let generation = session.documentGeneration,
                  let url = session.view.url, let conversation = session.conversation,
                  session.provider.conversationURL(url.absoluteString) == conversation,
                  let selection = session.selectionIntent, let evidence = session.selectionEvidence else { throw Failure.ownershipFailure(.unboundCleanup) }
            operation = .init(generation: generation, url: url, conversation: conversation, fingerprint: fingerprint, selection: selection, evidence: evidence)
            session.savedDeleteOperation = operation
        }
        let deadline = ContinuousClock.now + .seconds(10)
        while ContinuousClock.now < deadline {
            guard isCurrent(operation, session: session) else { throw Failure.ownershipFailure(.unboundCleanup) }
            let revision = try browser.modelChangeRevision(for: session.tabID)
            let action = operation.progress.claimNext()
            let observed = try await page(session, action: action.rawValue, recheckModelAfterAwait: false,
                recheckProductAfterAwait: false, allowBlockedProvider: true,
                savedDeleteOperation: operation, maximumWait: deadline - .now)
            if operation.progress.deleted {
                guard isCurrent(operation, session: session), session.view.url == session.provider.startURL,
                      ComputerToolArgumentContract.exactInt64(observed["userCount"]) == 0,
                      ComputerToolArgumentContract.exactInt64(observed["responseCount"]) == 0,
                      let busy = observed["busy"] as? NSNumber, CFGetTypeID(busy) == CFBooleanGetTypeID(), !busy.boolValue,
                      let composer = observed["composer"] as? NSNumber, CFGetTypeID(composer) == CFBooleanGetTypeID(), composer.boolValue else {
                    throw Failure.ownershipFailure(.unboundCleanup)
                }
                return "deleted"
            }
            // A ready next stage has its own claim. A spent stage always waits
            // for a new read-only observation; it can never regain dispatch.
            if operation.progress.nextActionReady,
               (operation.progress.phase == .menu && !operation.progress.claimed.contains(.selectDelete)
                || operation.progress.phase == .confirmation && !operation.progress.claimed.contains(.confirmDelete)) { continue }
            _ = try await browser.waitForModelChange(tabID: session.tabID, after: revision, until: deadline)
        }
        throw Failure.ownershipFailure(.unboundCleanup)
    }

    private func isCurrent(_ operation: Session.ExplicitClearOperation, session: Session) -> Bool {
        session.requiresExplicitClear && session.explicitClearReady && !session.temporary
            && sessions[session.token] === session && browser.webView(for: session.tabID) === session.view
            && session.documentGeneration == operation.generation
            && browser.documentGeneration(for: session.tabID) == operation.generation
            && session.view.url == operation.url && session.modelChoice == operation.model
            && session.modelSelectionVerified && session.selectionEvidence != nil
            && session.submitted && !session.pendingSubmission && session.sequence == 1
            && session.acknowledgedSendSequence == 1 && session.confirmedUsers == 1
            && operation.sequence == 1 && session.firstUserFingerprint == operation.firstUserFingerprint
            && session.explicitClearSubmission.map {
                $0.generation == operation.generation && $0.url == operation.url
                    && $0.outboundFingerprint == operation.firstUserFingerprint
            } == true
            && session.explicitClearOperation?.id == operation.id
    }

    private static func validExplicitClearProof(_ raw: Any?, operation: Session.ExplicitClearOperation) -> Bool {
        guard let proof = raw as? [String: Any],
              Set(proof.keys) == ["id", "documentGeneration", "sequence", "firstUserFingerprint", "clickAcknowledged", "transcriptEmpty"],
              proof["id"] as? String == operation.id.uuidString,
              proof["documentGeneration"] as? String == operation.generation.uuidString,
              ComputerToolArgumentContract.exactInt64(proof["sequence"]) == 1,
              proof["firstUserFingerprint"] as? String == operation.firstUserFingerprint,
              let acknowledged = proof["clickAcknowledged"] as? NSNumber,
              CFGetTypeID(acknowledged) == CFBooleanGetTypeID(), acknowledged.boolValue,
              let empty = proof["transcriptEmpty"] as? NSNumber,
              CFGetTypeID(empty) == CFBooleanGetTypeID() else { return false }
        return true
    }

    /// Clear the visible owned transcript, not provider-side retention. The
    /// operation is claimed before dispatch; every later attempt only observes
    /// that same private adapter record and can never repeat Clear.
    private func clearOwnedTranscript(_ session: Session) async throws -> String {
        guard session.requiresExplicitClear, session.explicitClearReady, !session.temporary else {
            throw Failure.ownershipFailure(.unboundCleanup)
        }
        if !session.submitted {
            guard session.sequence == 0, !session.pendingSubmission,
                  session.acknowledgedSendSequence == 0, session.firstUserFingerprint == nil,
                  session.explicitClearOperation == nil else { throw Failure.ownershipFailure(.unboundCleanup) }
            let observed = try await page(session, action: "inspect", allowBlockedProvider: true)
            try requireLifecycle(observed, session: session)
            guard count(observed, "userCount") == 0, count(observed, "responseCount") == 0,
                  observed["busy"] as? Bool == false, observed["composer"] as? Bool == true else { throw Failure.notFresh }
            return "not_created"
        }
        let action: String
        let operation: Session.ExplicitClearOperation
        if let existing = session.explicitClearOperation {
            operation = existing
            action = "observeClearTranscript"
        } else {
            let observed = try await page(session, action: "inspect", allowBlockedProvider: true)
            try requireLifecycle(observed, session: session)
            guard observed["ownershipPending"] as? Bool != true, observed["busy"] as? Bool == false,
                  session.sequence == 1, session.confirmedUsers == 1, !session.pendingSubmission,
                  session.acknowledgedSendSequence == 1, count(observed, "userCount") == 1,
                  let fingerprint = session.firstUserFingerprint, let generation = session.documentGeneration,
                  let url = session.view.url, let model = session.modelChoice else {
                throw Failure.ownershipFailure(.unboundCleanup)
            }
            operation = .init(id: UUID(), generation: generation, url: url, sequence: 1,
                firstUserFingerprint: fingerprint, model: model)
            session.explicitClearOperation = operation
            action = "clearTranscript"
        }
        guard isCurrent(operation, session: session) else { throw Failure.ownershipFailure(.unboundCleanup) }
        let deadline = ContinuousClock.now + .seconds(10)
        var nextAction = action
        while ContinuousClock.now < deadline {
            let revision = try browser.modelChangeRevision(for: session.tabID)
            let observed = try await page(session, action: nextAction, recheckModelAfterAwait: false,
                recheckProductAfterAwait: false, allowBlockedProvider: true,
                explicitClearOperation: operation, maximumWait: deadline - .now)
            let proof = observed["clearProof"] as? [String: Any]
            if proof?["transcriptEmpty"] as? Bool == true {
                guard ComputerToolArgumentContract.exactInt64(observed["userCount"]) == 0,
                      ComputerToolArgumentContract.exactInt64(observed["responseCount"]) == 0,
                      let busy = observed["busy"] as? NSNumber, CFGetTypeID(busy) == CFBooleanGetTypeID(), !busy.boolValue,
                      let composer = observed["composer"] as? NSNumber, CFGetTypeID(composer) == CFBooleanGetTypeID(), composer.boolValue,
                      isCurrent(operation, session: session) else { throw Failure.ownershipFailure(.unboundCleanup) }
                return "transcript_cleared"
            }
            nextAction = "observeClearTranscript"
            _ = try await browser.waitForModelChange(tabID: session.tabID, after: revision, until: deadline)
        }
        throw Failure.ownershipFailure(.unboundCleanup)
    }

    private func finish(_ session: Session, cancel: Bool,
                        cleanupCause: WebModelCleanupCause = .cancelled) async -> Data {
        session.groqCompletedReplyProof = nil
        session.adapterFailurePublication?.revoke()
        // Cleanup must finish its own fresh ownership proof even when its
        // caller is cancelled. Share one bounded cleanup task and receipt for
        // every provider; performFinish retains all provider ownership checks.
        if let task = finishingTasks[session.token] { return await task.value }
        if let closed = closedSessions[session.token] { return closed.receipt }
        let work = Task { @MainActor in await self.performFinish(session, cancel: cancel, cleanupCause: cleanupCause) }
        finishingTasks[session.token] = work
        let result = await work.value
        finishingTasks.removeValue(forKey: session.token)
        if !session.isDiscovery, sessions[session.token] === session {
            // performFinish removes closed handles. Remaining handles retain
            // their exact cleanup authority and may never start another Send.
            session.retainedForCleanup = true
        }
        if session.state == "finished" {
            while closedSessions.count >= 16 || closedSessions.values.reduce(0, { $0 + $1.receipt.count }) + result.count > 16 * 1_024 * 1_024 {
                guard let oldest = closedSessions.min(by: { $0.value.created < $1.value.created })?.key else { break }
                closedSessions.removeValue(forKey: oldest)
            }
            closedSessions[session.token] = (.now, result)
        }
        return result
    }

    private func performFinish(_ session: Session, cancel: Bool,
                               cleanupCause: WebModelCleanupCause) async -> Data {
        if session.requiresSavedDelete { session.cleanupFailureStage = .preflight; session.cleanupAdapterFailure = nil }
        defer { session.cleanupFailureStage = nil; session.cleanupAdapterFailure = nil }
        defer {
            if sessions[session.token] == nil { observationDiagnosticLogBudgets.removeValue(forKey: session.token) }
        }
        // Save finite diagnostic evidence while the exact owned view still
        // exists. This neither supplies nor bypasses any cleanup proof below.
        await captureClaudeResponseStream(session)
        finishInitialCheckpointSettlement(session, phase: cancel ? .cancelled : .finished)
        browser.revokeChatGPTResponseCompletion(tabID: session.tabID, ownerToken: session.token)
        browser.revokeModelInspectorDiagnostic(tabID: session.tabID, ownerToken: session.token)
        browser.revokeGroqFixtureInspectorDiagnostic(tabID: session.tabID, ownerToken: session.token)
        if let capture = session.postBlockDiagnostic, let task = capture.task {
            if cancel && cleanupCause != .failedTurn || Task.isCancelled { task.cancel() }
            let result = await withTaskCancellationHandler(operation: { await task.value }, onCancel: { task.cancel() })
            if capture.physicallyClosed, sessions[session.token] === session { sessions.removeValue(forKey: session.token) }
            return result
        }
        // The outer server can reach its deadline before another native poll
        // is scheduled. Observe only an already-expired running response;
        // successful, preparing and early-cancelled sessions are untouched.
        if session.state == "running", ContinuousClock.now >= session.responseDeadline(idleTimeout: responseTimeout) {
            logResponseProgressFailure(session, cause: "response_deadline")
            await logFailedPageDiagnostic(session)
        } else if cancel {
            logResponseProgressFailure(session, cause: "cancelled")
        }
        do {
            guard browser.webView(for: session.tabID) === session.view else { throw Failure.staleSession }
            if !session.isDiscovery {
                // A checkpoint may first arrive after the last poll or before
                // mode setup. Record it even when cleanup cannot own the page.
                do {
                    try rejectWebsiteBlocker(session, action: "cleanup", phase: "before")
                    if canDisposeUntouchedKimiSignIn(session) { throw Failure.signInRequired }
                } catch {
                    let googleCheckpoint = (error as? Failure) == .humanVerificationRequired(.gemini)
                        && canDisposeUntouchedGoogleCheckpoint(session)
                    let chatGPTSignIn = (error as? Failure) == .signInRequired && canDisposeUntouchedChatGPTSignIn(session)
                    let kimiSignIn = (error as? Failure) == .signInRequired && canDisposeUntouchedKimiSignIn(session)
                    guard googleCheckpoint || chatGPTSignIn || kimiSignIn else { throw error }
                    // No editor or Send action was granted. Keep the provider
                    // gate and retire only this exact app-created view.
                    browser.closeTab(session.tabID)
                    session.responseProfile?.mark(.physicalClose)
                    guard browser.webView(for: session.tabID) == nil,
                          !browser.tabs.contains(where: { $0.id == session.tabID }), session.view.superview == nil else {
                        throw Failure.staleSession
                    }
                    sessions.removeValue(forKey: session.token)
                    session.state = "finished"
                    if session.provider == .chatgpt {
                        session.responseProfile?.mark(.cookieSettleStart)
                        _ = await browser.settleChatGPTTemporaryCookieRetirement(until: .now + .seconds(2))
                        session.responseProfile?.mark(.cookieSettleEnd)
                    }
                    return try snapshot(session, cleanup: "not_created")
                }
            }
            if session.isDiscovery {
                // Discovery cannot Send and its private view cannot be adopted
                // by a human tab. Close exactly this read-only view even after
                // a sign-in redirect; inference cleanup authority is unchanged.
                guard !session.submitted, browser.webView(for: session.tabID) === session.view else { throw Failure.staleSession }
            } else if session.requiresSavedDelete {
                session.cleanupFailureStage = .savedDeletion
                let cleanup = try await deleteOwnedConversation(session)
                session.cleanupFailureStage = .physicalClose
                browser.closeTab(session.tabID)
                session.responseProfile?.mark(.physicalClose)
                guard browser.webView(for: session.tabID) == nil,
                      !browser.tabs.contains(where: { $0.id == session.tabID }), session.view.superview == nil else { throw Failure.staleSession }
                sessions.removeValue(forKey: session.token)
                session.state = "finished"
                session.cleanupFailureStage = .snapshot
                return try snapshot(session, cleanup: cleanup)
            } else if session.requiresExplicitClear {
                let cleanup = try await clearOwnedTranscript(session)
                browser.closeTab(session.tabID)
                session.responseProfile?.mark(.physicalClose)
                guard browser.webView(for: session.tabID) == nil,
                      !browser.tabs.contains(where: { $0.id == session.tabID }), session.view.superview == nil else {
                    throw Failure.staleSession
                }
                sessions.removeValue(forKey: session.token)
                session.state = "finished"
                return try snapshot(session, cleanup: cleanup)
            } else if session.submitted || session.temporaryRequested || session.temporary {
                let observed: [String: Any]
                session.responseProfile?.mark(.cleanupOwnershipInspectStart)
                do {
                    defer { session.responseProfile?.mark(.cleanupOwnershipInspectEnd) }
                    observed = try await page(session, action: "inspect", enforceModel: false, allowBlockedProvider: true,
                        allowUnsubmittedDraftCleanup: canInspectUnsubmittedChatGPTDraft(session),
                        allowFreshClaudeQuotaCleanup: session.provider == .claude)
                }
                catch {
                    guard let failure = error as? Failure,
                          session.submitted, session.firstUserFingerprint != nil else { throw error }
                    switch failure {
                    case .usageLimited(let provider) where provider == session.provider:
                        // Only the fixed adapter's exact quota surface can expose
                        // physical temporary indicators for cleanup. The ordinary
                        // first-message and session proofs remain mandatory.
                        observed = try await page(session, action: "stop", allowBlockedProvider: true)
                        guard observed["usageLimited"] as? Bool == true, observed["busy"] as? Bool == false else {
                            throw Failure.temporaryUnverified
                        }
                    case .responseBlocked(.claude) where session.provider == .claude:
                        // A paused response grants no ownership. This read must
                        // re-prove the pinned first body and ordinary Incognito
                        // indicators; its stop branch performs no click.
                        observed = try await page(session, action: "stop", enforceModel: false,
                            allowBlockedProvider: true, requireClaudeSafeguardPause: true)
                        guard observed["responseBlocked"] as? Bool == true,
                              observed["busy"] as? Bool == false, observed["stopped"] as? Bool == false else {
                            throw Failure.temporaryUnverified
                        }
                    default: throw error
                    }
                }
                guard observed["ownershipPending"] as? Bool != true else {
                    throw Failure.ownershipFailure(.promotionFirstUser)
                }
                if observed["unsubmittedDraftVerified"] as? Bool == true {
                    guard canInspectUnsubmittedChatGPTDraft(session) else { throw Failure.staleSession }
                }
                if session.submitted {
                    guard session.temporary, observed["temporary"] as? Bool == true else { throw Failure.temporaryUnverified }
                    if cancel, observed["busy"] as? Bool == true { _ = try await page(session, action: "stop", allowBlockedProvider: true) }
                } else {
                    guard count(observed, "userCount") == 0, count(observed, "responseCount") == 0 else { throw Failure.notFresh }
                }
            } else {
                guard browser.webView(for: session.tabID) === session.view else { throw Failure.staleSession }
                let ownedGeneration = session.documentGeneration ?? session.initialDocumentGeneration
                guard browser.documentGeneration(for: session.tabID) == ownedGeneration else {
                    throw Failure.ownershipFailure(.unboundCleanup)
                }
                if let url = session.view.url {
                    guard session.provider.acceptsUnboundStart(url) else {
                        throw Failure.ownershipFailure(.unboundCleanup)
                    }
                }
            }
            browser.closeTab(session.tabID)
            session.responseProfile?.mark(.physicalClose)
            sessions.removeValue(forKey: session.token)
            session.state = "finished"
            if session.provider == .chatgpt {
                // Physical website closure is already verified. Local cookie
                // maintenance has its own durable state and cannot reopen or
                // invalidate that receipt when a callback remains pending.
                session.responseProfile?.mark(.cookieSettleStart)
                _ = await browser.settleChatGPTTemporaryCookieRetirement(until: .now + .seconds(2))
                session.responseProfile?.mark(.cookieSettleEnd)
            }
            return try snapshot(session, cleanup: "not_created")
        } catch {
            // Diagnostic metadata cannot change the original failure or cleanup authority.
            if session.requiresSavedDelete, session.cleanupFailureDiagnostic == nil {
                session.cleanupFailureDiagnostic = Self.cleanupFailureDiagnostic(error,
                    stage: session.cleanupFailureStage ?? .preflight, adapter: session.cleanupAdapterFailure)
            }
            // Retain the exact owned tab for inspection/retry; never erase a human chat.
            return (try? snapshot(session, cleanup: "failed")) ?? Data("{}".utf8)
        }
    }

    static func cleanupFailureDiagnostic(_ error: Error, stage: WebsiteCleanupFailureDiagnostic.Stage,
                                         adapter: WebsiteCleanupFailureDiagnostic.Adapter? = nil) -> WebsiteCleanupFailureDiagnostic {
        let reason: OwnershipReason?
        if let failure = error as? Failure, case .ownershipFailure(let value) = failure { reason = value }
        else { reason = nil }
        return .init(stage: stage, failure: cleanupFailureKind(error), ownershipReason: reason, adapter: adapter)
    }

    private static func cleanupFailureKind(_ error: Error) -> WebsiteCleanupFailureDiagnostic.Failure {
        guard let failure = error as? Failure else { return error is CancellationError ? .cancelled : .other }
        switch failure {
        case .ownershipFailure: return .ownership
        case .staleSession: return .staleSession
        case .invalidRequest: return .invalidRequest
        case .temporaryUnverified, .explicitClearUnverified, .savedDeleteUnverified: return .lifecycleUnverified
        case .modelUnverified, .modelMismatch, .modelUnavailable: return .modelUnverified
        case .signInRequired, .humanVerificationRequired, .usageLimited, .unexpectedPage: return .websiteBlocked
        case .pageUnavailable: return .pageUnavailable
        default: return .other
        }
    }

    private func snapshot(_ session: Session, cleanup: String? = nil, verifiedGeneration: Bool = false) throws -> Data {
        if session.deepSeekComposerHandoffPending || session.qwenPendingFirstBody != nil,
           session.state == "running", cleanup == nil {
            guard canObservePendingSavedFirstBody(session),
                  session.deepSeekComposerHandoffPending == (session.provider == .deepseek),
                  (session.qwenPendingFirstBody != nil) == (session.provider == .qwen),
                  let binding = session.savedDeleteSubmission else {
                throw qwenModelUnverified(session, stage: .pendingBodySnapshot)
            }
            var value: [String: Any] = [
                "provider": session.provider.rawValue, "sessionToken": session.token, "state": "running", "text": "", "sequence": 1,
                "sessionLifecycle": "saved_conversation_delete", "temporary": false,
                "modelVerificationPending": true,
                "modelVerificationPendingReason": session.qwenPendingFirstBody?.reason ?? "deepseek_initial_composer_remount_v1",
                "pendingSubmissionContext": ["documentGeneration": binding.generation.uuidString, "sequence": 1,
                    "baselineResponseCount": 0, "responseCount": 0, "firstUserFingerprint": "",
                    "submittedPromptFingerprint": binding.promptFingerprint]
            ]
            if session.savedResponseChoice != nil {
                value["savedResponseChoiceReceipt"] = Self.savedResponseChoiceActionReceipt(
                    spent: session.savedResponseChoiceGrant != nil, acknowledged: session.savedResponseChoiceAcknowledged)
            }
            return try JSONSerialization.data(withJSONObject: value)
        }

        if session.claudeModelObservationPending, session.state == "running", cleanup == nil {
            guard canObservePendingClaudeModel(session), let binding = session.freshSubmissionBinding else {
                throw Failure.modelUnverified
            }
            return try JSONSerialization.data(withJSONObject: [
                "provider": "claude", "sessionToken": session.token, "state": "running", "text": "", "sequence": 1,
                "modelVerificationPending": true, "modelVerificationPendingReason": "claude_detached_header_v1",
                "freshSessionSubmissionCapability": Self.freshSessionSubmissionCapability,
                "pendingSubmissionContext": ["documentGeneration": binding.generation.uuidString, "sequence": 1,
                    "baselineResponseCount": 0, "responseCount": 0, "firstUserFingerprint": binding.outboundFingerprint,
                    "submittedPromptFingerprint": binding.promptFingerprint]
            ])
        }
        let pendingModel = session.provider == .chatgpt && session.state == "running" && session.modelVerificationPending
        let renderedGroq: Bool
        if case .renderedMessage? = session.groqCompletionSource { renderedGroq = true }
        else { renderedGroq = false }
        var value: [String: Any] = ["sessionToken": session.token, "provider": session.provider.rawValue,
                                  "state": session.state, "text": pendingModel || renderedGroq ? "" : session.response, "sequence": session.sequence]
        if verifiedGeneration, session.state == "running" { value["verifiedGenerationActive"] = true }
        if session.state == "complete", case .renderedMessage? = session.groqCompletedReplyProof?.payload {
            value[GroqCompletedReplyProof.renderedMessageSnapshotKey] = true
        }
        switch session.provider.lifecycle {
        case .temporary: break
        case .visibleTranscriptClear:
            value["sessionLifecycle"] = "explicit_clear"; value["temporary"] = false
        case .savedConversationDelete:
            value["sessionLifecycle"] = "saved_conversation_delete"; value["temporary"] = false
        }
        if pendingModel { value["modelVerificationPending"] = true }
        if !pendingModel, let evidence = session.selectionEvidence { value[evidence.snapshotField] = evidence.dictionary }
        if let evidence = session.productModeEvidence { value["productModeEvidence"] = evidence.dictionary }
        if session.usesSubmissionOwnership {
            value["turnContinuationCapability"] = Self.turnContinuationCapability
        }
        if session.supportsFreshSessionSubmission {
            value["freshSessionSubmissionCapability"] = Self.freshSessionSubmissionCapability
            if let proof = freshSessionSubmissionProof(session) { value["freshSessionSubmissionProof"] = proof }
        }
        if session.state == "complete", let structure = session.responseCodeStructure {
            value["completionEvidence"] = ["codeStructure": structure]
        }
        if let generation = session.documentGeneration {
            let contextKey = pendingModel ? "pendingSubmissionContext" : "modelProofContext"
            value[contextKey] = ["documentGeneration": generation.uuidString, "sequence": session.sequence,
                                            "firstUserFingerprint": session.firstUserFingerprint ?? "",
                                            "responseCount": session.observedResponseCount,
                                            "baselineResponseCount": session.baseline]
            if session.usesSubmissionOwnership,
               var context = value[contextKey] as? [String: Any] {
                context["submittedPromptFingerprint"] = session.currentSubmissionVerified
                    ? session.currentSubmission?.promptFingerprint ?? "" : ""
                value[contextKey] = context
            }
        }
        if session.savedResponseChoice != nil {
            value["savedResponseChoiceReceipt"] = Self.savedResponseChoiceActionReceipt(
                spent: session.savedResponseChoiceGrant != nil, acknowledged: session.savedResponseChoiceAcknowledged)
        }
        if let cleanup { value["cleanup"] = cleanup }
        if cleanup == "failed", let diagnostic = session.cleanupFailureDiagnostic {
            value["cleanupDiagnostic"] = diagnostic.dictionary
        }
        return try JSONSerialization.data(withJSONObject: value)
    }

    private func count(_ observation: [String: Any], _ key: String) -> Int { observation[key] as? Int ?? 0 }

    private static func groqCompletionSource(_ observation: [String: Any], text: String) -> GroqCompletionSource? {
        let literal = firstUserDiagnosticBool(observation["groqLiteralResponse"])
        let revision = observation["groqRenderedMessageRevision"]
        if literal == true { return revision == nil ? .literal : nil }
        guard literal == false, let revision = ComputerToolArgumentContract.exactInt64(revision),
              (1...1_024).contains(revision), WebModelResponseCodec.groqRenderedMessageText(text) != nil else { return nil }
        return .renderedMessage(revision: Int(revision))
    }

    /// Freeze the reply source after the matching independent final read.
    private func completedGroqReplyProof(_ session: Session, observation: [String: Any],
                                         source: GroqCompletionSource) -> GroqCompletedReplyProof? {
        guard session.provider == .groq, session.state == "running", !Task.isCancelled,
              session.terminalFailure == nil, !session.isDiscovery, !session.isRecoveryProbe,
              !session.temporary, session.explicitClearReady, session.explicitClearOperation == nil,
              finishingTasks[session.token] == nil, sessions[session.token] === session,
              let admission = session.groqStartAdmission, admission.provider == "groq",
              let choice = session.modelChoice, admission.modelID == choice.modelID,
              session.modelSelectionVerified, let generation = session.documentGeneration,
              browser.webView(for: session.tabID) === session.view,
              browser.documentGeneration(for: session.tabID) == generation,
              let binding = session.explicitClearSubmission, binding.generation == generation,
              session.view.url == binding.url, binding.url == session.provider.startURL(choice: choice),
              observation["url"] as? String == binding.url.absoluteString,
              session.sequence == 1, session.baseline == 0, session.submitted,
              session.acknowledgedSendSequence == 1, !session.pendingSubmission,
              session.confirmedUsers == 1, session.observedResponseCount == 1,
              Self.firstUserDiagnosticBool(observation["busy"]) == false,
              Self.firstUserDiagnosticBool(observation["answerComplete"]) == true,
              Self.firstUserDiagnosticBool(observation["interrupted"]) == false,
              Self.firstUserDiagnosticBool(observation["firstUserVerified"]) == true,
              Self.firstUserDiagnosticBool(observation["firstUserMarkerVerified"]) == true,
              ComputerToolArgumentContract.exactInt64(observation["userCount"]) == 1,
              ComputerToolArgumentContract.exactInt64(observation["responseCount"]) == 1,
              let first = session.firstUserFingerprint, first == binding.outboundFingerprint,
              observation["firstUserFingerprint"] as? String == first,
              let text = observation["text"] as? String, !text.isEmpty,
              text.utf8.elementsEqual(session.response.utf8),
              let model = try? validatedSelectionEvidence(observation, session: session, action: "inspect", logGrokRejection: false),
              case .model(let proof) = model,
              proof.selected.key == choice.key, proof.selected.label == choice.label,
              session.selectionEvidence?.isSameResolvedSelection(as: model) == true else { return nil }
        let payload: GroqCompletedReplyProof.Payload = switch source {
        case .literal: .literal
        case .renderedMessage: .renderedMessage(text)
        }
        return .init(admission: admission, sessionToken: session.token, documentGeneration: generation,
            modelChoice: choice, sequence: 1, firstUserFingerprint: first,
            promptFingerprint: binding.promptFingerprint, responseSHA256: Self.promptFingerprint(text), payload: payload)
    }

    /// A first completed request only; never a capability to retain or append
    /// another inference to this website conversation.
    static let freshSessionSubmissionCapability = "fresh_session_submission_v1"

    private func freshSubmissionCompletion(_ session: Session, observation: [String: Any]) -> Session.FreshSubmissionCompletion? {
        guard session.supportsFreshSessionSubmission, session.state == "running", !Task.isCancelled,
              session.terminalFailure == nil, !session.claudeModelObservationPending,
              session.sequence == 1, session.baseline == 0,
              session.submitted, session.acknowledgedSendSequence == 1,
              !session.pendingSubmission, session.confirmedUsers == 1, session.observedResponseCount == 1,
              session.temporary, session.modelChoice != nil, session.modelSelectionVerified,
              let binding = session.freshSubmissionBinding,
              session.documentGeneration == binding.generation,
              sessions[session.token] === session, browser.webView(for: session.tabID) === session.view,
              browser.documentGeneration(for: session.tabID) == binding.generation,
              let url = session.view.url, observation["url"] as? String == url.absoluteString,
              Self.firstUserDiagnosticBool(observation["temporary"]) == true,
              Self.firstUserDiagnosticBool(observation["firstUserVerified"]) == true,
              Self.firstUserDiagnosticBool(observation["firstUserMarkerVerified"]) == true,
              Self.firstUserDiagnosticBool(observation["busy"]) == false,
              Self.firstUserDiagnosticBool(observation["interrupted"]) == false,
              Self.firstUserDiagnosticBool(observation["answerComplete"]) == true,
              observation["modelVerificationPending"] == nil,
              observation["claudeModelObservationPending"] == nil,
              ComputerToolArgumentContract.exactInt64(observation["userCount"]) == 1,
              ComputerToolArgumentContract.exactInt64(observation["responseCount"]) == 1,
              let first = session.firstUserFingerprint, first == binding.outboundFingerprint,
              observation["firstUserFingerprint"] as? String == first,
              let text = observation["text"] as? String, !text.isEmpty,
              text.utf8.elementsEqual(session.response.utf8),
              let model = try? validatedSelectionEvidence(observation, session: session, action: "inspect", logGrokRejection: false) else { return nil }
        return .init(binding: binding, url: url, responseFingerprint: Self.promptFingerprint(text), selectionEvidence: model)
    }

    private func freshSessionSubmissionProof(_ session: Session) -> [String: Any]? {
        guard session.supportsFreshSessionSubmission, session.state == "complete", !Task.isCancelled,
              session.terminalFailure == nil, let proof = session.freshSubmissionCompletion,
              session.submitted, session.acknowledgedSendSequence == 1,
              session.sequence == 1, session.baseline == 0, session.observedResponseCount == 1,
              session.confirmedUsers == 1, !session.pendingSubmission, session.temporary,
              session.modelChoice != nil, session.modelSelectionVerified,
              session.selectionEvidence?.isSameResolvedSelection(as: proof.selectionEvidence) == true,
              session.firstUserFingerprint == proof.binding.outboundFingerprint,
              session.documentGeneration == proof.binding.generation,
              sessions[session.token] === session, browser.webView(for: session.tabID) === session.view,
              browser.documentGeneration(for: session.tabID) == proof.binding.generation,
              session.view.url == proof.url, Self.promptFingerprint(session.response) == proof.responseFingerprint else { return nil }
        return ["sessionToken": session.token, "documentGeneration": proof.binding.generation.uuidString,
                "sequence": 1, "baselineResponseCount": 0, "responseCount": 1,
                "firstUserFingerprint": proof.binding.outboundFingerprint,
                "submittedPromptFingerprint": proof.binding.promptFingerprint]
    }

    static let turnContinuationCapability = "per_submission_ownership_v1"
    static let maximumTurnSubmissions = 16
    static let maximumSubmissionUTF8Bytes = 180_000
    // Physical retained sessions count marker-inclusive outbound bytes. The
    // server separately bounds canonical prompt bytes across replaced pages.
    static let maximumTurnUTF8Bytes = maximumTurnSubmissions * maximumSubmissionUTF8Bytes

    nonisolated static func promptFingerprint(_ prompt: String) -> String {
        SHA256.hash(data: Data(prompt.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    /// Match the adapter's existing CRLF/NFC/ECMAScript trim policy exactly.
    /// This hash is proof of the full outbound body, including its private marker.
    nonisolated static func outboundFingerprint(_ outbound: String) -> String {
        let spaces = CharacterSet(charactersIn: "\u{0009}\u{000A}\u{000B}\u{000C}\u{000D}\u{0020}\u{00A0}\u{1680}\u{2000}\u{2001}\u{2002}\u{2003}\u{2004}\u{2005}\u{2006}\u{2007}\u{2008}\u{2009}\u{200A}\u{2028}\u{2029}\u{202F}\u{205F}\u{3000}\u{FEFF}")
        let canonical = outbound.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
            .precomposedStringWithCanonicalMapping.trimmingCharacters(in: spaces)
        return promptFingerprint(canonical)
    }

    static func validSubmissionProof(_ raw: Any, sequence: Int, fingerprint: String) -> Bool {
        guard (1...10_000).contains(sequence), fingerprint.utf8.count == 64,
              let value = raw as? [String: Any], Set(value.keys) == ["sequence", "fingerprint"],
              let observedSequence = ComputerToolArgumentContract.exactInt64(value["sequence"]),
              observedSequence == Int64(sequence), let observed = value["fingerprint"] as? String,
              observed.utf8.count == 64, observed.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }),
              observed == fingerprint else { return false }
        return true
    }

    /// This negative packet carries no response, URL or positive proof. Its
    /// sequence/hash must name the already acknowledged native submission.
    static func isChatGPTOptimisticSubmissionPending(_ raw: Any, sequence: Int, fingerprint: String) -> Bool {
        guard (1...maximumTurnSubmissions).contains(sequence),
              let value = raw as? [String: Any],
              Set(value.keys) == ["error", "detail", "submissionSequence", "submissionFingerprint"],
              value["error"] as? String == "submission_observation_pending",
              value["detail"] as? String == "optimistic_user_body",
              let observedSequence = value["submissionSequence"],
              let observedFingerprint = value["submissionFingerprint"] else { return false }
        return validSubmissionProof(["sequence": observedSequence, "fingerprint": observedFingerprint],
                                    sequence: sequence, fingerprint: fingerprint)
    }

    static func isChatGPTPendingProductReceipt(_ value: [String: Any]) -> Bool {
        Set(value.keys) == ["chatModeReady", "chatModeActionAvailable", "productModeEvidence", "temporary"]
            && firstUserDiagnosticBool(value["chatModeReady"]) == true
            && firstUserDiagnosticBool(value["chatModeActionAvailable"]) == false
            && firstUserDiagnosticBool(value["temporary"]) == true
            && value["productModeEvidence"] is [String: Any]
    }

    /// Diagnostic-only projection. Never publish message text, markers, hashes,
    /// page identities, URLs or an arbitrary JavaScript value on rejection.
    static func sanitizedSubmissionDiagnostic(_ raw: Any?) -> String? {
        let flags = ["statePresent", "recordPresent", "stateRevoked", "ownerMatches", "documentMatches",
                     "nonceMatches", "canonicalMatches", "suffixMatches", "contextMatches"]
        let keys = Set(flags + ["kind", "stage", "action", "phase", "requestedSequence", "recordSequence", "userCount"])
        guard let value = raw as? [String: Any], Set(value.keys) == keys,
              value["kind"] as? String == "gemini_submission_v1",
              let stage = value["stage"] as? String,
              ["invalid_input", "begin_initial", "begin_admission", "begin_digest", "claim_admission",
               "observe_state", "observe_record", "observe_parent", "observe_pending", "observe_count",
               "observe_body", "observe_text", "observe_digest", "observe_final"].contains(stage),
              let action = value["action"] as? String,
              ["inspect", "prepare", "insert", "sendReady", "submit", "verifyModel", "stop", "discoverModels",
               "selectModel", "modelDiagnostic", "enableTemporary", "unknown"].contains(action),
              let phase = value["phase"] as? String,
              ["none", "insert_claimed", "inserted", "send_claimed", "verified", "unknown"].contains(phase),
              let users = ComputerToolArgumentContract.exactInt64(value["userCount"]), (0...10_000).contains(users) else { return nil }
        var safe: [String: Any] = ["kind": "gemini_submission_v1", "stage": stage, "action": action, "phase": phase, "userCount": users]
        for key in ["requestedSequence", "recordSequence"] {
            if value[key] is NSNull { safe[key] = NSNull(); continue }
            guard let number = ComputerToolArgumentContract.exactInt64(value[key]), (0...10_000).contains(number) else { return nil }
            safe[key] = number
        }
        for key in flags {
            guard let flag = firstUserDiagnosticBool(value[key]) else { return nil }
            safe[key] = flag
        }
        guard let data = try? JSONSerialization.data(withJSONObject: safe, options: .sortedKeys), data.count <= 2_048 else { return nil }
        return String(decoding: data, as: UTF8.self)
    }

    static func sanitizedChatSubmissionDiagnostic(_ raw: Any?) -> String? {
        let flags = ["contextMatches", "nativePinMatches", "pendingRecord", "lastVerifiedRecord", "rootSame", "bodySame",
                     "oldRootConnected", "oldBodyConnected", "currentRootConnected", "currentBodyConnected", "canonicalMatches", "oldRootPresent", "oldBodyPresent"]
        let keys = Set(flags + ["kind", "action", "stage", "requestedSequence", "recordSequence", "userCount", "recordPhase", "contextChecks"])
        guard let value = raw as? [String: Any], Set(value.keys) == keys,
              value["kind"] as? String == "chatgpt_submission_v1",
              let action = value["action"] as? String,
              ["inspect", "prepare", "insert", "sendReady", "submit", "verifyModel", "verifyProductMode", "ensureChatMode",
               "stop", "discoverModels", "selectModel", "modelDiagnostic", "enableTemporary", "cleanup", "unknown"].contains(action),
              let stage = value["stage"] as? String,
              ["missing_state", "begin_invocation", "begin_input", "begin_text", "begin_initial", "begin_admission", "begin_digest",
               "claim_admission", "observe_context", "observe_ordinal", "observe_record", "observe_count", "observe_body",
               "observe_expansion", "observe_text", "observe_parent", "observe_digest"].contains(stage),
              let users = ComputerToolArgumentContract.exactInt64(value["userCount"]), (0...17).contains(users) else { return nil }
        var safe: [String: Any] = ["kind": "chatgpt_submission_v1", "action": action, "stage": stage, "userCount": users]
        for key in ["requestedSequence", "recordSequence"] {
            if value[key] is NSNull { safe[key] = NSNull(); continue }
            guard let number = ComputerToolArgumentContract.exactInt64(value[key]), (0...16).contains(number) else { return nil }
            safe[key] = number
        }
        for key in flags {
            guard let flag = firstUserDiagnosticBool(value[key]) else { return nil }; safe[key] = flag
        }
        guard let phase = value["recordPhase"] as? String,
              ["none", "prepared", "send_claimed", "verified", "unknown"].contains(phase) else { return nil }
        safe["recordPhase"] = phase
        let checkKeys = ["invocationClaimed", "invocationCurrent", "statePresent", "stateNotRevoked", "stateDocumentMatches",
                         "stateOwnerMatches", "stateCurrent", "globalOwnerMatches", "topFrame", "providerMatches",
                         "originMatches", "urlMatches", "firstMarkerMatches", "productProofVerified", "temporaryVerified", "modelChoiceMatches"]
        if value["contextChecks"] is NSNull {
            safe["contextChecks"] = NSNull()
        } else {
            guard let checks = value["contextChecks"] as? [String: Any], Set(checks.keys) == Set(checkKeys) else { return nil }
            var checked: [String: Any] = [:], stopped = false
            for key in checkKeys {
                if stopped {
                    guard checks[key] is NSNull else { return nil }; checked[key] = NSNull()
                } else {
                    guard let flag = firstUserDiagnosticBool(checks[key]) else { return nil }
                    checked[key] = flag
                    if !flag { stopped = true }
                }
            }
            guard stopped else { return nil }
            safe["contextChecks"] = checked
        }
        // This enlarged diagnostic-only bound accommodates sixteen nullable
        // checks; submission/body/request/journal limits are unchanged.
        guard let data = try? JSONSerialization.data(withJSONObject: safe, options: .sortedKeys), data.count <= 2_048 else { return nil }
        return String(decoding: data, as: UTF8.self)
    }

    static func sanitizedSubmissionNodeDiagnostic(_ raw: Any?) -> String? {
        let flags = ["rootSame", "bodySame", "oldRootConnected", "oldBodyConnected", "currentRootConnected",
                     "currentBodyConnected", "remountCertificatePresent", "projectedCanonicalMatches"]
        guard let value = raw as? [String: Any], Set(value.keys) == Set(flags + ["kind", "cause"]),
              value["kind"] as? String == "gemini_submission_nodes_v1",
              let cause = value["cause"] as? String,
              ["body_missing", "payload_type", "payload_limit", "physical_replaced"].contains(cause) else { return nil }
        var safe: [String: Any] = ["kind": "gemini_submission_nodes_v1", "cause": cause]
        for key in flags {
            guard let flag = firstUserDiagnosticBool(value[key]) else { return nil }; safe[key] = flag
        }
        if cause == "body_missing" {
            guard safe["currentBodyConnected"] as? Bool == false, safe["projectedCanonicalMatches"] as? Bool == false else { return nil }
        }
        if cause == "physical_replaced" {
            guard safe["rootSame"] as? Bool != true || safe["bodySame"] as? Bool != true else { return nil }
        }
        guard let data = try? JSONSerialization.data(withJSONObject: safe, options: .sortedKeys), data.count <= 960 else { return nil }
        return String(decoding: data, as: UTF8.self)
    }

    static func sanitizedSubmissionDigestDiagnostic(_ raw: Any?) -> String? {
        let flags = ["stateSame", "stateRevoked", "recordRetained", "parentRequired", "parentIntact",
                     "remountRequired", "remountIntact", "contextMatches", "rootCountMatches", "rootsSame",
                     "firstRootSame", "currentRootSame", "rootConnected", "bodyConnected", "bodySame",
                     "payloadAvailable", "payloadWithinLimit", "bodyTextUnchanged", "bodyCanonicalMatches",
                     "priorIntact", "digestMatches"]
        guard let value = raw as? [String: Any], Set(value.keys) == Set(flags + ["kind", "projectedLength"]),
              value["kind"] as? String == "gemini_submission_digest_v1",
              let length = ComputerToolArgumentContract.exactInt64(value["projectedLength"]),
              (0...180_201).contains(length) else { return nil }
        var safe: [String: Any] = ["kind": "gemini_submission_digest_v1", "projectedLength": length]
        for key in flags {
            guard let flag = firstUserDiagnosticBool(value[key]) else { return nil }; safe[key] = flag
        }
        let available = safe["payloadAvailable"] as? Bool == true
        let withinLimit = safe["payloadWithinLimit"] as? Bool == true
        guard available || length == 0,
              withinLimit == (available && length <= 180_200),
              withinLimit || (safe["bodyTextUnchanged"] as? Bool == false && safe["bodyCanonicalMatches"] as? Bool == false),
              safe["parentRequired"] as? Bool == true || safe["parentIntact"] as? Bool == true,
              safe["remountRequired"] as? Bool == true || safe["remountIntact"] as? Bool == true,
              let data = try? JSONSerialization.data(withJSONObject: safe, options: .sortedKeys), data.count <= 960 else { return nil }
        return String(decoding: data, as: UTF8.self)
    }

    /// The first refusal survives a discarded outer read, but supplies no proof.
    /// Each record remains below the existing unified logging message budget.
    static func submissionFirstFailureDiagnosticRecords(_ raw: Any?, current: Any?) -> [String]? {
        guard let value = raw as? [String: Any],
              Set(value.keys) == ["firstFailureKind", "stage", "action", "sequence", "digestDiagnostic"],
              value["firstFailureKind"] as? String == "gemini_submission_first_failure_v1",
              let stage = value["stage"] as? String,
              ["begin_digest", "claim_admission", "observe_record", "observe_parent", "observe_pending",
               "observe_count", "observe_body", "observe_text", "observe_digest", "observe_final"].contains(stage),
              let action = value["action"] as? String,
              ["inspect", "prepare", "insert", "sendReady", "submit", "verifyModel", "stop", "discoverModels",
               "selectModel", "modelDiagnostic", "enableTemporary"].contains(action),
              let sequence = ComputerToolArgumentContract.exactInt64(value["sequence"]), (1...10_000).contains(sequence),
              sanitizedSubmissionDiagnostic(current) != nil, let current = current as? [String: Any],
              ComputerToolArgumentContract.exactInt64(current["requestedSequence"]) == sequence,
              ComputerToolArgumentContract.exactInt64(current["recordSequence"]) == sequence else { return nil }
        let header: [String: Any] = ["firstFailureKind": "gemini_submission_first_failure_v1",
                                     "stage": stage, "action": action, "sequence": sequence]
        var records = [header]
        if !(value["digestDiagnostic"] is NSNull) {
            guard stage == "observe_digest", let safe = sanitizedSubmissionDigestDiagnostic(value["digestDiagnostic"]),
                  var digest = try? JSONSerialization.jsonObject(with: Data(safe.utf8)) as? [String: Any] else { return nil }
            digest.merge(header) { _, retained in retained }
            records.append(digest)
        }
        var encoded: [String] = []
        for record in records {
            guard let bytes = try? JSONSerialization.data(withJSONObject: record, options: .sortedKeys),
                  bytes.count <= 960 else { return nil }
            encoded.append(String(decoding: bytes, as: UTF8.self))
        }
        return encoded
    }

    static func sanitizedSubmissionBodyDiagnostic(_ raw: Any?) -> String? {
        let measurements = ["expectedLength", "innerTextLength", "textContentLength", "expectedLines", "innerTextLines",
                            "textContentLines", "firstMismatchIndex", "literalDOMLength", "innerTextExpectedOffset", "textContentExpectedOffset"]
        let counts = ["nodeCount", "paragraphCount", "brCount", "textNodeCount", "spanCount", "bodyChildElements"]
        let flags = ["innerTextMatches", "textContentMatches", "literalDOMAvailable", "literalDOMMatches",
                     "innerTextContainsExpected", "textContentContainsExpected"]
        let keys = Set(measurements + counts + flags + ["kind", "maximumDepth", "actualCategory", "expectedCategory", "literalDOMUnavailableReason"])
        guard let value = raw as? [String: Any], Set(value.keys) == keys,
              value["kind"] as? String == "gemini_submission_body_v1",
              let reason = value["literalDOMUnavailableReason"] as? String,
              ["none", "missing_body", "hidden", "inert", "control", "unsupported_markup", "length_budget", "node_budget", "depth_budget", "read_failure"].contains(reason)
        else { return nil }
        var safe: [String: Any] = ["kind": "gemini_submission_body_v1", "literalDOMUnavailableReason": reason]
        for key in ["actualCategory", "expectedCategory"] {
            guard let category = value[key] as? String,
                  ["linefeed", "carriage_return", "space", "quote", "bracket", "brace", "backslash", "other", "end"].contains(category) else { return nil }
            safe[key] = category
        }
        for (fields, maximum) in [(measurements, 180_201), (counts, 8_193), (["maximumDepth"], 65)] {
            for key in fields {
                guard let number = ComputerToolArgumentContract.exactInt64(value[key]), (0...Int64(maximum)).contains(number) else { return nil }
                safe[key] = number
            }
        }
        for key in flags {
            guard let flag = firstUserDiagnosticBool(value[key]) else { return nil }; safe[key] = flag
        }
        for prefix in ["innerText", "textContent"] {
            let contains = safe[prefix + "ContainsExpected"] as? Bool == true
            let matches = safe[prefix + "Matches"] as? Bool == true
            let offset = safe[prefix + "ExpectedOffset"] as? Int64
            guard contains == (offset != 180_201), !matches || contains && offset == 0 else { return nil }
        }
        guard !(safe["literalDOMAvailable"] as? Bool == false && safe["literalDOMMatches"] as? Bool == true),
              (safe["literalDOMAvailable"] as? Bool == true) == (reason == "none"),
              let data = try? JSONSerialization.data(withJSONObject: safe, options: .sortedKeys), data.count <= 2_048 else { return nil }
        return String(decoding: data, as: UTF8.self)
    }

    static func sanitizedHaikuFirstReadyReason(_ value: Any?) -> String? {
        guard let reason = value as? String, reason.utf8.count <= 18,
              ["editor_rendered", "editor_paragraph", "editor_node", "editor_text", "marker", "turn", "transcript",
               "picker", "prior_state", "row", "composer_pin", "picker_pin", "draft_binding", "composer_detached",
               "final_transcript"].contains(reason) else { return nil }
        return reason
    }

    private func logSubmissionFailure(_ session: Session, action: String, stage: SubmissionNativeStage, observed: [String: Any]) {
        guard session.usesSubmissionOwnership else { return }
        // Native Send is claimed before the click. These fields deliberately
        // distinguish that intent from a verified physical website submission.
        var context: [String: Any] = ["kind": "submission_native_v1", "action": action, "stage": stage.rawValue,
            "sequence": session.sequence, "confirmedUsers": session.confirmedUsers,
            "preparedSequence": session.preparedSubmission?.sequence ?? 0,
            "currentSequence": session.currentSubmission?.sequence ?? 0,
            "sendClaimed": session.submitted, "pending": session.pendingSubmission,
            "currentBodyVerified": session.currentSubmissionVerified,
            "capabilityMatches": observed["submissionOwnershipCapability"] as? String == Self.turnContinuationCapability,
            "proofPresent": observed["submissionProof"] != nil]
        if session.provider == .chatgpt { context["provider"] = "chatgpt" }
        if session.retainsClaudeTurn, action == "sendReady", stage == .adapterRejected,
           session.sequence == 0, session.confirmedUsers == 0, session.preparedSubmission?.sequence == 1,
           session.currentSubmission == nil, !session.submitted, !session.pendingSubmission,
           let reason = Self.sanitizedHaikuFirstReadyReason(observed["haikuFirstReadyReason"]) {
            context["haikuFirstReadyReason"] = reason
        }
        if let data = try? JSONSerialization.data(withJSONObject: context, options: .sortedKeys), data.count <= 1_024 {
            let encoded = String(decoding: data, as: UTF8.self)
            Self.inspectionLog.error("submissionNative \(encoded, privacy: .public)")
            #if DEBUG
            submissionDiagnosticsObserverForTesting?("submissionNative", encoded)
            #endif
        }
        if session.provider == .chatgpt {
            if let safe = Self.sanitizedChatSubmissionDiagnostic(observed["submissionDiagnostic"]) {
                Self.inspectionLog.error("submissionChatAdapter \(safe, privacy: .public)")
                #if DEBUG
                submissionDiagnosticsObserverForTesting?("submissionChatAdapter", safe)
                #endif
            }
            return
        }
        // The existing Gemini-only sidecars retain their schema and scope.
        if let safe = Self.sanitizedSubmissionDiagnostic(observed["submissionDiagnostic"]) {
            Self.inspectionLog.error("submissionAdapter \(safe, privacy: .public)")
            if let records = Self.submissionFirstFailureDiagnosticRecords(observed["submissionFirstFailure"],
                                                                          current: observed["submissionDiagnostic"]) {
                for record in records { Self.inspectionLog.error("submissionFirstFailure \(record, privacy: .public)") }
            }
            if (observed["submissionDiagnostic"] as? [String: Any])?["stage"] as? String == "observe_body",
               let nodes = Self.sanitizedSubmissionNodeDiagnostic(observed["submissionNodesDiagnostic"]) {
                Self.inspectionLog.error("submissionNodes \(nodes, privacy: .public)")
            }
            if (observed["submissionDiagnostic"] as? [String: Any])?["stage"] as? String == "observe_digest",
               let digest = Self.sanitizedSubmissionDigestDiagnostic(observed["submissionDigestDiagnostic"]) {
                Self.inspectionLog.error("submissionDigest \(digest, privacy: .public)")
            }
        }
        if let raw = observed["debugSubmissionStructure"] as? String,
           let records = Self.firstUserStructureDiagnosticRecords(raw, provider: .gemini, expectedReason: "submission_text") {
            logFirstUserStructure(records, sequence: session.sequence, isFailure: true)
        }
        if let safe = Self.sanitizedSubmissionBodyDiagnostic(observed["submissionBodyDiagnostic"]) {
            let data = Data(safe.utf8), id = UUID().uuidString
            let chunks = stride(from: 0, to: data.count, by: 512).map { offset in
                data.subdata(in: offset..<min(offset + 512, data.count)).base64EncodedString()
            }
            for (index, chunk) in chunks.enumerated() {
                Self.inspectionLog.error("submissionBody id=\(id, privacy: .public) part=\(index + 1)/\(chunks.count) base64=\(chunk, privacy: .public)")
            }
        }
    }

    private func rendererDiagnosticExpiry() -> Double? {
        #if DEBUG
        let defaults = rendererFailureDiagnosticDefaultsForTesting ?? UserDefaults.standard
        #else
        let defaults = UserDefaults.standard
        #endif
        let now = Date().timeIntervalSince1970
        guard let expiry = defaults.object(forKey: "ComputaRendererFailureDiagnosticExpiresAt") as? NSNumber,
              CFGetTypeID(expiry) != CFBooleanGetTypeID(), expiry.doubleValue.isFinite,
              expiry.doubleValue > now, expiry.doubleValue <= now + 600 else { return nil }
        return expiry.doubleValue
    }

    /// A second explicit arm permits one successful-response diagnostic. Its
    /// result is never response evidence; invalid or late data is discarded.
    /// Returns only whether a page read was dispatched, for native revalidation.
    private func captureArmedRendererSuccessDiagnostic(_ session: Session, deadline: ContinuousClock.Instant) async -> Bool {
        let key = "ComputaRendererSuccessDiagnosticExpiresAt"
        #if DEBUG
        let defaults = rendererFailureDiagnosticDefaultsForTesting ?? UserDefaults.standard
        #else
        let defaults = UserDefaults.standard
        #endif
        guard session.provider == .chatgpt, !session.isDiscovery, session.state == "complete",
              session.modelChoice != nil, session.modelSelectionVerified, !session.modelVerificationPending,
              session.selectionEvidence != nil,
              let expiry = rendererDiagnosticExpiry(),
              let successExpiry = defaults.object(forKey: key) as? NSNumber,
              CFGetTypeID(successExpiry) != CFBooleanGetTypeID(), successExpiry.doubleValue == expiry else { return false }
        defaults.removeObject(forKey: key)
        #if DEBUG
        let source = rendererFailureDiagnosticDefaultsForTesting == nil
            ? Self.rendererFailureDiagnosticScript() : rendererFailureDiagnosticSourceForTesting
        #else
        let source = Self.rendererFailureDiagnosticScript()
        #endif
        guard !Task.isCancelled, let generation = session.documentGeneration,
              let url = session.view.url, let script = source else { return false }
        let sequence = session.sequence
        let end = min(deadline, ContinuousClock.now + .milliseconds(500))
        func current() -> Bool {
            !Task.isCancelled && ContinuousClock.now < end && Date().timeIntervalSince1970 < expiry
                && rendererDiagnosticExpiry() == expiry && sessions[session.token] === session
                && browser.webView(for: session.tabID) === session.view
                && browser.documentGeneration(for: session.tabID) == generation
                && session.view.url == url && session.state == "complete" && session.sequence == sequence
                && session.currentSubmissionVerified && !session.pendingSubmission
                && session.currentSubmission?.sequence == sequence
        }
        guard current() else { return false }
        let result = EmbeddedScriptResult()
        let data: Data
        do {
            data = try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { continuation in
                    result.install(continuation)
                    result.setTimeout(Task { @MainActor in
                        do { try await Task.sleep(until: end, clock: .continuous) }
                        catch { return }
                        result.complete(.failure(Failure.pageUnavailable))
                    })
                    session.view.callAsyncJavaScript(script, arguments: ["input": [
                        "mode": "regex", "expectedURL": url.absoluteString,
                        "expectedUserCount": sequence, "expectedResponseCount": session.baseline + 1,
                        "expectedExpiryUnixSeconds": expiry]], in: nil, in: .page) { reply in
                        guard case .success(let raw) = reply,
                              let safe = Self.sanitizedRendererSuccessDiagnostic(raw),
                              let encoded = try? JSONSerialization.data(withJSONObject: safe, options: [.sortedKeys]) else {
                            result.complete(.failure(Failure.pageUnavailable)); return
                        }
                        result.complete(.success(encoded))
                    }
                }
            } onCancel: { result.complete(.failure(CancellationError())) }
        } catch { return true }
        guard current(), let projection = try? JSONSerialization.jsonObject(with: data),
              let sessionID = UUID(uuidString: session.token) else { return true }
        let captureID = UUID()
        let record: [String: Any] = ["version": 1, "kind": "verified_response_regex",
            "captureID": captureID.uuidString, "sessionID": sessionID.uuidString,
            "documentGeneration": generation.uuidString, "sequence": sequence,
            "capturedAt": ISO8601DateFormatter().string(from: Date()), "projection": projection]
        guard let encoded = try? JSONSerialization.data(withJSONObject: record, options: [.sortedKeys]),
              encoded.count <= 4_096 else { return true }
        #if DEBUG
        if let sink = rendererFailureDiagnosticSinkForTesting { sink(encoded); return true }
        #endif
        if Self.saveRendererFailureDiagnostic(encoded, captureID: captureID) {
            Self.inspectionLog.notice("rendererSuccessDiagnostic version=1 status=saved captureID=\(captureID.uuidString, privacy: .public)")
        }
        return true
    }

    nonisolated static func sanitizedRendererSuccessDiagnostic(_ raw: Any?) -> [String: Any]? {
        guard let value = raw as? [String: Any], Set(value.keys) == ["version", "status", "regex"],
              let version = value["version"] as? NSNumber, CFGetTypeID(version) != CFBooleanGetTypeID(),
              version.doubleValue == 1, value["status"] as? String == "regex_captured",
              let regex = value["regex"], validRendererRegexDiagnostic(regex) else { return nil }
        return value
    }

    /// Explicitly armed, single-use troubleshooting only. This projection is
    /// never response evidence and cannot change the error or recovery outcome.
    private func captureArmedRendererFailureDiagnostic(_ session: Session, deadline: ContinuousClock.Instant) async {
        let key = "ComputaRendererFailureDiagnosticExpiresAt"
        #if DEBUG
        let defaults = rendererFailureDiagnosticDefaultsForTesting ?? UserDefaults.standard
        #else
        let defaults = UserDefaults.standard
        #endif
        guard let expiry = rendererDiagnosticExpiry() else { return }
        // Consume only after the caller's completed response and model proof.
        defaults.removeObject(forKey: key)
        #if DEBUG
        let source = rendererFailureDiagnosticDefaultsForTesting == nil
            ? Self.rendererFailureDiagnosticScript() : rendererFailureDiagnosticSourceForTesting
        #else
        let source = Self.rendererFailureDiagnosticScript()
        #endif
        guard !Task.isCancelled, let generation = session.documentGeneration,
              let url = session.view.url, let script = source else { return }
        let end = min(deadline, ContinuousClock.now + .milliseconds(500))
        func current() -> Bool {
            !Task.isCancelled && ContinuousClock.now < end && sessions[session.token] === session
                && browser.webView(for: session.tabID) === session.view
                && browser.documentGeneration(for: session.tabID) == generation
                && session.view.url == url && session.currentSubmissionVerified && !session.pendingSubmission
        }
        guard current() else { return }
        let result = EmbeddedScriptResult()
        let data: Data
        do {
            data = try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { continuation in
                    result.install(continuation)
                    result.setTimeout(Task { @MainActor in
                        do { try await Task.sleep(until: end, clock: .continuous) }
                        catch { return }
                        result.complete(.failure(Failure.pageUnavailable))
                    })
                    session.view.callAsyncJavaScript(script, arguments: ["input": [
                        "expectedURL": url.absoluteString, "expectedUserCount": session.sequence,
                        "expectedResponseCount": session.baseline + 1]], in: nil, in: .page) { reply in
                        guard case .success(let raw) = reply,
                              let safe = Self.sanitizedRendererStateDiagnostic(raw),
                              let encoded = try? JSONSerialization.data(withJSONObject: safe, options: [.sortedKeys]),
                              encoded.count <= 16_384 else {
                            result.complete(.failure(Failure.pageUnavailable)); return
                        }
                        result.complete(.success(encoded))
                    }
                }
            } onCancel: { result.complete(.failure(CancellationError())) }
        } catch {
            Self.inspectionLog.notice("rendererStateDiagnostic version=1 status=unavailable")
            return
        }
        guard current(), let projection = try? JSONSerialization.jsonObject(with: data),
              let sessionID = UUID(uuidString: session.token) else { return }
        let captureID = UUID()
        var record: [String: Any] = ["version": 1, "captureID": captureID.uuidString,
            "sessionID": sessionID.uuidString, "sequence": session.sequence,
            "capturedAt": ISO8601DateFormatter().string(from: Date()), "projection": projection]
        if let work = session.rendererWorkDiagnostic, work.generation == generation,
           work.sequence == session.sequence, work.expiry == expiry {
            record["work"] = work.value
        }
        // Work timing must never crowd out the original renderer evidence.
        if let encoded = try? JSONSerialization.data(withJSONObject: record, options: [.sortedKeys]), encoded.count > 16_384 {
            record.removeValue(forKey: "work")
        }
        guard let encoded = try? JSONSerialization.data(withJSONObject: record, options: [.sortedKeys]), encoded.count <= 16_384 else { return }
        #if DEBUG
        if let sink = rendererFailureDiagnosticSinkForTesting { sink(encoded); return }
        #endif
        guard Self.saveRendererFailureDiagnostic(encoded, captureID: captureID) else { return }
        Self.inspectionLog.notice("rendererStateDiagnostic version=1 status=saved captureID=\(captureID.uuidString, privacy: .public)")
    }

    nonisolated static func sanitizedRendererWorkDiagnostic(_ raw: Any?) -> [String: Any]? {
        func number(_ raw: Any?, maximum: Double, integral: Bool = false) -> Double? {
            guard let numeric = raw as? NSNumber, CFGetTypeID(numeric) != CFBooleanGetTypeID() else { return nil }
            let value = numeric.doubleValue
            guard value.isFinite, value >= 0, value <= maximum, !integral || value.rounded() == value else { return nil }
            return value
        }
        func summary(_ raw: Any) -> Bool {
            guard let tuple = raw as? [Any], tuple.count == 3,
                  let count = number(tuple[0], maximum: 4_096, integral: true),
                  let total = number(tuple[1], maximum: 1e9),
                  let maximum = number(tuple[2], maximum: 600_000), maximum <= total else { return false }
            return count > 0 || total == 0 && maximum == 0
        }
        guard let value = raw as? [String: Any],
              Set(value.keys) == Set(["version", "invocationCount", "stages", "slowSpans", "saturated"] + (value["regex"] == nil ? [] : ["regex"])),
              number(value["version"], maximum: 1, integral: true) == 1,
              number(value["invocationCount"], maximum: 256, integral: true) != nil,
              let stages = value["stages"] as? [Any], stages.count == 13, stages.allSatisfy(summary),
              let spans = value["slowSpans"] as? [[Any]], spans.count <= 8,
              let saturated = value["saturated"] as? NSNumber, CFGetTypeID(saturated) == CFBooleanGetTypeID(),
              spans.allSatisfy({ span in
                  guard span.count == 3, number(span[0], maximum: 12, integral: true) != nil,
                        number(span[1], maximum: 1e15) != nil,
                        let duration = number(span[2], maximum: 600_000), duration >= 10 else { return false }
                  return true
              }), value["regex"].map(validRendererRegexDiagnostic) ?? true, JSONSerialization.isValidJSONObject(value),
              let encoded = try? JSONSerialization.data(withJSONObject: value), encoded.count <= 4_096 else { return nil }
        return value
    }

    nonisolated static func sanitizedRendererStateDiagnostic(_ raw: Any) -> [String: Any]? {
        func keys(_ value: [String: Any], _ expected: [String]) -> Bool { Set(value.keys) == Set(expected) }
        func integer(_ value: Any?, _ range: ClosedRange<Int>) -> Bool {
            guard let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID(),
                  number.doubleValue.isFinite, number.doubleValue.rounded() == number.doubleValue else { return false }
            return number.doubleValue >= Double(range.lowerBound) && number.doubleValue <= Double(range.upperBound)
        }
        func boolean(_ value: Any?) -> Bool { value.map { CFGetTypeID($0 as CFTypeRef) == CFBooleanGetTypeID() } == true }
        func nullableBoolean(_ value: Any?) -> Bool { value is NSNull || boolean(value) }
        let stages: Set<String> = ["host_error", "invalid_payload", "payload_too_large", "runtime_error", "callback_error",
            "frame_load_error", "frame_timeout", "protocol_mismatch", "worker_start_error", "worker_timeout", "messenger_error", "other"]
        func stage(_ value: Any?) -> Bool { value is NSNull || (value as? String).map(stages.contains) == true }
        guard let value = raw as? [String: Any], integer(value["version"], 1...1), let status = value["status"] as? String else { return nil }
        if status == "unavailable" {
            let reasons: Set<String> = ["committed_runner_snapshot_missing", "context_mismatch", "copy_ambiguous", "copy_budget", "copy_missing",
                "dom_budget", "dom_property_budget", "failure_body_mismatch", "failure_shape_mismatch", "fiber_cycle", "fiber_missing_or_ambiguous",
                "message_scope_mismatch", "read_failed", "response_busy", "runner_ambiguous", "state_changed"]
            guard keys(value, ["version", "status", "reason"]), let reason = value["reason"] as? String, reasons.contains(reason) else { return nil }
            return value
        }
        let capturedKeys = ["version", "status", "ancestorDepth", "snapshotVersion", "treeIsNull", "error", "lifecycle", "runnerDisposed", "frame"]
        let optionalKeys = ["startup", "regex"].filter { value[$0] != nil }
        guard status == "captured", keys(value, capturedKeys + optionalKeys),
              integer(value["ancestorDepth"], 0...15), integer(value["snapshotVersion"], 1...1_000_000),
              boolean(value["treeIsNull"]), value["treeIsNull"] as? Bool == true, nullableBoolean(value["runnerDisposed"]),
              let error = value["error"] as? [String: Any], keys(error, ["name", "message", "messageTruncated", "publicStack", "stage"]),
              let name = error["name"] as? String, name.range(of: #"\A[A-Za-z][A-Za-z0-9_]{0,63}\z"#, options: .regularExpression) != nil,
              boolean(error["messageTruncated"]), stage(error["stage"]),
              let stack = error["publicStack"] as? String, stack.utf8.count <= 512,
              let lifecycle = value["lifecycle"] as? [String: Any],
              keys(lifecycle, ["failureStage", "frameReady", "frameRecovering", "workerReady", "firstSnapshotSucceeded"]), stage(lifecycle["failureStage"]),
              ["frameReady", "frameRecovering", "workerReady", "firstSnapshotSucceeded"].allSatisfy({ nullableBoolean(lifecycle[$0]) }),
              let frame = value["frame"] as? [String: Any],
              keys(frame, ["readyResolved", "disposed", "retired", "retriedPreReadyFrame", "moduleErrorPresent", "policyDenied"]),
              ["readyResolved", "disposed", "retired", "retriedPreReadyFrame", "policyDenied"].allSatisfy({ nullableBoolean(frame[$0]) }),
              boolean(frame["moduleErrorPresent"]) else { return nil }
        if let message = error["message"] as? String {
            guard message.utf8.count <= 512, !message.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) else { return nil }
        } else if !(error["message"] is NSNull) { return nil }
        let frames = stack.isEmpty ? [] : stack.components(separatedBy: "\n")
        let publicFrame = #"\Ahttps://(?:chatgpt\.com/cdn/assets/(?:async/)?[0-9]{1,6}\.[0-9a-f]{10}\.js|cdn\.platform\.openai\.com/deployments/dil/v[A-Za-z0-9._-]{1,80}/[A-Za-z0-9._-]{1,128}\.(?:js|html)):[0-9]{1,7}:[0-9]{1,7}\z"#
        guard frames.count <= 4, frames.allSatisfy({ $0.range(of: publicFrame, options: .regularExpression) != nil }) else { return nil }
        if let startup = value["startup"], !validRendererStartupDiagnostic(startup) { return nil }
        if let regex = value["regex"], !validRendererRegexDiagnostic(regex) { return nil }
        return value
    }

    /// Optional troubleshooting attribution: hashes and public code locations
    /// only. Neither regex source nor its input may cross this boundary.
    nonisolated static func validRendererRegexDiagnostic(_ raw: Any) -> Bool {
        func number(_ raw: Any?, maximum: Double, minimum: Double = 0, integral: Bool = false) -> Bool {
            guard let numeric = raw as? NSNumber, CFGetTypeID(numeric) != CFBooleanGetTypeID() else { return false }
            let value = numeric.doubleValue
            return value.isFinite && value >= minimum && value <= maximum && (!integral || value.rounded() == value)
        }
        let reasons: Set<String> = ["active", "expired", "pagehide", "limit", "replaced"]
        guard let value = raw as? [String: Any],
              Set(value.keys) == ["version", "stopReason", "records", "callCount", "totalDurationMs", "maxDurationMs", "saturated"],
              number(value["version"], maximum: 3, minimum: 3, integral: true),
              number(value["callCount"], maximum: 1_000_000, integral: true),
              number(value["totalDurationMs"], maximum: 1e9), number(value["maxDurationMs"], maximum: 600_000),
              let total = value["totalDurationMs"] as? NSNumber, let maximum = value["maxDurationMs"] as? NSNumber,
              maximum.doubleValue <= total.doubleValue,
              (value["callCount"] as? NSNumber)?.intValue != 0 || total.doubleValue == 0 && maximum.doubleValue == 0,
              let saturated = value["saturated"] as? NSNumber, CFGetTypeID(saturated) == CFBooleanGetTypeID(),
              let reason = value["stopReason"] as? String, reasons.contains(reason),
              let records = value["records"] as? [[String: Any]], records.count <= 4 else { return false }
        let publicFrame = #"\Ahttps://(?:chatgpt\.com/cdn/assets/(?:async/)?[0-9]{1,6}\.[0-9a-f]{10}\.js|cdn\.platform\.openai\.com/deployments/dil/v[A-Za-z0-9._-]{1,80}/[A-Za-z0-9._-]{1,128}\.(?:js|html)):[0-9]{1,7}:[0-9]{1,7}\z"#
        let valid = records.allSatisfy { record in
            guard Set(record.keys) == ["kind", "sampleCallCount", "patternHash", "patternLength", "inputLength", "flags", "startEpochMs", "durationMs", "publicStack"],
                  let kind = record["kind"] as? String, ["slow", "periodic"].contains(kind),
                  number(record["sampleCallCount"], maximum: 1_000_000, minimum: 1, integral: true),
                  let sample = record["sampleCallCount"] as? NSNumber, let count = value["callCount"] as? NSNumber,
                  sample.intValue <= count.intValue,
                  kind == "slow" || [250_000, 500_000, 750_000, 1_000_000].contains(sample.intValue),
                  let hash = record["patternHash"] as? String, hash.range(of: #"\A[0-9a-f]{8}\z"#, options: .regularExpression) != nil,
                  number(record["patternLength"], maximum: 16_384, integral: true),
                  record["inputLength"] is NSNull || number(record["inputLength"], maximum: 1e9, integral: true),
                  let flags = record["flags"] as? String, flags.range(of: #"\Ad?g?i?m?s?u?v?y?\z"#, options: .regularExpression) != nil,
                  !(flags.contains("u") && flags.contains("v")),
                  number(record["startEpochMs"], maximum: 1e15),
                  number(record["durationMs"], maximum: 600_000, minimum: kind == "slow" ? 100 : 0),
                  let stack = record["publicStack"] as? String, stack.utf8.count <= 256 else { return false }
            let frames = stack.isEmpty ? [] : stack.components(separatedBy: "\n")
            return frames.count <= 2 && frames.allSatisfy { $0.range(of: publicFrame, options: .regularExpression) != nil }
        }
        guard valid, JSONSerialization.isValidJSONObject(value),
              let encoded = try? JSONSerialization.data(withJSONObject: value), encoded.count <= 2_304 else { return false }
        return true
    }

    /// A finite startup trace is troubleshooting data only. Never accept site
    /// payloads, URLs, free-form messages, or object identifiers in this channel.
    nonisolated static func validRendererStartupDiagnostic(_ raw: Any) -> Bool {
        func number(_ raw: Any?, maximum: Double, integral: Bool = false) -> Bool {
            guard let numeric = raw as? NSNumber, CFGetTypeID(numeric) != CFBooleanGetTypeID() else { return false }
            let value = numeric.doubleValue
            return value.isFinite && value >= 0 && value <= maximum && (!integral || value.rounded() == value)
        }
        guard let value = raw as? [String: Any], Set(value.keys) == ["version", "events", "dropped"],
              number(value["version"], maximum: 1, integral: true), (value["version"] as? NSNumber)?.intValue == 1,
              number(value["dropped"], maximum: 1_000_000, integral: true),
              let events = value["events"] as? [[String: Any]], events.count <= 64 else { return false }
        let realms: Set<String> = ["bootstrap", "iframe", "worker"]
        let operations: Set<String> = ["observer_bootstrap", "module_load", "module_resource", "module_entry", "frame_ready", "manager_create",
            "worker_create", "worker_control", "worker_module", "harden_worker", "runner_create", "worker_ready", "snapshot_post", "snapshot_receive",
            "snapshot_forward", "error", "visibility", "event_loop", "frame_probe", "health_probe", "request_timer", "recovery", "quarantine", "worker_stop", "runner_dispose"]
        let phases: Set<String> = ["begin", "returned", "threw", "reported_error", "sent", "received", "acknowledged", "resolved", "rejected",
            "armed", "paused", "rearmed", "cancelled", "fired", "ignored", "decision"]
        let errorNames: Set<String> = ["Error", "TypeError", "RangeError", "SyntaxError", "ReferenceError", "URIError", "EvalError", "AggregateError", "unknown"]
        let reasons: Set<String> = ["bundle_evaluation", "clear_all", "control_unavailable", "csp_violation", "disposed", "document_state",
            "execution_finished", "execution_started", "overflow", "restore_transport", "runner_module_exception", "session_restart",
            "source_changed", "stale_generation", "startup_exhausted", "startup_retry", "target_requested", "timing_unavailable",
            "uncaught_error", "unhandled_rejection", "worker_restart", "runner_module_script_error", "other_script_error", "status_unavailable",
            "timing_ambiguous", "timing_missing"]
        let timingKeys: Set<String> = ["localTimeMs", "timeOriginMs", "elapsedMs", "budgetMs"]
        let generationKeys: Set<String> = ["workerGeneration", "sessionGeneration", "startupAttempt"]
        let required: Set<String> = ["realm", "operation", "phase"]
        let allowed = required.union(timingKeys).union(generationKeys).union(["artifactId", "errorName", "reason"])
        let valid = events.allSatisfy { event in
            guard required.isSubset(of: Set(event.keys)), Set(event.keys).isSubset(of: allowed),
                  let realm = event["realm"] as? String, realms.contains(realm),
                  let operation = event["operation"] as? String, operations.contains(operation),
                  let phase = event["phase"] as? String, phases.contains(phase) else { return false }
            for key in timingKeys where event[key] != nil { if !number(event[key], maximum: 1e15) { return false } }
            for key in generationKeys where event[key] != nil { if !number(event[key], maximum: 1_000_000, integral: true) { return false } }
            if let raw = event["artifactId"] {
                guard let artifact = raw as? String, artifact.range(of: #"\A[A-Za-z0-9_-]{8,64}\z"#, options: .regularExpression) != nil else { return false }
            }
            if let raw = event["errorName"] { guard let name = raw as? String, errorNames.contains(name) else { return false } }
            if let raw = event["reason"] { guard let reason = raw as? String, reasons.contains(reason) else { return false } }
            return true
        }
        guard valid, JSONSerialization.isValidJSONObject(value),
              let encoded = try? JSONSerialization.data(withJSONObject: value), encoded.count <= 10_240 else { return false }
        return true
    }

    private static func saveRendererFailureDiagnostic(_ data: Data, captureID: UUID) -> Bool {
        let manager = FileManager.default
        guard let support = manager.urls(for: .applicationSupportDirectory, in: .userDomainMask).first else { return false }
        let directory = support.appendingPathComponent("ComputaRendererFailureDiagnostic", isDirectory: true)
        do {
            try manager.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            let attributes = try manager.attributesOfItem(atPath: directory.path)
            guard attributes[.type] as? FileAttributeType == .typeDirectory,
                  (attributes[.ownerAccountID] as? NSNumber)?.uint32Value == geteuid() else { return false }
            try manager.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)
            let path = directory.appendingPathComponent(captureID.uuidString + ".json").path
            let descriptor = Darwin.open(path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0o600)
            guard descriptor >= 0 else { return false }
            defer { Darwin.close(descriptor) }
            let written = data.withUnsafeBytes { bytes in Darwin.write(descriptor, bytes.baseAddress, bytes.count) }
            guard written == data.count else { try? manager.removeItem(atPath: path); return false }
            return true
        } catch { return false }
    }

    private static func rendererFailureDiagnosticScript() -> String? {
        #if SWIFT_PACKAGE
        let bundles = [Bundle.module, Bundle.main]
        #else
        let bundles = [Bundle.main]
        #endif
        for bundle in bundles {
            if let url = bundle.url(forResource: "chatgpt-renderer-failure-diagnostic", withExtension: "js", subdirectory: "BrowserModels"),
               let source = try? String(contentsOf: url, encoding: .utf8), source.utf8.count <= 32_768 { return source }
        }
        return nil
    }

    private func script(for provider: Provider) -> String? {
        if let script = scripts[provider] { return script }
        guard let script = Self.loadScript(provider: provider) else { return nil }
        scripts[provider] = script
        return script
    }

    private func observationDiagnosticScript() -> String? {
        if let source = observationDiagnosticSource { return source }
        #if SWIFT_PACKAGE
        let bundles = [Bundle.module, Bundle.main]
        #else
        let bundles = [Bundle.main]
        #endif
        for bundle in bundles {
            if let url = bundle.url(forResource: "chatgpt-observation-diagnostic", withExtension: "js", subdirectory: "BrowserModels"),
               let source = try? String(contentsOf: url, encoding: .utf8), source.utf8.count <= 32_768 {
                observationDiagnosticSource = source
                return source
            }
        }
        return nil
    }

    private static func loadScript(provider: Provider) -> String? {
        #if SWIFT_PACKAGE
        let bundles = [Bundle.module, Bundle.main]
        #else
        let bundles = [Bundle.main]
        #endif
        for bundle in bundles {
            if let url = bundle.url(forResource: provider.rawValue, withExtension: "js", subdirectory: "BrowserModels"),
               let source = try? String(contentsOf: url, encoding: .utf8) { return source }
        }
        return nil
    }
}

/// Post-Send diagnostic events only. Native and server epochs are distinct:
/// nativeTurn starts at the existing turnStarted; serverAcknowledged starts
/// after Send's existing callback. Join only exact session/sequence IDs, plus
/// the server's native inference ID and OSLog time. No event grants authority.
/// Elapsed marks share an epoch and are not additive phase durations. End
/// events also record a throwing scope's exit; they do not assert success.
struct WebsiteResponseProfile: Sendable {
    @TaskLocal static var cleanup: WebsiteResponseProfile?
    enum Source: String, Sendable, Codable, CaseIterable { case nativeTurn, serverAcknowledged }
    enum Phase: String, Sendable, Codable, CaseIterable {
        case firstPositive, firstCompletionCandidate, quietDeadlineReady
        case completionCandidateArmed, completionCandidateLost, candidateResponseChanged, quietWaitStarted, quietWaitFinished
        case finalFullInspectStart, finalFullInspectEnd, transportComplete
        case cleanupOwnershipInspectStart, cleanupOwnershipInspectEnd, physicalClose, cookieSettleStart, cookieSettleEnd
        case serverSendAcknowledged, codecStart, codecEnd
        case submissionEvidenceStart, submissionEvidenceEnd, completionEvidenceStart, completionEvidenceEnd
        case encodeStart, encoded, cleanupReceiptDone, inferenceReturnReady, httpWriteStart, httpWriteEnd
        case cleanupPersistStart, cleanupPersistEnd, cleanupReleaseStart, cleanupReleaseEnd, cleanupObserverStart, cleanupObserverEnd

        var source: Source {
            switch self {
            case .firstPositive, .firstCompletionCandidate, .quietDeadlineReady, .finalFullInspectStart, .finalFullInspectEnd,
                 .completionCandidateArmed, .completionCandidateLost, .candidateResponseChanged, .quietWaitStarted, .quietWaitFinished,
                 .transportComplete, .cleanupOwnershipInspectStart, .cleanupOwnershipInspectEnd, .physicalClose,
                 .cookieSettleStart, .cookieSettleEnd: .nativeTurn
            default: .serverAcknowledged
            }
        }
    }
    struct Event: Encodable, Equatable {
        let version: Int
        let source: Source
        let phase: Phase
        let sessionID: UUID
        let sequence: Int
        let inferenceID: UUID?
        let elapsedMs: Int
    }
    private static let log = Logger(subsystem: "com.ahmedelamin.LocalCodex", category: "WebsiteInference")
    private let source: Source
    private let sessionID: UUID
    private let sequence: Int
    private let inferenceID: UUID?
    private let started: ContinuousClock.Instant

    static func begin(source: Source, sessionToken: String, sequence: Int, inferenceID: UUID? = nil,
                      started: ContinuousClock.Instant = .now) -> Self? {
        guard let sessionID = UUID(uuidString: sessionToken), (1...16).contains(sequence),
              (source == .nativeTurn ? inferenceID == nil : inferenceID != nil) else { return nil }
        return Self(source: source, sessionID: sessionID, sequence: sequence, inferenceID: inferenceID, started: started)
    }

    /// Cleanup can inherit a different inference's TaskLocal through callbacks.
    /// Filter diagnostics only; a mismatch must never skip or alter cleanup.
    func matchingCleanup(sessionToken: String, sequence: Int, inferenceID: UUID) -> Self? {
        guard source == .serverAcknowledged, UUID(uuidString: sessionToken) == sessionID,
              sequence == self.sequence, inferenceID == self.inferenceID else { return nil }
        return self
    }

    static func milliseconds(_ value: Duration) -> Int {
        let parts = value.components
        return Int(max(0, min(600_000, Double(parts.seconds) * 1_000 + Double(parts.attoseconds) / 1e15)))
    }

    func event(_ phase: Phase, at now: ContinuousClock.Instant = .now) -> Event? {
        guard phase.source == source else { return nil }
        return Event(version: 1, source: source, phase: phase, sessionID: sessionID,
                     sequence: sequence, inferenceID: inferenceID, elapsedMs: Self.milliseconds(now - started))
    }

    func mark(_ phase: Phase) {
        guard let event = event(phase) else { return }
        let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]
        guard let data = try? encoder.encode(event), let encoded = String(data: data, encoding: .utf8) else { return }
        Self.log.notice("websiteResponse structure=\(encoded, privacy: .public)")
    }
}

/// WebKit can finish after timeout/cancellation. Only serialized bytes cross tasks,
/// and a late callback never resumes a continuation twice or replays an action.
final class EmbeddedScriptResult: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<Data, Error>?
    private var completed: Result<Data, Error>?
    private var timeout: Task<Void, Never>?

    var isPending: Bool {
        lock.lock(); defer { lock.unlock() }
        return completed == nil
    }

    func install(_ value: CheckedContinuation<Data, Error>) {
        lock.lock()
        if let completed { lock.unlock(); value.resume(with: completed) }
        else { continuation = value; lock.unlock() }
    }

    func setTimeout(_ task: Task<Void, Never>) {
        lock.lock()
        if completed != nil { lock.unlock(); task.cancel() }
        else { timeout = task; lock.unlock() }
    }

    func complete(_ value: Result<Data, Error>) {
        lock.lock()
        guard completed == nil else { lock.unlock(); return }
        completed = value
        let pending = continuation; continuation = nil
        let timer = timeout; timeout = nil
        lock.unlock()
        timer?.cancel()
        pending?.resume(with: value)
    }
}
