import CoreGraphics

/// Width arithmetic for the Chat / Agent conversation screen: the session
/// sidebar, the main column and the "Session settings" inspector share the
/// detail column of the app's NavigationSplitView.
///
/// At the 960-pt minimum window the detail column is about 750 pt wide. The
/// session sidebar (225 pt) + the main column's minimum (about 350–410 pt,
/// set by the header) + the inspector (280–320 pt) does not fit, and the
/// NavigationSplitView then grows wider than the window and is centred in it,
/// pushing the app sidebar partly off the left edge. So while the inspector is
/// open in a narrow screen the session sidebar steps aside.
enum ConversationLayout {
    /// The session sidebar, and the 1-pt rule between it and the main column.
    static let sessionSidebarWidth: CGFloat = 224
    static let dividerWidth: CGFloat = 1

    static let inspectorMinWidth: CGFloat = 280
    static let inspectorIdealWidth: CGFloat = 320
    static let inspectorMaxWidth: CGFloat = 420

    /// Room kept for the main column beside an open inspector: its measured
    /// minimum plus headroom for longer model names in the picker button.
    static let mainColumnMinWidth: CGFloat = 440

    /// Narrowest screen (detail column) that shows the session sidebar next to
    /// an open inspector.
    static var sessionSidebarWithInspectorMinWidth: CGFloat {
        sessionSidebarWidth + dividerWidth + mainColumnMinWidth + inspectorIdealWidth
    }

    static let readingWidth: CGFloat = 744

    /// Focus and the inspector are temporary overrides, never changes to the
    /// saved history preference. Keep this independent of the shell's nav.
    static func showsSessionSidebar(
        screenWidth: CGFloat, inspectorPresented: Bool, collapsed: Bool = false, focused: Bool = false
    ) -> Bool {
        guard !collapsed, !focused else { return false }
        guard inspectorPresented, screenWidth > 0 else { return true }
        return screenWidth >= sessionSidebarWithInspectorMinWidth
    }

    /// Whether a new width measurement replaces the stored one. While the
    /// inspector is open the stored width is latched (after a first
    /// measurement), because the sidebar decision changes the measured width
    /// and re-deciding from it would loop.
    static func acceptsWidthMeasurement(current: CGFloat, inspectorPresented: Bool) -> Bool {
        !inspectorPresented || current <= 0
    }
}
