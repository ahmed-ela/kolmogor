import Foundation
import CryptoKit
import CoreFoundation

/// The browser is a model transport. It never owns a tool or executes
/// an action: validated function calls return to the existing App Server loop.
enum WebModelResponseCodec {
    static let maximumPromptBytes = 160 * 1_024
    // Local body admission against the observed 8,000-token website ceiling.
    // The reserve covers unmeasured website framing/output; this is neither a
    // provider quota guarantee nor a reason to truncate history or retry Send.
    static let groqMaximumBodyTokens = 6_000
    static let groqReservedTokens = 2_000

    static func groqPromptBudgetUsesExactTokenizer(model: String) -> Bool {
        guard let choice = WebsiteModelCatalog.choice(for: model), choice.provider == "groq" else { return false }
        return ["openai/gpt-oss-120b", "openai/gpt-oss-20b", "qwen/qwen3.8-27b"].contains(choice.key)
    }

    @discardableResult
    static func validateGroqPromptBudget(model: String, prompt: String) throws -> Int? {
        guard LocalModelCatalog.webProvider(for: model) == "groq" else { return nil }
        guard groqPromptBudgetUsesExactTokenizer(model: model) else {
            // Unknown choices and an unpinned website default retain the
            // conservative byte allowance; they cannot borrow another tokenizer.
            let bytes = prompt.utf8.count
            guard bytes <= groqMaximumBodyTokens else {
                throw Failure.groqPromptByteBudgetExceeded(actualBytes: bytes, maximumBytes: groqMaximumBodyTokens,
                                                          reservedTokens: groqReservedTokens)
            }
            return bytes
        }
        let count: Int
        do {
            if WebsiteModelCatalog.choice(for: model)?.key == "qwen/qwen3.8-27b" {
                count = try QwenBodyTokenCounter.tokenCount(prompt)
            } else {
                count = try GroqBodyTokenCounter.tokenCount(prompt)
            }
        }
        catch is CancellationError { throw CancellationError() }
        catch { throw Failure.groqTokenCounterUnavailable }
        guard count <= groqMaximumBodyTokens else {
            throw Failure.groqPromptBudgetExceeded(actualTokens: count, maximumTokens: groqMaximumBodyTokens,
                                                  reservedTokens: groqReservedTokens)
        }
        return count
    }

    struct Request: Sendable {
        let model: String
        let singleActionRelay: Bool
        /// Provider-derived transport policy, never model-authored reply text.
        let requiresEmbeddedEnvelope: Bool
        let stream: Bool
        let prompt: String
        let promptStatistics: WebsitePromptProjection.Statistics
        let runtimeInstructions: String
        let currentUserInstructions: String
        /// Derived from validated original definitions; native admission supplies state.
        let requiresBrowserToolAvailability: Bool
        let toolCatalogDiagnostic: ToolCatalogDiagnostic
        let geminiFlashLiteRepairDiagnostic: GeminiFlashLiteRepairDiagnostic?
        /// Content-free facts for the final validated Groq loader projection only.
        let groqToolDiscoveryDiagnostic: GroqToolDiscoveryDiagnostic?
        let offeredToolNames: Set<String>
        let customToolNames: Set<String>
        /// Admitted current native custom definitions, never reply-authored aliases.
        fileprivate let declaredCustomFunctionSchemas: [String: String]
        fileprivate let limitsWebsiteCallsToOne: Bool
        /// Available only for an exact registered native Groq schema loader.
        /// The server owns selection state; page/model data cannot create it.
        let groqToolCatalogSeed: GroqToolCatalog.Seed?
        /// Exact registered reader, offered and allowed for THIS response only.
        /// Native scope/issued-call/publication checks remain server-owned.
        let groqHistoryReaderName: String?
        /// Only a chosen, fully budget-admitted request may publish this plan.
        /// Count-only previews carry no plan, even when they render references.
        let groqHistoryPlan: GroqContextManifestProjector.Plan?
        let groqHistoryPreviewOnly: Bool
        /// Native registered-history choice AND the exact currently allowed
        /// reader are required. This is never decoded from HTTP/model JSON.
        fileprivate let compactGroqCallIDs: Bool
        /// The same immutable native-profile predicate drives compact call IDs
        /// and known permission presentation. It grants no action/permission.
        var usesNativeGroqHistoryPresentation: Bool { compactGroqCallIDs }
        fileprivate let tools: [String: OfferedTool]
        fileprivate let toolPolicy: ToolPolicy
        fileprivate let parallelToolCalls: Bool
        fileprivate let maximumToolCalls: Int?
        /// Serialized storage keeps the request safely transferable across the
        /// server actor while preserving the standard response configuration.
        fileprivate let responseConfiguration: Data
        /// Private, lossless admission input, before presentation-only tool
        /// filtering. Continuations must also reject changes to hidden tools.
        let continuationRequest: Data
    }

    fileprivate struct OfferedTool: Sendable {
        let name: String
        let namespace: String?
        let isCustom: Bool
        let browserReadMode: ComputaModelToolCatalog.BrowserReadMode?
        let nativeBrowserBit: UInt16
    }

    fileprivate struct ToolPolicy: Sendable {
        let allowedNames: Set<String>
        let requiresCall: Bool
        let mode: ToolCatalogDiagnostic.Choice
    }

    /// Fixed facts about the patch capability and trusted instructions. No
    /// request values, tool arguments or history are retained by the diagnostic.
    struct GeminiFlashLiteRepairDiagnostic: Equatable, Sendable {
        let patchDeclared: Bool
        let patchOffered: Bool
        let patchAllowed: Bool
        let patchInFrame: Bool
        let repairInstructions: Bool

        var logFields: String {
            "patchDeclared=\(patchDeclared) patchOffered=\(patchOffered) patchAllowed=\(patchAllowed) patchInFrame=\(patchInFrame) repairInstructions=\(repairInstructions)"
        }

        fileprivate static func patchNames(in tools: [String: OfferedTool]) -> Set<String> {
            Set(["apply_patch", "functions.apply_patch"].filter { tools[$0]?.isCustom == true })
        }

        fileprivate static func hasPatchSchema(in renderedJSON: String) -> Bool {
            guard let object = try? JSONSerialization.jsonObject(with: Data(renderedJSON.utf8)) as? [String: Any],
                  let tools = object["tools"] as? [[String: Any]] else { return false }
            func isPatch(_ tool: [String: Any]) -> Bool {
                tool["type"] as? String == "custom" && tool["name"] as? String == "apply_patch"
            }
            return tools.contains { tool in
                if isPatch(tool) { return true }
                guard tool["type"] as? String == "namespace", tool["name"] as? String == "functions",
                      let children = tool["tools"] as? [[String: Any]] else { return false }
                return children.contains(where: isPatch)
            }
        }
    }

    /// Finite request facts only. These fields never alter model instructions,
    /// parser admission or native execution, and contain no client-authored text.
    struct ToolCatalogDiagnostic: Codable, Equatable, Sendable {
        enum Binding: String, Codable, Sendable { case unknown, unbound, bound }
        enum Choice: String, Codable, Sendable {
            case auto, none, required, selected
            case allowedAuto = "allowed_auto", allowedNone = "allowed_none", allowedRequired = "allowed_required"
        }
        // Version 1 bit positions; do not reorder without a diagnostic version change.
        static let browserNames = ["browser_tabs", "browser_open", "browser_bind", "browser_navigate",
            "browser_read", "browser_continue", "browser_click", "browser_fill", "browser_wait", "browser_close"]
        let binding: Binding
        let choice: Choice
        let offeredCount: Int
        let allowedCount: Int
        let offeredBrowserMask: UInt16
        /// tool_choice allowance only; no target/reference/permission authority.
        let allowedBrowserMask: UInt16
        let requiresCall: Bool
        let parallel: Bool
        let maxToolCalls: Int?

        fileprivate init(tools: [String: OfferedTool], policy: ToolPolicy,
                         availability: EmbeddedBrowserToolAvailability?, parallel: Bool, maxToolCalls: Int?) {
            binding = availability.map { $0 == .bound ? .bound : .unbound } ?? .unknown
            choice = policy.mode
            offeredCount = tools.count
            allowedCount = policy.allowedNames.count
            offeredBrowserMask = tools.values.reduce(0) { $0 | $1.nativeBrowserBit }
            allowedBrowserMask = tools.reduce(0) { mask, entry in
                mask | (policy.allowedNames.contains(entry.key) ? entry.value.nativeBrowserBit : 0)
            }
            requiresCall = policy.requiresCall
            self.parallel = parallel
            self.maxToolCalls = maxToolCalls
        }

        var logFields: String {
            "binding=\(binding.rawValue) choice=\(choice.rawValue) offeredCount=\(offeredCount) allowedCount=\(allowedCount) offeredBrowserMask=\(offeredBrowserMask) allowedBrowserMask=\(allowedBrowserMask) requiresCall=\(requiresCall) parallel=\(parallel) maxToolCalls=\(maxToolCalls.map(String.init) ?? "unset")"
        }
    }

    /// Separate finite diagnostic; never serialized into the website prompt or
    /// used by tool admission. Entry bits retain v1 positions: open=2, bind=4.
    struct GroqToolDiscoveryDiagnostic: Codable, Equatable, Sendable {
        let binding: ToolCatalogDiagnostic.Binding
        let revisionSHA256: String
        let loadedCount: Int
        let unloadedDiscoverableCount: Int
        let loaderOffered: Bool
        let discoverableEntryMask: UInt16
        let offeredEntryMask: UInt16
        /// Hash of the admitted Request.prompt, not a later correction reminder.
        let requestPromptSHA256: String

        fileprivate init(projection: GroqToolCatalog.Projection, tools: [String: OfferedTool],
                         policy: ToolPolicy, entryTools: [String: OfferedTool],
                         availability: EmbeddedBrowserToolAvailability?, prompt: String) {
            binding = availability.map { $0 == .bound ? .bound : .unbound } ?? .unknown
            revisionSHA256 = projection.revision
            loadedCount = projection.selectedNames.count
            let discoverable = Set(projection.discoverable.map(\.name))
            unloadedDiscoverableCount = discoverable.subtracting(projection.selectedNames).count
            let callable = Set(tools.keys).intersection(policy.allowedNames)
            loaderOffered = callable.contains { name in
                (name == GroqToolCatalog.name || name == "functions." + GroqToolCatalog.name)
                    && tools[name]?.isCustom == false
            }
            discoverableEntryMask = entryTools.reduce(0) { mask, entry in
                mask | (discoverable.contains(entry.key) ? entry.value.nativeBrowserBit : 0)
            }
            offeredEntryMask = entryTools.reduce(0) { mask, entry in
                mask | (callable.contains(entry.key) ? entry.value.nativeBrowserBit : 0)
            }
            requestPromptSHA256 = SHA256.hash(data: Data(prompt.utf8)).toolResultHex
        }

        var logFields: String {
            "binding=\(binding.rawValue) revisionSHA256=\(revisionSHA256) loadedCount=\(loadedCount) unloadedDiscoverableCount=\(unloadedDiscoverableCount) loaderOffered=\(loaderOffered) discoverableEntryMask=\(discoverableEntryMask) offeredEntryMask=\(offeredEntryMask) requestPromptSHA256=\(requestPromptSHA256)"
        }
    }

    enum AssistantPhase: String, Equatable, Sendable {
        case commentary
        case finalAnswer = "final_answer"
    }

    struct ToolCall: Equatable, Sendable {
        let name: String
        let argumentsJSON: String
        let namespace: String?
        var customInput: String? = nil
    }

    enum Reply: Equatable, Sendable {
        case message(String)
        case assistantMessage(String, phase: AssistantPhase)
        case toolCalls([ToolCall])
        case toolCallsWithCommentary([ToolCall], String)
    }

    /// Content-free diagnostics for a reply already rejected by the parser.
    /// Only finite classifications and scalar measurements may leave this type;
    /// reply text, JSON keys, tool names and arguments are never retained.
    struct MalformedEnvelopeDiagnostic: Codable, Equatable, Sendable {
        enum Reason: String, Codable, CaseIterable, Sendable {
            case invalidJSON = "invalid_json"
            case notObject = "not_object"
            case missingOrUnknownType = "missing_or_unknown_type"
            case invalidMessageText = "invalid_message_text"
            case invalidCalls = "invalid_calls"
            case invalidCallName = "invalid_call_name"
            case invalidEnvelopeFields = "invalid_envelope_fields"
            case invalidMessagePhase = "invalid_message_phase"
            case invalidToolCommentary = "invalid_tool_commentary"
        }

        let reason: Reason
        let utf8Bytes: Int
        /// True only when the existing parser removed a supported JSON fence.
        let fenced: Bool
    }

    enum Modality: String, Equatable, Sendable {
        case image
        case audio
        case file
        case video
    }

    enum Failure: LocalizedError, Equatable {
        case invalidRequest
        case missingModel
        case missingInput
        case previousResponseUnsupported
        case invalidTools
        case invalidBrowserReadArguments
        case unsupportedToolType
        case unsupportedModality(Modality)
        case promptTooLarge(actualBytes: Int, maximumBytes: Int)
        case groqPromptBudgetExceeded(actualTokens: Int, maximumTokens: Int, reservedTokens: Int)
        case groqPromptByteBudgetExceeded(actualBytes: Int, maximumBytes: Int, reservedTokens: Int)
        case groqTokenCounterUnavailable
        case emptyReply
        case malformedEnvelope
        case unsupportedWebsiteResponse
        case unknownTool(String)
        case unsupportedCallFields
        case argumentsMustBeObject
        case customInputMustBeString
        case invalidParameter(String)
        case unsupportedParameter(String)
        case invalidToolChoice
        case rejectedToolChoice
        case parallelToolCallsUnsupported
        case websiteCallLimitExceeded
        case customFunctionArgumentsInvalid
        case toolCallLimitExceeded

        var errorDescription: String? {
            switch self {
            case .invalidRequest: "The web model request must be a UTF-8 JSON object."
            case .missingModel: "The web model request needs a nonempty model name."
            case .missingInput: "The web model request needs input as a string or an array."
            case .previousResponseUnsupported:
                "Web models need the complete local conversation in input; previous_response_id is unsupported."
            case .invalidBrowserReadArguments: "Browser read arguments do not match the offered fresh-read or continuation contract."
            case .invalidTools: "The web model request contains an invalid or ambiguous tool definition."
            case .unsupportedToolType:
                "Web models support function tools with JSON object arguments and custom tools with literal string input, including namespaces. This request contains an unsupported tool type."
            case .unsupportedModality(.image):
                "Browser models cannot receive image attachments yet. Use a text or accessibility observation, or a model that supports images. No prompt was submitted."
            case .unsupportedModality(.audio):
                "Browser models cannot receive audio attachments yet. Provide a transcript or use a model that supports audio. No prompt was submitted."
            case .unsupportedModality(.file), .unsupportedModality(.video):
                "Browser models support text input only. Read the attachment through the local tools first. No prompt was submitted."
            case let .promptTooLarge(actual, maximum):
                "The complete web model prompt is \(actual) bytes, exceeding the \(maximum)-byte limit. No context was truncated or submitted."
            case let .groqPromptBudgetExceeded(actual, maximum, reserved):
                "The complete Groq website prompt uses \(actual) body tokens, exceeding the local \(maximum)-token budget with \(reserved) tokens reserved for website framing and output. No user content, history or action evidence was truncated, and no prompt was submitted. Use a model with a larger request allowance or a new shorter task."
            case let .groqPromptByteBudgetExceeded(actual, maximum, reserved):
                "This Groq model has no verified local tokenizer. Its complete prompt is \(actual) UTF-8 bytes, exceeding the conservative \(maximum)-byte allowance with \(reserved) tokens reserved for website framing and output. No content was truncated or submitted. Choose a supported model or a shorter task."
            case .groqTokenCounterUnavailable:
                "The Groq website prompt budget could not be verified. No context was truncated or submitted."
            case .emptyReply: "The website returned an empty model reply."
            case .malformedEnvelope: "The website returned a malformed model response envelope. No tool calls from this reply were dispatched."
            case .unsupportedWebsiteResponse: "ChatGPT returned website content outside the required response envelope. Kolmogor cannot verify a native website card or action. This reply was not accepted or retried, and no local tool calls from it were dispatched."
            case .unknownTool: "The website requested an unoffered tool. No tool calls from this reply were dispatched."
            case .unsupportedCallFields: "A website tool call included an unsupported field. Function entries allow only name and arguments. Custom entries allow only name and input. Kolmogor supplies call IDs and metadata. No tool calls from this reply were dispatched."
            case .argumentsMustBeObject: "Web model tool arguments must be a JSON object. No tool calls from this reply were dispatched."
            case .customInputMustBeString: "A custom tool needs literal string input and no function arguments. No tool calls from this reply were dispatched."
            case let .invalidParameter(parameter): "The web model request contains an invalid \(parameter) parameter. No prompt was submitted."
            case let .unsupportedParameter(parameter): "Browser models do not support the requested \(parameter) setting. No prompt was submitted."
            case .invalidToolChoice: "The requested tool_choice must identify currently offered tools and a supported selection mode. No prompt was submitted."
            case .rejectedToolChoice: "The website reply violated tool_choice. No tool calls from this reply were dispatched."
            case .parallelToolCallsUnsupported: "The website returned multiple calls when parallel_tool_calls was false. No tool calls from this reply were dispatched."
            case .websiteCallLimitExceeded: "This website response permits one tool call. The entire batch was rejected; no call was dispatched."
            case .customFunctionArgumentsInvalid: "The declared custom-tool function requires exactly one string argument named input. No call was dispatched."
            case .toolCallLimitExceeded: "The website returned more calls than max_tool_calls allows. No tool calls from this reply were dispatched."
            }
        }
    }

    enum GroqDirectToolSet {
        case standard, essential, loadedOnly

        fileprivate func includes(_ tool: OfferedTool, availability: EmbeddedBrowserToolAvailability?) -> Bool {
            guard self != .loadedOnly, tool.namespace == nil || tool.namespace == "functions" else { return false }
            if tool.nativeBrowserBit != 0 {
                switch (availability, tool.name) {
                case (.unbound, "browser_open"), (.bound, "browser_read"), (.bound, "browser_click"): return true
                case (.bound, "browser_fill"), (.bound, "browser_close"): return self == .standard
                default: return false
                }
            }
            guard availability != .bound else { return false }
            if tool.isCustom { return self == .standard && tool.name == "apply_patch" }
            return tool.name == "exec_command"
        }
    }

    /// Native-only presentation hook over one already validated candidate.
    /// Root authenticates the actual frame and resolves ledger fields before
    /// constructing its closure. A preview returns data, never a snapshot.
    enum GroqHistoryRendering: Sendable {
        case planned(GroqContextManifestProjector.Plan)
        case preview(Data)
    }
    typealias GroqHistoryProjection = @Sendable (GroqContextJSONLayout) throws -> GroqHistoryRendering

    /// Model state and the read-only loader retain their selected schemas.
    /// Direct tools are an inference-local presentation over that selection.
    /// The optional rejection observer receives only the ultimately thrown typed
    /// failure and its own returned candidate; pre-render failures have none.
    static func prepareBudgetedGroqRequest(_ data: Data, availability: EmbeddedBrowserToolAvailability?,
                                           projection: GroqToolCatalog.Projection, model: String,
                                           loadedOnly: Bool = false,
                                           compactHistoryInventory: Bool = false,
                                           historyProjection: GroqHistoryProjection? = nil,
                                           rejectionObserver: ((Request?, Failure) -> Void)? = nil) throws -> (request: Request, units: Int) {
        try prepareBudgetedGroqRequest(data, availability: availability, projection: projection, model: model,
                                      loadedOnly: loadedOnly, compactHistoryInventory: compactHistoryInventory,
                                      historyProjection: historyProjection, candidateObserver: nil,
                                      rejectionObserver: rejectionObserver)
    }

    #if DEBUG
    /// A synchronous fixture observer sees the actual candidate BEFORE its own
    /// validator. It cannot substitute bytes, change admission or replace errors.
    static func prepareBudgetedGroqRequest(_ data: Data, availability: EmbeddedBrowserToolAvailability?,
        projection: GroqToolCatalog.Projection, model: String,
        loadedOnly: Bool = false,
        compactHistoryInventory: Bool = false,
        historyProjection: GroqHistoryProjection? = nil,
        observingCandidate: @escaping (Request, String, Bool) -> Void,
        rejectionObserver: ((Request?, Failure) -> Void)? = nil) throws -> (request: Request, units: Int) {
        try prepareBudgetedGroqRequest(data, availability: availability, projection: projection, model: model,
                                      loadedOnly: loadedOnly, compactHistoryInventory: compactHistoryInventory,
                                      historyProjection: historyProjection, candidateObserver: observingCandidate,
                                      rejectionObserver: rejectionObserver)
    }
    #endif

    private static func prepareBudgetedGroqRequest(_ data: Data, availability: EmbeddedBrowserToolAvailability?,
        projection: GroqToolCatalog.Projection, model: String,
        loadedOnly: Bool,
        compactHistoryInventory: Bool,
        historyProjection: GroqHistoryProjection?,
        candidateObserver: ((Request, String, Bool) -> Void)?,
        rejectionObserver: ((Request?, Failure) -> Void)?) throws -> (request: Request, units: Int) {
        guard historyProjection == nil || loadedOnly else {
            rejectionObserver?(nil, .invalidTools)
            throw Failure.invalidTools
        }
        let exact = groqPromptBudgetUsesExactTokenizer(model: model)
        let choices: [GroqDirectToolSet] = exact && !loadedOnly
            ? [.standard, .essential, .loadedOnly] : [.loadedOnly]
        // Legacy candidates/fallbacks are unchanged. Typed history projection
        // must see the actual raw payload tokens, never legacy loader rewrites.
        let attempts = choices.map { ($0, false) }
            + (exact && historyProjection == nil ? [(.loadedOnly, true)] : [])
        var fullHistoryFailure: Failure?
        var fullHistoryFailureRequest: Request?
        for (index, attempt) in attempts.enumerated() {
            let (choice, compactHistory) = attempt
            var candidateRequest: Request?
            do {
                let request = try prepareRequest(data, browserToolAvailability: availability,
                    groqToolCatalogProjection: projection, groqDirectTools: choice, compactGroqLoaderHistory: compactHistory,
                    groqHistoryProjection: historyProjection, compactHistoryInventory: compactHistoryInventory)
                candidateRequest = rejectionObserver == nil ? nil : request
                if let candidateObserver {
                    let direct: String = switch choice {
                    case .standard: "standard"
                    case .essential: "essential"
                    case .loadedOnly: "loadedOnly"
                    }
                    candidateObserver(request, direct, compactHistory)
                }
                guard request.model == model,
                      let units = try validateGroqPromptBudget(model: model, prompt: request.prompt) else {
                    throw Failure.invalidTools
                }
                return (request, units)
            } catch let failure as Failure {
                switch failure {
                case .promptTooLarge, .groqPromptBudgetExceeded:
                    if compactHistory {
                        let selectedFailure = fullHistoryFailure ?? failure
                        rejectionObserver?(fullHistoryFailure == nil ? candidateRequest : fullHistoryFailureRequest,
                            selectedFailure)
                        throw selectedFailure
                    }
                    if choice == .loadedOnly {
                        fullHistoryFailure = failure
                        fullHistoryFailureRequest = candidateRequest
                    }
                    if index == attempts.count - 1 {
                        rejectionObserver?(candidateRequest, failure)
                        throw failure
                    }
                default:
                    rejectionObserver?(candidateRequest, failure)
                    throw failure
                }
            }
        }
        rejectionObserver?(nil, .invalidTools)
        throw Failure.invalidTools
    }

    static func prepareRequest(_ data: Data,
                               browserToolAvailability: EmbeddedBrowserToolAvailability? = nil,
                               groqToolCatalogProjection: GroqToolCatalog.Projection? = nil,
                               groqDirectTools: GroqDirectToolSet = .loadedOnly,
                               compactGroqLoaderHistory: Bool = false,
                               groqHistoryProjection: GroqHistoryProjection? = nil,
                               compactHistoryInventory: Bool = false) throws -> Request {
        // Reject before expanding a large JSON body into prompt storage.
        guard data.count <= maximumPromptBytes else {
            throw Failure.promptTooLarge(actualBytes: data.count, maximumBytes: maximumPromptBytes)
        }
        guard let originalJSON = String(data: data, encoding: .utf8),
              var object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw Failure.invalidRequest
        }
        guard let model = object["model"] as? String,
              !model.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw Failure.missingModel
        }
        let provider = LocalModelCatalog.webProvider(for: model)
        let isChatGPT = provider == "chatgpt", isClaude = provider == "claude", isGroq = provider == "groq"
        let claudeChoice = isClaude ? WebsiteModelCatalog.choice(for: model) : nil
        let isGeminiFlashLite = provider == "gemini" && WebsiteModelCatalog.choice(for: model) ==
            WebsiteModelChoice(provider: "gemini", key: "3.5 Flash-Lite", label: "3.5 Flash-Lite")
        if groqHistoryProjection != nil {
            guard isGroq, groqToolCatalogProjection != nil, groqDirectTools == .loadedOnly,
                  !compactGroqLoaderHistory else { throw Failure.invalidTools }
        }
        // DeepSeek's JSON code block preserves the literal PRE text, including
        // backslashes in patch inputs. Its ordinary paragraph renders Markdown.
        // Kimi also requires all authored content to be inside its single JSON block.
        let responseFormat: ComputaAgentInstructions.WebResponseFormat = switch provider {
        case "qwen": .codePayloadJSON
        case "claude", "deepseek", "kimi", "groq", "grok": .literalFencedJSON
        default: .fencedJSON
        }
        guard object["input"] is String || object["input"] is [Any] else {
            throw Failure.missingInput
        }
        if let items = object["input"] as? [Any], items.contains(where: { !($0 is [String: Any]) }) {
            throw Failure.invalidParameter("input")
        }
        try rejectUnsupportedModalities(in: object["input"])
        if let previous = object["previous_response_id"], !(previous is NSNull) {
            throw Failure.previousResponseUnsupported
        }
        if let instructions = object["instructions"], !(instructions is String), !(instructions is NSNull) {
            throw Failure.invalidRequest
        }
        var schemas: [[String: Any]]
        var registeredDefinitions: [[String: Any]] = []
        var registeredBrowserAllowedNames: Set<String>?
        let requiresBrowserToolAvailability: Bool
        let deferredBrowserInstructions: String?
        var toolDefinitionsChanged = false
        var nativePatchDeclared = false
        if let raw = object["tools"], !(raw is NSNull) {
            guard let values = raw as? [[String: Any]] else { throw Failure.invalidTools }
            registeredDefinitions = values
            var historical: [String: OfferedTool] = [:]
            for value in values {
                if value["type"] as? String == "namespace" {
                    guard let namespace = value["name"] as? String, !namespace.isEmpty,
                          let children = value["tools"] as? [[String: Any]] else { throw Failure.invalidTools }
                    for child in children { try insertTool(child, namespace: namespace, into: &historical) }
                } else { try insertTool(value, namespace: nil, into: &historical) }
            }
            if isGeminiFlashLite {
                nativePatchDeclared = !GeminiFlashLiteRepairDiagnostic.patchNames(in: historical).isEmpty
            }
            if isGroq { registeredBrowserAllowedNames = (try? toolPolicy(object["tool_choice"], tools: historical))?.allowedNames }
            requiresBrowserToolAvailability = ComputaModelToolCatalog.requiresBrowserToolAvailability(values)
            let stableGroqBrowserSchemas = isGroq && browserToolAvailability != nil
                && GroqToolCatalog.isRegisteredLoader(values)
                && [GroqToolCatalog.name, "functions." + GroqToolCatalog.name].contains {
                    registeredBrowserAllowedNames?.contains($0) == true
                }
            deferredBrowserInstructions = stableGroqBrowserSchemas ? nil
                : ComputaModelToolCatalog.deferredBrowserToolInstructions(values, availability: browserToolAvailability)
            schemas = ComputaModelToolCatalog.visibleToolDefinitions(values, modelID: model,
                browserToolAvailability: browserToolAvailability, stableGroqBrowserSchemas: stableGroqBrowserSchemas)
            toolDefinitionsChanged = !NSArray(array: values).isEqual(to: schemas)
            object["tools"] = schemas
        } else {
            schemas = []
            requiresBrowserToolAvailability = false
            deferredBrowserInstructions = nil
        }
        var offered: [String: OfferedTool] = [:]
        for schema in schemas {
            if schema["type"] as? String == "namespace" {
                guard let namespace = schema["name"] as? String, !namespace.isEmpty,
                      let children = schema["tools"] as? [[String: Any]] else { throw Failure.invalidTools }
                for child in children { try insertTool(child, namespace: namespace, into: &offered) }
            } else {
                try insertTool(schema, namespace: nil, into: &offered)
            }
        }
        let stream = try booleanParameter("stream", in: object, defaultValue: false, nullable: false)
        let parallel = try booleanParameter("parallel_tool_calls", in: object, defaultValue: true)
        var policy = try toolPolicy(object["tool_choice"], tools: offered)
        // Native availability and the complete callable catalog establish the
        // entry route even when its exact schema has not been loaded yet.
        let groqEntryTools = isGroq ? offered.filter {
            policy.allowedNames.contains($0.key) && $0.value.nativeBrowserBit != 0
                && ["browser_open", "browser_bind"].contains($0.value.name)
        } : [:]
        let groqToolCatalogSeed: GroqToolCatalog.Seed?
        if isGroq, GroqToolCatalog.isRegisteredLoader(registeredDefinitions) {
            let loaderAllowed = [GroqToolCatalog.name, "functions." + GroqToolCatalog.name].contains {
                policy.allowedNames.contains($0)
            }
            let reader = GroqHistoryTool.registeredName(in: registeredDefinitions).flatMap { name in
                offered[name] != nil && policy.allowedNames.contains(name) ? name : nil
            }
            groqToolCatalogSeed = .init(
                registeredDefinitionsJSON: try JSONSerialization.data(withJSONObject: registeredDefinitions,
                    options: [.sortedKeys, .withoutEscapingSlashes]),
                callableNames: Set(offered.keys), allowedNames: policy.allowedNames,
                preloadNames: loaderAllowed ? Set(reader.map { [$0] } ?? []) : policy.allowedNames,
                toolChoiceJSON: try JSONSerialization.data(withJSONObject: object["tool_choice"] ?? "auto",
                    options: [.fragmentsAllowed, .sortedKeys, .withoutEscapingSlashes]))
        } else { groqToolCatalogSeed = nil }
        // Preserve native current eligibility before optional schema selection.
        let browserEligibleNames = Set(offered.keys).intersection(policy.allowedNames)
        let displayProjection: GroqToolCatalog.Projection?
        if let loaded = groqToolCatalogProjection {
            guard let seed = groqToolCatalogSeed else { throw Failure.invalidTools }
            try GroqToolCatalog.validate(loaded, for: seed)
            var direct = Set<String>()
            if groqDirectTools != .loadedOnly, !loaded.selectedNames.isDisjoint(with: [GroqToolCatalog.name, "functions." + GroqToolCatalog.name]) {
                direct = Set(offered.filter { name, tool in
                    policy.allowedNames.contains(name) && groqDirectTools.includes(tool, availability: browserToolAvailability)
                }.keys)
            }
            let selection = GroqToolCatalog.Projection(revision: loaded.revision, inventory: loaded.inventory,
                                                       selectedNames: loaded.selectedNames.union(direct))
            displayProjection = selection
            schemas = schemas.compactMap { definition in
                if definition["type"] as? String == "namespace", let namespace = definition["name"] as? String,
                   let children = definition["tools"] as? [[String: Any]] {
                    let selected = children.filter { child in
                        (child["name"] as? String).map { selection.selectedNames.contains(namespace + "." + $0) } ?? false
                    }.map {
                        GroqToolCatalog.restoringRegisteredLoaderBounds($0, namespace: namespace)
                    }
                    guard !selected.isEmpty else { return nil }
                    var result = definition; result["tools"] = selected; return result
                }
                guard let name = definition["name"] as? String, selection.selectedNames.contains(name) else { return nil }
                return GroqToolCatalog.restoringRegisteredLoaderBounds(definition)
            }
            object["tools"] = schemas
            toolDefinitionsChanged = true
            offered = offered.filter { selection.selectedNames.contains($0.key) }
            policy = .init(allowedNames: policy.allowedNames.intersection(offered.keys),
                           requiresCall: policy.requiresCall, mode: policy.mode)
            guard !policy.requiresCall || !policy.allowedNames.isEmpty else { throw Failure.invalidToolChoice }
        } else { displayProjection = nil }
        let groqHistoryReaderName = isGroq ? GroqHistoryTool.registeredName(in: registeredDefinitions).flatMap { name in
            offered[name] != nil && policy.allowedNames.contains(name) ? name : nil
        } : nil
        let nativeGroqHistoryPresentation = compactHistoryInventory && groqHistoryReaderName != nil
        let configuration = try responseConfiguration(object, schemas: schemas, parallel: parallel)
        let customNames = Set(offered.filter { $0.value.isCustom }.keys)
        // Native policy/configuration above remain exact. Only this existing
        // trusted native history presentation declares a different wire shape.
        let declaredFunctionProfile = nativeGroqHistoryPresentation && displayProjection != nil
        let declared = try declaredCustomFunctionPresentation(schemas, allowedNames: policy.allowedNames,
            enabled: declaredFunctionProfile)
        let wireCustomNames = customNames.subtracting(declared.identities.keys)
        let includedInstructionText = trustedInstructionText(in: object)
        let compactGroq = isGroq && displayProjection != nil
        let browserCapabilities = compactGroq ? registeredBrowserAllowedNames.flatMap {
            ComputaModelToolCatalog.browserCapabilityDescriptor(registeredDefinitions,
                availability: browserToolAvailability, allowedNames: $0, eligibleNames: browserEligibleNames,
                loadedNames: Set(offered.keys).intersection(policy.allowedNames),
                loaderAvailable: [GroqToolCatalog.name, "functions." + GroqToolCatalog.name].contains {
                    offered[$0] != nil && policy.allowedNames.contains($0)
                })
        } : nil
        var groqDomains = Set<ComputaAgentInstructions.GroqInstructionDomain>()
        for tool in offered.values where tool.namespace == nil || tool.namespace == "functions" {
            if tool.nativeBrowserBit != 0 {
                groqDomains.insert(.browser)
                switch tool.name {
                case "browser_fill", "browser_click": groqDomains.insert(.browserInput)
                case "browser_close": groqDomains.insert(.browserClose)
                default: groqDomains.insert(.browserRead)
                }
            }
            if !tool.isCustom, ["exec_command", "write_stdin"].contains(tool.name) { groqDomains.insert(.terminal) }
            if tool.isCustom, tool.name == "apply_patch" { groqDomains.insert(.files) }
            if !tool.isCustom, tool.name.hasPrefix("computer_v2_") { groqDomains.insert(.computer) }
        }
        let runtimeInstructions = compactGroq
            ? [ComputaAgentInstructions.groqRuntimeContractForPresentation(includedInstructionText: includedInstructionText,
                    compactHistoryInventory: compactHistoryInventory),
               ComputaAgentInstructions.groqNativeSupplement(includedInstructionText: includedInstructionText,
                                                            needsBrowser: requiresBrowserToolAvailability, domains: groqDomains),
               try displayProjection.map { try groqCatalogNotice($0, compactHistoryInventory: compactHistoryInventory,
                   declaredCustomFunctions: !declared.identities.isEmpty) }].compactMap { $0 }.joined(separator: "\n\n")
            : [ComputaAgentInstructions.webInferenceContract(offeredFunctions: offered.mapValues(\.name),
            customToolNames: customNames, includedInstructionText: includedInstructionText, compactNativeContext: isChatGPT,
            deduplicateNativeContext: isClaude || isGroq,
            externalClientContext: claudeChoice ==
                WebsiteModelChoice(provider: "claude", key: "Opus 4.7", label: "Opus 4.7")),
            deferredBrowserInstructions].compactMap { $0 }.joined(separator: "\n\n")
        let latestUserItemIndex = (object["input"] as? [Any])?.lastIndex { item in
            guard let message = item as? [String: Any], message["role"] as? String == "user" else { return false }
            return message["type"] == nil || message["type"] as? String == "message"
        }
        let baseCurrentUserInstructions = compactGroq
            ? ComputaAgentInstructions.groqCurrentUserContract(latestUserItemIndex: latestUserItemIndex, inputIsString: object["input"] is String)
            : ComputaAgentInstructions.webCurrentUserContract(latestUserItemIndex: latestUserItemIndex, inputIsString: object["input"] is String)
        let fullDisplaySource = toolDefinitionsChanged
            ? String(decoding: try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys, .withoutEscapingSlashes]), as: UTF8.self)
            : originalJSON
        var usesLoaderReferences = false
        let taskDisplaySource = try displayProjection.map {
            try groqTrustedNativeProjection(originalJSON, object: object, schemas: $0.displaySchemas(declared.schemas, compactHistoryInventory: compactHistoryInventory), domains: groqDomains, nativePermissionCompaction: nativeGroqHistoryPresentation, compactLoaderHistory: compactGroqLoaderHistory,
                declaredCustomFunctionNames: Set(declared.identities.keys), usesLoaderReferences: &usesLoaderReferences)
        } ?? fullDisplaySource
        // API response/transport controls are validated above and retained in
        // the canonical request. They must not become website instructions to
        // supply unsupported reasoning output or transport metadata.
        let nativeDisplaySource = WebsitePromptProjection.omittingAPIOnlyTopLevelFields(taskDisplaySource)
        var displaySource = nativeDisplaySource
        var groqHistoryPlan: GroqContextManifestProjector.Plan?
        var groqHistoryPreviewOnly = false
        var usesHistoryReferences = false
        if let groqHistoryProjection {
            // Parse BEFORE whitespace compaction. The existing native policy and
            // schema splices leave all payload lexemes and user items untouched.
            let candidate = try GroqContextJSONLayout.parse(Data(nativeDisplaySource.utf8))
            let rendered: Data
            switch try groqHistoryProjection(candidate) {
            case let .planned(plan):
                guard plan.isCurrent() else { throw GroqContextManifestProjector.Failure.publication }
                rendered = plan.renderedJSON
                usesHistoryReferences = plan.requiresManifestContract
                groqHistoryPlan = plan
            case let .preview(bytes):
                rendered = bytes
                usesHistoryReferences = bytes != candidate.sourceUTF8
                groqHistoryPreviewOnly = true
            }
            guard rendered.count <= maximumPromptBytes,
                  let text = String(data: rendered, encoding: .utf8),
                  (try? JSONSerialization.jsonObject(with: rendered)) is [String: Any] else {
                throw Failure.invalidRequest
            }
            guard !usesHistoryReferences || groqHistoryReaderName != nil else { throw Failure.invalidToolChoice }
            displaySource = text
        }
        let requestLabel = usesHistoryReferences ? GroqContextManifestProjector.label : "COMPLETE_RESPONSES_REQUEST_JSON"
        let currentUserInstructions = usesHistoryReferences
            ? baseCurrentUserInstructions.replacingOccurrences(of: "COMPLETE_RESPONSES_REQUEST_JSON", with: requestLabel)
            : baseCurrentUserInstructions
        let projection = WebsitePromptProjection.compactValidatedJSON(displaySource)
        // Groq receives one compact JSON line inside a literal code block.
        // Valid JSON strings cannot contain raw CR/LF, so quoted backticks cannot
        // become a closing-fence line. Preserve JSON lexemes rather than expand
        // punctuation into Unicode escapes; the other providers keep their
        // existing rendering policy. This grants no relay/dispatch privileges.
        let displayJSON = isGroq ? projection.json
            : displayStableJSON(isChatGPT ? projection.json : displaySource, shieldURLPunctuation: isChatGPT)
        // The eight fence bytes count toward admission and ownership fingerprints.
        let framedRequestJSON = (isChatGPT || isClaude || isGroq) ? "```\n" + displayJSON + "\n```" : displayJSON
        let baseRequestContext = compactGroq ? ComputaAgentInstructions.groqRequestContext
            + (usesLoaderReferences ? "\nIn loader arguments and outputs, a $ref object repeats the exact earlier input field at its JSON pointer." : "")
            : ComputaAgentInstructions.requestContext(compactLiteralJSON: isGroq)
        let requestContext = usesHistoryReferences
            ? baseRequestContext + "\n" + groqHistoryManifestContract(readerName: groqHistoryReaderName!)
            : baseRequestContext
        let browserHandoff = compactGroq
            ? currentGroqBrowserHandoff(tools: offered, policy: policy, entryTools: groqEntryTools,
                                       availability: browserToolAvailability,
                                       capabilities: browserCapabilities)
            : currentBrowserHandoff(tools: offered, policy: policy, availability: browserToolAvailability)
        let latestItem = (object["input"] as? [Any])?.last as? [String: Any]
        let latestItemType = latestItem?["type"] as? String
        // Refresh the function-call example after Instant receives a tool result.
        // The example uses the same current policy as the other provider handoffs.
        let instantToolContinuation = isChatGPT && WebsiteModelCatalog.choice(for: model)?.key == "chat/latest/instant"
            && (latestItemType == "function_call_output" || latestItemType == "custom_tool_call_output")
        let baseResponseContract = compactGroq ? ComputaAgentInstructions.groqResponseContract(currentBrowserHandoff: browserHandoff,
            hasFunctions: offered.values.contains { !$0.isCustom } || !declared.identities.isEmpty,
            hasCustomTools: !wireCustomNames.isEmpty, singleCallProfile: declaredFunctionProfile,
            currentToolHandoff: try currentGroqToolHandoff(projection: displayProjection,
                offeredNames: Set(offered.keys), allowedNames: policy.allowedNames,
                validatedReaderName: groqHistoryReaderName, nativeBrowserEntryNames: Set(groqEntryTools.keys),
                browserAvailability: browserToolAvailability))
            : ComputaAgentInstructions.webResponseContract(offeredToolNames: Array(offered.keys), customToolNames: customNames,
            includedInstructionText: includedInstructionText, responseFormat: responseFormat,
            compactLiteralBoundary: provider == "groq",
            singleActionRelay: isChatGPT,
            illustrateFunctionArguments: provider == "qwen" || instantToolContinuation
                || isGeminiFlashLite
                || (provider == "kimi" && WebsiteModelCatalog.choice(for: model) ==
                    WebsiteModelChoice(provider: "kimi", key: "k28-instant", label: "Instant"))
                || claudeChoice == .claudeHaiku55
                || claudeChoice == .claudeOpus3,
            currentBrowserHandoff: browserHandoff,
            allowedToolNames: policy.allowedNames)
        let responseContract = baseResponseContract + (claudeChoice == .claudeOpus3
            ? ComputaAgentInstructions.claudeOpus3OutputBoundary : "")
        let prompt = """
        \(runtimeInstructions)

        \(requestContext)
        \(requestLabel):
        \(framedRequestJSON)
        END_\(requestLabel).

        \(currentUserInstructions)

        \(responseContract)
        """
        let bytes = prompt.utf8.count
        guard bytes <= maximumPromptBytes else {
            throw Failure.promptTooLarge(actualBytes: bytes, maximumBytes: maximumPromptBytes)
        }
        let statistics = projection.statistics(originalRequestBytes: data.count, presentedRequestBytes: displayJSON.utf8.count,
            runtimeBytes: runtimeInstructions.utf8.count, requestContextBytes: requestContext.utf8.count,
            currentUserBytes: currentUserInstructions.utf8.count, responseContractBytes: responseContract.utf8.count,
            finalPromptBytes: bytes)
        let geminiRepairDiagnostic: GeminiFlashLiteRepairDiagnostic?
        if isGeminiFlashLite {
            let patchNames = GeminiFlashLiteRepairDiagnostic.patchNames(in: offered)
            geminiRepairDiagnostic = .init(patchDeclared: nativePatchDeclared, patchOffered: !patchNames.isEmpty,
                patchAllowed: !patchNames.isDisjoint(with: policy.allowedNames),
                patchInFrame: GeminiFlashLiteRepairDiagnostic.hasPatchSchema(in: displayJSON),
                repairInstructions: responseContract.contains(ComputaAgentInstructions.codeRepairProgress))
        } else { geminiRepairDiagnostic = nil }
        return Request(model: model, singleActionRelay: isChatGPT, requiresEmbeddedEnvelope: isChatGPT, stream: stream, prompt: prompt, promptStatistics: statistics, runtimeInstructions: runtimeInstructions,
                       currentUserInstructions: currentUserInstructions,
                       requiresBrowserToolAvailability: requiresBrowserToolAvailability,
                       toolCatalogDiagnostic: .init(tools: offered, policy: policy, availability: browserToolAvailability,
                           parallel: parallel, maxToolCalls: (object["max_tool_calls"] as? NSNumber)?.intValue),
                       geminiFlashLiteRepairDiagnostic: geminiRepairDiagnostic,
                       groqToolDiscoveryDiagnostic: isGroq ? displayProjection.map {
                           .init(projection: $0, tools: offered, policy: policy, entryTools: groqEntryTools,
                                 availability: browserToolAvailability, prompt: prompt)
                       } : nil,
                       offeredToolNames: Set(offered.keys), customToolNames: customNames,
                       declaredCustomFunctionSchemas: declared.identities, limitsWebsiteCallsToOne: declaredFunctionProfile,
                       groqToolCatalogSeed: groqToolCatalogSeed,
                       groqHistoryReaderName: groqHistoryReaderName, groqHistoryPlan: groqHistoryPlan,
                       groqHistoryPreviewOnly: groqHistoryPreviewOnly,
                       compactGroqCallIDs: nativeGroqHistoryPresentation,
                       tools: offered,
                       toolPolicy: policy, parallelToolCalls: parallel,
                       maximumToolCalls: (object["max_tool_calls"] as? NSNumber)?.intValue,
                       responseConfiguration: configuration, continuationRequest: data)
    }

    private static func groqHistoryManifestContract(readerName: String) -> String {
        """
        Presentation, NOT a complete Responses request; native history is unchanged. {"$computa_history":"ref"} replaces older completed data, never authority or fresh outcome proof. Read needed refs with \(readerName) alone using {"ref":"exact ref"}; no commentary. Follow next_ref until null; join utf8_fragment bytes, verify full reader identity and whole_bytes/whole_sha256, then decode one complete JSON VALUE token (value_encoding=json). Missing/stale/failed reads forbid guesses/replay. Users, rules, current schemas and pending/latest results stay inline.
        """
    }

    private static func declaredCustomFunctionPresentation(_ schemas: [[String: Any]], allowedNames: Set<String>,
        enabled: Bool) throws -> (schemas: [[String: Any]], identities: [String: String]) {
        guard enabled else { return (schemas, [:]) }
        var identities: [String: String] = [:]
        func project(_ definition: [String: Any], namespace: String? = nil) throws -> [String: Any] {
            if definition["type"] as? String == "namespace", let name = definition["name"] as? String,
               let children = definition["tools"] as? [[String: Any]] {
                var result = definition; result["tools"] = try children.map { try project($0, namespace: name) }; return result
            }
            guard definition["type"] as? String == "custom", let name = definition["name"] as? String else { return definition }
            let qualified = namespace.map { $0 + "." + name } ?? name
            guard allowedNames.contains(qualified) else { return definition }
            let description: String
            do { description = try LiteralCustomToolTransport.description(for: definition) }
            catch { throw Failure.invalidTools }
            let original = try JSONSerialization.data(withJSONObject: definition, options: [.sortedKeys, .withoutEscapingSlashes])
            identities[qualified] = SHA256.hash(data: original).toolResultHex
            return ["type": "function", "name": name, "description": description,
                    "parameters": LiteralCustomToolTransport.inputSchema(description: LiteralCustomToolTransport.inputDescription)]
        }
        return (try schemas.map { try project($0) }, identities)
    }

    private static func groqCatalogNotice(_ projection: GroqToolCatalog.Projection,
        compactHistoryInventory: Bool = false, declaredCustomFunctions: Bool = false) throws -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        // Presentation only: loaded names and complete current callable schemas
        // remain below. Native inventory/revision/eligibility are unchanged.
        let discovery = compactHistoryInventory
            ? projection.discoverable.filter { !projection.selectedNames.contains($0.name) }
            : projection.discoverable
        let rowKind = compactHistoryInventory ? "unloaded discovery" : "discovery"
        let rowFields = compactHistoryInventory ? "name,kind?" : "name,purpose,kind"
        let kindRule = (compactHistoryInventory ? " Omitted kind uses kind_default." : "")
            + (declaredCustomFunctions ? " Kinds are native; current schemas declare transport." : "")
        let kindDefault = compactHistoryInventory ? "\"kind_default\":\"function\"," : ""
        let entries = String(decoding: try encoder.encode(discovery.map { entry in
            let kind = entry.isCustom ? "custom" : "function"
            if compactHistoryInventory { return entry.isCustom ? [entry.name, kind] : [entry.name] }
            return [entry.name, String(entry.summary.prefix(40)), kind]
        }), as: UTF8.self)
        let revision = String(decoding: try encoder.encode(projection.revision), as: UTF8.self)
        let loaded = String(decoding: try encoder.encode(projection.selectedNames.sorted()), as: UTF8.self)
        let loader = projection.inventory.first { $0.name == GroqToolCatalog.name || $0.name == "functions." + GroqToolCatalog.name }?.name
            ?? GroqToolCatalog.name
        return """
        GROQ_NATIVE_TOOL_INVENTORY:
        Rows [\(rowFields)] are \(rowKind); only loaded tools have callable schemas.\(kindRule) Load other exact names with \(loader), current catalog_revision and at most four names. Loading REPLACES optional selections, executes nothing; wait for the next request's schema before calling them.
        ```
        {"catalog_revision":\(revision),"loaded":\(loaded),\(kindDefault)"inventory":\(entries)}
        ```
        END_GROQ_NATIVE_TOOL_INVENTORY.
        """
    }

    /// Repeat the validated current selection at the final response boundary.
    /// Inventory summaries are discovery data, not callable schemas. An exact
    /// loader example avoids requiring the model to invent its first arguments.
    private static func currentGroqToolHandoff(projection: GroqToolCatalog.Projection?,
                                               offeredNames: Set<String>, allowedNames: Set<String>,
                                               validatedReaderName: String?, nativeBrowserEntryNames: Set<String>,
                                               browserAvailability: EmbeddedBrowserToolAvailability?) throws -> String {
        guard let projection else { return "" }
        func json(_ value: Any) throws -> String {
            String(decoding: try JSONSerialization.data(withJSONObject: value,
                options: [.sortedKeys, .withoutEscapingSlashes]), as: UTF8.self)
        }
        let callable = offeredNames.intersection(allowedNames)
        let heading = "Callable names for THIS response: \(try json(callable.sorted()))."
        guard let loader = callable.sorted().first(where: {
            $0 == GroqToolCatalog.name || $0 == "functions." + GroqToolCatalog.name
        }) else { return heading + " Other inventory names are not loaded schemas." }
        var result = heading + " Eligible unloaded inventory names are loadable with \(loader); load needed schemas yourself, not user enablement."
        let unloaded = projection.loaderChoices.filter { !projection.selectedNames.contains($0) }
        let needsBrowserCue = nativeBrowserEntryNames.isDisjoint(with: callable)
            && !nativeBrowserEntryNames.isDisjoint(with: unloaded)
        func compactLoaderRecipe(example: String, lead: String, callLoadedTools: Bool,
                                 loaderAlone: Bool, browserCue: Bool) throws -> String {
            let call: [String: Any] = ["type": "tool_calls", "calls": [["name": loader,
                "arguments": ["catalog_revision": projection.revision, "names": [example]]]]]
            let wait = loaderAlone ? " alone; await matching output and next-request schema."
                : "; await next-request schema."
            return "Callable: \(try json(callable.sorted()))." + (callLoadedTools ? " Call loaded tools." : "")
                + lead + (try json(call)) + wait + " Load eligible names yourself; no user enablement."
                + (browserCue ? " Webpages use browser_*; computer_v2_* is native-app UI." : "")
        }
        if needsBrowserCue {
            result += " Webpages use browser_*; computer_v2_* is native-app UI."
        }
        // A preloaded historical reader is not an execution route. Only the
        // exact registered, currently offered/allowed reader is excluded here;
        // a foreign tool with the same spelling keeps legacy behavior.
        var ordinaryCallable = callable.subtracting([loader])
        if let validatedReaderName { ordinaryCallable.remove(validatedReaderName) }
        if !ordinaryCallable.isEmpty {
            result += " Call listed tools directly. Do not reload them."
            // Replacing optional schemas can leave an execution tool loaded
            // while the native unbound entry route is eligible but unloaded.
            // Existing callable entries need no extra load. Never infer need
            // from task text or borrow a same-named, unregistered tool.
            guard browserAvailability == .unbound, nativeBrowserEntryNames.isDisjoint(with: callable),
                  let entry = unloaded.first(where: { nativeBrowserEntryNames.contains($0)
                    && ($0 == "browser_open" || $0 == "functions.browser_open") })
                    ?? unloaded.first(where: { nativeBrowserEntryNames.contains($0) }) else { return result }
            return try compactLoaderRecipe(example: entry, lead: " Entry if needed: ",
                callLoadedTools: true, loaderAlone: false, browserCue: true)
        }
        guard let example = unloaded.first(where: { $0 == "exec_command" || $0 == "functions.exec_command" })
            ?? unloaded.first else { return result }
        // The inventory and exact loader schema already retain eligibility,
        // replacement/max-four, and no-execution rules. Keep this final cue
        // concise without changing the example choice or any callable schema.
        return try compactLoaderRecipe(example: example, lead: " Example only if needed: ",
            callLoadedTools: false, loaderAlone: true, browserCue: needsBrowserCue)
    }

    private static func currentGroqBrowserHandoff(tools: [String: OfferedTool], policy: ToolPolicy,
                                                  entryTools: [String: OfferedTool],
                                                  availability: EmbeddedBrowserToolAvailability?,
                                                  capabilities: ComputaModelToolCatalog.BrowserCapabilityDescriptor?) -> String {
        if let capabilities {
            let separation = entryTools.keys.contains { tools[$0] != nil && policy.allowedNames.contains($0) }
                ? " Webpages use browser_*; computer_v2_* is native-app UI." : ""
            if capabilities.state == .unbound {
                let open = capabilities.entry.first { $0 == "browser_open" || $0 == "functions.browser_open" }.map {
                    " When browser work is next, supplied URL: " + (capabilities.loaded.contains($0) ? "call " : "first load ") + $0 + "."
                } ?? ""
                let bind = capabilities.entry.first { $0 == "browser_bind" || $0 == "functions.browser_bind" }.map {
                    " Observed tab_id only: " + (capabilities.loaded.contains($0) ? "call " : "first load ") + $0 + "."
                } ?? ""
                return "Current browser state: unbound. Schemas do not bind pages. Page tools require this task's browser binding; click/fill also need current refs." + open + bind
                    + " Shell HTTP cannot verify browser state; empty tabs do not prove denial." + separation
            }
            let read = capabilities.eligible.first { $0 == "browser_read" || $0 == "functions.browser_read" }.map {
                " Fresh " + $0 + " needs no cursor."
            } ?? ""
            let continuation = capabilities.eligible.first { $0 == "browser_continue" || $0 == "functions.browser_continue" }.map {
                " " + $0 + " requires an observed next_cursor."
            } ?? ""
            return "Native page bound." + read + continuation + " Use current refs." + separation
        }
        // Preserve the existing narrow route when no descriptor is proved;
        // never advertise registered-deferred capability from a name alone.
        if availability == .unbound, !entryTools.isEmpty {
            let routes = entryTools.sorted { ($0.value.name, $0.key) > ($1.value.name, $1.key) }.map { name, tool in
                let use = tools[name] != nil && policy.allowedNames.contains(name) ? "call" : "first load"
                return tool.name == "browser_open"
                    ? "Supplied URL: \(use) \(name)."
                    : "Existing human tab with an observed tab_id: \(use) \(name)."
            }
            var result = "Current browser state: unbound. " + routes.joined(separator: " ")
                + " Loading schemas executes no task tools. Shell HTTP cannot verify browser state. Empty tabs do not prove denial."
                + " After entry check catalog_revision for reads/actions."
            if entryTools.keys.contains(where: { tools[$0] != nil && policy.allowedNames.contains($0) }) {
                result += " Webpages use browser_*; computer_v2_* is native-app UI."
            }
            return result
        }
        let allowed = tools.filter { policy.allowedNames.contains($0.key) && $0.value.nativeBrowserBit != 0 }
        guard !allowed.isEmpty else { return "" }
        switch availability {
        case .bound:
            return "Current browser state: native page bound. Fresh browser_read needs no cursor; browser_continue requires an observed next_cursor. Use loaded exact schemas and current refs."
        default: return ""
        }
    }

    /// Native state and the final validated catalog establish this handoff,
    /// never tool-output claims or browser-shaped names in retained history.
    private static func currentBrowserHandoff(tools: [String: OfferedTool], policy: ToolPolicy,
                                              availability: EmbeddedBrowserToolAvailability?) -> String {
        let allowed = tools.filter { policy.allowedNames.contains($0.key) && $0.value.nativeBrowserBit != 0 }
        if availability == .unbound {
            let entry = allowed.filter { ["browser_tabs", "browser_open", "browser_bind"].contains($0.value.name) }
            guard !entry.isEmpty else { return "" }
            var lines = [
                "COMPUTA_CURRENT_BROWSER_ENTRY:",
                "Kolmogor offers these permitted browser entry operations: \(entry.keys.sorted().joined(separator: ", ")). This turn has not bound a page yet.",
                "If the task needs a webpage, request the relevant browser operation. Kolmogor executes it outside this website. A text-only reply needs no tab inventory.",
            ]
            if let open = entry.filter({ $0.value.name == "browser_open" }).keys.sorted().first {
                lines.append("For a supplied URL, request \(open) with its exact URL in the url argument, including localhost URLs. This creates and binds a task page, subject to native permissions.")
            }
            if let tabs = entry.filter({ $0.value.name == "browser_tabs" }).keys.sorted().first {
                lines.append("To inspect existing user tabs, request \(tabs) with {}. An empty inventory does not establish denied browser access.")
            }
            if let bind = entry.filter({ $0.value.name == "browser_bind" }).keys.sorted().first {
                lines.append("For an existing user tab, request \(bind) only with a matching tab_id actually observed in this turn. Never invent a tab ID or reuse a historical binding.")
            }
            lines.append("Wait for matching output and use the next request's permitted schemas. This notice proves no website outcome or existing connection; actual errors, permissions and user scope still govern.")
            return lines.joined(separator: "\n")
        }
        guard availability == .bound else { return "" }
        let closeHandoff = allowed.filter { $0.value.name == "browser_close" }.keys.sorted().first.map { close in
            "If this turn opened the current tab (matching native open output: ownership=task_created) and the task calls for closing it, request \(close) with {} before the final answer. Verify released=true and existing_user_tab_preserved=true in its matching output. A website receipt does not close a tab. Preserve existing user tabs and report an unverified close."
        }
        guard let read = allowed.filter({ $0.value.browserReadMode == .fresh }).keys.sorted().first else {
            return closeHandoff ?? ""
        }
        var lines = [
            "COMPUTA_CURRENT_BROWSER_CAPABILITIES:",
            "This request has a native browser binding. Tool_choice permits these native browser tools: \(allowed.keys.sorted().joined(separator: ", ")).",
            "For a fresh current-page observation, call \(read) with {}. No continuation cursor is required.",
            "These are Kolmogor's local relay tools; absent website-native integrations do not make them unavailable. Actual tool errors, permissions and user scope still govern.",
        ]
        if let wait = allowed.filter({ $0.value.name == "browser_wait" }).keys.sorted().first {
            lines.append("\(wait) reports read-only readiness. After its matching output reports navigation ready, use \(read) for current page evidence and refs; readiness is not task success. Do not replay the preceding input.")
        }
        if let continuation = allowed.filter({ $0.value.name == "browser_continue" }).keys.sorted().first {
            lines.append("\(continuation) is only for a next_cursor from a current read, not a prerequisite for \(read).")
        }
        if let closeHandoff { lines.append(closeHandoff) }
        return lines.joined(separator: "\n")
    }

    /// Only actual local instruction fields can establish an already-supplied
    /// complete contract block. Never promote quoted user/history/tool data or
    /// join separate parts into a match that no individual instruction contains.
    private static func trustedInstructionText(in object: [String: Any]) -> [String] {
        var texts = (object["instructions"] as? String).map { [$0] } ?? []
        for message in object["input"] as? [[String: Any]] ?? [] {
            guard message["type"] == nil || message["type"] as? String == "message",
                  let role = message["role"] as? String, ["system", "developer"].contains(role) else { continue }
            if let content = message["content"] as? String {
                texts.append(content)
            } else if let parts = message["content"] as? [[String: Any]] {
                for part in parts {
                    guard let type = part["type"] as? String, ["input_text", "text"].contains(type),
                          let text = part["text"] as? String else { continue }
                    texts.append(text)
                }
            }
        }
        return texts
    }

    private enum GroqJSONPath: Hashable {
        case key(String), index(Int)
    }

    /// Replace only known native policy within independently trusted string
    /// values. Lexical edits preserve every other byte, including number/escape
    /// spellings and foreign prefixes/suffixes. Tool schema filtering is the
    /// separately authorized native catalog projection. Ambiguous duplicate
    /// keys fail closed rather than choosing which contract to present.
    private static func groqTrustedNativeProjection(_ source: String, object: [String: Any],
                                                     schemas: [[String: Any]],
                                                     domains: Set<ComputaAgentInstructions.GroqInstructionDomain>,
                                                     nativePermissionCompaction: Bool,
                                                     compactLoaderHistory: Bool, declaredCustomFunctionNames: Set<String> = [],
                                                     usesLoaderReferences: inout Bool) throws -> String {
        let permission = GroqNativePermissionPresentation.replacement(in: trustedInstructionText(in: object),
            enabled: nativePermissionCompaction)
        var replacements: [[GroqJSONPath]: (original: String, permission: GroqNativePermissionPresentation.Replacement?)] = [:]
        var trustedIndex = 0
        func consider(_ value: Any?, at path: [GroqJSONPath]) {
            guard let text = value as? String else { return }
            let matchedPermission = permission?.partIndex == trustedIndex ? permission : nil
            trustedIndex += 1
            let compact = ComputaAgentInstructions.groqCompactTrustedNativeText(text, domains: domains)
            if Data(text.utf8) != Data(compact.utf8) || matchedPermission != nil {
                replacements[path] = (text, matchedPermission)
            }
        }
        consider(object["instructions"], at: [.key("instructions")])
        for (index, item) in (object["input"] as? [[String: Any]] ?? []).enumerated() {
            guard item["type"] == nil || item["type"] as? String == "message",
                  let role = item["role"] as? String, ["system", "developer"].contains(role) else { continue }
            let path: [GroqJSONPath] = [.key("input"), .index(index), .key("content")]
            consider(item["content"], at: path)
            for (partIndex, part) in (item["content"] as? [[String: Any]] ?? []).enumerated() {
                guard let type = part["type"] as? String, ["input_text", "text"].contains(type) else { continue }
                consider(part["text"], at: path + [.index(partIndex), .key("text")])
            }
        }
        // References exist only in the website display. Preserve the call, its
        // ID, position, and complete native payload; refer only to an identical
        // preceding loader field of the same kind. Skip ambiguous history.
        let input = compactLoaderHistory ? (object["input"] as? [[String: Any]] ?? []) : []
        var loaderIDs = Set<String>(), callIDs = Set<String>(), outputIDs = Set<String>()
        var referenceFields = [Int: String]()
        var unambiguous = true
        for (index, item) in input.prefix(2048).enumerated() {
            guard let id = item["call_id"] as? String, id.hasPrefix("call_"), (6...256).contains(id.utf8.count),
                  id.utf8.allSatisfy({ (65...90).contains($0) || (97...122).contains($0)
                      || (48...57).contains($0) || $0 == 45 || $0 == 95 }) else { continue }
            switch item["type"] as? String {
            case "function_call", "custom_tool_call":
                guard callIDs.insert(id).inserted, !outputIDs.contains(id) else { unambiguous = false; continue }
                let name = item["name"] as? String, namespace = item["namespace"] as? String
                let isLoader = item["namespace"] == nil && (name == GroqToolCatalog.name || name == "functions." + GroqToolCatalog.name)
                    || namespace == "functions" && name == GroqToolCatalog.name
                if item["type"] as? String == "function_call" && isLoader {
                    loaderIDs.insert(id)
                    referenceFields[index] = "arguments"
                }
            case "function_call_output", "custom_tool_call_output":
                guard outputIDs.insert(id).inserted else { unambiguous = false; continue }
                if loaderIDs.contains(id) {
                    if item["type"] as? String == "function_call_output" { referenceFields[index] = "output" }
                    else { unambiguous = false }
                }
            default: continue
            }
        }
        if input.count > 2048 || !unambiguous || !loaderIDs.isSubset(of: outputIDs) || referenceFields.contains(where: { input[$0.key][$0.value] as? String == nil }) {
            referenceFields.removeAll()
        }
        var earlier = [String: [Data: Int]]()
        var functionChoicePaths = Set<[GroqJSONPath]>()
        if let choice = object["tool_choice"] as? [String: Any] {
            if choice["type"] as? String == "custom", let name = choice["name"] as? String,
               declaredCustomFunctionNames.contains(name) { functionChoicePaths.insert([.key("tool_choice"), .key("type")]) }
            if choice["type"] as? String == "allowed_tools", let choices = choice["tools"] as? [[String: Any]] {
                for (index, value) in choices.enumerated() where value["type"] as? String == "custom" {
                    if let name = value["name"] as? String, declaredCustomFunctionNames.contains(name) {
                        functionChoicePaths.insert([.key("tool_choice"), .key("tools"), .index(index), .key("type")])
                    }
                }
            }
        }
        let projectedTools = try JSONSerialization.data(withJSONObject: schemas, options: [.sortedKeys, .withoutEscapingSlashes])
        let bytes = Array(source.utf8)
        var position = 0, edits: [(Range<Int>, Data)] = []
        enum ScanFailure: Error { case ambiguous }
        func whitespace() { while position < bytes.count, [9, 10, 13, 32].contains(bytes[position]) { position += 1 } }
        func stringRange() throws -> Range<Int> {
            guard position < bytes.count, bytes[position] == 34 else { throw ScanFailure.ambiguous }
            let start = position
            position += 1
            while position < bytes.count {
                if bytes[position] == 92 { position += 2 }
                else if bytes[position] == 34 { position += 1; return start..<position }
                else { position += 1 }
            }
            throw ScanFailure.ambiguous
        }
        func decoded(_ range: Range<Int>) throws -> String {
            guard let value = try JSONSerialization.jsonObject(with: Data(bytes[range]), options: .fragmentsAllowed) as? String
            else { throw ScanFailure.ambiguous }
            return value
        }
        func value(_ path: [GroqJSONPath], depth: Int) throws {
            whitespace()
            let start = position
            try body(path, depth: depth)
            if path == [.key("tools")] { edits.append((start..<position, projectedTools)) }
            if functionChoicePaths.contains(path) { edits.append((start..<position, Data("\"function\"".utf8))) }
        }
        func body(_ path: [GroqJSONPath], depth: Int) throws {
            guard depth <= 256 else { throw ScanFailure.ambiguous }
            whitespace()
            guard position < bytes.count else { throw ScanFailure.ambiguous }
            switch bytes[position] {
            case 34:
                let range = try stringRange()
                if let replacement = replacements[path] {
                    guard Data(try decoded(range).utf8) == Data(replacement.original.utf8) else { throw ScanFailure.ambiguous }
                    let encoded = try groqCompactEncodedNativeString(Data(bytes[range]), decoded: replacement.original,
                        domains: domains, permissionReplacement: replacement.permission)
                    edits.append((range, encoded))
                } else if path.count == 3, path[0] == .key("input"), case let .index(index) = path[1],
                          case let .key(field) = path[2], referenceFields[index] == field,
                          (100...4098).contains(range.count) {
                    let literal = Data(bytes[range])
                    if let source = earlier[field]?[literal] {
                        // field is either "arguments" or "output" and source is a native index.
                        let pointer = Data("{\"$ref\":\"#/input/\(source)/\(field)\"}".utf8)
                        edits.append((range, pointer))
                        usesLoaderReferences = true
                    } else if (earlier[field]?.count ?? 0) < 64 {
                        earlier[field, default: [:]][literal] = index
                    }
                }
            case 123:
                position += 1; whitespace()
                if position < bytes.count, bytes[position] == 125 { position += 1; return }
                var keys = Set<String>()
                while true {
                    whitespace()
                    let key = try decoded(stringRange())
                    guard keys.insert(key).inserted else { throw ScanFailure.ambiguous }
                    whitespace()
                    guard position < bytes.count, bytes[position] == 58 else { throw ScanFailure.ambiguous }
                    position += 1
                    try value(path + [.key(key)], depth: depth + 1)
                    whitespace()
                    guard position < bytes.count else { throw ScanFailure.ambiguous }
                    if bytes[position] == 125 { position += 1; return }
                    guard bytes[position] == 44 else { throw ScanFailure.ambiguous }
                    position += 1
                }
            case 91:
                position += 1; whitespace()
                if position < bytes.count, bytes[position] == 93 { position += 1; return }
                var index = 0
                while true {
                    try value(path + [.index(index)], depth: depth + 1); index += 1
                    whitespace()
                    guard position < bytes.count else { throw ScanFailure.ambiguous }
                    if bytes[position] == 93 { position += 1; return }
                    guard bytes[position] == 44 else { throw ScanFailure.ambiguous }
                    position += 1
                }
            default:
                let start = position
                while position < bytes.count, ![9, 10, 13, 32, 44, 93, 125].contains(bytes[position]) { position += 1 }
                guard position > start else { throw ScanFailure.ambiguous }
            }
        }
        do {
            try value([], depth: 0); whitespace()
            guard position == bytes.count else { throw Failure.invalidRequest }
        } catch { throw Failure.invalidRequest }
        var result = Data(), start = 0
        for (range, replacement) in edits.sorted(by: { $0.0.lowerBound < $1.0.lowerBound }) {
            result.append(contentsOf: bytes[start..<range.lowerBound]); result.append(replacement)
            start = range.upperBound
        }
        result.append(contentsOf: bytes[start...])
        return String(decoding: result, as: UTF8.self)
    }

    /// Map decoded UTF-8 boundaries back to the original JSON string lexeme.
    /// This preserves even foreign \u escapes around the replaced native block.
    private static func groqCompactEncodedNativeString(_ encoded: Data, decoded: String,
        domains: Set<ComputaAgentInstructions.GroqInstructionDomain>,
        permissionReplacement: GroqNativePermissionPresentation.Replacement?) throws -> Data {
        let raw = Array(encoded), text = Data(decoded.utf8)
        if let permissionReplacement {
            guard permissionReplacement.sourceUTF8 == text,
                  permissionReplacement.range.lowerBound >= 0, permissionReplacement.range.upperBound <= text.count,
                  text.subdata(in: permissionReplacement.range) == Data(GroqNativePermissionPresentation.fullSource.utf8) else {
                throw Failure.invalidRequest
            }
        }
        guard raw.count >= 2, raw.first == 34, raw.last == 34 else { throw Failure.invalidRequest }
        var offsets = [Int: Int](), cursor = 1, decodedOffset = 0
        offsets[0] = cursor
        while cursor < raw.count - 1 {
            let start = cursor
            if raw[cursor] == 92 {
                guard cursor + 2 <= raw.count - 1 else { throw Failure.invalidRequest }
                cursor += 2
                if raw[start + 1] == 117 {
                    guard start + 6 <= raw.count - 1 else { throw Failure.invalidRequest }
                    cursor = start + 6
                    guard let first = Int(String(decoding: raw[(start + 2)..<(start + 6)], as: UTF8.self), radix: 16) else { throw Failure.invalidRequest }
                    if (0xD800...0xDBFF).contains(first) {
                        guard cursor + 6 <= raw.count - 1, raw[cursor] == 92, raw[cursor + 1] == 117,
                              let second = Int(String(decoding: raw[(cursor + 2)..<(cursor + 6)], as: UTF8.self), radix: 16),
                              (0xDC00...0xDFFF).contains(second) else { throw Failure.invalidRequest }
                        cursor += 6
                    } else if (0xDC00...0xDFFF).contains(first) { throw Failure.invalidRequest }
                }
                let fragment = Data([34] + Array(raw[start..<cursor]) + [34])
                guard let value = try JSONSerialization.jsonObject(with: fragment, options: .fragmentsAllowed) as? String
                else { throw Failure.invalidRequest }
                decodedOffset += value.utf8.count
            } else {
                cursor += 1; decodedOffset += 1
            }
            offsets[decodedOffset] = cursor
        }
        guard decodedOffset == text.count else { throw Failure.invalidRequest }
        var result = Data([34]), offset = 0, rawOffset = 1
        while offset < text.count {
            var matches = ComputaAgentInstructions.groqNativeInstructionReplacements(domains: domains).compactMap { before, after -> (Range<Int>, Data)? in
                text.range(of: before, in: offset..<text.count).map { ($0, after) }
            }
            if let permissionReplacement, permissionReplacement.range.lowerBound >= offset {
                matches.append((permissionReplacement.range, permissionReplacement.replacementUTF8))
            }
            guard let next = matches.min(by: { lhs, rhs in
                lhs.0.lowerBound == rhs.0.lowerBound ? lhs.0.count > rhs.0.count : lhs.0.lowerBound < rhs.0.lowerBound
            }) else { break }
            guard let start = offsets[next.0.lowerBound], let end = offsets[next.0.upperBound] else { throw Failure.invalidRequest }
            result.append(contentsOf: raw[rawOffset..<start])
            let replacement = try JSONSerialization.data(withJSONObject: String(decoding: next.1, as: UTF8.self),
                options: [.fragmentsAllowed, .withoutEscapingSlashes])
            result.append(replacement.dropFirst().dropLast())
            offset = next.0.upperBound; rawOffset = end
        }
        result.append(contentsOf: raw[rawOffset...])
        return result
    }

    /// Protect rendering-sensitive punctuation in JSON strings. ChatGPT's
    /// selected message DOM was observed changing the literal request after
    /// Send; shielding . : / is a mitigation hypothesis, not a parser diagnosis.
    /// Structural JSON punctuation and decoded values remain unchanged. Other
    /// providers retain literal URL punctuation. ChatGPT keeps ASCII intraword
    /// underscores readable: between ASCII letters/digits they cannot delimit
    /// CommonMark emphasis. Edge/repeated underscores retain existing shielding.
    /// Consume complete escape pairs
    /// so quotes and literal backslashes retain their decoded values.
    private static func displayStableJSON(_ original: String, shieldURLPunctuation: Bool = false) -> String {
        let bytes = Array(original.utf8)
        var index = 0
        var result: [UInt8] = []
        result.reserveCapacity(original.utf8.count)
        let hex = Array("0123456789abcdef".utf8)
        var inString = false
        var previousLiteralAlphanumeric = false
        func appendUnicodeEscape(_ byte: UInt8) {
            result.append(contentsOf: [92, 117, 48, 48, hex[Int(byte >> 4)], hex[Int(byte & 15)]])
        }
        func asciiAlphanumeric(_ byte: UInt8) -> Bool {
            (48...57).contains(byte) || (65...90).contains(byte) || (97...122).contains(byte)
        }
        while index < bytes.count {
            let byte = bytes[index]
            index += 1
            if !inString {
                result.append(byte)
                if byte == 34 { inString = true; previousLiteralAlphanumeric = false }
                continue
            }
            if byte == 34 {
                result.append(byte)
                inString = false
                previousLiteralAlphanumeric = false
                continue
            }
            if byte == 92, index < bytes.count {
                let escaped = bytes[index]
                index += 1
                previousLiteralAlphanumeric = false
                if escaped == 47 {
                    if shieldURLPunctuation { appendUnicodeEscape(escaped) }
                    else { result.append(escaped) }
                }
                else if escaped == 34 || escaped == 92 { appendUnicodeEscape(escaped) }
                else {
                    result.append(byte); result.append(escaped)
                    // Validated JSON's Unicode escape is one token. Its hex
                    // tail must not become a literal identifier neighbor.
                    if escaped == 117 {
                        result.append(contentsOf: bytes[index..<(index + 4)])
                        index += 4
                    }
                }
            } else if shieldURLPunctuation && byte == 95 && previousLiteralAlphanumeric && index < bytes.count
                        && asciiAlphanumeric(bytes[index]) {
                result.append(byte)
            } else if shieldURLPunctuation && [46, 47, 58].contains(byte)
                        || (33...44).contains(byte) || (59...64).contains(byte)
                        || (91...96).contains(byte) || (123...126).contains(byte) {
                appendUnicodeEscape(byte)
            } else {
                result.append(byte)
            }
            if byte != 92 { previousLiteralAlphanumeric = asciiAlphanumeric(byte) }
        }
        return String(decoding: result, as: UTF8.self)
    }

    /// Observes a rejection at its original validation guard; contains no page values.
    enum RejectedCallShape: String {
        case functionUsedInput = "function_used_input", customUsedArguments = "custom_used_arguments"
        case functionMissingArguments = "function_missing_arguments", customMissingInput = "custom_missing_input"
        case functionExtraKeys = "function_extra_keys", customExtraKeys = "custom_extra_keys"
        case argumentsString = "arguments_string", argumentsArray = "arguments_array"
        case argumentsNull = "arguments_null", argumentsScalar = "arguments_scalar"
        case customInputNotString = "custom_input_not_string"

        static func classify(_ call: [String: Any], custom: Bool) -> Self {
            let field = custom ? "input" : "arguments"
            let keys = Set(call.keys)
            if keys == ["name", custom ? "arguments" : "input"] { return custom ? .customUsedArguments : .functionUsedInput }
            if keys == ["name"] { return custom ? .customMissingInput : .functionMissingArguments }
            if keys != ["name", field] { return custom ? .customExtraKeys : .functionExtraKeys }
            if custom { return .customInputNotString }
            switch call[field] {
            case is String: return .argumentsString
            case is [Any]: return .argumentsArray
            case is NSNull: return .argumentsNull
            default: return .argumentsScalar
            }
        }
    }

    /// ChatGPT must use the complete envelope: native website cards can mix
    /// controls and suggestions into rendered prose. Other providers retain
    /// ordinary-text compatibility; prose never grants an action. Never extract
    /// or repair a call hidden inside surrounding text.
    static func parseEmbeddedReply(_ text: String, request: Request,
                                   onRejectedCall: ((RejectedCallShape, Bool) -> Void)? = nil) throws -> Reply {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { throw Failure.emptyReply }
        if isPlainEmbeddedReply(trimmed) {
            // This previously accepted prose is not a JSON format correction:
            // a website-native action may have happened outside host history.
            // Do not resend its request automatically.
            guard !request.requiresEmbeddedEnvelope else { throw Failure.unsupportedWebsiteResponse }
            return try validated(.message(text), request: request)
        }
        return try parseReply(text, request: request, requireEnvelope: true, onRejectedCall: onRejectedCall)
    }

    private static func isPlainEmbeddedReply(_ trimmed: String) -> Bool {
        !trimmed.isEmpty && trimmed.rangeOfCharacter(from: CharacterSet(charactersIn: "{}")) == nil
            && !trimmed.contains("```") && !trimmed.hasPrefix("[") && !trimmed.hasPrefix("\"")
    }

    static func malformedEmbeddedReplyDiagnostic(_ text: String, request: Request) -> MalformedEnvelopeDiagnostic? {
        do { _ = try parseEmbeddedReply(text, request: request); return nil }
        catch {
            guard (error as? Failure) == .malformedEnvelope else { return nil }
            return malformedEnvelopeDiagnostic(text, request: request, requireEnvelope: true)
        }
    }

    static func closedGroqRenderedMessage(_ text: String) -> String? {
        closedGroqMessage(text, messageKeys: ["text"], requiresMessageType: true)
    }

    /// Only an exact message envelope or ordinary text can be released from a
    /// verified rendered paragraph. Structured replies require literal proof.
    static func groqRenderedMessageText(_ text: String) -> String? {
        guard text.utf8.count <= 220_000 else { return nil }
        if let message = closedGroqRenderedMessage(text) { return message }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return isPlainEmbeddedReply(trimmed) && !trimmed.hasPrefix("]") ? text : nil
    }

    /// Groq has returned both sole-string fields as final answers. The server
    /// releases them only with native literal proof and saved cleanup.
    static func closedGroqLiteralOutputMessage(_ text: String) -> String? {
        closedGroqMessage(text, messageKeys: ["output", "value"], requiresMessageType: false)
    }

    private static func closedGroqMessage(_ text: String, messageKeys: Set<String>, requiresMessageType: Bool) -> String? {
        let bytes = Data(text.utf8)
        guard bytes.count <= 220_000,
              let envelope = try? JSONSerialization.jsonObject(with: bytes) as? [String: Any] else { return nil }
        var keys = Set(envelope.keys)
        if requiresMessageType {
            guard envelope["type"] as? String == "message" else { return nil }
            keys.remove("type")
        }
        guard keys.count == 1, let key = keys.first, messageKeys.contains(key),
              let message = envelope[key] as? String,
              !message.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              APIModelCorrectionJSON.isUnambiguous(bytes) else { return nil }
        return message
    }

    static func parseGroqRenderedMessage(_ text: String, request: Request) throws -> Reply {
        guard LocalModelCatalog.webProvider(for: request.model) == "groq",
              let message = groqRenderedMessageText(text) else { throw Failure.unsupportedWebsiteResponse }
        return try validated(.message(message), request: request)
    }

    static func parseGroqLiteralOutputMessage(_ text: String, request: Request) throws -> Reply {
        guard LocalModelCatalog.webProvider(for: request.model) == "groq",
              let message = closedGroqLiteralOutputMessage(text) else { throw Failure.unsupportedWebsiteResponse }
        return try validated(.message(message), request: request)
    }

    /// Generic callers keep ordinary-text compatibility. Strict envelope
    /// callers never repair or extract JSON.
    static func parseReply(_ text: String, request: Request, requireEnvelope: Bool = false,
                           onRejectedCall: ((RejectedCallShape, Bool) -> Void)? = nil) throws -> Reply {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { throw Failure.emptyReply }
        let candidate = removingJSONFence(trimmed)
        guard let data = candidate.data(using: .utf8),
              let envelope = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            // A damaged tool envelope must never be presented as a successful
            // final answer. Ordinary prose/code/JSON still remains ordinary text.
            if requireEnvelope || looksLikeToolEnvelope(candidate) { throw Failure.malformedEnvelope }
            return try validated(.message(text), request: request)
        }
        if request.limitsWebsiteCallsToOne, !APIModelCorrectionJSON.isUnambiguous(data) { throw Failure.malformedEnvelope }
        switch envelope["type"] as? String {
        case "message":
            guard Set(envelope.keys).isSubset(of: ["type", "text", "phase"]),
                  let message = envelope["text"] as? String else { throw Failure.malformedEnvelope }
            if let rawPhase = envelope["phase"] {
                guard let value = rawPhase as? String, let phase = AssistantPhase(rawValue: value) else {
                    throw Failure.malformedEnvelope
                }
                return try validated(.assistantMessage(message, phase: phase), request: request)
            }
            return try validated(.message(message), request: request)
        case "tool_calls":
            guard Set(envelope.keys).isSubset(of: ["type", "calls", "commentary"]),
                  let calls = envelope["calls"] as? [[String: Any]], !calls.isEmpty else {
                throw Failure.malformedEnvelope
            }
            if let commentary = envelope["commentary"], !(commentary is String) {
                throw Failure.malformedEnvelope
            }
            if request.limitsWebsiteCallsToOne, calls.count != 1 { throw Failure.websiteCallLimitExceeded }
            let singleUncommentedCall = calls.count == 1 && envelope["commentary"] == nil
            let validated = try calls.map { call -> ToolCall in
                guard let offeredName = call["name"] as? String, !offeredName.isEmpty else {
                    throw Failure.malformedEnvelope
                }
                guard let tool = request.tools[offeredName] else { throw Failure.unknownTool(offeredName) }
                guard request.toolPolicy.allowedNames.contains(offeredName) else { throw Failure.rejectedToolChoice }
                if request.declaredCustomFunctionSchemas[offeredName] != nil {
                    guard tool.isCustom, Set(call.keys) == ["name", "arguments"],
                          let arguments = call["arguments"] as? [String: Any],
                          let input = LiteralCustomToolTransport.literalInput(in: arguments) else {
                        throw Failure.customFunctionArgumentsInvalid
                    }
                    return ToolCall(name: tool.name, argumentsJSON: "", namespace: tool.namespace, customInput: input)
                }
                guard Set(call.keys).isSubset(of: ["name", tool.isCustom ? "input" : "arguments"]) else {
                    onRejectedCall?(.classify(call, custom: tool.isCustom), singleUncommentedCall)
                    throw Failure.unsupportedCallFields
                }
                if tool.isCustom {
                    guard let input = call["input"] as? String else {
                        onRejectedCall?(.classify(call, custom: true), singleUncommentedCall)
                        throw Failure.customInputMustBeString
                    }
                    return ToolCall(name: tool.name, argumentsJSON: "", namespace: tool.namespace, customInput: input)
                }
                guard let arguments = call["arguments"] as? [String: Any] else {
                    onRejectedCall?(.classify(call, custom: false), singleUncommentedCall)
                    throw Failure.argumentsMustBeObject
                }
                let encoded = try JSONSerialization.data(withJSONObject: arguments, options: [.sortedKeys, .withoutEscapingSlashes])
                return ToolCall(name: tool.name, argumentsJSON: String(decoding: encoded, as: UTF8.self), namespace: tool.namespace)
            }
            let reply: Reply = if let commentary = envelope["commentary"] as? String {
                .toolCallsWithCommentary(validated, commentary)
            } else {
                .toolCalls(validated)
            }
            return try self.validated(reply, request: request)
        default:
            if requireEnvelope { throw Failure.malformedEnvelope }
            return try validated(.message(text), request: request)
        }
    }

    /// A rejected call can request one correction only when the current native
    /// catalog permits loading its exact name. This never validates its arguments
    /// against an absent schema or accepts/loads/dispatches the rejected call.
    static func isGroqUnloadedToolCorrectionCandidate(_ text: String, requestedName: String,
                                                       request: Request) -> Bool {
        guard LocalModelCatalog.webProvider(for: request.model) == "groq",
              let seed = request.groqToolCatalogSeed,
              let catalog = try? GroqToolCatalog.baseline(for: seed),
              request.tools[requestedName] == nil,
              let entry = catalog.inventory.first(where: { $0.name == requestedName }),
              entry.callable, entry.allowed,
              seed.callableNames.contains(requestedName), seed.allowedNames.contains(requestedName),
              [GroqToolCatalog.name, "functions." + GroqToolCatalog.name].contains(where: {
                  request.tools[$0] != nil && request.toolPolicy.allowedNames.contains($0)
                      && catalog.selectedNames.contains($0)
              }),
              request.maximumToolCalls == nil || request.maximumToolCalls! >= 1 else { return false }
        let candidate = removingJSONFence(text.trimmingCharacters(in: .whitespacesAndNewlines))
        let data = Data(candidate.utf8)
        guard !data.isEmpty, data.count <= maximumPromptBytes,
              APIModelCorrectionJSON.isUnambiguous(data),
              let envelope = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              Set(envelope.keys) == ["type", "calls"], envelope["type"] as? String == "tool_calls",
              let calls = envelope["calls"] as? [[String: Any]], calls.count == 1,
              let call = calls.first, call["name"] as? String == requestedName else { return false }
        if entry.isCustom {
            return Set(call.keys) == ["name", "input"] && call["input"] is String
        }
        return Set(call.keys) == ["name", "arguments"] && call["arguments"] is [String: Any]
    }

    /// Narrow one rejected alternate envelope to a correction request only.
    /// The original reply remains malformed; no call or repaired reply escapes.
    static func isGroqEnvelopeFormatCorrectionCandidate(_ text: String, request: Request) -> Bool {
        guard LocalModelCatalog.webProvider(for: request.model) == "groq",
              request.limitsWebsiteCallsToOne else { return false }
        let candidate = removingJSONFence(text.trimmingCharacters(in: .whitespacesAndNewlines))
        let data = Data(candidate.utf8)
        guard !data.isEmpty, data.count <= maximumPromptBytes,
              APIModelCorrectionJSON.isUnambiguous(data),
              let envelope = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              Set(envelope.keys) == ["tool_calls"],
              let calls = envelope["tool_calls"] as? [[String: Any]], calls.count == 1,
              let call = calls.first, Set(call.keys) == ["name", "arguments"],
              let name = call["name"] as? String,
              request.tools[name] != nil, request.toolPolicy.allowedNames.contains(name),
              call["arguments"] is [String: Any],
              let canonical = try? JSONSerialization.data(withJSONObject: ["type": "tool_calls", "calls": calls],
                  options: [.sortedKeys, .withoutEscapingSlashes]),
              let validated = try? parseReply(String(decoding: canonical, as: UTF8.self),
                  request: request, requireEnvelope: true),
              case let .toolCalls(validatedCalls) = validated, validatedCalls.count == 1 else { return false }
        return true
    }

    /// Diagnose exactly the existing malformed-envelope failure without
    /// changing acceptance, repairing JSON, or exposing provider response data.
    /// Other failures (including unoffered tools) keep their existing identity.
    static func malformedEnvelopeDiagnostic(_ text: String, request: Request,
                                            requireEnvelope: Bool = true) -> MalformedEnvelopeDiagnostic? {
        do {
            _ = try parseReply(text, request: request, requireEnvelope: requireEnvelope)
            return nil
        } catch {
            guard (error as? Failure) == .malformedEnvelope else { return nil }
        }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let candidate = removingJSONFence(trimmed)
        let diagnostic: (MalformedEnvelopeDiagnostic.Reason) -> MalformedEnvelopeDiagnostic = {
            .init(reason: $0, utf8Bytes: text.utf8.count, fenced: candidate != trimmed)
        }
        // Fragments distinguish valid scalar/array JSON from invalid JSON for
        // diagnostics only. parseReply above remains the acceptance authority.
        guard let object = try? JSONSerialization.jsonObject(with: Data(candidate.utf8), options: .fragmentsAllowed) else {
            return diagnostic(.invalidJSON)
        }
        guard let envelope = object as? [String: Any] else { return diagnostic(.notObject) }
        switch envelope["type"] as? String {
        case "message":
            guard Set(envelope.keys).isSubset(of: ["type", "text", "phase"]) else { return diagnostic(.invalidEnvelopeFields) }
            guard envelope["text"] is String else { return diagnostic(.invalidMessageText) }
            if let rawPhase = envelope["phase"], (rawPhase as? String).flatMap(AssistantPhase.init(rawValue:)) == nil {
                return diagnostic(.invalidMessagePhase)
            }
            return nil
        case "tool_calls":
            guard Set(envelope.keys).isSubset(of: ["type", "calls", "commentary"]) else { return diagnostic(.invalidEnvelopeFields) }
            if let commentary = envelope["commentary"], !(commentary is String) {
                return diagnostic(.invalidToolCommentary)
            }
            guard let calls = envelope["calls"] as? [[String: Any]], !calls.isEmpty else {
                return diagnostic(.invalidCalls)
            }
            if calls.contains(where: { ($0["name"] as? String)?.isEmpty != false }) {
                return diagnostic(.invalidCallName)
            }
            return nil
        default:
            return diagnostic(.missingOrUnknownType)
        }
    }

    /// All items are buffered from the website before this stream is emitted.
    /// Browser providers do not expose verified token counts, so usage is null.
    static func streamData(
        for reply: Reply,
        request: Request,
        responseID: String = "resp_" + UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased(),
        createdAt: Int = Int(Date().timeIntervalSince1970),
        websiteModelEvidence: WebsiteModelEvidence? = nil,
        websiteSelectionEvidence: WebsiteSelectionEvidence? = nil,
        websiteToolSelection: String? = nil
    ) throws -> Data {
        guard websiteModelEvidence == nil || websiteSelectionEvidence == nil else { throw Failure.invalidRequest }
        let selectionEvidence = websiteSelectionEvidence ?? websiteModelEvidence.map(WebsiteSelectionEvidence.model)
        _ = try validated(reply, request: request)
        let output = outputItems(for: reply, request: request, responseID: responseID)
        let initial = response(request: request, reply: reply, responseID: responseID, createdAt: createdAt, output: [], completed: false, websiteSelectionEvidence: selectionEvidence, websiteToolSelection: websiteToolSelection)
        var events: [[String: Any]] = [
            ["type": "response.created", "response": initial],
            ["type": "response.in_progress", "response": initial],
        ]
        for (index, item) in output.enumerated() {
            let id = item["id"] as! String
            if item["type"] as? String == "message" {
                let content = item["content"] as! [[String: Any]]
                let part = content[0]
                let text = part["text"] as! String
                var pending = item
                pending["status"] = "in_progress"
                pending["content"] = [] as [String]
                let common: [String: Any] = ["item_id": id, "output_index": index, "content_index": 0]
                events.append(["type": "response.output_item.added", "output_index": index, "item": pending])
                events.append(common.merging(["type": "response.content_part.added", "part": ["type": "output_text", "text": "", "annotations": [] as [String]]]) { _, new in new })
                events.append(common.merging(["type": "response.output_text.delta", "delta": text]) { _, new in new })
                events.append(common.merging(["type": "response.output_text.done", "text": text]) { _, new in new })
                events.append(common.merging(["type": "response.content_part.done", "part": part]) { _, new in new })
            } else {
                // The engine consumes complete function/custom calls in item.done.
                var pending = item
                pending["status"] = "in_progress"
                let custom = item["type"] as? String == "custom_tool_call"
                let field = custom ? "input" : "arguments"
                let eventName = custom ? "custom_tool_call_input" : "function_call_arguments"
                pending[field] = ""
                events.append(["type": "response.output_item.added", "output_index": index, "item": pending])
                let common: [String: Any] = ["item_id": id, "output_index": index, "call_id": item["call_id"]!, "name": item["name"]!]
                events.append(common.merging(["type": "response.\(eventName).delta", "delta": item[field]!]) { _, new in new })
                events.append(common.merging(["type": "response.\(eventName).done", field: item[field]!]) { _, new in new })
            }
            events.append(["type": "response.output_item.done", "output_index": index, "item": item])
        }
        let completed = response(request: request, reply: reply, responseID: responseID, createdAt: createdAt, output: output, completed: true, websiteSelectionEvidence: selectionEvidence, websiteToolSelection: websiteToolSelection)
        events.append(["type": "response.completed", "response": completed])
        var result = Data()
        for (sequence, var event) in events.enumerated() {
            event["sequence_number"] = sequence
            let encoded = try JSONSerialization.data(withJSONObject: event, options: [.sortedKeys, .withoutEscapingSlashes])
            result.append(Data("event: \(event["type"] as! String)\ndata: ".utf8))
            result.append(encoded)
            result.append(Data("\n\n".utf8))
        }
        result.append(Data("data: [DONE]\n\n".utf8))
        return result
    }

    static func completedResponse(
        for reply: Reply,
        request: Request,
        responseID: String = "resp_" + UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased(),
        createdAt: Int = Int(Date().timeIntervalSince1970),
        websiteModelEvidence: WebsiteModelEvidence? = nil,
        websiteSelectionEvidence: WebsiteSelectionEvidence? = nil,
        websiteToolSelection: String? = nil
    ) throws -> Data {
        guard websiteModelEvidence == nil || websiteSelectionEvidence == nil else { throw Failure.invalidRequest }
        let selectionEvidence = websiteSelectionEvidence ?? websiteModelEvidence.map(WebsiteSelectionEvidence.model)
        _ = try validated(reply, request: request)
        return try JSONSerialization.data(withJSONObject: response(
            request: request, reply: reply, responseID: responseID, createdAt: createdAt,
            output: outputItems(for: reply, request: request, responseID: responseID), completed: true, websiteSelectionEvidence: selectionEvidence, websiteToolSelection: websiteToolSelection
        ), options: [.sortedKeys, .withoutEscapingSlashes])
    }

    private static func validated(_ reply: Reply, request: Request) throws -> Reply {
        switch reply {
        case .message, .assistantMessage:
            guard !request.toolPolicy.requiresCall else { throw Failure.rejectedToolChoice }
        case let .toolCalls(calls), let .toolCallsWithCommentary(calls, _):
            guard !calls.isEmpty else { throw Failure.malformedEnvelope }
            if request.limitsWebsiteCallsToOne, calls.count != 1 { throw Failure.websiteCallLimitExceeded }
            guard request.parallelToolCalls || calls.count == 1 else { throw Failure.parallelToolCallsUnsupported }
            if let maximum = request.maximumToolCalls, calls.count > maximum { throw Failure.toolCallLimitExceeded }
            for call in calls {
                let name = call.namespace.map { "\($0).\(call.name)" } ?? call.name
                guard let tool = request.tools[name] else { throw Failure.unknownTool(name) }
                guard request.toolPolicy.allowedNames.contains(name) else { throw Failure.rejectedToolChoice }
                if tool.isCustom {
                    guard call.customInput != nil, call.argumentsJSON.isEmpty else { throw Failure.customInputMustBeString }
                } else {
                    guard call.customInput == nil,
                          let arguments = try? JSONSerialization.jsonObject(with: Data(call.argumentsJSON.utf8)) as? [String: Any] else {
                        throw Failure.argumentsMustBeObject
                    }
                    if let mode = tool.browserReadMode {
                        if mode == .fresh, arguments["cursor"] != nil { throw Failure.invalidBrowserReadArguments }
                        do { try EmbeddedBrowserTools.validate(tool: tool.name, arguments: arguments) }
                        catch { throw Failure.invalidBrowserReadArguments }
                    }
                }
            }
        }
        return reply
    }

    private static func booleanParameter(_ name: String, in object: [String: Any], defaultValue: Bool, nullable: Bool = true) throws -> Bool {
        guard let raw = object[name] else { return defaultValue }
        if nullable, raw is NSNull { return defaultValue }
        guard let number = raw as? NSNumber, CFGetTypeID(number) == CFBooleanGetTypeID() else {
            throw Failure.invalidParameter(name)
        }
        return number.boolValue
    }

    private static func toolPolicy(_ raw: Any?, tools: [String: OfferedTool]) throws -> ToolPolicy {
        let allNames = Set(tools.keys)
        guard let raw, !(raw is NSNull) else { return .init(allowedNames: allNames, requiresCall: false, mode: .auto) }
        if let mode = raw as? String {
            switch mode {
            case "auto": return .init(allowedNames: allNames, requiresCall: false, mode: .auto)
            case "none": return .init(allowedNames: [], requiresCall: false, mode: .none)
            case "required":
                guard !allNames.isEmpty else { throw Failure.invalidToolChoice }
                return .init(allowedNames: allNames, requiresCall: true, mode: .required)
            default: throw Failure.invalidToolChoice
            }
        }
        guard let choice = raw as? [String: Any] else { throw Failure.invalidToolChoice }
        func toolName(_ value: [String: Any]) throws -> String {
            guard Set(value.keys) == ["type", "name"], let name = value["name"] as? String,
                  let tool = tools[name], let type = value["type"] as? String,
                  type == (tool.isCustom ? "custom" : "function") else { throw Failure.invalidToolChoice }
            return name
        }
        if choice["type"] as? String == "allowed_tools" {
            guard Set(choice.keys).isSubset(of: ["type", "mode", "tools"]),
                  let values = choice["tools"] as? [[String: Any]], !values.isEmpty, values.count <= 128 else {
                throw Failure.invalidToolChoice
            }
            let names = try values.map(toolName)
            guard Set(names).count == names.count else { throw Failure.invalidToolChoice }
            let mode: String
            if let rawMode = choice["mode"] {
                guard let value = rawMode as? String else { throw Failure.invalidToolChoice }
                mode = value
            } else { mode = "auto" }
            guard ["auto", "required", "none"].contains(mode) else { throw Failure.invalidToolChoice }
            return .init(allowedNames: mode == "none" ? [] : Set(names), requiresCall: mode == "required",
                mode: mode == "none" ? .allowedNone : mode == "required" ? .allowedRequired : .allowedAuto)
        }
        return .init(allowedNames: [try toolName(choice)], requiresCall: true, mode: .selected)
    }

    /// Website adapters have no sampler or provider-side storage controls. The
    /// numeric defaults below describe this adapter's normalized contract;
    /// they are not measurements of the website's inaccessible sampler.
    private static func responseConfiguration(_ object: [String: Any], schemas: [[String: Any]], parallel: Bool) throws -> Data {
        if try booleanParameter("store", in: object, defaultValue: false, nullable: false) { throw Failure.unsupportedParameter("store") }
        if try booleanParameter("background", in: object, defaultValue: false, nullable: false) { throw Failure.unsupportedParameter("background") }
        let defaults: [String: Double] = ["temperature": 1, "top_p": 1, "presence_penalty": 0, "frequency_penalty": 0, "top_logprobs": 0]
        for (name, expected) in defaults {
            guard let raw = object[name], !(raw is NSNull) else { continue }
            guard let value = raw as? NSNumber, CFGetTypeID(value) != CFBooleanGetTypeID(), value.doubleValue.isFinite else {
                throw Failure.invalidParameter(name)
            }
            if value.doubleValue != expected { throw Failure.unsupportedParameter(name) }
        }
        if let truncation = object["truncation"] {
            guard let value = truncation as? String, ["auto", "disabled"].contains(value) else { throw Failure.invalidParameter("truncation") }
        }
        if let tier = object["service_tier"] {
            guard let value = tier as? String, ["auto", "default"].contains(value) else { throw Failure.unsupportedParameter("service_tier") }
        }
        var text: [String: Any] = ["format": ["type": "text"]]
        if let raw = object["text"], !(raw is NSNull) {
            guard let value = raw as? [String: Any], Set(value.keys).isSubset(of: ["format", "verbosity"]) else { throw Failure.invalidParameter("text") }
            if let format = value["format"], !(format is NSNull) {
                guard let spec = format as? [String: Any], Set(spec.keys) == ["type"], spec["type"] as? String == "text" else {
                    throw Failure.unsupportedParameter("text.format")
                }
            }
            if let rawVerbosity = value["verbosity"] {
                guard let verbosity = rawVerbosity as? String, ["low", "medium", "high"].contains(verbosity) else { throw Failure.invalidParameter("text.verbosity") }
                text["verbosity"] = verbosity
            }
        }
        for name in ["max_output_tokens", "max_tool_calls"] {
            if let raw = object[name], !(raw is NSNull) {
                guard let n = raw as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID(), n.doubleValue.isFinite,
                      n.doubleValue.rounded(.towardZero) == n.doubleValue,
                      n.doubleValue >= (name == "max_output_tokens" ? 16 : 1),
                      n.doubleValue <= Double(Int32.max) else { throw Failure.invalidParameter(name) }
            }
        }
        if let raw = object["reasoning"], !(raw is NSNull) {
            guard let value = raw as? [String: Any], Set(value.keys).isSubset(of: ["effort", "summary"]) else { throw Failure.invalidParameter("reasoning") }
            for (name, allowed) in ["effort": ["none", "minimal", "low", "medium", "high", "xhigh"], "summary": ["concise", "detailed", "auto"]] {
                if let rawValue = value[name], !(rawValue is NSNull) {
                    guard let text = rawValue as? String, allowed.contains(text) else { throw Failure.invalidParameter("reasoning.\(name)") }
                }
            }
        }
        var metadata: [String: String] = [:]
        if let raw = object["metadata"], !(raw is NSNull) {
            guard let value = raw as? [String: String], value.count <= 16,
                  value.allSatisfy({ $0.key.count <= 64 && $0.value.count <= 512 }) else { throw Failure.invalidParameter("metadata") }
            metadata = value
        }
        for name in ["safety_identifier", "prompt_cache_key"] {
            if let raw = object[name], !(raw is NSNull) {
                guard let value = raw as? String, value.count <= 64 else { throw Failure.invalidParameter(name) }
            }
        }
        if let raw = object["stream_options"], !(raw is NSNull) {
            guard let value = raw as? [String: Any], Set(value.keys).isSubset(of: ["include_obfuscation"]) else { throw Failure.invalidParameter("stream_options") }
            if try booleanParameter("include_obfuscation", in: value, defaultValue: false, nullable: false) {
                throw Failure.unsupportedParameter("stream_options.include_obfuscation")
            }
        }
        if let raw = object["include"], !(raw is NSNull) {
            guard let values = raw as? [String] else { throw Failure.invalidParameter("include") }
            // The pinned Codex engine sends this optional include on every
            // request. No reasoning items or encrypted payload are invented;
            // absence of such items remains a valid response to this hint.
            guard values.allSatisfy({ $0 == "reasoning.encrypted_content" }) else { throw Failure.unsupportedParameter("include") }
        }
        func normalizedTool(_ tool: [String: Any]) -> [String: Any] {
            var value = tool
            if value["type"] as? String == "function" {
                value["description"] = value["description"] ?? NSNull()
                value["strict"] = value["strict"] ?? NSNull()
            } else if value["type"] as? String == "namespace", let children = value["tools"] as? [[String: Any]] {
                value["tools"] = children.map(normalizedTool)
            }
            return value
        }
        var choice: Any = object["tool_choice"] ?? "auto"
        if choice is NSNull { choice = "auto" }
        if var allowed = choice as? [String: Any], allowed["type"] as? String == "allowed_tools", allowed["mode"] == nil {
            allowed["mode"] = "auto"; choice = allowed
        }
        let result: [String: Any] = [
            "previous_response_id": NSNull(), "instructions": object["instructions"] ?? NSNull(),
            "tools": schemas.map(normalizedTool), "tool_choice": choice, "truncation": "disabled",
            "parallel_tool_calls": parallel, "text": text, "temperature": 1, "top_p": 1,
            "presence_penalty": 0, "frequency_penalty": 0, "top_logprobs": 0, "reasoning": NSNull(),
            "max_output_tokens": NSNull(), "max_tool_calls": object["max_tool_calls"] ?? NSNull(), "store": false,
            "background": false, "service_tier": "default", "metadata": metadata,
            "safety_identifier": NSNull(), "prompt_cache_key": NSNull(),
        ]
        return try JSONSerialization.data(withJSONObject: result, options: [.sortedKeys, .withoutEscapingSlashes])
    }

    private static func insertTool(_ schema: [String: Any], namespace: String?, into tools: inout [String: OfferedTool]) throws {
        guard let type = schema["type"] as? String, type == "function" || type == "custom" else { throw Failure.unsupportedToolType }
        guard let name = schema["name"] as? String, !name.isEmpty else { throw Failure.invalidTools }
        if type == "function", !(schema["parameters"] is [String: Any]) { throw Failure.invalidTools }
        if let description = schema["description"], !(description is NSNull), !(description is String) { throw Failure.invalidTools }
        if type == "function", let strict = schema["strict"], !(strict is NSNull) {
            guard let value = strict as? NSNumber, CFGetTypeID(value) == CFBooleanGetTypeID() else { throw Failure.invalidTools }
            // Object shape and offered identity are validated here; the host
            // executor validates its own native argument contract. Arbitrary
            // client JSON Schema enforcement is not yet implemented.
            if value.boolValue { throw Failure.unsupportedParameter("tools.strict") }
        }
        if type == "custom", let format = schema["format"], !(format is [String: Any]) { throw Failure.invalidTools }
        let offeredName = namespace.map { "\($0).\(name)" } ?? name
        guard tools[offeredName] == nil else { throw Failure.invalidTools }
        let readMode = type == "function" ? (schema["parameters"] as? [String: Any]).flatMap {
            ComputaModelToolCatalog.browserReadMode(name: name, namespace: namespace, schema: $0)
        } : nil
        let browserBit = ComputaModelToolCatalog.nativeBrowserToolName(schema, namespace: namespace)
            .flatMap { ToolCatalogDiagnostic.browserNames.firstIndex(of: $0) }.map { UInt16(1) << $0 } ?? 0
        tools[offeredName] = OfferedTool(name: name, namespace: namespace, isCustom: type == "custom",
            browserReadMode: readMode, nativeBrowserBit: browserBit)
    }

    private static func rejectUnsupportedModalities(in input: Any?) throws {
        guard let items = input as? [Any] else { return }
        for value in items {
            guard let item = value as? [String: Any] else { continue }
            switch item["type"] as? String {
            case "item_reference": throw Failure.unsupportedParameter("input.item_reference")
            case "message":
                try rejectUnsupportedContentParts(item["content"])
            case nil where item["role"] is String:
                // Responses also accepts messages without an explicit type.
                try rejectUnsupportedContentParts(item["content"])
            case "function_call_output", "custom_tool_call_output":
                // Codex serializes structured tool observations as an output
                // content array. A string output is ordinary quoted tool data.
                try rejectUnsupportedContentParts(item["output"])
            default:
                break
            }
        }
    }

    private static func rejectUnsupportedContentParts(_ content: Any?) throws {
        guard let parts = content as? [Any] else { return }
        for value in parts {
            guard let part = value as? [String: Any] else { continue }
            switch part["type"] as? String {
            case "input_image": throw Failure.unsupportedModality(.image)
            case "input_audio": throw Failure.unsupportedModality(.audio)
            case "input_file": throw Failure.unsupportedModality(.file)
            case "input_video": throw Failure.unsupportedModality(.video)
            default: break
            }
        }
        // Do not recursively inspect arbitrary objects or parse text as JSON:
        // page text, tool arguments, and examples can legitimately mention
        // input_image/input_audio without being attachments.
    }

    private static func removingJSONFence(_ text: String) -> String {
        guard text.count >= 6, text.hasPrefix("```"), text.hasSuffix("```") else { return text }
        let end = text.index(text.endIndex, offsetBy: -3)
        if let newline = text.firstIndex(of: "\n") {
            let label = text[text.index(text.startIndex, offsetBy: 3)..<newline]
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if label.isEmpty || label.lowercased() == "json" {
                return text[text.index(after: newline)..<end].trimmingCharacters(in: .whitespacesAndNewlines)
            }
        }
        // A website can render a whole JSON wrapper inline. Remove only its
        // exact outer delimiters; the complete body still must parse as JSON.
        // Never search for an object inside prose or repair damaged JSON.
        let content = text[text.index(text.startIndex, offsetBy: 3)..<end]
        guard let boundary = content.firstIndex(where: \.isWhitespace),
              content[..<boundary].lowercased() == "json" else { return text }
        return content[boundary...].trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func looksLikeToolEnvelope(_ text: String) -> Bool {
        guard text.hasPrefix("{") else { return false }
        return text.range(of: #"["']type["']\s*:\s*["']tool_calls["']"#, options: .regularExpression) != nil
    }

    /// Native staging uses the same IDs/namespace/payload items as both actual
    /// encoders. This is not HTTP-write acknowledgement or completion evidence.
    static func nativeOutputItems(for reply: Reply, request: Request, responseID: String) -> [[String: Any]] {
        outputItems(for: reply, request: request, responseID: responseID)
    }

    private static func outputItems(for reply: Reply, request: Request, responseID: String) -> [[String: Any]] {
        let identity = responseID.hasPrefix("resp_") ? String(responseID.dropFirst(5)) : responseID
        switch reply {
        case let .message(text):
            return [["id": "msg_\(identity)", "type": "message", "role": "assistant", "status": "completed", "phase": "final_answer",
                     "content": [["type": "output_text", "text": text, "annotations": [] as [String]]]]]
        case let .assistantMessage(text, phase):
            return [["id": "msg_\(identity)", "type": "message", "role": "assistant", "status": "completed", "phase": phase.rawValue,
                     "content": [["type": "output_text", "text": text, "annotations": [] as [String]]]]]
        case let .toolCallsWithCommentary(calls, commentary):
            return outputItems(for: .assistantMessage(commentary, phase: .commentary), request: request, responseID: responseID)
                + outputItems(for: .toolCalls(calls), request: request, responseID: responseID)
        case let .toolCalls(calls):
            return calls.enumerated().map { index, call in
                let callID = request.compactGroqCallIDs ? compactNativeCallID(responseID: responseID, index: index)
                    : "call_\(identity)_\(index)"
                var item: [String: Any] = ["id": "fc_\(identity)_\(index)", "type": "function_call", "status": "completed",
                                          "call_id": callID, "name": call.name, "arguments": call.argumentsJSON]
                if let input = call.customInput {
                    item["type"] = "custom_tool_call"
                    item["id"] = "ctc_\(identity)_\(index)"
                    item.removeValue(forKey: "arguments")
                    item["input"] = input
                }
                if let namespace = call.namespace { item["namespace"] = namespace }
                return item
            }
        }
    }

    private static func compactNativeCallID(responseID: String, index: Int) -> String {
        var source = Data()
        for part in [Data(responseID.utf8), Data(String(index).utf8)] {
            source.append(Data("\(part.count):".utf8)); source.append(part)
        }
        let raw = Data(SHA256.hash(data: source).prefix(16))
        let value = raw.base64EncodedString().replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
        return "call_" + value
    }

    private static func response(request: Request, reply: Reply, responseID: String, createdAt: Int, output: [[String: Any]], completed: Bool, websiteSelectionEvidence: WebsiteSelectionEvidence? = nil, websiteToolSelection: String? = nil) -> [String: Any] {
        let finalText: String
        let endTurn: Bool
        switch reply {
        case let .message(text): finalText = completed ? text : ""; endTurn = true
        case let .assistantMessage(text, phase): finalText = completed ? text : ""; endTurn = phase == .finalAnswer
        case let .toolCallsWithCommentary(_, commentary): finalText = completed ? commentary : ""; endTurn = false
        case .toolCalls: finalText = ""; endTurn = false
        }
        // Configuration was validated before the browser was contacted.
        var value = (try? JSONSerialization.jsonObject(with: request.responseConfiguration)) as? [String: Any] ?? [:]
        value.merge(["id": responseID, "object": "response", "created_at": createdAt, "model": request.model,
                "completed_at": completed ? createdAt : NSNull(),
                "status": completed ? "completed" : "in_progress", "output": output, "output_text": finalText,
                "error": NSNull(), "incomplete_details": NSNull(), "usage": NSNull(),
                "end_turn": completed ? endTurn : false]) { _, new in new }
        // This reserved key describes host selection, never execution. A client
        // metadata value cannot impersonate the host's finite diagnostic.
        var metadata = value["metadata"] as? [String: Any] ?? [:]
        var metadataChanged = metadata.removeValue(forKey: "computa_website_tool_selection") != nil
        if let websiteSelectionEvidence {
            metadata = websiteSelectionEvidence.responseMetadata(preserving: metadata)
            metadataChanged = true
        }
        if let websiteToolSelection {
            metadata["computa_website_tool_selection"] = websiteToolSelection
            metadataChanged = true
        }
        if metadataChanged { value["metadata"] = metadata }
        return value
    }
}
