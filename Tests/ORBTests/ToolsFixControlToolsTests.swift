import Foundation
import Testing

@testable import ORB
@testable import ORBCore

/// Audit B2: the ORB control host is the Agent service, which loads Agent
/// sessions only. The tools must say so instead of reporting "0 chat" and
/// calling Agent-only totals overall.
@Suite("ToolsFix: ORB control tools scope")
@MainActor
struct ToolsFixControlToolsTests {
    private func call(_ name: String, _ args: [String: Any] = [:], _ host: ORBControlTests.Host) -> NativeAgentToolResult {
        let json = String(decoding: try! JSONSerialization.data(withJSONObject: args), as: UTF8.self)
        return ORBControlTools.execute(name: name, argumentsJSON: json, host: host)
    }

    private func agentOnlyHost() -> ORBControlTests.Host {
        var first = ChatConversation(modelId: "vendor/alpha", mode: .agent)
        first.title = "Refactor parser"; first.totalTokens = 600; first.totalCost = 0.25
        first.messages = [ChatMessage(role: "user", content: "please refactor the parser")]
        var second = ChatConversation(modelId: "vendor/beta", mode: .agent)
        second.title = "Write tests"; second.totalTokens = 300; second.totalCost = 0.05
        return ORBControlTests.Host([first, second])
    }

    private func description(_ name: String) throws -> String {
        try #require(ORBControlTools.definitions().first { $0.function.name == name }).function.description
    }

    @Test("descriptions promise Agent sessions only")
    func descriptions() throws {
        for name in ["orb_overview", "orb_list_sessions", "orb_search_sessions", "orb_usage"] {
            let text = try description(name)
            #expect(text.contains("Agent sessions"), "\(name): \(text)")
            #expect(!text.contains("chat/agent"), "\(name): \(text)")
            #expect(!text.localizedCaseInsensitiveContains("every session"), "\(name): \(text)")
            #expect(!text.localizedCaseInsensitiveContains("overall"), "\(name): \(text)")
        }
        let listText = try description("orb_list_sessions")
        let usageText = try description("orb_usage")
        #expect(listText.contains("Chat conversations are not visible"))
        #expect(usageText.contains("not ORB-wide"))
        let list = try #require(ORBControlTools.definitions().first { $0.function.name == "orb_list_sessions" })
        guard case .native(let parameters) = list.function.parameters else {
            Issue.record("orb_list_sessions should use the native schema")
            return
        }
        #expect(parameters.properties["mode"] == nil, "a chat filter can never match on the Agent host")
        #expect(Set(parameters.properties.keys) == ["query", "limit"])
    }

    @Test("overview counts Agent sessions without a chat line or an overall claim")
    func overview() {
        let text = call("orb_overview", [:], agentOnlyHost()).content
        #expect(text.hasPrefix("Agent sessions: 2\n"))
        #expect(!text.contains("0 chat"))
        #expect(text.contains("Agent-session tokens: 900, cost: $0.3000"))
        #expect(text.contains("Scope: Agent sessions only."))
        #expect(text.contains("Chat conversations"))
        #expect(!text.localizedCaseInsensitiveContains("total cost"))
    }

    @Test("usage, search and list say what they cover")
    func scopedOutputs() {
        let host = agentOnlyHost()
        let usage = call("orb_usage", [:], host).content
        #expect(usage.hasPrefix("Agent sessions only (not ORB-wide"))
        #expect(usage.contains("vendor/alpha: 600 tokens, $0.2500, 1 sessions"))
        let miss = call("orb_search_sessions", ["query": "zebra"], host).content
        #expect(miss == "No matches in Agent sessions. Chat conversations are not visible to these tools.")
        let chats = call("orb_list_sessions", ["mode": "chat"], host).content
        #expect(chats == "No sessions. Chat conversations are not visible to these tools; only Agent sessions are listed.")
        let agents = call("orb_list_sessions", ["mode": "agent"], host).content
        #expect(agents.components(separatedBy: "\n").count == 2)
        #expect(call("orb_usage", [:], ORBControlTests.Host([])).content == "No Agent-session usage yet.")
    }

    @Test("a host that does supply chat sessions is reported as it is")
    func mixedHost() {
        var chat = ChatConversation(modelId: "vendor/alpha", mode: .chat)
        chat.title = "Chat one"
        chat.messages = [ChatMessage(role: "user", content: "nothing relevant")]
        let agent = ChatConversation(modelId: "vendor/beta", mode: .agent)
        let host = ORBControlTests.Host([chat, agent])
        let overview = call("orb_overview", [:], host).content
        #expect(overview.hasPrefix("Sessions: 2 (1 chat, 1 agent)\n"))
        #expect(!overview.contains("Scope: Agent sessions only."))
        #expect(call("orb_search_sessions", ["query": "zebra"], host).content == "No matches.")
        #expect(!call("orb_usage", [:], host).content.contains("Agent sessions only"))
    }
}
