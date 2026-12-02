import AppKit
import Quartz

/// Shows library items in the system Quick Look panel. It previews files that
/// already exist on disk (staged creation copies) and never deletes them.
@MainActor
final class QuickLookPreview: NSObject, QLPreviewPanelDataSource, QLPreviewPanelDelegate {
    static let shared = QuickLookPreview()

    private var urls: [URL] = []

    /// Shows files that already exist on disk (e.g. staged creation links).
    /// They are not deleted on close — the staging area is pruned separately.
    @discardableResult
    func show(fileURLs: [URL]) -> Bool {
        guard !fileURLs.isEmpty, let panel = QLPreviewPanel.shared() else { return false }
        urls = fileURLs
        panel.dataSource = self
        panel.delegate = self
        panel.reloadData()
        panel.currentPreviewItemIndex = 0
        panel.makeKeyAndOrderFront(nil)
        return true
    }

    func cleanUp() { urls = [] }

    nonisolated func numberOfPreviewItems(in panel: QLPreviewPanel!) -> Int {
        MainActor.assumeIsolated { urls.count }
    }

    nonisolated func previewPanel(_ panel: QLPreviewPanel!, previewItemAt index: Int) -> QLPreviewItem! {
        MainActor.assumeIsolated { urls.indices.contains(index) ? urls[index] as NSURL : nil }
    }

    nonisolated func windowWillClose(_ notification: Notification) {
        MainActor.assumeIsolated { cleanUp() }
    }
}
