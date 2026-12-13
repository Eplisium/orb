import AppKit
import Foundation
import SwiftUI
import Testing

@testable import ORB
@testable import ORBCore
@testable import ORBDesign

/// Offscreen production views, not a second launch of the user's ORB app.
/// Run separately from the timing-sensitive stream tests. No live keys,
/// session database, agent tools, model inference or window activation.
@Suite("Offline workspace snapshots", .serialized)
@MainActor
struct WorkspaceSnapshotTests {
    @Test("Inspect actual workspace layouts in both appearances", .enabled(if: ProcessInfo.processInfo.environment["ORB_WORKSPACE_SNAPSHOT_DIR"] != nil))
    func workspaces() async throws {
        let path = try #require(ProcessInfo.processInfo.environment["ORB_WORKSPACE_SNAPSHOT_DIR"])
        let directory = URL(fileURLWithPath: path, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let fixture = try #require(Bundle.module.url(forResource: "w1_browse_catalog", withExtension: "json", subdirectory: "Fixtures"))
        let models = try JSONDecoder().decode(OpenRouterResponse.self, from: Data(contentsOf: fixture)).data
        let image = try #require(models.first { $0.supportsImageOutput && !$0.isBatchOnly })
        let api = APIService(cacheURL: directory.appendingPathComponent("offline-\(UUID().uuidString).json")) { _ in
            throw URLError(.notConnectedToInternet)
        }
        api.catalog = models
        let vm = BrowserViewModel(api: api, db: DatabaseManager(), defaults: nil)
        let account = AccountService(secretStore: InMemoryCredentialStore())
        for scheme in [ColorScheme.light, .dark] {
            let detail = ModelDetailView(model: image, viewModel: vm).environment(ShellController())
            let discover = HStack(spacing: 0) {
                navigation(.allModels, compact: true, total: models.count)
                BrowserDiscoveryView(vm: vm).environment(ShellController())
                Divider()
                detail.frame(width: 460)
            }.environment(account)
            try await capture(discover, name: "discovery", width: 1060, scheme: scheme, directory: directory)
            try await capture(detail, name: "model", width: 520, scheme: scheme, directory: directory)
            let chat = ChatService(client: WaveScriptedClient([]), store: CountingConversationStore(), apiKeyProvider: { nil }, mcpServerProvider: { [] })
            _ = chat.newConversation(modelId: "google/gemini-2.5-flash", mode: .chat)
            let workspace = HStack(spacing: 0) {
                navigation(.chat, compact: false, total: models.count)
                Divider()
                ConversationScreen(mode: ChatConversationMode(), viewModel: vm, chatService: chat, hasAPIKey: { true })
            }.environment(account)
            try await capture(workspace, name: "workspace", width: 1200, scheme: scheme, directory: directory)
            try await capture(
                ConversationScreen(mode: ChatConversationMode(), viewModel: vm, chatService: chat, hasAPIKey: { true }),
                name: "chat", width: 950, scheme: scheme, directory: directory)
            let agent = ChatService(client: WaveScriptedClient([]), store: CountingConversationStore(), apiKeyProvider: { nil }, mcpServerProvider: { [] })
            _ = agent.newConversation(modelId: "anthropic/claude-sonnet-4.5", mode: .agent)
            try await capture(
                ConversationScreen(mode: AgentConversationMode(), viewModel: vm, chatService: agent, hasAPIKey: { true }),
                name: "agent", width: 760, scheme: scheme, directory: directory)
        }
    }

    private func navigation(_ selection: SidebarSection, compact: Bool, total: Int) -> some View {
        ShellSidebarView(
            compact: compact, selection: selection, select: { _ in }, toggleRail: {},
            count: { $0 == .allModels ? total : 0 }, approvalPending: false, activity: { _ in EmptyView() }
        ).frame(width: compact ? ORBMetrics.railWidth : 208)
    }

    private func capture<V: View>(_ workspace: V, name: String, width: CGFloat, scheme: ColorScheme, directory: URL) async throws {
        let size = CGSize(width: width, height: 680)
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: size), styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer {
            window.contentViewController = nil
            window.close()
        }
        window.appearance = NSAppearance(named: scheme == .light ? .aqua : .darkAqua)
        window.contentViewController = NSHostingController(
            rootView: workspace.frame(width: width, height: size.height).background(Color(nsColor: .windowBackgroundColor)).environment(\.colorScheme, scheme))
        window.setContentSize(size)
        for _ in 0..<3 {
            window.layoutIfNeeded()
            try await Task.sleep(for: .milliseconds(60))
        }
        let view = try #require(window.contentView)
        #expect(!window.isVisible)
        let rep = try #require(view.bitmapImageRepForCachingDisplay(in: view.bounds))
        view.cacheDisplay(in: view.bounds, to: rep)
        let png = try #require(rep.representation(using: .png, properties: [:]))
        #expect(png.count > 10_000, "A flat capture is not evidence of a rendered workspace")
        let variant = scheme == .dark ? "dark" : "light"
        try png.write(to: directory.appendingPathComponent("\(variant)-\(name).png"))
    }
}
