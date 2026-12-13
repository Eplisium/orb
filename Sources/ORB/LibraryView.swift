import AVFoundation
import AppKit
import ORBCore
import ORBDesign
import SwiftUI
import UniformTypeIdentifiers

// Local outputs are intentionally not mixed with OpenRouter's remote Files API.
func creationExtension(_ creation: SavedCreation) -> String {
    // Same table the asset store names files with; only a type it does not
    // know falls back to a plain-text name.
    MediaFileExtension.forMIMEType(creation.mimeType) ?? "txt"
}

@MainActor
func exportCreation(_ creation: SavedCreation, store: SavedCreationsStore) throws {
    let panel = NSSavePanel()
    panel.title = "Export Saved Creation"
    panel.nameFieldStringValue = "orb-\(creation.id.uuidString).\(creationExtension(creation))"
    if panel.runModal() == .OK, let url = panel.url {
        try store.export(creation, to: url)
    }
}

struct SavedCreationsLibraryView: View {
    private var store = SavedCreationsStore.shared
    @AppStorage("orb.library.layout") private var layout = LibraryLayout.grid.rawValue
    @State private var query = LibraryQuery()
    @State private var selection = LibrarySelection()
    @State private var errorMessage: String?
    @State private var gridWidth: CGFloat = 0
    @State private var asOf = Date()
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    /// Set by "Show in Library" from a studio or the job tray (STUDIO-4).
    @StudioState(StudioNavigation.libraryFocusKey) private var focusID: UUID? = nil
    @Environment(ShellController.self) private var shell
    @State private var pendingDelete: [SavedCreation]?
    @State private var undoPresentation = LibraryUndoPresentation()
    @State private var maintenanceObserver = UUID()
    @FocusState private var focused: Bool

    /// A filter plus a sort over the whole library. `body` evaluates it once
    /// and hands the result down; event handlers read it when they fire.
    private var visible: [SavedCreation] { query.apply(to: store.creations, now: asOf) }
    private var isGrid: Bool { layout != LibraryLayout.list.rawValue }
    private var compact: Bool { layout == LibraryLayout.compact.rawValue }
    private var tileMinimum: CGFloat { compact ? 150 : 212 }
    private var kindChips: [(kind: SavedCreation.Kind, count: Int)] {
        let counts = LibraryQuery.counts(store.creations)
        return SavedCreation.Kind.allCases.compactMap { k in counts[k].map { (k, $0) } }
    }

    var body: some View {
        let shown = visible
        VStack(alignment: .leading, spacing: 10) {
            toolbar(shown)
            if let errorMessage { PlaygroundErrorBanner(message: errorMessage) { self.errorMessage = nil } }
            if let error = undoPresentation.errorMessage {
                PlaygroundErrorBanner(message: error) { undoPresentation.clearError() }
            }
            if let loadError = store.loadError {
                Label(loadError.localizedDescription, systemImage: "exclamationmark.triangle.fill")
                    .font(ORBFont.caption).foregroundStyle(ORBTheme.danger)
            }
            if !store.reclamationStatus.isEmpty {
                Text(store.reclamationStatus).font(ORBFont.caption).foregroundStyle(.secondary)
            }
            if store.cleanupWarning != nil || store.exportWarning != nil {
                VStack(alignment: .leading, spacing: 4) {
                    if let warning = store.cleanupWarning {
                        Text(warning).font(ORBFont.caption).foregroundStyle(ORBTheme.danger)
                    }
                    if let warning = store.exportWarning {
                        Text(warning).font(ORBFont.caption).foregroundStyle(ORBTheme.danger)
                    }
                    Button("Retry cleanup / export") { Task { await store.retryMaintenance() } }
                }
            }
            content(shown)
        }
        .padding(16)
        .focusable()
        .focusEffectDisabled()
        .focused($focused)
        .onAppear {
            asOf = Date()
            store.startForegroundMaintenance(observer: maintenanceObserver)
        }
        .onReceive(NotificationCenter.default.publisher(for: .NSCalendarDayChanged)) { _ in asOf = Date() }
        // A studio can target an item even while this view has zero matches.
        .onChange(of: focusID, initial: true) { _, id in
            if let id, store.creations.contains(where: { $0.id == id }) { query.clear() }
        }
        .onKeyPress(.space) {
            guard
                let target = LibraryPreview.target(
                    selection: selection.ids, anchor: selection.anchorID,
                    visible: visible)
            else { return .ignored }
            open(target, previewSelection: true); return .handled
        }
        // Finder keys (STUDIO-7): Esc clears, ⌘A selects all, arrows move.
        .onExitCommand { selection.clear() }
        .onCommand(#selector(NSResponder.selectAll(_:))) { selection.selectAll(visible.map(\.id)) }
        .onKeyPress(keys: [.leftArrow, .rightArrow, .upArrow, .downArrow]) { press in
            let columns = isGrid ? LibraryPreview.gridColumns(width: gridWidth, minimum: tileMinimum) : 1
            let offset: Int
            switch press.key {
            case .leftArrow: offset = isGrid ? -1 : 0
            case .rightArrow: offset = isGrid ? 1 : 0
            case .upArrow: offset = -columns
            default: offset = columns
            }
            guard offset != 0 else { return .ignored }
            selection.move(by: offset, in: visible.map(\.id), extending: press.modifiers.contains(.shift))
            return .handled
        }
        .onChange(of: shown.map(\.id)) { _, ids in selection.prune(toVisible: ids) }
        .confirmationDialog(
            LibraryDelete.confirmTitle(count: pendingDelete?.count ?? 0),
            isPresented: Binding(get: { pendingDelete != nil }, set: { if !$0 { pendingDelete = nil } }),
            titleVisibility: .visible
        ) {
            Button("Delete", role: .destructive) { if let items = pendingDelete { delete(items) } }
            Button("Cancel", role: .cancel) { pendingDelete = nil }
        } message: {
            Text(
                "Undo is available for 8 seconds. Unowned files in managed storage are then reclaimed. Shared files and legacy storage are retained; see the Library storage status."
            )
        }
        .overlay(alignment: .bottom) {
            if let removed = undoPresentation.current {
                UndoToastView(
                    message: LibraryDelete.message(count: removed.creations.count),
                    token: removed.token.id,
                    expiresAt: removed.expiresAt,
                    isBusy: undoPresentation.isRestoring,
                    undo: { undoDelete(removed) },
                    dismiss: { finalizeDelete(removed) }
                )
                .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
        .onDisappear {
            store.stopForegroundMaintenance(observer: maintenanceObserver)
            if let removed = undoPresentation.current { finalizeDelete(removed) }
        }
        .onDeleteCommand {
            let chosen = visible.filter { selection.contains($0.id) }
            if !chosen.isEmpty { pendingDelete = chosen }
        }
    }

    // MARK: Toolbar

    private func toolbar(_ shown: [SavedCreation]) -> some View {
        VStack(alignment: .leading, spacing: ORBMetrics.spacingXS) {
            HStack(spacing: ORBMetrics.spacingXS) {
                HStack {
                    Image(systemName: "magnifyingglass").foregroundStyle(.secondary).accessibilityHidden(true)
                    TextField("Search prompts, models, formats or #tags", text: $query.text)
                        .textFieldStyle(.plain)
                        .accessibilityLabel("Search creation history")
                    if !query.text.isEmpty {
                        Button {
                            query.text = ""
                        } label: {
                            Image(systemName: "xmark.circle.fill")
                        }
                        .buttonStyle(.plain).accessibilityLabel("Clear search")
                    }
                }
                .padding(.horizontal, ORBMetrics.spacingXS).frame(minHeight: 30)
                .background(.orbSurface(0.05), in: RoundedRectangle(cornerRadius: ORBMetrics.radiusSM))
                Picker("Date created", selection: $query.period) {
                    ForEach(HistoryRange.allCases) { Text($0.rawValue).tag($0) }
                }
                .pickerStyle(.menu).labelsHidden().fixedSize().help("Filter by date created")
                Picker("Sort", selection: $query.sort) {
                    ForEach(LibraryQuery.Sort.allCases) { Text($0.title).tag($0) }
                }
                .pickerStyle(.menu).labelsHidden().fixedSize().help("Sort creations")
                Picker("Layout", selection: $layout) {
                    Label("Large previews", systemImage: "square.grid.2x2").tag(LibraryLayout.grid.rawValue)
                    Label("Compact grid", systemImage: "square.grid.3x3").tag(LibraryLayout.compact.rawValue)
                    Label("List", systemImage: "list.bullet").tag(LibraryLayout.list.rawValue)
                }
                .pickerStyle(.segmented).labelsHidden().labelStyle(.iconOnly).fixedSize()
                .accessibilityLabel("Layout").help("Large previews, compact grid or list")
                Button {
                    Task { await store.retryMaintenance() }
                } label: {
                    Label("Refresh Library", systemImage: "arrow.clockwise").labelStyle(.iconOnly)
                }
                .help("Reload saved creations and retry cleanup and export")
            }
            if !store.creations.isEmpty {
                FlowLayout(spacing: ORBMetrics.spacingXS) {
                    ForEach(kindChips, id: \.kind) { chip in
                        let kind = chip.kind
                        let on = query.kinds.contains(kind)
                        Button {
                            if on { query.kinds.remove(kind) } else { query.kinds.insert(kind) }
                        } label: {
                            Label("\(kind.title) \(chip.count)", systemImage: on ? "checkmark" : kind.symbol).orbFont(.caption)
                        }
                        .buttonStyle(StudioChipButtonStyle(isSelected: on, accent: ORBTheme.accent))
                        .accessibilityAddTraits(on ? .isSelected : [])
                    }
                    if query.isFiltering { Button("Clear filters") { query.clear() }.buttonStyle(.link) }
                }
                if selection.isEmpty {
                    HStack {
                        Text(query.summary(shown: shown.count, total: store.creations.count))
                            .lineLimit(1).truncationMode(.tail)
                        Spacer()
                        Text("Select an item and press Space to preview").lineLimit(1)
                    }
                    .orbFont(.caption).foregroundStyle(.secondary).frame(minHeight: 34)
                } else {
                    selectionBar(shown)
                }
            }
        }
    }

    private func selectionBar(_ shown: [SavedCreation]) -> some View {
        let target = LibraryPreview.target(selection: selection.ids, anchor: selection.anchorID, visible: shown)
        return FlowLayout(spacing: ORBMetrics.spacingXS) {
            Text("\(selection.count) selected").orbFont(.footnote, weight: .semibold).monospacedDigit()
            Button("Select All") { selection.selectAll(shown.map(\.id)) }
            Button("Deselect") { selection.clear() }
            if let target {
                if LibraryPreview.canQuickLook(target) {
                    Button("Preview") { open(target, previewSelection: true) }.help("Quick Look (Space)")
                }
                if selection.count == 1, StudioReusePlan.plan(for: target) != nil {
                    Button("Open in Studio") { StudioNavigation.openInStudio(target, shell: shell) }
                        .help("Load this prompt and model without generating")
                }
            }
            Button(role: .destructive) {
                pendingDelete = shown.filter { selection.contains($0.id) }
            } label: {
                Label("Delete…", systemImage: "trash")
            }
            Button {
                exportSelected()
            } label: {
                Label("Export…", systemImage: "square.and.arrow.up")
            }
            .buttonStyle(.borderedProminent)
        }
        .controlSize(.small)
        .padding(.horizontal, ORBMetrics.spacingXS)
        .frame(maxWidth: .infinity, minHeight: 34, alignment: .leading)
        .background(ORBTheme.accentSubtle, in: RoundedRectangle(cornerRadius: ORBMetrics.radiusMD))
    }

    // MARK: Content

    @ViewBuilder private func content(_ shown: [SavedCreation]) -> some View {
        if store.creations.isEmpty {
            ContentUnavailableView {
                Label("No saved creations yet", systemImage: "square.stack")
            } description: {
                Text("Images, videos, speech, transcripts and embeddings you save appear here on this Mac.")
            } actions: {
                Button("Open Images") { shell.send(.section(.images)) }
                Button("Open Video") { shell.send(.section(.video)) }
                Button("Open Speech") { shell.send(.section(.speech)) }
            }
            .frame(maxWidth: .infinity, minHeight: 240)
        } else if shown.isEmpty {
            ContentUnavailableView(
                "Nothing matches", systemImage: "magnifyingglass",
                description: Text("Try a different search or clear the date and type filters.")
            )
            .frame(maxWidth: .infinity, minHeight: 200)
        } else {
            ScrollViewReader { proxy in
                ScrollView {
                    Group {
                        if isGrid {
                            LazyVGrid(
                                columns: [GridItem(.adaptive(minimum: tileMinimum), spacing: 10, alignment: .top)], alignment: .leading, spacing: 10
                            ) {
                                ForEach(shown) { cell($0).id($0.id) }
                            }
                        } else {
                            LazyVStack(spacing: 6) { ForEach(shown) { row($0).id($0.id) } }
                        }
                    }
                    .background(
                        GeometryReader { geo in
                            Color.clear.onAppear { gridWidth = geo.size.width }
                                .onChange(of: geo.size.width) { _, width in gridWidth = width }
                        }
                    )
                    // Clicking empty space clears the selection, as in Finder.
                    .frame(maxWidth: .infinity, minHeight: 200, alignment: .topLeading)
                    .contentShape(Rectangle())
                    .onTapGesture {
                        selection.clear(); focused = true
                    }
                }
                .onChange(of: selection.anchorID) { _, id in
                    if let id { withAnimation(ORBMotion.oneShot(.easeOut(duration: 0.15), system: reduceMotion)) { proxy.scrollTo(id) } }
                }
                .task(id: query.isFiltering ? nil : focusID) {
                    if !query.isFiltering { applyFocus(proxy) }
                }
            }
        }
    }

    /// Finder-like click (STUDIO-7). One gesture reads the click count, so a
    /// single click selects immediately instead of waiting out a double-tap.
    private func tap(_ c: SavedCreation) {
        let mods = NSEvent.modifierFlags
        if NSApp.currentEvent?.clickCount == 2 {
            selection.select(c.id)
            open(c)
        } else {
            selection.click(
                c.id, command: mods.contains(.command), shift: mods.contains(.shift),
                in: visible.map(\.id))
        }
        focused = true
    }

    /// Selects and scrolls to a creation requested by "Show in Library".
    private func applyFocus(_ proxy: ScrollViewProxy) {
        guard let id = focusID else { return }
        if store.creations.contains(where: { $0.id == id }) {
            selection.select(id)
            focused = true
            proxy.scrollTo(id, anchor: .center)
        }
        focusID = nil
    }

    private func label(_ c: SavedCreation) -> String { c.prompt.flatMap { $0.isEmpty ? nil : $0 } ?? c.kind.title }

    private func cell(_ c: SavedCreation) -> some View {
        let on = selection.contains(c.id)
        let shape = RoundedRectangle(cornerRadius: ORBMetrics.cardRadius)
        let model = c.modelID.split(separator: "/").last.map(String.init) ?? c.modelID
        let card = VStack(alignment: .leading, spacing: ORBMetrics.spacingXS) {
            LibraryThumbnail(creation: c, store: store, maxPixel: compact ? 320 : 480, fit: !compact)
                .frame(maxWidth: .infinity)
                .frame(height: compact ? 104 : 176)
                .background(.orbSurface(0.06))
                .clipShape(RoundedRectangle(cornerRadius: ORBMetrics.radiusSM))
                .overlay(alignment: .topLeading) {
                    if on {
                        Image(systemName: "checkmark.circle.fill").orbFont(.title3)
                            .foregroundStyle(ORBTheme.onAccent, ORBTheme.accent)
                            .padding(ORBMetrics.spacingXXS).accessibilityHidden(true)
                    }
                }
            Text(CreationIdentity.title(for: c)).orbFont(.body, weight: .medium)
                .lineLimit(2, reservesSpace: true).frame(maxWidth: .infinity, alignment: .topLeading)
            VStack(alignment: .leading, spacing: ORBMetrics.spacingXXS) {
                Label(model, systemImage: c.kind.symbol).lineLimit(1).truncationMode(.middle)
                Text("\(c.createdAt.formatted(date: .abbreviated, time: .omitted)) · #\(CreationIdentity.variantTag(for: c))")
                    .lineLimit(1).truncationMode(.middle).monospacedDigit()
            }
            .orbFont(.caption).foregroundStyle(.secondary).padding(.trailing, 28)
        }
        .padding(ORBMetrics.spacingXS)
        .background(on ? ORBTheme.accentSubtle : Color.clear, in: shape)
        .overlay(shape.strokeBorder(on ? ORBTheme.accent : ORBTheme.stroke, lineWidth: on ? 2 : 1))
        .contentShape(Rectangle())
        .creationDrag(c, store: store)
        .onTapGesture { tap(c) }
        .contextMenu { itemMenu(c) }
        .help(label(c))
        .accessibilityElement(children: .combine)
        .accessibilityLabel(CreationIdentity.accessibilityLabel(for: c))
        .accessibilityHint(c.prompt ?? "")
        .accessibilityAddTraits(on ? [.isButton, .isSelected] : .isButton)
        .accessibilityAction { selection.select(c.id) }
        .accessibilityAction(named: "Open") { open(c) }
        .accessibilityAction(named: on ? "Deselect" : "Select") { selection.toggle(c.id) }

        return card.overlay(alignment: .bottomTrailing) {
            moreActions(c).padding(ORBMetrics.spacingXS)
        }
    }

    private func moreActions(_ c: SavedCreation) -> some View {
        Menu {
            itemMenu(c)
        } label: {
            Image(systemName: "ellipsis.circle").frame(width: 28, height: 28).contentShape(Rectangle())
        }
        .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
        .accessibilityLabel("Actions for \(CreationIdentity.title(for: c))")
        .help("Copy, share, reveal in Finder or export")
    }

    private func row(_ c: SavedCreation) -> some View {
        let on = selection.contains(c.id)
        return HStack(spacing: 12) {
            LibraryThumbnail(creation: c, store: store, maxPixel: 120)
                .frame(width: 64, height: 52)
                .background(.orbSurface(0.06))
                .clipShape(RoundedRectangle(cornerRadius: 6))
                .overlay(alignment: .topLeading) {
                    if on {
                        Image(systemName: "checkmark.circle.fill")
                            .foregroundStyle(.white, ORBTheme.accent)
                            .padding(2)
                            .accessibilityHidden(true)
                    }
                }
            VStack(alignment: .leading, spacing: 3) {
                Text(CreationIdentity.title(for: c)).font(ORBFont.footnote.weight(.medium)).lineLimit(1)
                Text(CreationIdentity.metadata(for: c))
                    .font(ORBFont.caption).foregroundStyle(.secondary).lineLimit(1)
                    .truncationMode(.middle)
            }
            .help(label(c))
            Spacer()
            if LibraryPreview.canQuickLook(c) { Button("Preview") { open(c) } }
            Button("Export…") { export(c) }
            moreActions(c)
        }
        .padding(10)
        .background(on ? ORBTheme.accent.opacity(0.12) : Color.primary.opacity(0.04), in: RoundedRectangle(cornerRadius: 8))
        .contentShape(Rectangle())
        .onTapGesture { tap(c) }
        .creationDrag(c, store: store)
        .contextMenu { itemMenu(c) }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(CreationIdentity.accessibilityLabel(for: c))
        .accessibilityAddTraits(on ? .isSelected : [])
    }

    @ViewBuilder private func itemMenu(_ c: SavedCreation) -> some View {
        Button("Export…") { export(c) }
        CreationActionItems(
            creation: c, store: store, onError: { errorMessage = $0 },
            openInStudio: { StudioNavigation.openInStudio($0, shell: shell) })
        Divider()
        Button(selection.contains(c.id) ? "Deselect" : "Select") { selection.toggle(c.id) }
        Button("Delete…", role: .destructive) {
            pendingDelete = selection.contains(c.id) ? visible.filter { selection.contains($0.id) } : [c]
        }
        if let prompt = c.prompt, !prompt.isEmpty { Button("Copy Prompt") { AppToasts.copy(prompt, what: "Prompt") } }
    }

    // MARK: Actions

    private func open(_ creation: SavedCreation, previewSelection: Bool = false) {
        guard LibraryPreview.canQuickLook(creation) else {
            errorMessage = "Raw PCM audio has no container or sample-rate metadata for safe playback. Export the .pcm bytes instead."
            return
        }
        do {
            // Space previews the whole selection; double-click previews one item.
            // Files are cloned from the library, never read into memory.
            // The clicked/anchor item is shown first, then the rest in order.
            let group =
                previewSelection && selection.contains(creation.id) && selection.count > 1
                ? [creation] + visible.filter { $0.id != creation.id && selection.contains($0.id) && LibraryPreview.canQuickLook($0) }
                : [creation]
            let urls = try group.map { try CreationActions.stagedFileURL(for: $0, in: store) }
            guard QuickLookPreview.shared.show(fileURLs: urls) else { throw CocoaError(.fileReadUnknown) }
        } catch { errorMessage = error.localizedDescription }
    }

    /// Copies the stored file to the chosen location (no in-memory read).
    private func export(_ creation: SavedCreation) {
        let panel = NSSavePanel()
        panel.title = "Export Saved Creation"
        panel.nameFieldStringValue = LibraryExport.fileName(for: creation)
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do { try store.export(creation, to: url) } catch { errorMessage = error.localizedDescription }
    }

    private func delete(_ items: [SavedCreation]) {
        pendingDelete = nil
        // Preserve the previous Undo if this deletion fails. Only a committed
        // replacement finalizes the old presentation, and never a busy restore.
        Task {
            do {
                let removed = try await store.removeWithUndo(ids: Set(items.map(\.id)))
                guard !removed.creations.isEmpty else { return }
                selection.clear()
                // A delete begun while another was committing can arrive later.
                // Finalize the displayed generation, never an in-flight restore.
                if let previous = undoPresentation.current { finalizeDelete(previous) }
                undoPresentation.present(removed)
            } catch {
                errorMessage = "Couldn't delete: \(error.localizedDescription). Nothing was removed."
            }
        }
    }

    private func undoDelete(_ removed: LibraryRemoval) {
        guard undoPresentation.current?.token == removed.token,
            let captured = undoPresentation.beginUndo(at: Date())
        else { return }
        Task {
            do {
                try await store.restore(captured.token)
                undoPresentation.completeUndo(captured.token, error: nil)
            } catch { undoPresentation.completeUndo(captured.token, error: error) }
        }
    }

    private func finalizeDelete(_ removed: LibraryRemoval) {
        guard undoPresentation.dismiss(removed.token) else { return }
        Task {
            do {
                try await store.finalize(removed.token)
                undoPresentation.completeDismiss(removed.token, error: nil)
            } catch { undoPresentation.completeDismiss(removed.token, error: error) }
        }
    }

    private func exportSelected() {
        let chosen = visible.filter { selection.contains($0.id) }
        guard !chosen.isEmpty else { return }
        let panel = NSOpenPanel()
        panel.title = "Export \(chosen.count) \(chosen.count == 1 ? "item" : "items")"
        panel.prompt = "Export Here"
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        guard panel.runModal() == .OK, let folder = panel.url else { return }
        // Copy stored files directly (validated paths; nothing read into memory).
        let outcome = LibraryExport.copy(LibraryExport.plan(chosen), to: folder, store: store)
        let text = LibraryExport.resultText(written: outcome.written, failed: outcome.failed)
        if outcome.failed.isEmpty { AppToasts.center.show(text, kind: .success) } else { errorMessage = text }
    }
}

enum LibraryLayout: String { case grid, compact, list }

/// Thumbnails are decoded lazily for images and videos (poster frame);
/// other kinds show their symbol. Decoding is a downsampled ImageIO thumbnail of the stored file,
/// cached in memory — no full decode or checksum per cell.
struct LibraryThumbnail: View {
    let creation: SavedCreation
    let store: SavedCreationsStore
    var maxPixel: Int = 320
    var fit = false
    @State private var image: NSImage?

    var body: some View {
        // Color.clear defines the size; the image is only an overlay, so a
        // scaledToFill image can never widen its grid cell.
        Color.clear
            .overlay {
                if let image {
                    Image(nsImage: image).resizable().aspectRatio(contentMode: fit ? .fit : .fill)
                } else {
                    Image(systemName: creation.kind.symbol).font(.system(size: 28)).foregroundStyle(.secondary)
                }
            }
            .clipped()
            .accessibilityHidden(true)
            .overlay {
                if creation.kind == .video, image != nil {
                    Image(systemName: "play.circle.fill")
                        .font(ORBFont.title2)
                        .foregroundStyle(.white, .black.opacity(0.45))
                        .accessibilityHidden(true)
                }
            }
            .task(id: "\(creation.id)-\(maxPixel)") {
                image = nil
                guard creation.kind == .image || creation.kind == .video else { return }
                if let hit = CreationThumbnails.shared.cached(id: creation.id, maxPixel: maxPixel) { image = hit; return }
                guard let url = try? store.fileURL(for: creation) else { return }
                let decoded: NSImage?
                if creation.kind == .video {
                    decoded = await CreationThumbnails.shared.videoPoster(
                        id: creation.id, fileURL: url,
                        mimeType: creation.mimeType, maxPixel: maxPixel)
                } else {
                    decoded = await CreationThumbnails.shared.thumbnail(id: creation.id, fileURL: url, maxPixel: maxPixel)
                }
                if !Task.isCancelled { image = decoded }
            }
    }
}
