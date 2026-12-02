import AVKit
import AppKit
import ORBCore
import ORBDesign
import SwiftUI
import UniformTypeIdentifiers

// MARK: - Shared creation actions
//
// One set of file actions for every place a saved creation appears (Library
// grid/list, studio result cards): drag out to Finder, Copy, Reveal in
// Finder, Share. All of them work on the stored file through
// `SavedCreationsStore.fileURL(for:)` — never by reading bytes into memory.

@MainActor
enum CreationActions {
    /// Friendly-named copy of the stored file, so drags, shares and Quick
    /// Look don't surface a bare checksum filename — and can never modify the
    /// content-addressed original. On APFS `copyItem` is a copy-on-write
    /// clone, so this costs no extra space or time. Lives in Caches and is
    /// pruned after a day.
    static var stagingDirectory: URL {
        FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("ORB/OutgoingCreations", isDirectory: true)
    }

    static func stagedFileURL(for creation: SavedCreation, in store: SavedCreationsStore) throws -> URL {
        let source = try store.fileURL(for: creation)
        let fm = FileManager.default
        let folder = stagingDirectory.appendingPathComponent(creation.id.uuidString, isDirectory: true)
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        let target = folder.appendingPathComponent(LibraryExport.fileName(for: creation))
        if fm.fileExists(atPath: target.path) { return target }
        try fm.copyItem(at: source, to: target)
        return target
    }

    /// Removes staged files older than `maxAge` (best-effort).
    static func pruneStaging(olderThan maxAge: TimeInterval = 86_400, now: Date = Date()) {
        let fm = FileManager.default
        guard
            let entries = try? fm.contentsOfDirectory(
                at: stagingDirectory, includingPropertiesForKeys: [.contentModificationDateKey]
            )
        else { return }
        for entry in entries {
            let modified = (try? entry.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate ?? .distantPast
            if now.timeIntervalSince(modified) > maxAge { try? fm.removeItem(at: entry) }
        }
    }

    /// Failures the shared actions report that are not file errors.
    enum Failure: LocalizedError, Equatable {
        case previewUnavailable
        case pasteboardRejected
        case noWindow

        var errorDescription: String? {
            switch self {
            case .previewUnavailable: return "Quick Look can't preview this file."
            case .pasteboardRejected: return "The clipboard didn't accept it."
            case .noWindow: return "There is no window to show the share menu in."
            }
        }
    }

    /// One menu action, so every menu runs it and reports failure the same way.
    enum Item: Equatable {
        case open, copy, reveal, share

        func failurePrefix(for creation: SavedCreation) -> String {
            switch self {
            case .open: return "Couldn't open this file"
            case .copy: return creation.kind == .image ? "Couldn't copy this image" : "Couldn't copy this file"
            case .reveal: return "Couldn't show this file in Finder"
            case .share: return "Couldn't share this file"
            }
        }
    }

    /// Runs `item`; a failure reaches `onError` as one user-facing sentence.
    static func perform(
        _ item: Item, _ creation: SavedCreation, in store: SavedCreationsStore,
        onError: (String) -> Void
    ) {
        do {
            switch item {
            case .open: try open(creation, in: store)
            case .copy: try copy(creation, in: store)
            case .reveal: try reveal(creation, in: store)
            case .share: try share(creation, in: store)
            }
        } catch {
            onError("\(item.failurePrefix(for: creation)): \(error.localizedDescription)")
        }
    }

    /// Quick Look preview of the staged, friendly-named copy (STUDIO-1).
    /// Raw PCM has nothing safe to preview and is refused.
    static func open(_ creation: SavedCreation, in store: SavedCreationsStore) throws {
        guard LibraryPreview.canQuickLook(creation) else { throw Failure.previewUnavailable }
        let url = try stagedFileURL(for: creation, in: store)
        guard QuickLookPreview.shared.show(fileURLs: [url]) else { throw Failure.previewUnavailable }
    }

    /// Item titles in menu order, so tests can assert the shared menu.
    static func menuTitles(for creation: SavedCreation, canOpenInStudio: Bool) -> [String] {
        var titles: [String] = []
        if LibraryPreview.canQuickLook(creation) { titles.append("Open") }
        if canOpenInStudio, StudioReusePlan.plan(for: creation) != nil { titles.append("Open in Studio") }
        titles += [creation.kind == .image ? "Copy Image" : "Copy File", "Reveal in Finder", "Share…"]
        return titles
    }

    static func reveal(_ creation: SavedCreation, in store: SavedCreationsStore) throws {
        let url = try store.fileURL(for: creation)
        NSWorkspace.shared.activateFileViewerSelecting([url])
    }

    /// Copies an image as image data AND as a file URL (so it pastes into
    /// both image editors and Finder); other kinds copy the file.
    static func copy(_ creation: SavedCreation, in store: SavedCreationsStore) throws {
        let url = try stagedFileURL(for: creation, in: store)
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        var objects: [NSPasteboardWriting] = [url as NSURL]
        if creation.kind == .image, let image = NSImage(contentsOf: url) { objects.insert(image, at: 0) }
        guard pasteboard.writeObjects(objects) else { throw Failure.pasteboardRejected }
        AppToasts.center.show(creation.kind == .image ? "Image copied" : "File copied", kind: .success)
    }

    /// Shows the system share picker anchored at the mouse in the key window.
    static func share(_ creation: SavedCreation, in store: SavedCreationsStore) throws {
        let url = try stagedFileURL(for: creation, in: store)
        guard let view = NSApp?.keyWindow?.contentView else { throw Failure.noWindow }
        let picker = NSSharingServicePicker(items: [url])
        let point = view.convert(NSApp.keyWindow?.mouseLocationOutsideOfEventStream ?? .zero, from: nil)
        picker.show(relativeTo: NSRect(origin: point, size: CGSize(width: 1, height: 1)), of: view, preferredEdge: .minY)
    }

    /// File-URL item provider for drag-out to Finder and other apps.
    static func itemProvider(for creation: SavedCreation, in store: SavedCreationsStore) -> NSItemProvider {
        guard let url = try? stagedFileURL(for: creation, in: store),
            let provider = NSItemProvider(contentsOf: url)
        else { return NSItemProvider() }
        provider.suggestedName = url.lastPathComponent
        return provider
    }
}

/// Menu items shared by Library context menus and studio card menus.
struct CreationActionItems: View {
    let creation: SavedCreation
    let store: SavedCreationsStore
    /// Where a failed action is reported; nil shows an error toast instead,
    /// so a failure is never silent.
    var onError: ((String) -> Void)? = nil
    /// Re-run in the matching studio (STUDIO-13); nil hides the item.
    var openInStudio: ((SavedCreation) -> Void)? = nil

    var body: some View {
        if LibraryPreview.canQuickLook(creation) {
            Button("Open") { run(.open) }
        }
        if let openInStudio, StudioReusePlan.plan(for: creation) != nil {
            Button("Open in Studio") { openInStudio(creation) }
        }
        Button(creation.kind == .image ? "Copy Image" : "Copy File") { run(.copy) }
        Button("Reveal in Finder") { run(.reveal) }
        Button("Share…") { run(.share) }
    }

    func run(_ item: CreationActions.Item) {
        CreationActions.perform(item, creation, in: store) { message in
            if let onError { onError(message) } else { AppToasts.center.show(message, kind: .error) }
        }
    }
}

/// Compact "…" menu for result cards.
struct CreationActionsMenu: View {
    let creation: SavedCreation
    let store: SavedCreationsStore
    /// Where a failed copy/open/reveal/share is reported (the studio's error
    /// banner); nil falls back to an error toast.
    var onError: ((String) -> Void)? = nil
    var openInStudio: ((SavedCreation) -> Void)? = nil

    /// The menu's items, wired to this menu's error sink.
    var items: CreationActionItems {
        CreationActionItems(creation: creation, store: store, onError: onError, openInStudio: openInStudio)
    }

    var body: some View {
        Menu {
            items
        } label: {
            Image(systemName: "ellipsis.circle")
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .accessibilityLabel("More actions")
        .help("Open, copy, reveal in Finder, or share")
    }
}

extension View {
    /// Drag the creation's file out to Finder or another app.
    func creationDrag(_ creation: SavedCreation, store: SavedCreationsStore) -> some View {
        onDrag { CreationActions.itemProvider(for: creation, in: store) }
    }
}

// MARK: - In-studio video playback (STUDIO-1)

/// A saved video's poster frame; clicking it plays the video inline with
/// AVKit controls. The player plays the staged friendly-named copy, never
/// the content-addressed original, and stops when the card leaves screen.
struct SavedVideoPlayerCard: View {
    let creation: SavedCreation
    let store: SavedCreationsStore
    var height: CGFloat = 180
    @State private var player: AVPlayer?
    @State private var failure: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            ZStack {
                if let player {
                    VideoPlayer(player: player)
                } else {
                    Button(action: start) {
                        LibraryThumbnail(creation: creation, store: store, maxPixel: 640)
                            .overlay {
                                Image(systemName: "play.circle.fill")
                                    .font(.system(.largeTitle))
                                    .foregroundStyle(.white, .black.opacity(0.45))
                            }
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Play video")
                    .help("Play")
                }
            }
            .frame(maxWidth: .infinity)
            .frame(height: height)
            .background(.black.opacity(0.85))
            .clipShape(RoundedRectangle(cornerRadius: ORBMetrics.radiusMD))
            if let failure {
                Text(failure).font(ORBFont.caption).foregroundStyle(ORBTheme.warning)
            }
        }
        .onDisappear {
            player?.pause(); player = nil
        }
    }

    private func start() {
        do {
            let url = try CreationActions.stagedFileURL(for: creation, in: store)
            let player = AVPlayer(url: url)
            self.player = player
            failure = nil
            player.play()
        } catch {
            failure = "Couldn't play this video: \(error.localizedDescription)"
        }
    }
}
