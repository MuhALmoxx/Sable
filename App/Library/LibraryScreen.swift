import SwiftUI
import LibraryKit

// OWNER: library agent.
struct LibraryScreen: View {
    @Environment(AppServices.self) private var services

    @State private var search = ""
    @State private var showVideoPicker = false
    @State private var showSettings = false
    @State private var subtitleTarget: MediaItem?
    @State private var isRenaming = false
    @State private var renameItemID: UUID?
    @State private var renameText = ""
    @State private var removalTarget: MediaItem?
    /// Select mode: tapping a video toggles its check instead of playing it.
    @State private var isSelecting = false
    @State private var selection: Set<UUID> = []
    /// The batch translation sheet (a new selection, or the current batch).
    @State private var batchSheet: BatchSheetRequest?
    @FocusState private var searchFocused: Bool

    var body: some View {
        // Reading the revision makes the screen refresh whenever the library changes.
        let _ = services.libraryRevision
        let allItems = services.library.items
        let items = LibraryQuery.apply(allItems, search: search, sort: services.settings.librarySort)
        let jobs = services.imports.jobs
        // Videos whose file is gone from the Sable folder: dimmed, tagged, not selectable.
        let missing = services.filesFolder.missingItemIDs

        column(items: items, allItems: allItems, jobs: jobs, missing: missing)
            .modifier(LibraryBatchHooks(services: services, missing: missing, selection: $selection,
                                        batchSheet: $batchSheet, onStarted: { endSelection() }))
        .toolbar(.hidden, for: .navigationBar)
        .navigationDestination(isPresented: $showSettings) { SettingsScreen() }
        .sheet(isPresented: $showVideoPicker) {
            DocumentPicker(contentTypes: ImportPaths.videoTypes, allowsMultipleSelection: true, onPick: { urls in
                showVideoPicker = false
                services.importVideos(urls)
            }, onCancel: {
                showVideoPicker = false
            })
            .ignoresSafeArea()
        }
        .sheet(item: $subtitleTarget) { item in
            DocumentPicker(contentTypes: ImportPaths.subtitleTypes, allowsMultipleSelection: true, onPick: { urls in
                subtitleTarget = nil
                services.attachSubtitles(urls, to: item.id)
            }, onCancel: {
                subtitleTarget = nil
            })
            .ignoresSafeArea()
        }
        .alert("Rename video", isPresented: $isRenaming) {
            TextField("Title", text: $renameText)
                .accessibilityIdentifier(AX.Library.renameField)
            Button("Save") { commitRename() }
            Button("Cancel", role: .cancel) { renameItemID = nil }
        } message: {
            Text("Changes the title shown in Sable. The file itself keeps its name.")
        }
        .confirmationDialog(removalTitle, isPresented: removalPresented, titleVisibility: .visible, presenting: removalTarget) { item in
            Button("Remove", role: .destructive) { remove(item) }
                .accessibilityIdentifier(AX.Library.remove)
            Button("Cancel", role: .cancel) { removalTarget = nil }
        } message: { _ in
            Text("Deletes the video file from the Sable folder in Files, together with its subtitles, translations and timing in Sable. This cannot be undone.")
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier(AX.Library.screen)
    }

    /// Header, search row, batch strip, the videos and (in select mode) the selection bar.
    private func column(items: [MediaItem], allItems: [MediaItem], jobs: [ImportCoordinator.Job],
                        missing: Set<UUID>) -> some View {
        let selectable = items.filter { !missing.contains($0.id) }.map(\.id)
        return VStack(spacing: 0) {
            header(count: allItems.count, isEmpty: allItems.isEmpty)
            if !allItems.isEmpty {
                searchBar
                    .padding(.horizontal, Spacing.md)
                    .padding(.bottom, Spacing.sm)
            }
            Rectangle().fill(Palette.border).frame(height: 1)
            if let batch = services.batch.queue {
                BatchTranslationStrip(queue: batch,
                                      onOpen: { resume in openBatch(resume: resume) },
                                      onDismiss: { services.batch.discard() })
            }
            content(items: items, allItems: allItems, jobs: jobs, missing: missing)
            if isSelecting {
                LibrarySelectionBar(selectedCount: selection.count,
                                    canSelectAll: !selection.isSuperset(of: selectable),
                                    onSelectAll: { selection.formUnion(selectable) },
                                    onTranslate: { translateSelection(in: items) },
                                    onDone: { endSelection() })
            }
        }
        .background(Palette.background.ignoresSafeArea())
    }

    // MARK: Header

    private func header(count: Int, isEmpty: Bool) -> some View {
        // One row normally; at large text sizes the controls move under the wordmark.
        ViewThatFits(in: .horizontal) {
            HStack(alignment: .center, spacing: Spacing.xs) {
                wordmark(count: count)
                Spacer(minLength: Spacing.xs)
                headerControls(isEmpty: isEmpty)
            }
            VStack(alignment: .leading, spacing: Spacing.xs) {
                wordmark(count: count)
                HStack(spacing: Spacing.xs) {
                    headerControls(isEmpty: isEmpty)
                    Spacer(minLength: 0)
                }
            }
        }
        .padding(.leading, Spacing.md)
        .padding(.trailing, Spacing.xs)
        .padding(.top, Spacing.sm)
        .padding(.bottom, Spacing.sm)
    }

    private func wordmark(count: Int) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text("SABLE")
                .font(Typo.display)
                .tracking(2)
                .foregroundStyle(Palette.textPrimary)
                .lineLimit(1)
                .accessibilityLabel("Sable")
                .accessibilityAddTraits(.isHeader)
            Text(verbatim: count == 1 ? "1 VIDEO" : "\(count) VIDEOS")
                .font(Typo.micro)
                .tracking(1)
                .foregroundStyle(Palette.textTertiary)
                .accessibilityLabel(Text(verbatim: count == 1 ? "1 video" : "\(count) videos"))
        }
    }

    @ViewBuilder
    private func headerControls(isEmpty: Bool) -> some View {
        if !isEmpty {
            PixelIconButton(services.settings.libraryUsesGrid ? .list : .grid,
                            label: services.settings.libraryUsesGrid ? "Show as list" : "Show as grid",
                            size: 18) {
                services.settings.libraryUsesGrid.toggle()
            }
            .accessibilityIdentifier(AX.Library.layoutToggle)
        }
        PixelIconButton(.settings, label: "Settings", size: 20) {
            searchFocused = false
            showSettings = true
        }
        .accessibilityIdentifier(AX.Library.settings)
        if !isEmpty, !isSelecting {
            importButton(title: "Import")
        }
    }

    private func importButton(title: String) -> some View {
        Button {
            searchFocused = false
            showVideoPicker = true
        } label: {
            HStack(spacing: Spacing.xs) {
                PixelIcon(.plus, size: 14, color: Palette.onAccent)
                Text(title)
            }
        }
        .buttonStyle(PixelButtonStyle(kind: .primary))
        .accessibilityLabel(title == "Import" ? "Import videos" : title)
        .accessibilityHint("Opens Files to choose videos")
        .accessibilityIdentifier(AX.Library.importVideo)
    }

    // MARK: Search and sort

    private var searchBar: some View {
        HStack(spacing: Spacing.xs) {
            HStack(spacing: Spacing.xs) {
                PixelIcon(.search, size: 16, color: Palette.textTertiary)
                TextField("", text: $search, prompt: Text("Search titles").foregroundStyle(Palette.textTertiary))
                    .font(Typo.body)
                    .foregroundStyle(Palette.textPrimary)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .submitLabel(.search)
                    .focused($searchFocused)
                    .accessibilityLabel("Search library")
                    .accessibilityIdentifier(AX.Library.search)
                if !search.isEmpty {
                    PixelIconButton(.close, label: "Clear search", size: 12) { search = "" }
                        .accessibilityIdentifier(AX.Library.clearSearch)
                }
            }
            .padding(.leading, Spacing.sm)
            .frame(minHeight: Spacing.touch)
            .frame(maxWidth: .infinity)
            .pixelPanel(fill: Palette.surface, border: searchFocused ? Palette.borderStrong : Palette.border)

            sortMenu
            selectToggle
        }
    }

    /// Enters select mode ("Select") and leaves it ("Done").
    private var selectToggle: some View {
        Button {
            if isSelecting { endSelection() } else { beginSelection() }
        } label: {
            Text(isSelecting ? "Done" : "Select")
                .font(Typo.callout)
                .foregroundStyle(isSelecting ? Palette.accent : Palette.textPrimary)
                .lineLimit(1)
                .padding(.horizontal, Spacing.sm)
                .frame(minHeight: Spacing.touch)
                .pixelPanel(fill: Palette.surface, border: isSelecting ? Palette.accent : Palette.border)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(isSelecting ? "Done selecting" : "Select videos")
        .accessibilityHint(isSelecting ? "Leaves select mode" : "Selects several videos to translate their subtitles together")
        .accessibilityAddTraits(isSelecting ? .isSelected : [])
        .accessibilityIdentifier(AX.LibrarySelection.toggle)
    }

    private var sortMenu: some View {
        let current = services.settings.librarySort
        return Menu {
            Picker("Sort by", selection: Binding(
                get: { services.settings.librarySort },
                set: { services.settings.librarySort = $0 }
            )) {
                ForEach(LibrarySort.allCases, id: \.self) { sort in
                    Text(sort.label).tag(sort)
                }
            }
        } label: {
            HStack(spacing: 6) {
                PixelIcon(.sort, size: 16, color: Palette.textPrimary)
                Text(shortLabel(current))
                    .font(Typo.callout)
                    .foregroundStyle(Palette.textPrimary)
                    .lineLimit(1)
            }
            .padding(.horizontal, Spacing.sm)
            .frame(minHeight: Spacing.touch)
            .pixelPanel(fill: Palette.surface)
            .contentShape(Rectangle())
        }
        .accessibilityLabel("Sort")
        .accessibilityValue(current.label)
        .accessibilityIdentifier(AX.Library.sort)
    }

    private func shortLabel(_ sort: LibrarySort) -> String {
        switch sort {
        case .recentlyAdded: return "Added"
        case .recentlyPlayed: return "Played"
        case .title: return "A–Z"
        case .duration: return "Length"
        case .size: return "Size"
        }
    }

    // MARK: Content

    @ViewBuilder
    private func content(items: [MediaItem], allItems: [MediaItem], jobs: [ImportCoordinator.Job],
                         missing: Set<UUID>) -> some View {
        if allItems.isEmpty && jobs.isEmpty {
            LibraryEmptyState { importButton(title: "Import a video from Files") }
        } else if items.isEmpty && jobs.isEmpty {
            noResults
        } else if services.settings.libraryUsesGrid {
            grid(items: items, jobs: jobs, missing: missing)
        } else {
            list(items: items, jobs: jobs, missing: missing)
        }
    }

    /// The check of a row in select mode; nil outside it.
    private func rowSelection(_ item: MediaItem, missing: Set<UUID>) -> LibraryRowSelection? {
        guard isSelecting else { return nil }
        return LibraryRowSelection(isSelected: selection.contains(item.id), isSelectable: !missing.contains(item.id))
    }

    /// Pull to refresh: look into the Sable folder in Files again.
    private func refreshFromFiles() async {
        await services.filesFolder.rescan(services: services, reason: .manual)
    }

    private var noResults: some View {
        VStack(spacing: Spacing.md) {
            Spacer(minLength: Spacing.xl)
            PixelMessage(glyph: .search, title: "No matches",
                         message: "Nothing in your library matches “\(search.trimmingCharacters(in: .whitespaces))”.")
            Button("Clear search") { search = "" }
                .buttonStyle(PixelButtonStyle(kind: .secondary))
            Spacer()
        }
        .frame(maxWidth: .infinity)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier(AX.Library.noResults)
    }

    private func list(items: [MediaItem], jobs: [ImportCoordinator.Job], missing: Set<UUID>) -> some View {
        List {
            ForEach(jobs) { job in
                ImportJobRow(job: job) { services.imports.dismiss(job.id) }
                    .listRowInsets(EdgeInsets(top: 0, leading: Spacing.md, bottom: 0, trailing: Spacing.xs))
                    .listRowBackground(Palette.surface)
                    .listRowSeparatorTint(Palette.border)
            }
            ForEach(items) { item in
                LibraryRow(item: item, thumbnail: services.thumbnails.image(for: item),
                           showResumeHint: services.settings.resumePlayback,
                           isMissing: missing.contains(item.id),
                           selection: rowSelection(item, missing: missing)) { activate(item, missing: missing) }
                    .listRowInsets(EdgeInsets(top: 0, leading: Spacing.md, bottom: 0, trailing: Spacing.md))
                    .listRowBackground(Palette.background)
                    .listRowSeparatorTint(Palette.border)
                    .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                        Button { removalTarget = item } label: { Text("Remove") }
                            .tint(Palette.danger)
                        Button { beginRename(item) } label: { Text("Rename") }
                            .tint(Palette.surfaceHigh)
                    }
                    .swipeActions(edge: .leading, allowsFullSwipe: false) {
                        Button { subtitleTarget = item } label: { Text("Subtitle") }
                            .tint(Palette.surfaceHigh)
                        if hasProgress(item) {
                            Button { markUnwatched(item) } label: { Text("Unwatched") }
                                .tint(Palette.borderStrong)
                        }
                    }
                    .contextMenu { itemMenu(item) }
                    .accessibilityActions { accessibilityActions(item) }
                    .task(id: item.id) {
                        await services.imports.repairMetadataIfNeeded(for: item, services: services)
                    }
            }
        }
        .listStyle(.plain)
        .scrollContentBackground(.hidden)
        .background(Palette.background)
        .scrollDismissesKeyboard(.immediately)
        .environment(\.defaultMinListRowHeight, Spacing.touch)
        .refreshable { await refreshFromFiles() }
    }

    private func grid(items: [MediaItem], jobs: [ImportCoordinator.Job], missing: Set<UUID>) -> some View {
        ScrollView {
            VStack(spacing: Spacing.sm) {
                ForEach(jobs) { job in
                    ImportJobRow(job: job) { services.imports.dismiss(job.id) }
                        .padding(.horizontal, Spacing.sm)
                        .pixelPanel(fill: Palette.surface)
                }
                LazyVGrid(columns: [GridItem(.flexible(), spacing: Spacing.md, alignment: .top),
                                    GridItem(.flexible(), spacing: Spacing.md, alignment: .top)],
                          alignment: .leading, spacing: Spacing.lg) {
                    ForEach(items) { item in
                        LibraryGridCell(item: item, thumbnail: services.thumbnails.image(for: item),
                                        showResumeHint: services.settings.resumePlayback,
                                        isMissing: missing.contains(item.id),
                                        selection: rowSelection(item, missing: missing)) { activate(item, missing: missing) }
                            .contextMenu { itemMenu(item) }
                            .accessibilityActions { accessibilityActions(item) }
                            .task(id: item.id) {
                                await services.imports.repairMetadataIfNeeded(for: item, services: services)
                            }
                    }
                }
            }
            .padding(Spacing.md)
        }
        .scrollDismissesKeyboard(.immediately)
        .refreshable { await refreshFromFiles() }
    }

    @ViewBuilder
    private func itemMenu(_ item: MediaItem) -> some View {
        if !services.filesFolder.missingItemIDs.contains(item.id) {
            Button("Select") { beginSelection(with: item) }
                .accessibilityIdentifier(AX.LibrarySelection.menuSelect)
        }
        Button("Rename") { beginRename(item) }
            .accessibilityIdentifier(AX.Library.rename)
        Button("Add subtitle file") { subtitleTarget = item }
            .accessibilityIdentifier(AX.Library.addSubtitle)
        if hasProgress(item) {
            Button("Mark as unwatched") { markUnwatched(item) }
                .accessibilityIdentifier(AX.Library.markUnwatched)
        }
        Divider()
        Button("Remove", role: .destructive) { removalTarget = item }
            .accessibilityIdentifier(AX.Library.remove)
    }

    @ViewBuilder
    private func accessibilityActions(_ item: MediaItem) -> some View {
        if !services.filesFolder.missingItemIDs.contains(item.id) {
            Button("Select") { beginSelection(with: item) }
        }
        Button("Rename") { beginRename(item) }
        Button("Add subtitle file") { subtitleTarget = item }
        if hasProgress(item) {
            Button("Mark as unwatched") { markUnwatched(item) }
        }
        Button("Remove") { removalTarget = item }
    }

    // MARK: Selection and batch translation

    private func beginSelection(with item: MediaItem? = nil) {
        searchFocused = false
        isSelecting = true
        if let item { selection.insert(item.id) }
    }

    private func endSelection() {
        isSelecting = false
        selection.removeAll()
    }

    /// A tap on a row or card: toggles its check in select mode, plays the video otherwise.
    private func activate(_ item: MediaItem, missing: Set<UUID>) {
        guard isSelecting else {
            play(item)
            return
        }
        if selection.contains(item.id) {
            selection.remove(item.id)
        } else if !missing.contains(item.id) {
            selection.insert(item.id)
        }
    }

    /// "Translate…": the selected videos, in the order they are shown.
    private func translateSelection(in items: [MediaItem]) {
        let shown = items.map(\.id).filter { selection.contains($0) }
        let hidden = services.library.items.map(\.id).filter { selection.contains($0) && !shown.contains($0) }
        let chosen = shown + hidden
        guard !chosen.isEmpty else { return }
        searchFocused = false
        batchSheet = BatchSheetRequest(videoIDs: chosen)
    }

    /// The strip: look at the batch, or continue it once its sheet is on screen.
    private func openBatch(resume: Bool) {
        searchFocused = false
        batchSheet = BatchSheetRequest(resume: resume)
    }

    // MARK: Actions

    private func play(_ item: MediaItem) {
        searchFocused = false
        let url = services.library.mediaURL(for: item)
        guard FileManager.default.fileExists(atPath: url.path) else {
            services.banner = "The video file for “\(item.title)” is missing. Remove it and import it again."
            return
        }
        services.playingItemID = item.id
    }

    private func hasProgress(_ item: MediaItem) -> Bool {
        item.playback.position > 0 || item.playback.completed || item.lastPlayedAt != nil
    }

    private func beginRename(_ item: MediaItem) {
        renameText = item.title
        renameItemID = item.id
        isRenaming = true
    }

    private func commitRename() {
        guard let id = renameItemID else { return }
        renameItemID = nil
        do {
            try services.library.rename(itemID: id, to: renameText)
            services.libraryDidChange()
        } catch {
            services.banner = "Could not rename the video: \(error.localizedDescription)"
        }
    }

    private func markUnwatched(_ item: MediaItem) {
        do {
            try services.library.markUnwatched(itemID: item.id)
            services.libraryDidChange()
        } catch {
            services.banner = "Could not update “\(item.title)”: \(error.localizedDescription)"
        }
    }

    private func remove(_ item: MediaItem) {
        removalTarget = nil
        do {
            try services.removeItem(id: item.id)
        } catch {
            services.banner = "Could not remove “\(item.title)”: \(error.localizedDescription)"
        }
    }

    private var removalTitle: String {
        guard let item = removalTarget else { return "Remove video?" }
        return "Remove “\(item.title)”?"
    }

    private var removalPresented: Binding<Bool> {
        Binding(get: { removalTarget != nil }, set: { if !$0 { removalTarget = nil } })
    }
}

/// What the library does for batch translation besides drawing: connects the coordinator, keeps
/// the selection and the batch in step with the library, and presents the batch sheet.
private struct LibraryBatchHooks: ViewModifier {
    let services: AppServices
    let missing: Set<UUID>
    @Binding var selection: Set<UUID>
    @Binding var batchSheet: BatchSheetRequest?
    let onStarted: () -> Void

    func body(content: Content) -> some View {
        content
            .task { services.batch.attach(services) }
            .onChange(of: services.libraryRevision) { _, _ in
                libraryChanged()
            }
            .onChange(of: missing) { _, nowMissing in
                // A video whose file went missing cannot stay selected.
                selection.subtract(nowMissing)
            }
            .sheet(item: $batchSheet) { request in
                BatchTranslationSheet(services: services, request: request, onStarted: onStarted)
                    .environment(services)
                    .presentationBackground(Palette.background)
                    .presentationDragIndicator(.visible)
                    .presentationCornerRadius(6)
                    .preferredColorScheme(.dark)
            }
    }

    /// Removed videos leave the selection and the batch.
    private func libraryChanged() {
        services.batch.libraryDidChange()
        guard !selection.isEmpty else { return }
        let existing = Set(services.library.items.map(\.id))
        if !selection.isSubset(of: existing) { selection.formIntersection(existing) }
    }
}
