import Foundation

// MARK: Endpoint facts

extension ModelEndpoint {
    /// Per-token input price used to rank providers. A real $0 is 0, so a
    /// free endpoint is the cheapest; variable ("-1") and missing prices are
    /// nil and rank last. (`promptCostPer1M` is nil for $0 as well.)
    package var rankingInputPrice: Double? { PriceDisplay.perToken(pricing?.prompt) }

    /// The lowest input price in `endpoints`, for the "Cheapest input" seal.
    package static func cheapestInputPrice(in endpoints: [ModelEndpoint]) -> Double? {
        endpoints.compactMap(\.rankingInputPrice).min()
    }
}

// MARK: Catalog routes

extension ModelInfo {
    /// API routes from the catalog's top-level `endpoints`; nil when the
    /// field is missing (caches written by older builds).
    package var apiRoutes: [String]? {
        guard let values = apiEndpoints?.values, !values.isEmpty else { return nil }
        return values
    }

    /// `:batch` variants: callable only through `/api/v1/batches`.
    package var isBatchOnly: Bool {
        if let routes = apiRoutes { return routes.allSatisfy { $0.hasSuffix("/batches") } }
        return id.hasSuffix(":batch")
    }

    /// Whether `/chat/completions` accepts this model. Without route data
    /// (older caches) everything but a `:batch` id is assumed to.
    package var supportsChatCompletions: Bool {
        if let routes = apiRoutes { return routes.contains { $0.hasSuffix("/chat/completions") } }
        return !id.hasSuffix(":batch")
    }

    /// Text comes out (or the catalog doesn't say).
    package var producesText: Bool {
        outputModalities.isEmpty || outputModalities.contains("text")
    }

    /// Usable by Chat, Agent and Test Suite: a chat-completions model that
    /// answers in text.
    package var isChatCapable: Bool { supportsChatCompletions && producesText }
}
