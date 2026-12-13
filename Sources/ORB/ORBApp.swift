import AppKit
import ORBCore
import ORBDesign
import SwiftUI

@main
struct ORBApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) var appDelegate
    @State private var focusManager = FocusManager()
    @State private var shell = ShellController()
    // Application-owned dependencies (W07): one container for the app's
    // lifetime, handed to the view tree so features can stop creating
    // per-view controller instances.
    @State private var environment = AppEnvironment()

    var body: some Scene {
        // One main window (SHELL-1 / CORE-3). `Window` is single-instance:
        // an orb:// link or a menu command reuses it (or reopens it after
        // ⌘W) instead of opening a second window with its own browser model
        // and Chat/Agent services writing the same database.
        Window("ORB", id: ORBShell.mainWindowID) {
            ContentView()
                .orbAppearance()
                .environment(focusManager)
                .environment(shell)
                .environment(environment)
                .onChange(of: StudioHandoff.shared.pending?.id) { _, id in
                    guard id != nil else { return }
                    if AppLock.shared.isUnlocked {
                        StudioHandoff.shared.route(using: shell)
                    } else {
                        StudioHandoff.shared.discardUnlessEntering(nil)
                    }
                }
                .onChange(of: shell.currentSection) { _, section in
                    StudioHandoff.shared.discardUnlessEntering(section)
                }
                .onChange(of: AppLock.shared.isUnlocked) { _, unlocked in
                    if !unlocked { StudioHandoff.shared.discardUnlessEntering(nil) }
                }
                .frame(
                    minWidth: ORBShell.minimumWindowSize.width,
                    minHeight: ORBShell.minimumWindowSize.height
                )
                .background(WindowChromeConfigurator(hideTitleBar: ORBShell.useHiddenTitleBar))
        }
        .windowToolbarStyle(.unified)
        .handlesExternalEvents(matching: [DeepLink.scheme])
        .commands {
            SidebarCommands()
            ShellCommands(shell: shell, focusManager: focusManager)
            ModelCommands(shell: shell)
            ConversationCommands()
        }

        Settings {
            SettingsSceneView()
        }
    }
}

/// Menu bar commands. Shortcuts are routed through `ShellController`;
/// `ContentView` performs them. While ORB is locked every item that would
/// act on the app is disabled (the lock screen ignores them anyway); only
/// Quit, About and Help stay live. `orb://` links are handled by
/// `ContentView.onOpenURL`, which holds them until unlock.
struct ShellCommands: Commands {
    let shell: ShellController
    let focusManager: FocusManager
    var lock: AppLock = .shared
    var updates: UpdateChecker = .shared
    @Environment(\.openWindow) private var openWindow
    @FocusedValue(\.conversationActions) private var conversationActions

    private var locked: Bool { lock.isLocked }

    private var findTarget: FindTarget {
        FindRouting.target(for: shell.currentSection, hasSessionSearch: conversationActions?.searchSessions != nil)
    }

    /// Brings the main window back (it may have been closed with ⌘W), then
    /// queues the request for it.
    private func send(_ action: ShellAction) {
        openWindow(id: ORBShell.mainWindowID)
        shell.send(action)
    }

    var body: some Commands {
        CommandGroup(replacing: .appInfo) {
            ObservedMenuContent {
                Button("About ORB") { AboutWindow.show() }
                Button("Check for Updates…") { Task { await updates.checkNow() } }
                    .disabled(updates.isChecking)
            }
        }
        CommandGroup(after: .appSettings) {
            ObservedMenuContent {
                Button("Lock ORB") { lock.lock() }
                    .shortcut(.lockNow)
                    .disabled(locked || !lock.isEnabled)
            }
        }
        CommandGroup(replacing: .newItem) {
            ObservedMenuContent {
                Button("New Chat") { send(.newChat) }
                    .shortcut(.newChat)
                    .disabled(locked)
                Button("New Agent Session") { send(.newAgent) }
                    .shortcut(.newAgent)
                    .disabled(locked)
            }
        }
        CommandGroup(after: .textEditing) {
            ObservedMenuContent {
                let target = findTarget
                Button(target.menuTitle) {
                    switch target {
                    case .browserSearch:
                        openWindow(id: ORBShell.mainWindowID)
                        focusManager.searchFocused = true
                    case .sessionSearch:
                        conversationActions?.searchSessions?()
                    case .unavailable:
                        break
                    }
                }
                .shortcut(.find)
                .disabled(locked || target == .unavailable)
            }
        }
        CommandMenu("Go") {
            ObservedMenuContent {
                Button("Command Palette…") { send(.showPalette) }
                    .shortcut(.palette)
                    .disabled(locked)
                Button("Refresh Models") { send(.refreshModels) }
                    .shortcut(.refresh)
                    .disabled(locked)
                Divider()
                ForEach(Array(ShellShortcuts.numberedSections.enumerated()), id: \.offset) { offset, section in
                    Button(section.title) { send(.section(section)) }
                        .keyboardShortcut(KeyEquivalent(Character("\(offset + 1)")), modifiers: .command)
                        .disabled(locked)
                }
                ForEach(ShellShortcuts.extraSectionCommands, id: \.1) { section, command in
                    Button(section.title) { send(.section(section)) }
                        .shortcut(command)
                        .disabled(locked)
                }
            }
        }
        // Replaces the default "ORB Help" item, which only says help isn't
        // available.
        CommandGroup(replacing: .help) {
            ObservedMenuContent {
                Button("Keyboard Shortcuts") { send(.showShortcuts) }
                    .shortcut(.shortcuts)
                    .disabled(locked)
                Divider()
                Button("ORB on GitHub") { NSWorkspace.shared.open(ORBProjectLinks.readme) }
                Button("Report an Issue…") { NSWorkspace.shared.open(ORBProjectLinks.issues) }
                Button("Release Notes") { NSWorkspace.shared.open(ORBProjectLinks.releases) }
            }
        }
    }
}

/// Menu-bar content that reads `@Observable` state (lock, shell, updates).
/// Observation tracking is guaranteed for a `View` body, so menu items built
/// here refresh their titles and enabled state when that state changes, as
/// they did when the commands held `@ObservedObject`s.
struct ObservedMenuContent<Content: View>: View {
    @ViewBuilder let content: () -> Content

    var body: some View { content() }
}

/// Applies the hidden-title-bar fallback (`ORBShell.useHiddenTitleBar`) at
/// the NSWindow level so the scene can keep a single, unconditional style.
struct WindowChromeConfigurator: NSViewRepresentable {
    let hideTitleBar: Bool

    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        DispatchQueue.main.async { apply(view.window) }
        return view
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        DispatchQueue.main.async { apply(nsView.window) }
    }

    private func apply(_ window: NSWindow?) {
        guard let window, hideTitleBar else { return }
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
        window.styleMask.insert(.fullSizeContentView)
    }
}

/// Simple bridge to allow the App scene's `.commands` to focus the search field in ContentView.
@Observable
final class FocusManager {
    var searchFocused = false
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    /// Set the saved colour scheme before the first window draws, so no
    /// window ever renders a frame in the wrong appearance.
    @MainActor
    func applicationWillFinishLaunching(_ notification: Notification) {
        AppAppearance.apply(AppearancePrefs.load().scheme)
        // ORB has one main window: no window tabs, no "+" tab button, no
        // Show Tab Bar / Merge All Windows items.
        NSWindow.allowsAutomaticWindowTabbing = false
    }

    @MainActor
    func applicationDidFinishLaunching(_ notification: Notification) {
        // Public, unauthenticated release check; silent unless an update exists.
        UpdateChecker.shared.startBackgroundChecks()
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        .terminateNow
    }

    /// Quitting must not orphan commands the agent started: stop every
    /// process group its tools spawned (SIGTERM, short grace, SIGKILL).
    func applicationWillTerminate(_ notification: Notification) {
        NativeAgentTools.terminateAllRunningProcesses()
    }
}
