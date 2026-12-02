import AppKit
import Foundation
import SwiftUI
import Testing
@testable import ORB

// MARK: - Auto-follow decisions (macOS 15 `onScrollGeometryChange` inputs)

@Suite("Conversation screen: auto-follow")
struct ConversationAutoFollowTests {
    private let viewport: CGFloat = 600
    private let padding: CGFloat = 28

    /// A reading as `onScrollGeometryChange` reports it: `offset` is the
    /// visible rect's distance into the content (scrolled-down distance).
    private func metrics(offset: CGFloat, height: CGFloat, viewport: CGFloat? = nil) -> ConversationScrollMetrics {
        ConversationScrollMetrics(top: -offset, contentHeight: height,
                                  viewportHeight: viewport ?? self.viewport, bottomPadding: padding)
    }

    @Test("ScrollGeometry maps to the content top the old preference key measured")
    func geometryMapping() {
        let geometry = ScrollGeometry(contentOffset: CGPoint(x: 0, y: 340), contentSize: CGSize(width: 800, height: 2_000),
                                      contentInsets: EdgeInsets(), containerSize: CGSize(width: 800, height: 600))
        let reading = ConversationScrollMetrics(geometry, bottomPadding: 28)
        #expect(reading.top == -340)
        #expect(reading.contentHeight == 2_000)
        #expect(reading.viewportHeight == 600)
        // The 1-pt sentinel ends where the LazyVStack ends: above the padding.
        let sentinel: CGFloat = 1_632  // -340 + 2000 - 28
        #expect(reading.sentinelBottom == sentinel)
    }

    @Test("a top content inset reads as the content origin, as the named coordinate space did")
    func insetMapping() {
        let geometry = ScrollGeometry(contentOffset: CGPoint(x: 0, y: -12), contentSize: CGSize(width: 800, height: 900),
                                      contentInsets: EdgeInsets(top: 12, leading: 0, bottom: 0, trailing: 0),
                                      containerSize: CGSize(width: 800, height: 600))
        #expect(ConversationScrollMetrics(geometry, bottomPadding: 28).top == 12)
    }

    @Test("follows by default; streaming growth alone never disengages it")
    func growthKeepsFollowing() {
        var follow = ConversationAutoFollow()
        #expect(follow.followsLatest)
        var height: CGFloat = 800
        for _ in 0..<50 {
            height += 40
            // Follow-scroll keeps the visible rect pinned to the end.
            let decided = follow.observe(metrics(offset: height - viewport, height: height))
            #expect(!decided)
        }
        #expect(follow.followsLatest)
    }

    @Test("small wheel ticks add up across follow-scroll corrections and stop following past 200 pt")
    func wheelTicksAccumulate() {
        var follow = ConversationAutoFollow()
        _ = follow.observe(metrics(offset: 1_400, height: 2_000))
        var offset: CGFloat = 1_400
        var stopped = false
        for _ in 0..<5 {
            offset -= 35            // wheel tick up (5 × 35 = 175 pt of travel)
            stopped = follow.observe(metrics(offset: offset, height: 2_000)) || stopped
            offset += 5             // tiny follow correction back down
            stopped = follow.observe(metrics(offset: offset, height: 2_000)) || stopped
        }
        #expect(follow.followsLatest)
        #expect(!stopped)
        offset -= 30
        let decided = follow.observe(metrics(offset: offset, height: 2_000))
        #expect(decided)
        #expect(!follow.followsLatest)
    }

    @Test("collapsing a reasoning block or growing the window is not upward travel")
    func layoutClampsAreDiscounted() {
        var follow = ConversationAutoFollow()
        _ = follow.observe(metrics(offset: 1_400, height: 2_000))
        // Content shrinks by 500 pt: the origin is clamped 500 pt down.
        let decided = follow.observe(metrics(offset: 900, height: 1_500))
        #expect(!decided)
        // Window grows by 300 pt at the bottom: origin clamps again.
        let decidedAfterResize = follow.observe(metrics(offset: 600, height: 1_500, viewport: 900))
        #expect(!decidedAfterResize)
        #expect(follow.followsLatest)
        #expect(follow.intent.upwardDistance == 0)
    }

    @Test("returning within 80 pt of the end re-engages and forgets travel")
    func reengagesNearBottom() {
        var follow = ConversationAutoFollow()
        _ = follow.observe(metrics(offset: 1_400, height: 2_000))
        _ = follow.observe(metrics(offset: 1_000, height: 2_000))
        #expect(!follow.followsLatest)
        // Sentinel bottom = -offset + 2000 - 28; within 80 of 600 needs offset >= 1292.
        _ = follow.observe(metrics(offset: 1_291, height: 2_000))
        #expect(!follow.followsLatest)
        _ = follow.observe(metrics(offset: 1_292, height: 2_000))
        #expect(follow.followsLatest)
        #expect(follow.intent.upwardDistance == 0)
    }

    @Test("a viewport-only change (no content movement) decides nothing")
    func viewportOnlyChange() {
        var follow = ConversationAutoFollow()
        _ = follow.observe(metrics(offset: 1_400, height: 2_000))
        _ = follow.observe(metrics(offset: 1_000, height: 2_000))
        #expect(!follow.followsLatest)
        // The old preference keys did not fire for a pure viewport resize.
        _ = follow.observe(metrics(offset: 1_000, height: 2_000, viewport: 1_100))
        #expect(!follow.followsLatest)
    }

    @Test("jump to latest, find pauses, and session switches")
    func explicitTransitions() {
        var follow = ConversationAutoFollow()
        _ = follow.observe(metrics(offset: 1_400, height: 2_000))
        follow.pause()
        #expect(!follow.followsLatest)
        follow.jumpToLatest()
        #expect(follow.followsLatest)
        // Jumping forgets the baseline too, so the jump's own scroll only re-arms it.
        _ = follow.observe(metrics(offset: 1_390, height: 2_000))
        #expect(follow.followsLatest)
        _ = follow.observe(metrics(offset: 1_000, height: 2_000))
        #expect(!follow.followsLatest)
        follow.reset()
        #expect(follow.followsLatest)
        #expect(follow.bottomOffset == .infinity)
        #expect(follow.intent.previousTop == nil)
        // The first reading after a reset only establishes a baseline.
        let decided = follow.observe(metrics(offset: 0, height: 5_000))
        #expect(!decided)
    }

    /// The pre-unification logic, verbatim in shape: two preference streams
    /// (content top + height, sentinel maxY) feeding `MessageScrollIntent` and
    /// `updateFollowsLatest`. The new type must decide identically.
    private struct PreferenceKeyReference {
        var followsLatest = true
        var bottomOffset: CGFloat = .infinity
        var scrollIntent = MessageScrollIntent()
        var lastTop: (CGFloat, CGFloat)?
        var lastBottom: CGFloat?

        mutating func feed(top: CGFloat, height: CGFloat, bottomY: CGFloat, viewport: CGFloat) -> Bool {
            var cancelled = false
            if lastTop.map({ $0 != (top, height) }) ?? true {
                lastTop = (top, height)
                if scrollIntent.observe(top: top, contentHeight: height, viewportHeight: viewport, threshold: 200) {
                    followsLatest = false
                    cancelled = true
                }
            }
            if lastBottom != bottomY {
                lastBottom = bottomY
                bottomOffset = bottomY
                if !followsLatest && bottomOffset - viewport <= 80 {
                    followsLatest = true
                    scrollIntent.reset()
                }
            }
            return cancelled
        }
    }

    @Test("decides exactly like the preference-key implementation over a long random trace")
    func parityWithPreferenceKeys() {
        var generator = SplitMix64(seed: 0x0_5EED)
        var reference = PreferenceKeyReference()
        var follow = ConversationAutoFollow()
        var height: CGFloat = 3_000
        var offset: CGFloat = 2_400
        var viewport: CGFloat = 600
        var disengaged = 0
        var reengaged = 0
        for step in 0..<5_000 {
            switch generator.next() % 10 {
            case 0, 1, 2: height += CGFloat(generator.next() % 120)                 // streaming growth
            case 3: height = max(1_200, height - CGFloat(generator.next() % 150))   // reasoning collapse
            case 4, 5: offset -= CGFloat(generator.next() % 60)                     // wheel up
            case 6: offset += CGFloat(generator.next() % 160)                       // wheel down
            case 7: if reference.followsLatest { offset = height - viewport }      // follow-scroll
            case 8: viewport = CGFloat(500 + generator.next() % 300)                // window resize
            default: offset = height - viewport                                     // jump / End key
            }
            offset = min(max(0, offset), max(0, height - viewport))
            let reading = metrics(offset: offset, height: height, viewport: viewport)
            let wasFollowing = reference.followsLatest
            let expected = reference.feed(top: reading.top, height: height, bottomY: reading.sentinelBottom, viewport: viewport)
            let actual = follow.observe(reading)
            #expect(actual == expected, "step \(step)")
            #expect(follow.followsLatest == reference.followsLatest, "step \(step)")
            if wasFollowing && !reference.followsLatest { disengaged += 1 }
            if !wasFollowing && reference.followsLatest { reengaged += 1 }
            if step % 997 == 0 { follow.reset(); reference = PreferenceKeyReference() }
        }
        // The trace must actually exercise both transitions to prove anything.
        #expect(disengaged > 20)
        #expect(reengaged > 20)
    }
}

private struct SplitMix64 {
    var state: UInt64
    init(seed: UInt64) { state = seed }
    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}

// MARK: - Follow-scroll throttle and composite key

@Suite("Conversation screen: follow-scroll throttle and key")
struct ConversationFollowScrollTests {
    @Test("scrolls now when idle, defers inside 33 ms, and collapses a burst")
    func throttle() {
        let start = ContinuousClock.now
        #expect(FollowScrollThrottle.decide(now: start, lastScroll: nil, hasPendingScroll: false) == .scrollNow)
        #expect(FollowScrollThrottle.decide(now: start + .milliseconds(10), lastScroll: start, hasPendingScroll: false)
                == .scrollAfter(.milliseconds(23)))
        #expect(FollowScrollThrottle.decide(now: start + .milliseconds(10), lastScroll: start, hasPendingScroll: true)
                == .alreadyQueued)
        #expect(FollowScrollThrottle.decide(now: start + .milliseconds(33), lastScroll: start, hasPendingScroll: true)
                == .scrollNow)
        #expect(FollowScrollThrottle.interval == .milliseconds(33))
    }

    private func reply(_ content: String, reasoning: String? = nil, tools: [ToolCallDisplay]? = nil,
                       images: Int = 0) -> ChatMessage {
        let attachments = (0..<images).map { _ in ChatImageAttachment(dataURL: "data:image/png;base64,AA==") }
        return ChatMessage(role: "assistant", content: content, images: attachments.isEmpty ? nil : attachments,
                           toolCalls: tools, reasoning: reasoning)
    }

    @Test("every source of transcript growth changes the key")
    func keyCoversGrowth() {
        let user = ChatMessage(role: "user", content: "hi")
        func key(_ last: ChatMessage, label: String = "Thinking…", images: Bool = true) -> String {
            ConversationScrollFollowKey.make(messages: [user, last], activityLabel: label, countsImages: images)
        }
        let base = key(reply("abc"))
        #expect(base == "2|3|0|0|0|0|Thinking…")
        #expect(key(reply("abcd")) != base)
        #expect(key(reply("abc", reasoning: "r")) != base)
        let call = ToolCallDisplay(id: "1", name: "run", argumentsSummary: "ls")
        var finished = call
        finished.result = "a.txt"
        #expect(key(reply("abc", tools: [call])) != base)
        #expect(key(reply("abc", tools: [finished])) != key(reply("abc", tools: [call])))
        #expect(key(reply("abc"), label: "Running tool…") != base)
        #expect(key(reply("abc", images: 1)) != base)
    }

    @Test("Agent's key leaves out image count, exactly as before")
    func agentKeyShape() {
        let messages = [ChatMessage(role: "assistant", content: "abc")]
        #expect(ConversationScrollFollowKey.make(messages: messages, activityLabel: "x", countsImages: false) == "1|3|0|0|0|x")
        #expect(ConversationScrollFollowKey.make(messages: [], activityLabel: "", countsImages: false) == "0|0|0|0|0|")
    }
}

// MARK: - Mode configuration (storage keys and copy must not drift)

@MainActor
@Suite("Conversation screen: mode configuration")
struct ConversationModeSpecTests {
    @Test("Chat keeps its StudioState prefix, pin key, defaults key and copy")
    func chat() {
        let spec = ChatConversationMode.spec
        #expect(spec.playgroundMode == .chat)
        #expect(spec.storagePrefix == "ChatView")
        #expect(spec.pinKey == "orb.pinned.chat")
        #expect(spec.defaultModelKey == "playground.defaultChatModelId")
        #expect(spec.bottomAnchorID == "chat-message-bottom")
        #expect(!spec.hidesToolMessages && !spec.showsToolCalls && spec.followKeyCountsImages)
        #expect(spec.editsLastMessageOnUpArrow && spec.offersModelShortcut && spec.offersFind)
        #expect(spec.sendLabel == "Send Chat message")
        #expect(spec.stopLabel == "Stop Chat response")
        #expect(spec.modelPickerHelp == "Choose a model (⌘L)")
        #expect(spec.assistantName == "Assistant")
        #expect(spec.missingKeyError == "Add your OpenRouter API key in Settings → Accounts & Keys before using Chat.")
    }

    @Test("Agent keeps its StudioState prefix, pin key, defaults key and copy")
    func agent() {
        let spec = AgentConversationMode.spec
        #expect(spec.playgroundMode == .agent)
        #expect(spec.storagePrefix == "AgentView")
        #expect(spec.pinKey == "orb.pinned.agent")
        #expect(spec.defaultModelKey == "playground.defaultAgentModelId")
        #expect(spec.bottomAnchorID == "agent-message-bottom")
        #expect(spec.hidesToolMessages && spec.showsToolCalls && !spec.followKeyCountsImages)
        #expect(!spec.editsLastMessageOnUpArrow && !spec.offersModelShortcut && !spec.offersFind)
        #expect(spec.sendLabel == "Send Agent message")
        #expect(spec.stopLabel == "Stop Agent run")
        #expect(spec.modelPickerHelp == nil)
        #expect(spec.assistantName == "OpenRouter Agent")
        #expect(spec.missingKeyError == "Add your OpenRouter API key in Settings → Accounts & Keys before using the Agent.")
    }

    @Test("the shared screen keeps the guarded behaviours the old per-mode screens had")
    func sharedScreenSource() throws {
        let source = try ConversationScreenSource.read("ConversationScreen.swift")
        // Undoable sidebar delete, mode-aware error banner, delete-with-reply.
        #expect(source.contains(".environment(\\.conversationDeleteIsUndoable, true)"))
        #expect(source.contains("PlaygroundErrorBanner(message: error, mode: spec.playgroundMode)"))
        #expect(source.contains("deleteMessageUndoable(message.id, from: conversation.id, includingReply: true)"))
        #expect(!source.contains("chatService.deleteConversation($0)"))
        // Return handled by .onKeyPress via ComposerKeyPolicy (pitfall 59).
        #expect(source.contains(".composerReturnKey(requireCommand: requireCommandToSend, send: sendMessage)"))
        // Activity row stays inside the LazyVStack, collapsed rather than removed (pitfall 34).
        let rows = try #require(source.range(of: "LazyVStack(spacing: 28)"))
        let activity = try #require(source.range(of: "mode.activityRow(isActive: conversationIsRunning, context)"))
        #expect(rows.lowerBound < activity.lowerBound)
        #expect(source.contains(".frame(maxHeight: conversationIsRunning ? nil : 0)"))
        for file in ["ChatView.swift", "AgentView.swift", "ConversationScreen.swift", "ConversationMode.swift"] {
            #expect(!(try ConversationScreenSource.read(file)).contains("\"openai/gpt-4o\""), "\(file)")
        }
    }
}

enum ConversationScreenSource {
    static func read(_ file: String) throws -> String {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        return try String(contentsOf: root.appendingPathComponent("Sources/ORB/\(file)"), encoding: .utf8)
    }
}

// MARK: - Render smoke

@MainActor
@Suite("Conversation screen: render smoke", .serialized)
struct ConversationScreenRenderTests {
    private func makeViewModel() -> BrowserViewModel {
        let cache = FileManager.default.temporaryDirectory
            .appendingPathComponent("orb-conversation-screen-\(UUID().uuidString).json")
        let api = APIService(cacheURL: cache) { _ in throw URLError(.notConnectedToInternet) }
        // DatabaseManager() is an isolated implicit test database.
        return BrowserViewModel(api: api, db: DatabaseManager())
    }

    private func makeService(reply: String? = nil) -> ChatService {
        let scripts: [WaveScriptedClient.Script] = reply.map { [.init(events: [.contentDelta(choiceIndex: 0, text: $0), .done])] } ?? []
        return ChatService(client: WaveScriptedClient(scripts), store: CountingConversationStore(),
                           apiKeyProvider: { "fixture" }, mcpServerProvider: { [] })
    }

    private func render<V: View>(_ view: V) -> NSBitmapImageRep? {
        let renderer = ImageRenderer(content: view.frame(width: 1_100, height: 700).background(Color.white))
        renderer.scale = 1
        guard let image = renderer.nsImage, let tiff = image.tiffRepresentation else { return nil }
        return NSBitmapImageRep(data: tiff)
    }

    private func distinctColors(_ rep: NSBitmapImageRep) -> Int {
        var seen = Set<UInt32>()
        for x in stride(from: 0, to: rep.pixelsWide, by: 6) {
            for y in stride(from: 0, to: rep.pixelsHigh, by: 6) {
                if let c = rep.colorAt(x: x, y: y)?.usingColorSpace(.sRGB) {
                    seen.insert(UInt32(c.redComponent * 255) << 16 | UInt32(c.greenComponent * 255) << 8 | UInt32(c.blueComponent * 255))
                }
            }
        }
        return seen.count
    }

    @Test("Chat's and Agent's mode parts render with a live screen context")
    func modeParts() throws {
        let viewModel = makeViewModel()
        let service = makeService()
        let chat = try #require(render(ConversationModePartsHost(mode: ChatConversationMode(), viewModel: viewModel, chatService: service)))
        let agent = try #require(render(ConversationModePartsHost(mode: AgentConversationMode(), viewModel: viewModel, chatService: service)))
        #expect(distinctColors(chat) > 2)
        #expect(distinctColors(agent) > 2)
    }

    @Test("a chat transcript's mode parts render once a reply exists")
    func transcriptParts() async throws {
        let service = makeService(reply: "Fixture reply")
        service.sendMessage("Fixture question", modelId: "fixture/model")
        try await waitUntilIdle(service)
        #expect(service.activeConversation?.messages.count == 2)
        let rep = try #require(render(ConversationModePartsHost(mode: ChatConversationMode(), viewModel: makeViewModel(), chatService: service)))
        #expect(distinctColors(rep) > 2)
    }
}

/// Hosts a mode's parts the way `ConversationScreen` does, with a real
/// context. (The whole screen cannot go through `ImageRenderer`: its
/// inspector, popovers and scene focus need a window.)
private struct ConversationModePartsHost<Mode: ConversationScreenMode>: View {
    var mode: Mode
    let viewModel: BrowserViewModel
    let chatService: ChatService
    @State private var text = "Draft"
    @State private var edit: ChatService.ConversationEdit?
    @State private var preparing = false
    @State private var settings = false
    @State private var requireCommand = false
    @FocusState private var focused: Bool

    var body: some View {
        let context = ConversationScreenContext(
            viewModel: viewModel, chatService: chatService, spec: mode.spec,
            messageText: $text, pendingEdit: $edit, isPreparingAttachments: $preparing,
            showSettings: $settings, requireCommandToSend: $requireCommand, composerFocus: $focused,
            hasAPIKeyProvider: { false }, currentModelIdProvider: { "fixture/model" },
            activeEditProvider: { nil }, openModelPicker: {}
        )
        return VStack(alignment: .leading, spacing: 12) {
            HStack { mode.headerAccessories(context) }
            mode.welcome(context)
            mode.activityRow(isActive: true, context)
            mode.composerAccessories(context)
            HStack { mode.composerTools(context) }
            Text(mode.composerFootnote().text).foregroundStyle(mode.composerFootnote().color)
            mode.settingsSections(context)
        }
        .padding()
    }
}
