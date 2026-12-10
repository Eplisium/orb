import Foundation
import ORBCore

// MARK: - Fuzzy matching and palette index (Phase 2). Pure and testable.

enum FuzzyMatcher {
    /// Higher is better; nil means no match. Empty query matches with 0.
    /// Tiers: exact > prefix > word-start substring > substring > subsequence.
    static func score(query: String, in text: String) -> Double? {
        score(folded: fold(query), in: text)
    }

    /// The query in the form `score(folded:in:)` compares against. A search
    /// folds its query once, not once per candidate.
    static func fold(_ query: String) -> [Character] {
        Array(query.lowercased())
    }

    static func score(folded q: [Character], in text: String) -> Double? {
        if q.isEmpty { return 0 }
        let t = Array(text.lowercased())
        guard q.count <= t.count else { return nil }
        let lengthPenalty = Double(t.count) * 0.1

        if q == t { return 1000 }
        if t.starts(with: q) { return 800 - lengthPenalty }

        if let start = firstSubstring(q, in: t) {
            return (isWordStart(t, start) ? 600 : 400) - Double(start) * 0.5 - lengthPenalty
        }

        // Subsequence with word-start / adjacency bonuses.
        var ti = 0
        var score = 100.0
        var previous = -2
        var first = -1
        for ch in q {
            while ti < t.count, t[ti] != ch { ti += 1 }
            guard ti < t.count else { return nil }
            if first < 0 { first = ti }
            if isWordStart(t, ti) { score += 15 }
            if ti == previous + 1 { score += 8 }
            previous = ti
            ti += 1
        }
        let span = previous - first + 1
        score -= Double(span - q.count) * 0.5
        return score - lengthPenalty
    }

    private static func firstSubstring(_ q: [Character], in t: [Character]) -> Int? {
        guard q.count <= t.count else { return nil }
        // Compared in place: no array per start offset.
        for start in 0...(t.count - q.count) where t[start..<(start + q.count)].elementsEqual(q) {
            return start
        }
        return nil
    }

    private static func isWordStart(_ t: [Character], _ i: Int) -> Bool {
        i == 0 || !(t[i - 1].isLetter || t[i - 1].isNumber)
    }
}

enum PaletteGroup: String, CaseIterable, Identifiable {
    case sections = "Sections"
    case actions = "Actions"
    /// Favourites when the query is empty; the whole catalog once you type.
    case models = "Models"
    case conversations = "Recent conversations"
    var id: String { rawValue }
}

struct PaletteModel: Equatable {
    let id: String
    let name: String
}

struct PaletteConversation: Equatable {
    let id: UUID
    let title: String
    let mode: PlaygroundMode
    let createdAt: Date
    /// Newest message time. A month-old chat continued today is recent.
    var lastActivityAt: Date? = nil

    var recency: Date { max(lastActivityAt ?? createdAt, createdAt) }
}

/// Palette items the palette performs itself rather than handing to the
/// main window (they don't need it, or must work from any section).
enum PaletteLocalCommand: Equatable, Hashable {
    case lock
    case openSettingsPane(SettingsPane)
    case checkForUpdates
}

struct PaletteItem: Identifiable, Equatable {
    let id: String
    let group: PaletteGroup
    let title: String
    let subtitle: String?
    let symbol: String
    let shortcut: String?
    let action: ShellAction
    /// When set, the palette runs this instead of sending `action`.
    var localCommand: PaletteLocalCommand? = nil
}

struct PaletteGroupResult: Equatable {
    let group: PaletteGroup
    let items: [PaletteItem]
}

struct PaletteIndex: Equatable {
    static let emptyQueryLimit = 5
    static let queryLimit = 8

    var favoriteModels: [PaletteModel]
    var conversations: [PaletteConversation]
    /// Every catalog model; searched once the user types.
    var catalogModels: [PaletteModel] = []
    /// The browser's selected model, for "Copy Model ID".
    var focusedModelID: String? = nil
    /// Whether "Lock ORB" is offered (the lock is turned on).
    var canLock = false

    /// A favourite outranks an equally good catalog match.
    static let favoriteBonus = 40.0

    static let actionItems: [PaletteItem] =
        [
            PaletteItem(
                id: "act.newChat", group: .actions, title: "New Chat", subtitle: nil,
                symbol: "square.and.pencil", shortcut: "⌘N", action: .newChat),
            PaletteItem(
                id: "act.newAgent", group: .actions, title: "New Agent Session", subtitle: nil,
                symbol: "wand.and.stars", shortcut: "⇧⌘N", action: .newAgent),
            PaletteItem(
                id: "act.refresh", group: .actions, title: "Refresh Models", subtitle: nil,
                symbol: "arrow.clockwise", shortcut: "⌘R", action: .refreshModels),
            PaletteItem(
                id: "act.sidebar", group: .actions, title: "Toggle Sidebar", subtitle: nil,
                symbol: "sidebar.leading", shortcut: nil, action: .toggleSidebar),
            PaletteItem(
                id: "act.settings", group: .actions, title: "Open Settings", subtitle: nil,
                symbol: "gearshape", shortcut: "⌘,", action: .openSettings),
            PaletteItem(
                id: "act.shortcuts", group: .actions, title: "Keyboard Shortcuts", subtitle: nil,
                symbol: "keyboard", shortcut: "⌘/", action: .showShortcuts),
            PaletteItem(
                id: "act.compare", group: .actions, title: "Open Compare", subtitle: nil,
                symbol: "square.split.2x1", shortcut: ShortcutCommand.openCompare.combo.display, action: .openCompare),
        ]
        + ModelExportFormat.allCases.map { format in
            PaletteItem(
                id: "act.export.\(format.rawValue)", group: .actions, title: "Export Model List as \(format.title)…",
                subtitle: nil, symbol: "square.and.arrow.up", shortcut: nil, action: .exportModels(format))
        }
        + SettingsPane.allCases.map { pane in
            PaletteItem(
                id: "act.settings.\(pane.rawValue)", group: .actions, title: "Settings: \(pane.title)",
                subtitle: nil, symbol: pane.symbol, shortcut: nil, action: .openSettings,
                localCommand: .openSettingsPane(pane))
        }
        + [
            PaletteItem(
                id: "act.updates", group: .actions, title: "Check for Updates…", subtitle: nil,
                symbol: "arrow.down.circle", shortcut: nil, action: .openSettings,
                localCommand: .checkForUpdates)
        ]

    /// Actions that depend on app state (selected model, lock).
    var contextualActionItems: [PaletteItem] {
        var items: [PaletteItem] = []
        if let id = focusedModelID {
            items.append(
                PaletteItem(
                    id: "act.copyModelID", group: .actions, title: "Copy Model ID", subtitle: id,
                    symbol: "doc.on.doc", shortcut: ShortcutCommand.copyModelID.combo.display,
                    action: .copyModelID(id)))
        }
        if canLock {
            items.append(
                PaletteItem(
                    id: "act.lock", group: .actions, title: "Lock ORB", subtitle: nil,
                    symbol: "lock", shortcut: ShortcutCommand.lockNow.combo.display,
                    action: .openSettings, localCommand: .lock))
        }
        return items
    }

    static var sectionItems: [PaletteItem] {
        ShellShortcuts.sidebarOrder.map { section in
            PaletteItem(
                id: "sec.\(section.rawValue)", group: .sections, title: section.title, subtitle: nil,
                symbol: section.icon,
                shortcut: ShellShortcuts.shortcutDisplay(for: section),
                action: .section(section)
            )
        }
    }

    func results(query rawQuery: String) -> [PaletteGroupResult] {
        let query = rawQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        let limit = query.isEmpty ? Self.emptyQueryLimit : Self.queryLimit

        let favoriteIDs = Set(favoriteModels.map(\.id))
        var models = favoriteModels.map { model in
            PaletteItem(
                id: "model.\(model.id)", group: .models, title: model.name, subtitle: model.id,
                symbol: "star.fill", shortcut: nil, action: .selectModel(model.id))
        }
        if !query.isEmpty {
            models += catalogModels.filter { !favoriteIDs.contains($0.id) }.map { model in
                PaletteItem(
                    id: "model.\(model.id)", group: .models, title: model.name, subtitle: model.id,
                    symbol: "cpu", shortcut: nil, action: .selectModel(model.id))
            }
        }
        let recent = conversations.sorted { $0.recency > $1.recency }.map { c in
            PaletteItem(
                id: "conv.\(c.id.uuidString)", group: .conversations, title: c.title,
                subtitle: c.mode.rawValue,
                symbol: c.mode == .chat ? "bubble.left" : "wand.and.stars",
                shortcut: nil, action: .openConversation(c.id, c.mode))
        }

        let candidates: [(PaletteGroup, [PaletteItem], Int?)] = [
            (.sections, Self.sectionItems, nil),
            (.actions, Self.actionItems + contextualActionItems, nil),
            (.models, models, limit),
            (.conversations, recent, limit),
        ]
        let folded = FuzzyMatcher.fold(query)
        return candidates.compactMap { group, items, cap in
            var ranked: [PaletteItem]
            if query.isEmpty {
                ranked = items
            } else {
                ranked = items.enumerated().compactMap { offset, item -> (Double, Int, PaletteItem)? in
                    let titleScore = FuzzyMatcher.score(folded: folded, in: item.title)
                    let subScore = item.subtitle.flatMap { FuzzyMatcher.score(folded: folded, in: $0) }.map { $0 * 0.9 }
                    guard var best = [titleScore, subScore].compactMap({ $0 }).max() else { return nil }
                    if group == .models, case .selectModel(let id) = item.action, favoriteIDs.contains(id) {
                        best += Self.favoriteBonus
                    }
                    return (best, offset, item)
                }
                .sorted { $0.0 != $1.0 ? $0.0 > $1.0 : $0.1 < $1.1 }
                .map(\.2)
            }
            if let cap { ranked = Array(ranked.prefix(cap)) }
            return ranked.isEmpty ? nil : PaletteGroupResult(group: group, items: ranked)
        }
    }

    static func flatten(_ groups: [PaletteGroupResult]) -> [PaletteItem] {
        groups.flatMap(\.items)
    }
}

extension PaletteIndex {
    /// The index the shell hands the palette, built from the live sources:
    /// the whole catalog (favourites are its starred subset), each
    /// conversation's last activity, and the browser's selected model.
    static func make(
        catalog: [ModelInfo], favoriteIDs: Set<String>, conversations: [ChatConversation], focusedModelID: String?
    ) -> PaletteIndex {
        // One row per id: a repeated catalog entry would repeat a row id.
        var seen = Set<String>()
        let models = catalog.filter { seen.insert($0.id).inserted }.map { PaletteModel(id: $0.id, name: $0.name) }
        return PaletteIndex(
            favoriteModels: models.filter { favoriteIDs.contains($0.id) },
            conversations: conversations.map {
                PaletteConversation(
                    id: $0.id, title: $0.title, mode: $0.mode, createdAt: $0.createdAt, lastActivityAt: $0.lastActivity)
            },
            catalogModels: models,
            focusedModelID: focusedModelID
        )
    }
}

/// Remembers the last search so the palette ranks the catalog once per
/// query, not on every read of its results within a render or on a re-render
/// that changed nothing it searches.
@MainActor
final class PaletteResultsMemo {
    private var last: (index: PaletteIndex, query: String, groups: [PaletteGroupResult])?
    /// How many searches actually ran (tests).
    private(set) var searchCount = 0

    func results(for index: PaletteIndex, query: String) -> [PaletteGroupResult] {
        if let last, last.query == query, last.index == index { return last.groups }
        searchCount += 1
        let groups = index.results(query: query)
        last = (index, query, groups)
        return groups
    }
}
