import Foundation
import SwiftUI
import Testing

@testable import ORB
@testable import ORBCore

@Suite("Conversation workspace")
struct ConversationExperienceTests {
    @Test("Focus temporarily overrides history without changing the user's choice")
    func visibility() {
        for collapsed in [false, true] {
            func visible(focus: Bool, settings: Bool = false) -> Bool {
                ConversationLayout.showsSessionSidebar(
                    screenWidth: 740, inspectorPresented: settings, collapsed: collapsed, focused: focus)
            }
            #expect(!visible(focus: true))
            #expect(visible(focus: false) == !collapsed)
            #expect(!visible(focus: false, settings: true))
        }
    }

    @MainActor
    @Test("Search Sessions focuses once, not on later history remounts")
    func sessionSearchFocus() {
        var pending = true
        let request = Binding(get: { pending }, set: { pending = $0 })
        func field() -> ConversationSearchField {
            ConversationSearchField(text: .constant(""), focusRequest: request)
        }
        #expect(field().consumeFocusRequest())
        #expect(!pending)
        #expect(!field().consumeFocusRequest())
        pending = true
        #expect(field().consumeFocusRequest())
    }

    @Test("Recent starters use only this mode's nonempty sessions in last-used order")
    func starters() {
        let start = Date(timeIntervalSince1970: 100)
        func session(_ offset: TimeInterval, _ mode: PlaygroundMode = .chat) -> ChatConversation {
            let message = ChatMessage(role: "user", content: "not a starter prompt", createdAt: start.addingTimeInterval(offset))
            return ChatConversation(modelId: "fixture", mode: mode, messages: [message], createdAt: start)
        }
        let old = session(1), recent = session(3), next = session(2), current = session(4)
        let empty = ChatConversation(modelId: "fixture", mode: .chat)
        let all = [old, session(5, .agent), next, empty, current, recent]
        let ids = ConversationListModel.recentStarters(all, mode: .chat, excluding: current.id)
        #expect(ids == [recent.id, next.id])
        #expect(ConversationListModel.recentStarters([empty], mode: .chat, excluding: nil).isEmpty)
    }

    @Test("Files being prepared cannot transfer to a different session, model, or edit")
    func attachmentTarget() {
        let conversation = ChatConversation(modelId: "original"), edit = UUID()
        let other = ChatConversation(modelId: "original")
        let target = PreparedMessageTarget(activeConversation: conversation, modelID: "original", editID: edit)
        #expect(target != PreparedMessageTarget(activeConversation: other, modelID: "original", editID: edit))
        #expect(target != PreparedMessageTarget(activeConversation: conversation, modelID: "other", editID: edit))
        #expect(target != PreparedMessageTarget(activeConversation: conversation, modelID: "original", editID: nil))
    }

    @MainActor
    @Test("New Session invalidates prepared files before the picker catches up in Chat and Agent")
    func reusedAttachmentTarget() {
        for mode in [PlaygroundMode.chat, .agent] {
            let service = ChatService(client: WaveScriptedClient([]), store: CountingConversationStore(), apiKeyProvider: { nil })
            let original = service.newConversation(modelId: "original", mode: mode)
            func target() -> PreparedMessageTarget {
                PreparedMessageTarget(activeConversation: service.activeConversation, modelID: "original", editID: nil)
            }
            let pending = target()
            #expect(target() == pending)
            let reused = service.newConversation(modelId: "replacement", mode: mode)
            #expect(reused.id == original.id)
            #expect(target() != pending)
        }
    }

    @Test("OP is only an approval bypass at full access")
    func access() {
        func label(_ mode: AgentAccessMode, op: Bool) -> String {
            AgentAccessCopy.indicator(.init(mode: mode, workspace: "/fixture", opMode: op))
        }
        #expect(label(.webOnly, op: true) == "Web Only · OP inactive")
        #expect(label(.workspaceFiles, op: false) == "Workspace Files")
        #expect(label(.fullComputerAccess, op: true) == "Full Access · No approvals")
        #expect(label(.fullComputerAccess, op: false) == "Full Access · Prompts on")
        #expect(AgentAccessCopy.indicator(nil) == "Access unavailable")
    }

    @Test("Live output is not completion; completed groups preserve order, failures and exact payloads")
    func timeline() {
        let first = ToolCallDisplay(id: "1", name: "read_file", argumentsSummary: "", result: "")
        let second = ToolCallDisplay(id: "2", name: "read_file", argumentsSummary: "", result: "denied", isError: true)
        let live = ToolCallDisplay(id: "3", name: "run_command", argumentsSummary: "", arguments: "raw", result: "partial", isExecuting: true)
        let pending = ToolCallDisplay(id: "4", name: "write_file", argumentsSummary: "")
        let timeline = ToolTimeline([first, second, live, pending])
        #expect(timeline.groups.map(\.calls) == [[first, second]])
        #expect(timeline.groups.first?.failures == 1)
        #expect(timeline.current == [live])
        #expect(timeline.unresolved == [pending])
        var finished = live
        finished.isExecuting = false
        finished.result = "full output"
        let complete = ToolTimeline([first, second, finished, pending])
        #expect(complete.current.isEmpty)
        #expect(complete.groups.map(\.calls) == [[first, second], [finished]])
        #expect(complete.groups.first?.id == timeline.groups.first?.id)
    }
}
