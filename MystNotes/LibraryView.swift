import SwiftUI
import SwiftData
import UniformTypeIdentifiers

/// Browsable library at a given folder level (nil = top level / "My Library").
/// Recursive: navigating into a subfolder pushes another LibraryView.
struct LibraryView: View {
    let parentFolder: Folder?

    @Environment(\.modelContext) private var modelContext
    @Environment(\.openWindow) private var openWindow

    // Deliberately unfiltered @Query + in-view filtering rather than a
    // SwiftData #Predicate with a captured optional parent ID — simpler,
    // more reliable, and plenty fast at personal-library scale.
    @Query(sort: \Folder.name) private var allFolders: [Folder]
    @Query(sort: \Notebook.title) private var storedNotebooks: [Notebook]
    @Query private var allImportedDocuments: [ImportedDocument]
    @Query private var allRecordings: [Recording]
    /// Tape only (the "N due" badges): one filtered query for the whole
    /// library, never one per cell.
    @Query(filter: #Predicate<Link> { $0.kind == "tape" }) private var tapeLinks: [Link]

    /// Transclusions and the nodes they show (`resolveTransclusions` needs
    /// both), for the cover previews. One query for the library.
    @Query(filter: #Predicate<Link> { $0.kind == "transclusion" || $0.kind == "node" }) private var transclusionLinks: [Link]

    @State private var showingNewFolderAlert = false
    @State private var newFolderName = ""
    /// The New Smart Folder / Edit Search alert. `smartFolderToEdit` is nil
    /// for a new one.
    @State private var showingSmartFolderAlert = false
    @State private var smartFolderToEdit: Folder?
    @State private var smartFolderSearch = ""
    @State private var showingNewNotebookSheet = false
    /// A notebook just created opens once its sheet is gone: a push
    /// during the sheet's dismissal can be dropped.
    @State private var createdNotebook: Notebook?
    @State private var notebookToOpen: Notebook?
    /// The Library Map (M2 task 12). A notebook picked on it opens once the
    /// map's sheet is gone, as with `createdNotebook`.
    @State private var showingMap = false
    @State private var mapPick: Notebook?
    /// Set when the Library Map's Open Page Map was used: the notebook
    /// opens straight onto its Page Map.
    @State private var openWithPageMap = false

    @State private var itemToRename: LibraryItem?
    @State private var renameText = ""

    @State private var itemToMove: LibraryItem?
    @State private var showingMovePicker = false

    @State private var searchText = ""
    @State private var showingSettings = false
    @State private var showingTemplates = false
    @State private var pdfExportURL: PDFExport?
    @State private var exportMessage: String?
    @State private var showingImporter = false

    // Sort and layout: per device (AppSettings). Notebook positions in the
    // Custom sort sync (`Notebook.manualOrder`); folder positions do not -
    // folders have no settings clock - so they live here as JSON.
    @AppStorage(AppSettings.Keys.librarySortKey) private var sortKeyRaw = LibrarySortOrder.default.key.rawValue
    @AppStorage(AppSettings.Keys.librarySortAscending) private var sortAscending = LibrarySortOrder.default.ascending
    @AppStorage(AppSettings.Keys.libraryViewMode) private var viewMode = "grid"
    @AppStorage(AppSettings.Keys.libraryFolderOrder) private var folderOrderData = Data()

    /// Custom sort only: cells can be dragged. A mode, not a bare long
    /// press, so dragging can't fight the context menu (see `libraryItem`).
    @State private var isArranging = false
    /// Multi-select: tapping ticks instead of navigating; the bottom bar acts
    /// on the ticked notebooks and folders.
    @State private var isSelecting = false
    @State private var selection = LibrarySelection()
    @State private var showingBulkMovePicker = false
    @State private var confirmingBulkDelete = false

    /// Identifiable wrapper so a finished PDF can drive a `.sheet(item:)`.
    private struct PDFExport: Identifiable {
        let id = UUID()
        let url: URL
    }

    /// Two columns on a phone, five or six on a 13" iPad. The maximum keeps
    /// covers from ballooning in a wide window.
    private let gridColumns = [GridItem(.adaptive(minimum: 148, maximum: 220), spacing: Space.l, alignment: .top)]

    private var sortOrder: LibrarySortOrder {
        LibrarySortOrder(key: LibrarySortKey(rawValue: sortKeyRaw) ?? LibrarySortOrder.default.key,
                         ascending: sortAscending)
    }

    private var isCustom: Bool { sortOrder.key == .custom }
    private var isList: Bool { viewMode == "list" }
    /// Dragging is live: Custom, and the user pressed Arrange.
    private var arrangeActive: Bool { isArranging && isCustom }

    private var levelFolders: [Folder] {
        allFolders.filter { $0.parentFolder?.id == parentFolder?.id }
    }

    /// This level's folders in the chosen order (or as they look mid-drag).
    private var folders: [Folder] {
        let positions = AppSettings.decodeFolderOrder(folderOrderData)
        let sorted = LibrarySort.sorted(levelFolders, by: sortOrder) { Self.sortItem(for: $0, positions: positions) }
        return sorted
    }

    /// A folder has no dates of its own; it takes its contents': created is
    /// its oldest notebook's, edited its newest's. An empty one sorts as oldest.
    private static func sortItem(for folder: Folder, positions: [UUID: Double]) -> LibrarySortItem {
        let dates = contentDates(of: folder)
        return LibrarySortItem(id: folder.id, title: folder.name.isEmpty ? "Untitled Folder" : folder.name,
                               created: dates?.created ?? .distantPast, modified: dates?.modified ?? .distantPast,
                               manualOrder: positions[folder.id])
    }

    private static func contentDates(of folder: Folder) -> (created: Date, modified: Date)? {
        var created: Date?
        var modified: Date?
        for notebook in folder.notebooks ?? [] {
            created = created.map { min($0, notebook.createdAt) } ?? notebook.createdAt
            modified = modified.map { max($0, notebook.modifiedAt) } ?? notebook.modifiedAt
        }
        for sub in folder.subfolders ?? [] {
            guard let inner = contentDates(of: sub) else { continue }
            created = created.map { min($0, inner.created) } ?? inner.created
            modified = modified.map { max($0, inner.modified) } ?? inner.modified
        }
        guard let created, let modified else { return nil }
        return (created, modified)
    }

    private static func sortItem(for notebook: Notebook) -> LibrarySortItem {
        LibrarySortItem(id: notebook.id, title: notebook.title.isEmpty ? "Untitled" : notebook.title,
                        created: notebook.createdAt, modified: notebook.modifiedAt,
                        manualOrder: notebook.manualOrder)
    }


    /// Every notebook the library lists - the page-templates notebook
    /// (`role == "templates"`) is managed from Page Templates instead.
    private var allNotebooks: [Notebook] {
        PageTemplates.libraryNotebooks(storedNotebooks)
    }

    private var levelNotebooks: [Notebook] {
        allNotebooks.filter { $0.folder?.id == parentFolder?.id }
    }

    private var notebooks: [Notebook] {
        let sorted = LibrarySort.sorted(levelNotebooks, by: sortOrder) { Self.sortItem(for: $0) }
        return sorted
    }

    /// The most recently touched notebooks across the whole library
    /// (regardless of which folder they live in) — shown as a strip at the
    /// top of the root library so it doesn't open on a blank page.
    /// Starred notebooks, wherever they live, by title.
    private var favoriteNotebooks: [Notebook] {
        allNotebooks.filter { $0.isFavorite == true }
            .sorted { $0.title.localizedStandardCompare($1.title) == .orderedAscending }
    }

    private var pageTags: [PageTags.Tag] {
        PageTags.counts(in: allNotebooks.flatMap { $0.pages ?? [] })
    }

    private var recentNotebooks: [Notebook] {
        allNotebooks
            .sorted { $0.modifiedAt > $1.modifiedAt }
            .prefix(8)
            .map { $0 }
    }

    /// Search is a global feature: only active at the root of the library, once
    /// the user has typed a non-empty query. Nested folder levels stay as plain
    /// browsing.
    private var isSearching: Bool {
        parentFolder == nil && !searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    var body: some View {
        Group {
            if isSearching {
                SearchResultsView(query: searchText)
                    .navigationTitle("Search")
            } else {
                libraryContent
            }
        }
        .modifier(SearchableModifier(text: $searchText, enabled: parentFolder == nil))
        .sheet(isPresented: $showingSettings) {
            // A stack for Settings' own links (Restore Pages), and a Done
            // for a Mac, where a sheet can't be swiped away.
            NavigationStack {
                SettingsView()
                    .toolbar {
                        ToolbarItem(placement: .confirmationAction) {
                            Button("Done") { showingSettings = false }
                        }
                    }
            }
        }
        .sheet(isPresented: $showingTemplates) {
            NavigationStack {
                PageTemplatesView()
                    .toolbar {
                        ToolbarItem(placement: .confirmationAction) {
                            Button("Done") { showingTemplates = false }
                        }
                    }
            }
        }
        #if targetEnvironment(macCatalyst) || canImport(UIKit)
        .sheet(item: $pdfExportURL) { export in
            ShareSheet(items: [export.url])
        }
        .alert("Export", isPresented: Binding(
            get: { exportMessage != nil },
            set: { if !$0 { exportMessage = nil } }
        )) {
            Button("OK") { exportMessage = nil }
        } message: {
            Text(exportMessage ?? "")
        }
        #endif
        .task(id: parentFolder?.id) {
            MainThreadWatchdog.checkpoint("LibraryView.task")
            seedTutorialNotebookIfNeeded()
        }
    }

    #if targetEnvironment(macCatalyst) || canImport(UIKit)
    /// Flattens every page of a notebook into one PDF and hands it to the
    /// share sheet. Reuses the same renderer the in-notebook export uses, so
    /// both produce identical pages.
    /// The notebook's words - page names, typed text, recognized
    /// handwriting - as Markdown (`LibraryExport.markdown`).
    /// Exports of a locked notebook ask first, like opening it.
    private func whenOpen(_ notebook: Notebook, _ action: @escaping () -> Void) {
        Task { if await NotebookLock.shared.unlock(notebook) { action() } }
    }

    private func exportNotebookAsMarkdown(_ notebook: Notebook) {
        let name = (notebook.title.isEmpty ? "Notebook" : notebook.title)
            .replacingOccurrences(of: "/", with: "-").replacingOccurrences(of: ":", with: "-")
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(name).md")
        Task {
            // Handwriting comes from the OCR cache, which only search fills:
            // read any page it has not seen yet, or its ink is missing.
            await HandwritingRecognizer.indexAllIfNeeded(pages: notebook.pages ?? [], modelContext: modelContext)
            do {
                try Data(LibraryExport.markdown(for: notebook).utf8).write(to: url, options: .atomic)
                pdfExportURL = PDFExport(url: url)
            } catch {
                exportMessage = "Couldn't create the Markdown file: \(error.localizedDescription)"
            }
        }
    }

    private func exportNotebookAsPDF(_ notebook: Notebook) {
        let pages = (notebook.pages ?? []).sorted { $0.index < $1.index }
        guard !pages.isEmpty else {
            exportMessage = "That notebook has no pages to export."
            return
        }
        let stacked = ImportedDocument.stacksByPage(allImportedDocuments)
        let entries = pages.map { page in
            (page: page, artwork: ArtworkLayer.stack(for: page, stacked: stacked))
        }
        let data = PageRenderer.pdfData(for: entries)
        do {
            pdfExportURL = PDFExport(url: try PageRenderer.writeTemporaryPDF(data, named: notebook.title))
        } catch {
            exportMessage = "Couldn't create the PDF: \(error.localizedDescription)"
        }
    }
    #endif

    /// Creates the "Welcome to Linework" notebook once, the first time the
    /// root library is opened with nothing in it yet. Gated on a persistent
    /// flag rather than "is the library empty right now" so deleting that
    /// notebook later doesn't bring it back.
    private func seedTutorialNotebookIfNeeded() {
        guard parentFolder == nil,
              allNotebooks.isEmpty,
              !AppSettings.hasSeededTutorialNotebook else { return }
        AppSettings.hasSeededTutorialNotebook = true
        TutorialNotebookFactory.makeWelcomeNotebook(in: modelContext)
        save()
    }

    private var libraryContent: some View {
        Group {
        if arrangeActive {
            arrangeList
        } else {
        ScrollView {
            VStack(alignment: .leading, spacing: Space.xxl) {
                if parentFolder == nil && !favoriteNotebooks.isEmpty {
                    section("Favorites") { notebookStrip(favoriteNotebooks) }
                }

                if parentFolder == nil && !recentNotebooks.isEmpty {
                    section("Recent") { notebookStrip(recentNotebooks) }
                }

                if parentFolder == nil {
                    let tags = pageTags
                    if !tags.isEmpty {
                        section("Tags") {
                            ScrollView(.horizontal, showsIndicators: false) {
                                HStack(spacing: Space.s) {
                                    ForEach(tags) { tag in
                                        NavigationLink(destination: TagPagesView(tag: tag)) {
                                            Chip(title: "#\(tag.name) · \(tag.pages.count)")
                                                .fixedSize()
                                                .minimumHitTarget()
                                        }
                                        .buttonStyle(LibraryCellButtonStyle())
                                    }
                                }
                            }
                            .scrollClipDisabled()
                        }
                    }
                }

                if !folders.isEmpty {
                    section("Folders") {
                        itemLayout(gridSpacing: Space.l) {
                            ForEach(folders, id: \.id) { folder in
                                folderItem(folder)
                            }
                        }
                    }
                }

                if !notebooks.isEmpty {
                    section("Notebooks") {
                        let previewArtwork = ImportedDocument.stacksByPage(allImportedDocuments)
                        let dueCounts = notebookDueCounts(for: notebooks)
                        let transclusions = previewTransclusions(for: notebooks)
                        itemLayout(gridSpacing: Space.xl) {
                            ForEach(notebooks, id: \.id) { notebook in
                                notebookItem(notebook, previewArtwork: previewArtwork, transclusions: transclusions,
                                             dueCounts: dueCounts)
                            }
                        }
                    }
                }

                if folders.isEmpty && notebooks.isEmpty {
                    emptyState
                }
            }
            .padding(.horizontal, Space.l)
            .padding(.top, Space.s)
            .padding(.bottom, Space.xxl)
        }
        }
        }
        .navigationTitle(isSelecting ? selectionTitle : (parentFolder?.name ?? "My Library"))
        .safeAreaInset(edge: .bottom) {
            if isSelecting { selectionBar }
        }
        .confirmationDialog(LibrarySelection.deleteTitle(count: selection.count),
                            isPresented: $confirmingBulkDelete, titleVisibility: .visible) {
            Button("Delete \(selection.count) \(selection.count == 1 ? "Item" : "Items")", role: .destructive) {
                deleteSelection()
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("\(LibrarySelection.deleteTitle(count: selection.count)) They go to the trash and can be restored for 30 days.")
        }
        .onChange(of: sortKeyRaw) { _, newValue in
            if newValue != LibrarySortKey.custom.rawValue { endArranging() }
        }
        .toolbar {
            if parentFolder == nil {
                ToolbarItem(placement: .automatic) {
                    Button {
                        showingMap = true
                    } label: {
                        Label("Map", systemImage: "point.3.filled.connected.trianglepath.dotted")
                            .labelStyle(.titleAndIcon)
                    }
                    .buttonStyle(.bordered)
                    .accessibilityHint("Shows how your notebooks link to each other")
                }
            }
            ToolbarItem(placement: .automatic) {
                sortMenu
            }
            ToolbarItem(placement: .automatic) {
                Button {
                    viewMode = isList ? "grid" : "list"
                } label: {
                    Image(systemName: isList ? "square.grid.2x2" : "list.bullet")
                }
                .accessibilityLabel(isList ? "Show as Grid" : "Show as List")
            }
            if !isArranging && !(folders.isEmpty && notebooks.isEmpty) {
                ToolbarItem(placement: .automatic) {
                    Button(isSelecting ? "Done" : "Select") {
                        if isSelecting { endSelecting() } else { isSelecting = true }
                    }
                    .fontWeight(isSelecting ? .semibold : .regular)
                    .accessibilityHint(isSelecting ? "Stops selecting" : "Lets you pick several notebooks and folders to move or delete")
                }
            }
            if isCustom && !isSelecting && !(folders.isEmpty && notebooks.isEmpty) {
                ToolbarItem(placement: .automatic) {
                    Button(isArranging ? "Done" : "Arrange") {
                        if isArranging { endArranging() } else { isArranging = true }
                    }
                    .fontWeight(isArranging ? .semibold : .regular)
                    .accessibilityHint(isArranging ? "Stops rearranging" : "Lets you drag notebooks and folders into your own order")
                }
            }
            if parentFolder == nil {
                ToolbarItem(placement: .automatic) {
                    Button {
                        showingSettings = true
                    } label: {
                        Image(systemName: "gearshape")
                    }
                    .accessibilityLabel("Settings")
                }
            }
            // Last, so the primary action sits at the trailing edge.
            ToolbarItem(placement: addPlacement) {
                addMenu
            }
        }
        .alert("New Folder", isPresented: $showingNewFolderAlert) {
            TextField("Folder name", text: $newFolderName)
            Button("Cancel", role: .cancel) {}
            Button("Create") { createFolder() }
        }
        .alert(smartFolderToEdit == nil ? "New Smart Folder" : "Edit Search", isPresented: $showingSmartFolderAlert) {
            if smartFolderToEdit == nil {
                TextField("Folder name", text: $newFolderName)
            }
            TextField("Search for", text: $smartFolderSearch)
            Button("Cancel", role: .cancel) {}
            Button(smartFolderToEdit == nil ? "Create" : "Save") { saveSmartFolder() }
        } message: {
            Text("Shows every page that matches, in every notebook: typed text, handwriting, PDF text and tags.")
        }
        .fileImporter(isPresented: $showingImporter, allowedContentTypes: [.pdf, .image],
                      allowsMultipleSelection: true) { result in
            guard case .success(let urls) = result else { return }
            Task { await importFiles(urls) }
        }
        // A PDF or picture dragged onto the library (Split View, Stage
        // Manager, a Mac) becomes a notebook in this folder.
        .onDrop(of: [.pdf, .image], isTargeted: nil) { providers in
            importDropped(providers)
            return true
        }
        // "Open in Mystnotes" from Files or another app's share sheet.
        // Only the top level handles it, so one file makes one notebook.
        .onOpenURL { url in
            guard parentFolder == nil else { return }
            Task { await importFiles([url]) }
        }
        .sheet(isPresented: $showingNewNotebookSheet, onDismiss: {
            notebookToOpen = createdNotebook
            createdNotebook = nil
        }) {
            NewNotebookSheet(templates: PageTemplates.templates(in: storedNotebooks),
                             artwork: ImportedDocument.stacksByPage(allImportedDocuments)) { title, template, cover, custom in
                createNotebook(title: title, template: template, coverStyle: cover, customTemplate: custom)
            }
        }
        .sheet(isPresented: $showingMap, onDismiss: {
            notebookToOpen = mapPick
            mapPick = nil
        }) {
            LibraryGraphView(notebooks: storedNotebooks,
                             onOpenNotebook: { notebook in
                                 openWithPageMap = false
                                 mapPick = notebook
                                 showingMap = false
                             },
                             onOpenPageMap: { notebook in
                                 openWithPageMap = true
                                 mapPick = notebook
                                 showingMap = false
                             })
            .presentationSizing(.page)
        }
        .navigationDestination(item: $notebookToOpen) { notebook in
            LockedNotebookGate(notebook: notebook) {
                NotebookDetailView(notebook: notebook, initialShowsPageMap: openWithPageMap)
            }
        }
        .onChange(of: notebookToOpen) { _, opened in
            // One-shot: only the open that came from the map's button.
            if opened == nil { openWithPageMap = false }
        }
        .alert("Rename", isPresented: renameAlertBinding) {
            TextField("Name", text: $renameText)
            Button("Cancel", role: .cancel) {}
            Button("Save") { applyRename() }
        }
        .sheet(isPresented: $showingBulkMovePicker) {
            FolderPickerView(excludingFolder: nil) { destination in
                moveSelection(to: destination)
            }
        }
        .sheet(isPresented: $showingMovePicker) {
            FolderPickerView(excludingFolder: excludingFolderForMove) { destination in
                applyMove(to: destination)
            }
        }
    }

    // MARK: Sort menu and item layout

    private func ascendingLabel(descending: Bool) -> String {
        switch sortOrder.key {
        case .title: return descending ? "Z to A" : "A to Z"
        case .created, .modified: return descending ? "Newest First" : "Oldest First"
        case .custom: return ""
        }
    }

    private var sortMenu: some View {
        Menu {
            Picker("Sort By", selection: Binding(get: { sortOrder.key }, set: { selectSortKey($0) })) {
                ForEach(LibrarySortKey.allCases) { key in
                    Label(key.label, systemImage: key.systemImage).tag(key)
                }
            }
            // Custom is always the user's own order: no direction.
            if !isCustom {
                Picker("Order", selection: $sortAscending) {
                    Text(ascendingLabel(descending: false)).tag(true)
                    Text(ascendingLabel(descending: true)).tag(false)
                }
            }
        } label: {
            Image(systemName: "arrow.up.arrow.down")
        }
        .accessibilityLabel("Sort")
        .accessibilityValue(isCustom ? sortOrder.key.label
                            : "\(sortOrder.key.label), \(ascendingLabel(descending: !sortOrder.ascending))")
    }

    /// A grid of covers, or a stack of compact rows.
    @ViewBuilder
    private func itemLayout<Content: View>(gridSpacing: CGFloat, @ViewBuilder content: () -> Content) -> some View {
        if isList {
            LazyVStack(spacing: Space.s) { content() }
        } else {
            LazyVGrid(columns: gridColumns, spacing: gridSpacing) { content() }
        }
    }

    /// One folder. Arranging: no navigation, no context menu, draggable.
    /// Otherwise as always, so a long press keeps meaning "context menu".
    /// (Whether a drag and a context menu can share one long press on the
    /// iPad is not verified, which is why dragging is a mode.)
    @ViewBuilder
    private func folderItem(_ folder: Folder) -> some View {
        if isSelecting {
            Button {
                selection.toggleFolder(folder.id)
            } label: {
                folderCell(folder, showsGrip: false)
                    .selectionMark(selection.containsFolder(folder.id))
            }
            .buttonStyle(LibraryCellButtonStyle())
            .accessibilityAddTraits(selection.containsFolder(folder.id) ? .isSelected : [])
        } else {
            NavigationLink(value: folder) {
                folderCell(folder, showsGrip: false)
            }
            .buttonStyle(LibraryCellButtonStyle())
            .contextMenu { folderMenu(for: folder) }
            .libraryMoveActions(enabled: isCustom, earlier: { moveFolder(folder, by: -1) }, later: { moveFolder(folder, by: 1) })
        }
    }

    @ViewBuilder
    private func folderCell(_ folder: Folder, showsGrip: Bool) -> some View {
        if isList {
            FolderRowView(folder: folder, showsGrip: showsGrip)
        } else {
            FolderCellView(folder: folder, showsGrip: showsGrip)
        }
    }

    @ViewBuilder
    private func notebookItem(_ notebook: Notebook, previewArtwork: [UUID: [ImportedDocument]],
                              transclusions: [UUID: [PageElements.Transclusion]],
                              dueCounts: [UUID: Int]) -> some View {
        if isSelecting {
            Button {
                selection.toggleNotebook(notebook.id)
            } label: {
                notebookCell(notebook, previewArtwork: previewArtwork, transclusions: transclusions,
                             dueCount: dueCounts[notebook.id] ?? 0, showsGrip: false)
                    .selectionMark(selection.containsNotebook(notebook.id))
            }
            .buttonStyle(LibraryCellButtonStyle())
            .accessibilityAddTraits(selection.containsNotebook(notebook.id) ? .isSelected : [])
        } else {
            NavigationLink(value: notebook) {
                notebookCell(notebook, previewArtwork: previewArtwork, transclusions: transclusions, dueCount: dueCounts[notebook.id] ?? 0, showsGrip: false)
            }
            .buttonStyle(LibraryCellButtonStyle())
            .contextMenu {
                notebookMenu(for: notebook)
            } preview: {
                NotebookCoverView(notebook: notebook)
                    .frame(width: 200)
                    .padding(Space.l)
            }
            .libraryMoveActions(enabled: isCustom, earlier: { moveNotebook(notebook, by: -1) }, later: { moveNotebook(notebook, by: 1) })
        }
    }

    @ViewBuilder
    private func notebookCell(_ notebook: Notebook, previewArtwork: [UUID: [ImportedDocument]],
                              transclusions: [UUID: [PageElements.Transclusion]],
                              dueCount: Int, showsGrip: Bool) -> some View {
        if isList {
            NotebookRowView(notebook: notebook, dueCount: dueCount, showsGrip: showsGrip)
        } else {
            NotebookCellView(notebook: notebook, previewArtwork: previewArtwork, previewTransclusions: transclusions,
                             dueCount: dueCount, showsGrip: showsGrip)
        }
    }

    /// Due tapes per notebook id, from the one tape query and a page-to-
    /// notebook map built once per body (not per cell).
    private func notebookDueCounts(for notebooks: [Notebook]) -> [UUID: Int] {
        guard !tapeLinks.isEmpty else { return [:] }
        var notebookByPage: [UUID: UUID] = [:]
        for notebook in notebooks {
            for page in notebook.pages ?? [] { notebookByPage[page.id] = notebook.id }
        }
        return Links.dueCounts(links: tapeLinks, notebookByPage: notebookByPage, now: Date())
    }

    // MARK: Multi-select

    private var selectionTitle: String {
        selection.isEmpty ? "Select Items" : "\(selection.count) Selected"
    }

    private var selectionBar: some View {
        HStack {
            Button(selection.isAll(notebooks: notebooks.map(\.id), folders: folders.map(\.id)) ? "Deselect All" : "Select All") {
                if selection.isAll(notebooks: notebooks.map(\.id), folders: folders.map(\.id)) {
                    selection.clear()
                } else {
                    selection.selectAll(notebooks: notebooks.map(\.id), folders: folders.map(\.id))
                }
            }
            Spacer()
            Button {
                showingBulkMovePicker = true
            } label: {
                Label("Move to Folder\u{2026}", systemImage: "folder")
            }
            .disabled(selection.isEmpty)
            Spacer()
            Button(role: .destructive) {
                confirmingBulkDelete = true
            } label: {
                Label("Delete", systemImage: "trash")
            }
            .disabled(selection.isEmpty)
        }
        .padding(.horizontal, Space.l)
        .padding(.vertical, Space.m)
        .background(.bar)
    }

    private func endSelecting() {
        isSelecting = false
        selection.clear()
    }

    private var folderParents: [UUID: UUID] {
        var map: [UUID: UUID] = [:]
        for folder in allFolders {
            if let parent = folder.parentFolder { map[folder.id] = parent.id }
        }
        return map
    }

    /// Moves every ticked notebook and folder into `destination`. A folder
    /// can't go into itself or one of its own subfolders; those are skipped.
    private func moveSelection(to destination: Folder?) {
        let parents = folderParents
        for folder in allFolders where selection.containsFolder(folder.id) {
            guard selection.canMoveFolder(folder.id, into: destination?.id, parents: parents) else { continue }
            folder.parentFolder = destination
        }
        for notebook in allNotebooks where selection.containsNotebook(notebook.id) {
            notebook.folder = destination
            // Its old Custom position means nothing in the new folder.
            notebook.manualOrder = nil
            notebook.markSettingsModified()
        }
        save()
        SyncEngine.shared.pushOnBackground()
        endSelecting()
    }

    /// Deletes through the single-item paths (links cleaned, files to trash,
    /// tombstones). A notebook inside a ticked folder, and a ticked folder
    /// inside another, are left to the cascade of the outer folder.
    private func deleteSelection() {
        let parents = folderParents
        var notebookFolders: [UUID: UUID] = [:]
        for notebook in allNotebooks {
            if let folder = notebook.folder { notebookFolders[notebook.id] = folder.id }
        }
        let folderIDs = selection.outermostFolderIDs(parents: parents)
        let notebookIDs = selection.notebookIDsOutsideSelectedFolders(notebookFolders: notebookFolders, parents: parents)
        let folderTargets = allFolders.filter { folderIDs.contains($0.id) }
        let notebookTargets = allNotebooks.filter { notebookIDs.contains($0.id) }
        for notebook in notebookTargets { deleteNotebook(notebook) }
        for folder in folderTargets { deleteFolder(folder) }
        endSelecting()
    }

    /// Transclusions to draw on each notebook's cover preview page, resolved
    /// once per body for the preview pages only.
    private func previewTransclusions(for notebooks: [Notebook]) -> [UUID: [PageElements.Transclusion]] {
        guard transclusionLinks.contains(where: { Links.isTransclusion($0) }) else { return [:] }
        let hosts = Set(notebooks.compactMap { NotebookCoverView.previewPage(of: $0)?.id })
        let hosted = transclusionLinks.filter { Links.isTransclusion($0) && hosts.contains($0.sourcePageID) }
        guard !hosted.isEmpty else { return [:] }
        let ownerIDs = Set(hosted.map(\.destinationPageID))
        var owners: [UUID: Page] = [:]
        for notebook in allNotebooks {
            for page in notebook.pages ?? [] where ownerIDs.contains(page.id) { owners[page.id] = page }
        }
        var result: [UUID: [PageElements.Transclusion]] = [:]
        for host in hosts {
            let resolved = PageElements.resolveTransclusions(hostedOn: host, links: transclusionLinks, owners: owners)
            if !resolved.isEmpty { result[host] = resolved }
        }
        return result
    }

    // MARK: Custom order

    /// Arrange mode (Nov 3, 2026): a list with the system's own reorder
    /// handles. It replaced drag-and-drop on the grid, which never lifted a
    /// cell on the iPad.
    private var arrangeList: some View {
        List {
            if !folders.isEmpty {
                Section("Folders") {
                    ForEach(folders, id: \.id) { FolderRowView(folder: $0) }
                        .onMove { moveRows(folders.map(\.id), $0, $1, commit: commitFolderOrder) }
                }
            }
            if !notebooks.isEmpty {
                let dueCounts = notebookDueCounts(for: notebooks)
                Section("Notebooks") {
                    ForEach(notebooks, id: \.id) { NotebookRowView(notebook: $0, dueCount: dueCounts[$0.id] ?? 0) }
                        .onMove { moveRows(notebooks.map(\.id), $0, $1, commit: commitNotebookOrder) }
                }
            }
        }
        #if os(iOS)
        .environment(\.editMode, .constant(.active))
        #endif
    }

    private func moveRows(_ ids: [UUID], _ source: IndexSet, _ destination: Int,
                          commit: ([UUID], UUID) -> Void) {
        guard let from = source.first, ids.indices.contains(from) else { return }
        var order = ids
        order.move(fromOffsets: source, toOffset: destination)
        commit(order, ids[from])
    }

    private func endArranging() {
        isArranging = false
    }

    /// Picks a sort key. The first switch to Custom numbers this level in
    /// the order on screen, so the arrangement starts as the user last saw it.
    private func selectSortKey(_ key: LibrarySortKey) {
        if key == .custom && !isCustom { seedCustomOrder() }
        sortKeyRaw = key.rawValue
    }

    private func seedCustomOrder() {
        let visibleNotebooks = notebooks
        if !visibleNotebooks.isEmpty, visibleNotebooks.allSatisfy({ $0.manualOrder == nil }) {
            applyNotebookOrders(LibrarySort.seed(visibleOrder: visibleNotebooks.map { $0.id }))
        }
        let visibleFolders = folders
        let positions = AppSettings.decodeFolderOrder(folderOrderData)
        if !visibleFolders.isEmpty, visibleFolders.allSatisfy({ positions[$0.id] == nil }) {
            applyFolderOrders(LibrarySort.seed(visibleOrder: visibleFolders.map { $0.id }))
        }
    }

    private func commitNotebookOrder(_ ids: [UUID], moved: UUID) {
        var orders: [UUID: Double] = [:]
        for notebook in levelNotebooks {
            if let value = notebook.manualOrder { orders[notebook.id] = value }
        }
        applyNotebookOrders(LibrarySort.assignments(finalOrder: ids, moved: moved, orders: orders))
    }

    private func commitFolderOrder(_ ids: [UUID], moved: UUID) {
        let positions = AppSettings.decodeFolderOrder(folderOrderData)
        applyFolderOrders(LibrarySort.assignments(finalOrder: ids, moved: moved, orders: positions))
    }

    /// A position is a notebook setting: on the settings clock, but not an
    /// edit, so `modifiedAt` (Recent, "Edited ...") stays where it was.
    private func applyNotebookOrders(_ assigned: [UUID: Double]) {
        guard !assigned.isEmpty else { return }
        let now = Date()
        for notebook in levelNotebooks {
            guard let value = assigned[notebook.id] else { continue }
            notebook.manualOrder = value
            notebook.markSettingsModified(at: now, liftModifiedAt: false)
        }
        save()
    }

    private func applyFolderOrders(_ assigned: [UUID: Double]) {
        guard !assigned.isEmpty else { return }
        var positions = AppSettings.decodeFolderOrder(folderOrderData)
        for (id, value) in assigned { positions[id] = value }
        // Forget folders that no longer exist.
        let existing = Set(allFolders.map { $0.id })
        positions = positions.filter { existing.contains($0.key) }
        folderOrderData = AppSettings.encodeFolderOrder(positions)
    }

    /// VoiceOver's Move Earlier / Move Later.
    private func moveNotebook(_ notebook: Notebook, by delta: Int) {
        guard let ids = LibrarySort.shifted(notebooks.map { $0.id }, moving: notebook.id, by: delta) else { return }
        commitNotebookOrder(ids, moved: notebook.id)
    }

    private func moveFolder(_ folder: Folder, by delta: Int) {
        guard let ids = LibrarySort.shifted(folders.map { $0.id }, moving: folder.id, by: delta) else { return }
        commitFolderOrder(ids, moved: folder.id)
    }

    private var renameAlertBinding: Binding<Bool> {
        Binding(get: { itemToRename != nil }, set: { if !$0 { itemToRename = nil } })
    }

    private var excludingFolderForMove: Folder? {
        if case .folder(let f) = itemToMove { return f }
        return nil
    }

    private var addPlacement: ToolbarItemPlacement {
#if targetEnvironment(macCatalyst) || canImport(UIKit)
        .navigationBarTrailing
#else
        .automatic
#endif
    }

    /// The one "+" menu, prominent: semibold glyph in the accent colour.
    private var addMenu: some View {
        Menu {
            Button {
                newFolderName = ""
                showingNewFolderAlert = true
            } label: {
                Label("New Folder", systemImage: "folder.badge.plus")
            }
            Button {
                showingNewNotebookSheet = true
            } label: {
                Label("New Notebook", systemImage: "book.badge.plus")
            }
            Button {
                smartFolderToEdit = nil
                newFolderName = ""
                smartFolderSearch = ""
                showingSmartFolderAlert = true
            } label: {
                Label("New Smart Folder", systemImage: "folder.badge.gearshape")
            }
            Button {
                showingImporter = true
            } label: {
                Label("Import PDF or Image", systemImage: "square.and.arrow.down")
            }
            Button {
                showingTemplates = true
            } label: {
                Label("Page Templates…", systemImage: "doc.on.doc")
            }
        } label: {
            Image(systemName: "plus")
                .fontWeight(.semibold)
        }
    }

    /// A titled block: a large-title-style header, then its content.
    private func section<Content: View>(_ title: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: Space.m) {
            Text(title)
                .font(Typography.title)
                .foregroundStyle(.primary)
                .accessibilityAddTraits(.isHeader)
            content()
        }
    }

    /// Nothing in this folder: the brand mark, a plain line, two actions.
    private var emptyState: some View {
        VStack(spacing: Space.xl) {
            BrandMarkShape()
                .frame(width: 72, height: 72)
                .padding(Space.xl)
                .background(
                    RoundedRectangle(cornerRadius: Radius.xl, style: .continuous)
                        .fill(LinearGradient(colors: [Palette.ink.opacity(0.85), Palette.ink],
                                             startPoint: .topLeading, endPoint: .bottomTrailing))
                )
                .shadow(color: Palette.ink.opacity(0.25), radius: 16, y: 8)
            VStack(spacing: Space.s) {
                Text("Nothing here yet")
                    .font(Typography.title)
                Text("Start a notebook, or bring in a PDF or a picture. You can also drop files here.")
                    .font(Typography.body)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: 360)
            }
            VStack(spacing: Space.m) {
                Button("New Notebook") { showingNewNotebookSheet = true }
                    .buttonStyle(.borderedProminent)
                Button("Import PDF or Image") { showingImporter = true }
                    .buttonStyle(.bordered)
            }
            .controlSize(.large)
        }
        .frame(maxWidth: .infinity)
        .padding(.top, Space.xxl * 2)
    }

    @ViewBuilder
    private func folderMenu(for folder: Folder) -> some View {
        Button {
            itemToRename = .folder(folder)
            renameText = folder.name
        } label: {
            Label("Rename", systemImage: "pencil")
        }
        if folder.smartQuery != nil {
            Button {
                smartFolderToEdit = folder
                smartFolderSearch = folder.smartQuery ?? ""
                showingSmartFolderAlert = true
            } label: {
                Label("Edit Search", systemImage: "magnifyingglass")
            }
        }
        Button {
            itemToMove = .folder(folder)
            showingMovePicker = true
        } label: {
            Label("Move", systemImage: "folder")
        }
        Button(role: .destructive) {
            deleteFolder(folder)
        } label: {
            Label("Delete", systemImage: "trash")
        }
    }

    fileprivate static let coverStyleOptions: [(name: String, label: String)] = [
        ("default", "Indigo"),
        ("sunset", "Sunset"),
        ("ocean", "Ocean"),
        ("forest", "Forest"),
        ("mono", "Mono"),
        ("berry", "Berry")
    ]

    /// A horizontal strip of small covers, as Recent shows them.
    private func notebookStrip(_ notebooks: [Notebook]) -> some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(alignment: .top, spacing: Space.l) {
                ForEach(notebooks, id: \.id) { notebook in
                    NavigationLink(value: notebook) {
                        RecentNotebookCellView(notebook: notebook)
                    }
                    .buttonStyle(LibraryCellButtonStyle())
                    .contextMenu {
                        notebookMenu(for: notebook)
                    } preview: {
                        NotebookCoverView(notebook: notebook)
                            .frame(width: 200)
                            .padding(Space.l)
                    }
                }
            }
            .padding(.vertical, Space.s)
        }
        .scrollClipDisabled()
    }

    /// A star is a setting, so it syncs on the settings clock - set
    /// directly, not through `markSettingsModified`, which would also lift
    /// `modifiedAt` and move the notebook to the front of Recent.
    private func toggleFavorite(_ notebook: Notebook) {
        notebook.isFavorite = !(notebook.isFavorite ?? false)
        notebook.settingsModifiedAt = Date()
        save()
    }

    @ViewBuilder
    private func notebookMenu(for notebook: Notebook) -> some View {
        Button {
            Task {
                let locking = notebook.isLocked != true
                if await NotebookLock.shared.setLocked(locking, for: notebook) {
                    save()
                } else if locking {
                    exportMessage = "Set a passcode on this device to lock notebooks."
                }
            }
        } label: {
            if notebook.isLocked == true {
                Label("Remove Lock", systemImage: "lock.open")
            } else {
                Label("Lock", systemImage: "lock")
            }
        }
        Button {
            toggleFavorite(notebook)
        } label: {
            if notebook.isFavorite == true {
                Label("Remove from Favorites", systemImage: "star.slash")
            } else {
                Label("Add to Favorites", systemImage: "star")
            }
        }
        Button {
            openWindow(id: "notebook", value: notebook.persistentModelID)
        } label: {
            Label("Open in New Window", systemImage: "rectangle.badge.plus")
        }
        Button {
            itemToRename = .notebook(notebook)
            renameText = notebook.title
        } label: {
            Label("Rename", systemImage: "pencil")
        }
        #if targetEnvironment(macCatalyst) || canImport(UIKit)
        Button {
            whenOpen(notebook) { exportNotebookAsPDF(notebook) }
        } label: {
            Label("Export as PDF", systemImage: "arrow.up.doc")
        }
        Button {
            whenOpen(notebook) { exportNotebookAsMarkdown(notebook) }
        } label: {
            Label("Export as Markdown", systemImage: "doc.plaintext")
        }
        #endif
        Menu {
            ForEach(Self.coverStyleOptions, id: \.name) { option in
                Button(option.label) {
                    notebook.coverStyle = option.name
                    notebook.markSettingsModified()
                    save()
                }
            }
        } label: {
            Label("Change Cover", systemImage: "paintpalette")
        }
        Button {
            itemToMove = .notebook(notebook)
            showingMovePicker = true
        } label: {
            Label("Move", systemImage: "folder")
        }
        Button(role: .destructive) {
            deleteNotebook(notebook)
        } label: {
            Label("Delete", systemImage: "trash")
        }
    }

    // MARK: - Actions

    private func saveSmartFolder() {
        let search = smartFolderSearch.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !search.isEmpty else { return }
        if let folder = smartFolderToEdit {
            folder.smartQuery = search
        } else {
            let name = newFolderName.trimmingCharacters(in: .whitespacesAndNewlines)
            let folder = Folder(name: name.isEmpty ? search : name, parentFolder: parentFolder)
            folder.smartQuery = search
            modelContext.insert(folder)
        }
        save()
    }

    private func createFolder() {
        let trimmed = newFolderName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        let folder = Folder(name: trimmed, parentFolder: parentFolder)
        modelContext.insert(folder)
        save()
    }

    /// Each file becomes its own notebook in this folder. A single file
    /// opens straight away, like a new notebook does.
    private func importFiles(_ urls: [URL]) async {
        var made: [Notebook] = []
        for url in urls {
            guard let data = await NotebookImport.readFile(at: url),
                  let notebook = await importData(data, fileName: url.lastPathComponent) else { continue }
            made.append(notebook)
        }
        if made.count == 1 { notebookToOpen = made[0] }
    }

    private func importDropped(_ providers: [NSItemProvider]) {
        for provider in providers {
            guard let type = provider.registeredTypeIdentifiers.first(where: {
                guard let type = UTType($0) else { return false }
                return type.conforms(to: .pdf) || type.conforms(to: .image)
            }) else { continue }
            let name = provider.suggestedName ?? "Imported"
            _ = provider.loadDataRepresentation(forTypeIdentifier: type) { data, _ in
                guard let data else { return }
                Task { @MainActor in _ = await importData(data, fileName: name) }
            }
        }
    }

    private func importData(_ data: Data, fileName: String) async -> Notebook? {
        guard let notebook = await NotebookImport.makeNotebook(from: data, fileName: fileName,
                                                                in: parentFolder, context: modelContext) else {
            exportMessage = "Couldn't import \(fileName). Linework imports PDFs and images."
            return nil
        }
        return notebook
    }

    private func createNotebook(title: String, template: String, coverStyle: String, customTemplate: Page?) {
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        let title = trimmed.isEmpty ? "Untitled Notebook" : trimmed
        let notebook = Notebook(title: title, coverStyle: coverStyle, folder: parentFolder)
        modelContext.insert(notebook)
        if let customTemplate {
            // The same copy the page strip's template menu makes.
            PageTemplates.insertPage(copyingPaperOf: customTemplate, into: notebook, at: 0,
                                     paperOnly: false, in: modelContext)
        } else {
            let firstPage = Page(index: 0, type: "paged", template: template, notebook: notebook)
            notebook.pages = [firstPage]
            modelContext.insert(firstPage)
        }
        save()
        createdNotebook = notebook
    }

    private func applyRename() {
        guard let item = itemToRename else { return }
        let trimmed = renameText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        switch item {
        case .folder(let folder):
            folder.name = trimmed
        case .notebook(let notebook):
            notebook.title = trimmed
            notebook.markSettingsModified()
        }
        save()
        itemToRename = nil
    }

    private func applyMove(to destination: Folder?) {
        guard let item = itemToMove else { return }
        switch item {
        case .folder(let folder):
            folder.parentFolder = destination
        case .notebook(let notebook):
            notebook.folder = destination
            // Its old Custom position means nothing in the new folder: it
            // sorts after the ordered notebooks there until moved.
            notebook.manualOrder = nil
            notebook.markSettingsModified()
        }
        save()
        itemToMove = nil
    }

    private func deleteFolder(_ folder: Folder) {
        let pageIDs = allPageIDs(in: folder)
        cleanUpLinks(forPageIDs: pageIDs)
        deleteStoredFiles(forPageIDs: pageIDs)
        // Record the deletion so folder sync propagates it instead of the
        // items coming back from another device's older snapshot.
        SyncTombstones.merge(tombstones(for: folder))
        modelContext.delete(folder) // cascade delete rule removes subfolders/notebooks too
        save()
        SyncEngine.shared.pushOnBackground()
    }

    private func deleteNotebook(_ notebook: Notebook) {
        let pageIDs = Set((notebook.pages ?? []).map { $0.id })
        cleanUpLinks(forPageIDs: pageIDs)
        deleteStoredFiles(forPageIDs: pageIDs)
        SyncTombstones.merge([Tombstone(kind: .notebook, id: notebook.id, deletedAt: Date())])
        modelContext.delete(notebook) // cascade delete rule removes pages too
        save()
        SyncEngine.shared.pushOnBackground()
    }

    /// A tombstone for `folder` and everything the cascade delete will take
    /// with it (its notebooks and, recursively, its subfolders).
    private func tombstones(for folder: Folder) -> [Tombstone] {
        var stones = [Tombstone(kind: .folder, id: folder.id, deletedAt: Date())]
        for notebook in folder.notebooks ?? [] {
            stones.append(Tombstone(kind: .notebook, id: notebook.id, deletedAt: Date()))
        }
        for subfolder in folder.subfolders ?? [] {
            stones.append(contentsOf: tombstones(for: subfolder))
        }
        return stones
    }

    /// Removes the on-disk payloads for pages that are about to be deleted.
    /// The SwiftData cascade only takes the records; the drawing files and
    /// imported photos/PDFs live outside the database and would otherwise
    /// stay on disk (and in iCloud) forever - a whole notebook's worth at a
    /// time.
    private func deleteStoredFiles(forPageIDs pageIDs: Set<UUID>) {
        guard !pageIDs.isEmpty else { return }

        // Never removeItem on ink: it goes to trash/ (invariant 3).
        let store = DrawingStore.live
        for id in pageIDs {
            store.trashDrawing(forPageID: id)
        }

        // A multi-page PDF import shares one file across its pages, so only
        // drop imported files that nothing outside this deletion still uses.
        func belongsToDeletedPage(_ doc: ImportedDocument) -> Bool {
            doc.page.map { pageIDs.contains($0.id) } ?? false
        }
        let refsInside = Set(allImportedDocuments.filter(belongsToDeletedPage).map(\.fileRef))
        let refsOutside = Set(allImportedDocuments.filter { !belongsToDeletedPage($0) }.map(\.fileRef))
        for ref in refsInside.subtracting(refsOutside) where !ref.isEmpty {
            store.trashPayload(named: ref)
        }

        // Recorded audio goes the same way.
        func recordingBelongsToDeletedPage(_ recording: Recording) -> Bool {
            recording.page.map { pageIDs.contains($0.id) } ?? false
        }
        let audioInside = Set(allRecordings.filter(recordingBelongsToDeletedPage).map(\.fileRef))
        let audioOutside = Set(allRecordings.filter { !recordingBelongsToDeletedPage($0) }.map(\.fileRef))
        for ref in audioInside.subtracting(audioOutside) where !ref.isEmpty {
            store.trashPayload(named: ref)
        }
    }

    /// Link stores its source/destination as raw UUIDs rather than a real
    /// SwiftData relationship, so deleting a page's owning notebook (or a
    /// folder full of notebooks) doesn't cascade-delete related Links
    /// automatically — we clean them up manually here to avoid leaving
    /// dangling references behind.
    private func cleanUpLinks(forPageIDs pageIDs: Set<UUID>) {
        Links.removeAll(touching: pageIDs, in: modelContext)
    }

    private func allPageIDs(in folder: Folder) -> Set<UUID> {
        var ids = Set((folder.notebooks ?? []).flatMap { ($0.pages ?? []).map { $0.id } })
        for sub in folder.subfolders ?? [] {
            ids.formUnion(allPageIDs(in: sub))
        }
        return ids
    }

    private func save() {
        do {
            try modelContext.save()
        } catch {
            print("Failed to save library change: \(error)")
        }
    }
}

/// Which notebooks and folders are ticked in the library. A plain value so
/// the rules (toggle, select all, no folder into itself) are testable.
nonisolated struct LibrarySelection: Equatable {
    private(set) var notebookIDs: Set<UUID> = []
    private(set) var folderIDs: Set<UUID> = []

    var count: Int { notebookIDs.count + folderIDs.count }
    var isEmpty: Bool { count == 0 }

    func containsNotebook(_ id: UUID) -> Bool { notebookIDs.contains(id) }
    func containsFolder(_ id: UUID) -> Bool { folderIDs.contains(id) }

    mutating func toggleNotebook(_ id: UUID) {
        if notebookIDs.contains(id) { notebookIDs.remove(id) } else { notebookIDs.insert(id) }
    }

    mutating func toggleFolder(_ id: UUID) {
        if folderIDs.contains(id) { folderIDs.remove(id) } else { folderIDs.insert(id) }
    }

    mutating func selectAll(notebooks: [UUID], folders: [UUID]) {
        notebookIDs = Set(notebooks)
        folderIDs = Set(folders)
    }

    mutating func clear() {
        notebookIDs = []
        folderIDs = []
    }

    func isAll(notebooks: [UUID], folders: [UUID]) -> Bool {
        let total = notebooks.count + folders.count
        return total > 0 && notebooks.allSatisfy(notebookIDs.contains) && folders.allSatisfy(folderIDs.contains)
    }

    /// True when `id` is `ancestor` or sits anywhere below it.
    /// `parents` maps a folder id to its parent's id (absent = top level).
    static func isSelfOrDescendant(_ id: UUID, of ancestor: UUID, parents: [UUID: UUID]) -> Bool {
        var current: UUID? = id
        var steps = 0
        while let node = current, steps <= parents.count + 1 {
            if node == ancestor { return true }
            current = parents[node]
            steps += 1
        }
        return false
    }

    /// A folder may move to the top level (nil) or anywhere that is not
    /// itself or inside itself.
    func canMoveFolder(_ id: UUID, into destination: UUID?, parents: [UUID: UUID]) -> Bool {
        guard let destination else { return true }
        return !Self.isSelfOrDescendant(destination, of: id, parents: parents)
    }

    private func hasSelectedAncestor(_ folder: UUID, parents: [UUID: UUID]) -> Bool {
        var current = parents[folder]
        var steps = 0
        while let node = current, steps <= parents.count {
            if folderIDs.contains(node) { return true }
            current = parents[node]
            steps += 1
        }
        return false
    }

    /// Ticked folders with no ticked folder above them: deleting these (the
    /// cascade takes the rest) never touches an already-deleted object.
    func outermostFolderIDs(parents: [UUID: UUID]) -> Set<UUID> {
        folderIDs.filter { !hasSelectedAncestor($0, parents: parents) }
    }

    /// Ticked notebooks not inside any ticked folder.
    func notebookIDsOutsideSelectedFolders(notebookFolders: [UUID: UUID], parents: [UUID: UUID]) -> Set<UUID> {
        notebookIDs.filter { id in
            guard let folder = notebookFolders[id] else { return true }
            return !(folderIDs.contains(folder) || hasSelectedAncestor(folder, parents: parents))
        }
    }

    /// "Delete 3 items?" copy for the confirmation dialog.
    static func deleteTitle(count: Int) -> String {
        "Delete \(count) \(count == 1 ? "item" : "items")?"
    }
}

private extension View {
    /// A tick in the corner of a cell in selection mode.
    func selectionMark(_ isPicked: Bool) -> some View {
        overlay(alignment: .topTrailing) {
            Image(systemName: isPicked ? "checkmark.circle.fill" : "circle")
                .font(.title2)
                .symbolRenderingMode(.palette)
                .foregroundStyle(isPicked ? Color.white : Color.secondary,
                                 isPicked ? Palette.selectionRing : Color.clear)
                .background(Circle().fill(.thinMaterial))
                .padding(Space.xs)
                .accessibilityHidden(true)
        }
    }
}

enum LibraryItem: Hashable {
    case folder(Folder)
    case notebook(Notebook)
}

/// Applies `.searchable` only when `enabled`. The library recurses (each folder
/// pushes another LibraryView), but the global search field belongs at the root
/// level only — a modifier can't be attached conditionally, so this wrapper
/// carries the gate.
private struct SearchableModifier: ViewModifier {
    @Binding var text: String
    let enabled: Bool

    func body(content: Content) -> some View {
        if enabled {
            content.searchable(
                text: $text,
                placement: .automatic,   // valid on iOS/Catalyst and native macOS
                prompt: "Search notes"
            )
        } else {
            content
        }
    }
}

/// Title and first-page paper for a new notebook. A sheet rather than an
/// alert because an alert can hold text fields and buttons only, and the
/// paper used to be whatever Settings said with no say at creation.
private struct NewNotebookSheet: View {
    var templates: [Page]
    var artwork: [UUID: [ImportedDocument]]
    var onCreate: (_ title: String, _ template: String, _ coverStyle: String, _ customTemplate: Page?) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var title = ""
    @State private var template = AppSettings.defaultTemplate
    @State private var customTemplate: Page?
    @State private var coverStyle = "default"
    @State private var managingTemplates = false

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: Space.l) {
                    cover.frame(maxWidth: .infinity)
                    TextField("Notebook title", text: $title)
                        .textFieldStyle(.roundedBorder)
                    Text("Paper").font(.headline)
                    paperRow
                    Text("Cover").font(.headline)
                    HStack(spacing: Space.m) {
                        ForEach(LibraryView.coverStyleOptions, id: \.name) { option in
                            Button {
                                coverStyle = option.name
                            } label: {
                                Circle()
                                    .fill(NotebookCoverView.color(for: option.name))
                                    .frame(width: 32, height: 32)
                                    .overlay {
                                        if coverStyle == option.name {
                                            Image(systemName: "checkmark")
                                                .font(.caption.weight(.bold))
                                                .foregroundStyle(.white)
                                        }
                                    }
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel(option.label)
                            .accessibilityAddTraits(coverStyle == option.name ? .isSelected : [])
                        }
                    }
                }
                .padding(Space.l)
            }
            .navigationTitle("New Notebook")
            .navigationBarTitleDisplayMode(.inline)
            // A template deleted in Manage Templates must not stay picked:
            // Create would copy a deleted model.
            .onChange(of: templates.map(\.id)) { _, ids in
                if let picked = customTemplate?.id, !ids.contains(picked) { customTemplate = nil }
            }
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Create") {
                        onCreate(title, template, coverStyle, customTemplate)
                        dismiss()
                    }
                }
            }
            // Import PDF as Template is PageTemplatesView's own flow, in its
            // own sheet, so it keeps the one `.fileImporter` it has.
            .sheet(isPresented: $managingTemplates) {
                NavigationStack {
                    PageTemplatesView()
                        .toolbar {
                            ToolbarItem(placement: .confirmationAction) {
                                Button("Done") { managingTemplates = false }
                            }
                        }
                }
            }
        }
        .presentationDetents([.medium, .large])
    }

    private var cover: some View {
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        return RoundedRectangle(cornerRadius: Radius.m, style: .continuous)
            .fill(NotebookCoverView.color(for: coverStyle))
            .frame(width: 120, height: 160)
            .overlay {
                Text(trimmed.isEmpty ? "Untitled Notebook" : trimmed)
                    .font(.headline)
                    .foregroundStyle(.white)
                    .multilineTextAlignment(.center)
                    .padding(Space.s)
            }
            .accessibilityHidden(true)
    }

    private var paperRow: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            LazyHStack(alignment: .top, spacing: Space.m) {
                ForEach(PageTemplate.options, id: \.id) { option in
                    tile(label: option.label, selected: customTemplate == nil && template == option.id) {
                        PageBackgroundView(template: option.id)
                            .frame(width: 72, height: 96)
                    } action: {
                        template = option.id
                        customTemplate = nil
                    }
                }
                ForEach(templates, id: \.id) { page in
                    tile(label: PageTemplates.displayName(page), selected: customTemplate?.id == page.id) {
                        PageThumbnailView(page: page, importedDocuments: artwork[page.id] ?? [], height: 96)
                    } action: {
                        customTemplate = page
                    }
                }
                tile(label: "Import PDF as Template", selected: false) {
                    Image(systemName: "square.and.arrow.down")
                        .font(.title2)
                        .frame(width: 72, height: 96)
                        .background(Color.primary.opacity(0.05))
                } action: {
                    managingTemplates = true
                }
            }
            .padding(2)
        }
    }

    private func tile<Content: View>(label: String, selected: Bool,
                                     @ViewBuilder content: () -> Content,
                                     action: @escaping () -> Void) -> some View {
        Button(action: action) {
            VStack(spacing: Space.xs) {
                content()
                    .clipShape(RoundedRectangle(cornerRadius: Radius.s, style: .continuous))
                    .overlay(RoundedRectangle(cornerRadius: Radius.s, style: .continuous)
                        .strokeBorder(selected ? Palette.selectionRing : Color.gray.opacity(0.3),
                                      lineWidth: selected ? 3 : 1))
                Text(label)
                    .font(.caption2)
                    .lineLimit(2)
                    .multilineTextAlignment(.center)
                    .frame(width: 72)
            }
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}
