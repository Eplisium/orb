import Foundation

// MARK: - Favorite-aware model catalog

package struct AgentModelSection: Identifiable {
    package let title: String
    package let models: [ModelInfo]

    package var id: String { title }
}

package enum AgentModelCatalog {
    package static func sections(
        models: [ModelInfo],
        favoriteIds: Set<String>,
        searchText: String,
        toolCapableOnly: Bool,
        recentIds: [String] = [],
        sortField: SortField = .name,
        sortOrder: SortOrder = .ascending
    ) -> [AgentModelSection] {
        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let filtered = models.filter { model in
            let supportsRequestedMode = !toolCapableOnly || model.supportsTools
            let matchesSearch = query.isEmpty
                || model.name.lowercased().contains(query)
                || model.id.lowercased().contains(query)
                || model.provider.lowercased().contains(query)
            return supportsRequestedMode && matchesSearch
        }

        // Favorites keep their own complete, stably-sorted home; recents and
        // the remainder are disjoint from it (and from each other), so no
        // model row appears twice in the picker.
        let favorites = sort(
            filtered.filter { favoriteIds.contains($0.id) },
            by: sortField, order: sortOrder
        )

        var claimed = Set(favoriteIds)
        var recents: [ModelInfo] = []
        for id in recentIds {
            guard !claimed.contains(id),
                  let model = filtered.first(where: { $0.id == id }) else { continue }
            claimed.insert(id)
            recents.append(model)
        }

        let remaining = sort(
            filtered.filter { !claimed.contains($0.id) },
            by: sortField, order: sortOrder
        )

        var sections: [AgentModelSection] = []
        if !favorites.isEmpty {
            sections.append(AgentModelSection(title: "Favorites", models: favorites))
        }
        if !recents.isEmpty {
            sections.append(AgentModelSection(title: "Recents", models: recents))
        }
        if !remaining.isEmpty {
            sections.append(AgentModelSection(
                title: toolCapableOnly ? "Tool-capable models" : "All models",
                models: remaining
            ))
        }
        return sections
    }

    /// Why the picker has nothing to list.
    package enum EmptyState: Equatable {
        /// The catalog itself is empty: not loaded yet, or the load failed.
        case catalogNotLoaded
        /// Models exist, but none pass the search and filters.
        case noMatches

        package var title: String {
            switch self {
            case .catalogNotLoaded: return "Models are not loaded yet"
            case .noMatches: return "No matching models"
            }
        }

        package func guidance(toolCapableOnly: Bool) -> String {
            switch self {
            case .catalogNotLoaded:
                return "Choose Go ▸ Refresh Models (⌘R) to load the catalog. If the list stays empty, check your network connection."
            case .noMatches:
                return toolCapableOnly
                    ? "Try another search or include models without function calling."
                    : "Try another search."
            }
        }
    }

    /// Nil when there are results to show.
    package static func emptyState(catalogIsEmpty: Bool, hasResults: Bool) -> EmptyState? {
        if hasResults { return nil }
        return catalogIsEmpty ? .catalogNotLoaded : .noMatches
    }

    /// The model Return selects: the first row in display order.
    static func firstResult(in sections: [AgentModelSection]) -> ModelInfo? {
        sections.lazy.compactMap(\.models.first).first
    }

    /// Sorts a section's models by the chosen field and direction. Missing
    /// values always sort last (in both directions) and ties break on name,
    /// so the comparison is consistent in every direction. Prices follow the
    /// model browser's rule (`ModelSorter.sortablePrice`): free counts as 0,
    /// and only variable or unknown prices are missing. Pure — unit-tested
    /// directly.
    static func sort(
        _ models: [ModelInfo],
        by field: SortField,
        order: SortOrder
    ) -> [ModelInfo] {
        models.sorted { lhs, rhs in
            // Missing values always sort last, in either direction.
            let lhsMissing = isMissing(lhs, field)
            let rhsMissing = isMissing(rhs, field)
            if lhsMissing != rhsMissing { return !lhsMissing }
            if !lhsMissing {
                let result = valueCompare(lhs, rhs, by: field)
                if result == .orderedAscending { return order == .ascending }
                if result == .orderedDescending { return order == .descending }
            }
            // Ties break on name for a stable, reproducible order.
            return lhs.name.localizedCaseInsensitiveCompare(rhs.name) == .orderedAscending
        }
    }

    private static func isMissing(_ model: ModelInfo, _ field: SortField) -> Bool {
        switch field {
        case .name, .provider: return false
        case .contextLength: return model.contextLength == nil
        case .created: return model.created == nil
        case .designElo: return model.bestDesignElo == nil
        default: return ModelSorter.key(model, field) == nil
        }
    }

    /// Three-way comparison over present values only (missing handled above).
    private static func valueCompare(_ lhs: ModelInfo, _ rhs: ModelInfo, by field: SortField) -> ComparisonResult {
        switch field {
        case .name:
            return lhs.name.localizedCaseInsensitiveCompare(rhs.name)
        case .provider:
            return lhs.provider.localizedCaseInsensitiveCompare(rhs.provider)
        case .contextLength:
            return compareValues(lhs.contextLength, rhs.contextLength)
        case .created:
            return compareValues(lhs.created, rhs.created)
        case .designElo:
            return compareValues(lhs.bestDesignElo, rhs.bestDesignElo)
        default:
            return compareValues(ModelSorter.key(lhs, field), ModelSorter.key(rhs, field))
        }
    }

    private static func compareValues<T: Comparable>(_ lhs: T?, _ rhs: T?) -> ComparisonResult {
        guard let lhs, let rhs else { return .orderedSame }
        if lhs < rhs { return .orderedAscending }
        if lhs > rhs { return .orderedDescending }
        return .orderedSame
    }
}

// MARK: - OpenRouter function-calling wire models

struct AgentCompletionRequest: Encodable {
    let model: String
    let messages: [AgentAPIMessage]
    let tools: [AgentToolDefinition]?
    let toolChoice: String?
    let temperature: Double

    enum CodingKeys: String, CodingKey {
        case model, messages, tools, temperature
        case toolChoice = "tool_choice"
    }
}

struct AgentCompletionResponse: Decodable {
    let choices: [AgentChoice]
    let usage: ChatUsage?
    let error: ChatAPIError?

    private enum CodingKeys: String, CodingKey {
        case choices, usage, error
    }

    package init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        choices = try container.decodeIfPresent([AgentChoice].self, forKey: .choices) ?? []
        usage = try container.decodeIfPresent(ChatUsage.self, forKey: .usage)
        error = try container.decodeIfPresent(ChatAPIError.self, forKey: .error)
    }
}

struct AgentChoice: Decodable {
    let message: AgentAPIMessage
    let finishReason: String?

    enum CodingKeys: String, CodingKey {
        case message
        case finishReason = "finish_reason"
    }
}

package struct AgentAPIMessage: Codable, Sendable {
    package let role: String
    /// Plain-text content. Mutually exclusive with `parts` on the wire: when
    /// attachments are present the message encodes as a content-part array.
    package let content: String?
    /// Multimodal content parts. Encodes as `content: [...]` when non-nil.
    let parts: [MessageContentPart]?
    package let toolCalls: [AgentToolCall]?
    package let toolCallId: String?
    let name: String?
    /// Generated images attached to an assistant message (`images: [...]`).
    let images: [AssistantImagePart]?
    /// Structured reasoning blocks the API returned for this assistant
    /// message. OpenRouter requires the consecutive sequence to be passed
    /// back unmodified on the following tool turn, so this is encoded to the
    /// wire verbatim (F07).
    package let reasoningDetails: [ReasoningDetail]?

    package init(
        role: String,
        content: String? = nil,
        parts: [MessageContentPart]? = nil,
        toolCalls: [AgentToolCall]? = nil,
        toolCallId: String? = nil,
        name: String? = nil,
        images: [AssistantImagePart]? = nil,
        reasoningDetails: [ReasoningDetail]? = nil
    ) {
        self.role = role
        self.content = content
        self.parts = parts
        self.toolCalls = toolCalls
        self.toolCallId = toolCallId
        self.name = name
        self.images = images
        self.reasoningDetails = reasoningDetails
    }

    /// Convenience for a multimodal user turn: text plus attachment parts.
    /// A nil/empty text produces a parts-only message with no empty text part.
    static func multimodal(role: String = "user", text: String?, parts: [MessageContentPart]) -> AgentAPIMessage {
        var all: [MessageContentPart] = []
        if let text, !text.isEmpty { all.append(.textPart(text)) }
        all += parts
        return .init(role: role, parts: all)
    }

    enum CodingKeys: String, CodingKey {
        case role, content, name, images
        case toolCalls = "tool_calls"
        case toolCallId = "tool_call_id"
        case reasoningDetails = "reasoning_details"
    }

    package init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        role = try container.decode(String.self, forKey: .role)
        // `content` is polymorphic: a string, a part array, or null.
        // Try the string form first; the part array only when that fails.
        if let text = try? container.decode(String.self, forKey: .content) {
            content = text
            parts = nil
        } else if let decoded = try? container.decode([MessageContentPart].self, forKey: .content) {
            parts = decoded
            content = nil
        } else if (try? container.decodeNil(forKey: .content)) == true {
            content = nil
            parts = nil
        } else {
            content = try container.decodeIfPresent(String.self, forKey: .content)
            parts = nil
        }
        toolCalls = try container.decodeIfPresent([AgentToolCall].self, forKey: .toolCalls)
        toolCallId = try container.decodeIfPresent(String.self, forKey: .toolCallId)
        name = try container.decodeIfPresent(String.self, forKey: .name)
        images = try container.decodeIfPresent([AssistantImagePart].self, forKey: .images)
        reasoningDetails = try container.decodeIfPresent([ReasoningDetail].self, forKey: .reasoningDetails)
    }

    package func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(role, forKey: .role)
        if let parts {
            try container.encode(parts, forKey: .content)
        } else {
            try container.encodeIfPresent(content, forKey: .content)
        }
        try container.encodeIfPresent(toolCalls, forKey: .toolCalls)
        try container.encodeIfPresent(toolCallId, forKey: .toolCallId)
        try container.encodeIfPresent(name, forKey: .name)
        try container.encodeIfPresent(images, forKey: .images)
        // Omitted when absent so messages without reasoning details keep the
        // exact wire shape they always had.
        try container.encodeIfPresent(reasoningDetails, forKey: .reasoningDetails)
    }
}

package struct AgentToolCall: Codable, Sendable {
    package let id: String
    let type: String
    let function: AgentFunctionCall

    package init(id: String, type: String, function: AgentFunctionCall) {
        self.id = id
        self.type = type
        self.function = function
    }
}

package struct AgentFunctionCall: Codable, Sendable {
    let name: String
    let arguments: String

    package init(name: String, arguments: String) {
        self.name = name
        self.arguments = arguments
    }
}

package struct AgentToolDefinition: Codable, Sendable {
    let type: String
    package let function: AgentToolFunctionDefinition

    package init(function: AgentToolFunctionDefinition) {
        self.type = "function"
        self.function = function
    }
}

package struct AgentToolFunctionDefinition: Codable, Sendable {
    package let name: String
    let description: String
    let parameters: AgentToolSchema
}

/// A tool's parameter schema. Native ORB tools use the flat `.native` form;
/// MCP-provided tools carry arbitrary JSON Schema through `.raw` so nested
/// objects, arrays, and enums survive the trip to OpenRouter intact.
enum AgentToolSchema: Codable, Sendable {
    case native(AgentToolParameters)
    case raw(JSONValue)

    package init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if let native = try? container.decode(AgentToolParameters.self) {
            self = .native(native)
        } else {
            self = .raw(try container.decode(JSONValue.self))
        }
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .native(let value): try container.encode(value)
        case .raw(let value): try container.encode(value)
        }
    }
}

struct AgentToolParameters: Codable, Sendable {
    let type: String
    let properties: [String: AgentToolProperty]
    let required: [String]

    package init(properties: [String: AgentToolProperty], required: [String] = []) {
        self.type = "object"
        self.properties = properties
        self.required = required
    }
}

struct AgentToolProperty: Codable, Sendable {
    let type: String
    let description: String
}

package struct NativeAgentToolResult: Sendable, Equatable {
    package let content: String
    package let isError: Bool

    package init(content: String, isError: Bool) {
        self.content = content
        self.isError = isError
    }
}

package struct AssembledAgentToolCall: Sendable, Equatable {
    let index: Int
    package let id: String
    package let type: String
    package let name: String
    package let arguments: String

    package init(index: Int, id: String, type: String, name: String, arguments: String) {
        self.index = index
        self.id = id
        self.type = type
        self.name = name
        self.arguments = arguments
    }
}

package enum NativeAgentEvent: Sendable, Equatable {
    case modelTurnStarted(Int)
    case textDelta(String)
    case reasoningDelta(String)
    /// Structured reasoning blocks streamed for the current turn, forwarded
    /// so the UI/persistence layer can store the same wire state the agent
    /// keeps in its history (pitfall 28: both streaming paths stay in sync).
    case reasoningDetails([ReasoningDetail])
    case toolCallUpdated(AssembledAgentToolCall)
    /// A risky call is waiting for the user's decision; nothing has run yet.
    /// `.toolExecutionStarted` follows only if the call is approved.
    case awaitingApproval(AssembledAgentToolCall)
    case toolExecutionStarted(AssembledAgentToolCall)
    /// Rolling tail of a running tool's live output (run_command), throttled
    /// to a few updates per second. The final result still arrives as
    /// `.toolResult`, always after the last `.toolOutput` for that call.
    case toolOutput(AssembledAgentToolCall, String)
    case toolResult(AssembledAgentToolCall, NativeAgentToolResult)
    case usage(turn: Int, cumulative: ChatUsage)
    case turnFinished(reason: String?)
    /// The turn budget is spent; the agent is composing a final tool-free answer.
    case finalizing
    /// A turn failed transiently and is being re-sent; carries the status text.
    case retrying(String)
    case runCompleted
}

package struct NativeAgentRunResult: Sendable {
    package let response: String
    package let history: [AgentAPIMessage]
    package let usage: ChatUsage?
    package let toolNames: [String]
    /// Tool call display summaries for UI rendering.
    let toolCallDisplays: [ToolCallDisplay]
    /// Tool result messages for insertion into the conversation.
    let toolMessages: [ChatMessage]
    /// True when the run exhausted its turn budget and was force-summarized,
    /// so the UI can say the answer may be incomplete.
    package let hitToolBudget: Bool
    /// Raw primary finish reason of the final model turn (e.g. "length").
    package let finishReason: String?
    /// Independent helper ledger charges, excluded from `usage`.
    let helperUsage: AgentHelperUsage
    /// Complete model + helper cost for between-run budget checks. Unknown
    /// model or helper charges keep this nil; never use the subtotal as a cap.
    package var reportedTotalCost: Double? {
        guard let cost = usage?.cost, cost.isFinite, cost >= 0,
              usage?.unpricedRequests == 0, helperUsage.isComplete else { return nil }
        let total = cost + helperUsage.knownCostSubtotal
        return total.isFinite ? total : nil
    }
    package var knownTotalCostSubtotal: Double {
        (usage?.knownCostSubtotal ?? 0) + helperUsage.knownCostSubtotal
    }

    package init(
        response: String,
        history: [AgentAPIMessage],
        usage: ChatUsage?,
        toolNames: [String],
        toolCallDisplays: [ToolCallDisplay],
        toolMessages: [ChatMessage],
        hitToolBudget: Bool = false,
        finishReason: String? = nil,
        helperUsage: AgentHelperUsage = .init()
    ) {
        self.response = response
        self.history = history
        self.usage = usage
        self.toolNames = toolNames
        self.toolCallDisplays = toolCallDisplays
        self.toolMessages = toolMessages
        self.hitToolBudget = hitToolBudget
        self.finishReason = finishReason
        self.helperUsage = helperUsage
    }
}

package enum NativeAgentError: LocalizedError {
    case invalidResponse
    case api(String)
    case exhausted
    case invalidToolCall(String)
    case truncatedToolCall
    case duplicateToolCallID(String)
    case reasoningOnly

    package var errorDescription: String? {
        switch self {
        case .invalidResponse:
            return "OpenRouter returned an invalid agent response."
        case .api(let message):
            return message
        case .exhausted:
            return "The agent reached its tool-call limit before completing the task."
        case .invalidToolCall(let message):
            return "Invalid streamed tool call: \(message)"
        case .truncatedToolCall:
            return "The model's tool calls were truncated at its output limit several times in a row, so the run stopped. Nothing truncated was executed."
        case .duplicateToolCallID(let id):
            return "OpenRouter returned duplicate tool-call ID \(id)."
        case .reasoningOnly:
            return "The model returned only reasoning and never produced a final answer."
        }
    }
}


/// Where a running tool sends live output. The runner binds it around each
/// tool execution; tools read it with `ToolOutputRelay.current`.
package enum ToolOutputRelay {
    @TaskLocal package static var current: (@Sendable (String) -> Void)?
}
