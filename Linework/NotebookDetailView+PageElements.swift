import SwiftUI
import SwiftData
#if targetEnvironment(macCatalyst) || canImport(UIKit)
import PencilKit
import UIKit
#elseif canImport(AppKit)
import AppKit
#endif
import PDFKit
import PhotosUI

extension NotebookDetailView {
    // MARK: - Page elements

    /// `[[page]]` in a text box: an anchorless "mention" edge, tied to its box.
    /// `label` is the text inserted between the brackets; it is kept in
    /// `Link.title` so editing the text can tell which links still have a
    /// token. nil (a restored legacy box) stays nil.
    func addMention(from page: Page, to destinationID: UUID, blockID: UUID, label: String?) {
        let key = blockID.uuidString
        let existing = (try? modelContext.fetch(FetchDescriptor<Link>())) ?? []
        guard !existing.contains(where: {
            $0.kind == "mention" && $0.sourcePageID == page.id && $0.destinationPageID == destinationID && $0.destinationID == key
        }) else { return }
        let link = Link(sourcePageID: page.id, destinationPageID: destinationID)
        link.kind = "mention"
        link.destinationID = key
        link.title = label
        link.anchorWidth = 0
        link.anchorHeight = 0
        modelContext.insert(link)
        page.markModified()
        saveMetadata("Couldn't save mention")
    }

    /// Lasso → Convert to Text: the selection's handwriting, read by the
    /// same Vision pipeline search uses, becomes a text box where the ink
    /// was, and the ink goes - one undo step that brings the ink back and
    /// takes the box away.
    func convertSelectionToText(on page: Page) {
        guard let selection = inkSelection.selectedStrokes else { return }
        let canvas = canvasView
        Task {
            let recognized = await HandwritingRecognizer.text(in: PKDrawing(strokes: selection.strokes), separator: "\n")
            guard canvasView === canvas else { return }
            guard let text = recognized?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty else {
                exportMessage = "Couldn't read any handwriting in the selection."
                return
            }
            canvas.undoManager?.beginUndoGrouping()
            defer {
                canvas.undoManager?.endUndoGrouping()
                refreshUndoRedoState()
            }
            // Where the ink is now: the selection may have moved while it was read.
            guard let bounds = inkSelection.delete(exactly: selection.strokes) else { return }
            let lines = max(text.split(separator: "\n").count, 1)
            var block = TextBlockSnapshot(id: UUID(), content: text)
            block.frame = CGRect(x: bounds.minX - 6, y: bounds.minY - 6,
                                 width: max(bounds.width + 12, 120), height: bounds.height + 12)
            block.fontSize = min(max(Double(bounds.height) / Double(lines) * 0.6, 12), 48)
            setTextBlock(block, present: true, on: page)
        }
    }

    /// Adds or removes one text box and registers the opposite on the
    /// page's undo stack (so undo registers redo).
    func setTextBlock(_ snapshot: TextBlockSnapshot, present: Bool, on page: Page) {
        if present {
            let block = TypedTextBlock(content: snapshot.content, page: page)
            block.id = snapshot.id
            (block.frameX, block.frameY) = (snapshot.frame.minX, snapshot.frame.minY)
            (block.frameWidth, block.frameHeight) = (snapshot.frame.width, snapshot.frame.height)
            block.fontSize = snapshot.fontSize
            block.textColorHex = snapshot.textColorHex
            block.fontDesign = snapshot.fontDesign
            (block.isBold, block.isItalic) = (snapshot.isBold, snapshot.isItalic)
            modelContext.insert(block)
            page.textBlocks = (page.textBlocks ?? []) + [block]
            for destination in snapshot.mentions { addMention(from: page, to: destination, blockID: snapshot.id, label: nil) }
        } else if let block = page.textBlocks?.first(where: { $0.id == snapshot.id }) {
            page.textBlocks?.removeAll { $0.id == snapshot.id }
            modelContext.delete(block)
            // Its mentions go with it; "Linked from" and the Page Map kept
            // showing them after the text was gone.
            mentionLinks(of: snapshot.id, on: page).forEach(modelContext.delete)
        }
        page.markModified()
        saveMetadata("Failed to save text block")
        let canvas = canvasView
        canvas.undoManager?.registerUndo(withTarget: canvas) { _ in
            setTextBlock(snapshot, present: !present, on: page)
        }
    }

    /// The text box's own delete button. Undoable, like every other edit:
    /// before, a deleted box and its typing were gone for good.
    func deleteTextBlock(_ block: TypedTextBlock, on page: Page) {
        let mentions = mentionLinks(of: block.id, on: page).map(\.destinationPageID)
        setTextBlock(TextBlockSnapshot(of: block, mentions: mentions), present: false, on: page)
    }

    /// A text box's text is settled: mention links whose `[[ ]]` token is
    /// gone go too (they kept showing in "Linked from" and the Page Map).
    func pruneMentions(of block: TypedTextBlock, on page: Page) {
        let removed = Links.pruneMentions(forBlock: block.id, text: block.content, on: page, in: modelContext)
        if removed > 0 { scheduleAutosave() }
    }

    func mentionLinks(of blockID: UUID, on page: Page) -> [Link] {
        let key = blockID.uuidString
        return ((try? modelContext.fetch(FetchDescriptor<Link>())) ?? []).filter {
            $0.kind == "mention" && $0.sourcePageID == page.id && $0.destinationID == key
        }
    }

    /// Where a new text box or sticker goes: the middle of what is on
    /// screen, kept on the page, and stepped down past any element already
    /// there. A fixed corner put it off screen when zoomed in, and a second
    /// one exactly on top of the first.
    func newElementOrigin(size: CGSize, on page: Page) -> CGPoint {
        let center = viewport.pagePoint(from: CGPoint(x: canvasView.bounds.midX, y: canvasView.bounds.midY))
        let taken = (page.textBlocks ?? []).map { CGPoint(x: $0.frameX, y: $0.frameY) }
            + (page.stickers ?? []).map { CGPoint(x: $0.frameX, y: $0.frameY) }
        return Self.elementOrigin(centeredOn: center, size: size, pageSize: PageGeometry.contentSize(for: page), taken: taken)
    }

    static func elementOrigin(centeredOn center: CGPoint, size: CGSize, pageSize: CGSize, taken: [CGPoint]) -> CGPoint {
        var origin = CGPoint(x: min(max(center.x - size.width / 2, 0), max(pageSize.width - size.width, 0)),
                             y: min(max(center.y - size.height / 2, 0), max(pageSize.height - size.height, 0)))
        // Bounded: on a page full of elements it stops rather than walking
        // off the page.
        for _ in 0..<20 where taken.contains(where: { abs($0.x - origin.x) < 4 && abs($0.y - origin.y) < 4 }) {
            origin.x += 24
            origin.y += 24
        }
        return origin
    }

    func addTextBlock() {
        guard let page = currentPage else { return }
        let block = TypedTextBlock(content: "", page: page)
        let origin = newElementOrigin(size: CGSize(width: block.frameWidth, height: block.frameHeight), on: page)
        block.frameX = origin.x
        block.frameY = origin.y
        modelContext.insert(block)
        if page.textBlocks == nil {
            page.textBlocks = [block]
        } else {
            page.textBlocks?.append(block)
        }
        page.markModified()
        saveMetadata("Failed to save text block")
    }

    func addSticker(_ symbolName: String) {
        guard let page = currentPage else { return }
        let sticker = Sticker(assetRef: symbolName, page: page)
        let origin = newElementOrigin(size: CGSize(width: sticker.frameWidth, height: sticker.frameHeight), on: page)
        sticker.frameX = origin.x
        sticker.frameY = origin.y
        modelContext.insert(sticker)
        if page.stickers == nil {
            page.stickers = [sticker]
        } else {
            page.stickers?.append(sticker)
        }
        page.markModified()
        saveMetadata("Failed to save sticker")
    }

    /// Lasso → "Link This To…": a link whose tap area is the selection's
    /// box, then the same destination picker as a plain link. The link also
    /// records the selection's stroke ids (invariant 6), so its anchor can
    /// follow the ink; if they can't be read yet it is still made, without.
    func linkSelection() {
        guard let page = currentPage,
              let anchor = Self.linkAnchor(around: inkSelection.display.corners ?? []) else { return }
        let strokes = inkSelection.selectedStrokes?.strokes ?? []
        let canvas = canvasView
        inkSelection.clear()
        Task {
            let ids = strokes.isEmpty ? nil : await flushInkAndReadIDs(strokes, on: page)
            // A page turn in the meantime installed another canvas.
            guard canvasView === canvas else { return }
            addLink(anchoredTo: anchor, strokeIDs: ids)
        }
    }

    /// Writes the canvas if it has unsaved ink, then returns the stable ids
    /// of `strokes` - or nil if any has none yet. A stroke only has an id
    /// once a record holding it has been written, so a node made seconds
    /// after drawing must save first. A clean canvas is never saved: it may
    /// be blank only because its ink hasn't arrived.
    func flushInkAndReadIDs(_ strokes: [PKStroke], on page: Page) async -> [String]? {
        if canvasIsDirty && canvasPageID == page.id {
            canvasIsDirty = false
            autosaveTask?.cancel()
            let drawing = canvasView.drawing
            let before = page.modifiedAt
            await save(drawing, to: page)
            // A successful save stamps the page; an unchanged date means the
            // write failed. `save` re-marks the canvas dirty when it is still
            // this page's, but that leaves nothing scheduled - re-arm the
            // autosave. If the canvas has moved on, the ink exists only in
            // `drawing`: one more try, so it isn't stranded.
            if page.modifiedAt == before {
                if canvasPageID == page.id {
                    canvasIsDirty = true
                    scheduleAutosave()
                } else {
                    await save(drawing, to: page)
                }
            }
        }
        let map = StrokeIDCache.shared.map(for: page.id)
        var ids: [String] = []
        for stroke in strokes {
            guard let id = map.existingID(for: stroke) else { return nil }
            ids.append(id.uuidString)
        }
        return ids.isEmpty ? nil : ids
    }

    /// The cache's input: changes when a tape is made or removed, or the
    /// notebook's pages change. O(links) of trivial work, no fetch.
    struct NodeSetKey: Equatable {
        var linkCount: Int
        var nodeFingerprint: Int
        var pageCount: Int
    }

    var nodeSetKey: NodeSetKey {
        var fingerprint = 0
        for link in allLinks where Links.isTape(link) { fingerprint ^= link.id.hashValue }
        return NodeSetKey(linkCount: allLinks.count, nodeFingerprint: fingerprint, pageCount: notebook.pages?.count ?? 0)
    }

    func refreshNodeCache() {
        let pageIDs = Set((notebook.pages ?? []).map(\.id))
        tapeCache = allLinks.filter { Links.isTape($0) && pageIDs.contains($0.sourcePageID) }
    }

    /// What `.task(id:)` watches to re-probe the nodes' ink: the node set,
    /// and each node page's `modifiedAt` (cheap to read; the task itself
    /// compares the record's `InkStamp`, so a page whose ink didn't change
    /// is not decoded). The open page is left out while it has unsaved
    /// ink - its record is about to change and the canvas is the truth.
    nonisolated struct GoneNodesKey: Equatable {
        var nodeIDs: [UUID]
        var stamps: [Date?]
    }

    var goneNodesKey: GoneNodesKey {
        // Tape is probed: do its strokes still resolve?
        let probed = tapeCache
        let nodePageIDs = Set(probed.map(\.sourcePageID))
        let skipped = canvasIsDirty ? canvasPageID : nil
        let pages = (notebook.pages ?? []).filter { nodePageIDs.contains($0.id) && $0.id != skipped }
            .sorted { $0.id.uuidString < $1.id.uuidString }
        return GoneNodesKey(nodeIDs: probed.map(\.id).sorted { $0.uuidString < $1.uuidString },
                            stamps: pages.map(\.modifiedAt))
    }

    /// Which nodes' ink is gone, read from the records off the main thread.
    /// Debounced (2 s, so a burst of autosaves while drawing costs nothing),
    /// and per page: only a page whose record changed on disk is decoded
    /// again. A page that's being drawn on is left to its last verdict.
    func refreshGoneNodes() async {
        try? await Task.sleep(for: .seconds(2))
        if Task.isCancelled { return }
        let byPage = Dictionary(grouping: NodeInk.probes(of: tapeCache), by: \.pageID)
        var cache = goneCache.filter { byPage[$0.key] != nil }
        let drawingOn = canvasIsDirty ? canvasPageID : nil
        for (pageID, probes) in byPage where pageID != drawingOn {
            if Task.isCancelled { return }
            let result = await NodeInk.recheckDetached(pageID: pageID, probes: probes,
                                                       previous: cache[pageID], store: drawingStore).value
            if let result { cache[pageID] = result }
        }
        if Task.isCancelled { return }
        if cache != goneCache { goneCache = cache }
        let gone = cache.values.reduce(into: Set<UUID>()) { $0.formUnion($1.gone) }
        if gone != goneNodeIDs { goneNodeIDs = gone }
    }

    // MARK: - Tape and review

    /// Lasso > Tape: covers the selection with a strip. Reads the stroke ids
    /// (saving first, like Make Node); one undo step removes the tape.
    func makeTape(on page: Page) {
        guard page.type != "whiteboard", let selection = inkSelection.selectedStrokes else { return }
        let canvas = canvasView
        let strokes = selection.strokes
        let bounds = selection.bounds
        Task {
            let ids = await flushInkAndReadIDs(strokes, on: page)
            guard canvasView === canvas else { return }
            guard let ids else {
                exportMessage = "Couldn't tape this ink yet. Try again in a moment."
                return
            }
            let snapshot = Links.TapeSnapshot(id: UUID(), pageID: page.id, strokeIDs: ids,
                                              anchor: bounds.insetBy(dx: -6, dy: -6), reviewState: nil)
            hideAllTape = false
            setTape(snapshot, present: true, on: page)
            inkSelection.clear()
        }
    }

    /// Adds or removes one tape and registers the opposite on the page's
    /// undo stack, like `setNode`.
    func setTape(_ snapshot: Links.TapeSnapshot, present: Bool, on page: Page) {
        Self.applyTape(snapshot, present: present, on: page, in: modelContext)
        let canvas = canvasView
        canvas.undoManager?.registerUndo(withTarget: canvas) { _ in
            setTape(snapshot, present: !present, on: page)
        }
        refreshUndoRedoState()
    }

    /// The model half of `setTape`. Putting a tape back keeps its id and
    /// schedule; one already there is left alone.
    static func applyTape(_ snapshot: Links.TapeSnapshot, present: Bool, on page: Page, in context: ModelContext) {
        let id = snapshot.id
        let found = (try? context.fetch(FetchDescriptor<Link>(predicate: #Predicate { $0.id == id }))) ?? []
        if present {
            guard found.isEmpty else { return }
            Links.makeTape(on: page, strokeIDs: snapshot.strokeIDs, anchor: snapshot.anchor, in: context,
                           id: snapshot.id, reviewState: snapshot.reviewState)
        } else {
            for link in found { Links.removeTape(link, in: context) }
        }
    }

    func deleteTape(_ link: Link, on page: Page) {
        setTape(Links.tapeSnapshot(of: link), present: false, on: page)
    }

    /// Tapes due now in this notebook, skipping ones over erased ink.
    var dueTapes: [Link] {
        Links.dueTapes(in: tapeCache, pageIDs: Set((notebook.pages ?? []).map(\.id)), now: Date(),
                       excluding: goneNodeIDs)
    }

    var dueTapeCount: Int { dueTapes.count }

    /// What Review shows, as plain values: the tape, where it sits, the
    /// strokes it covers and its schedule so far.
    func reviewQueue() -> [ReviewItem] {
        let pagesByID = Dictionary((notebook.pages ?? []).map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        return dueTapes.compactMap { link in
            guard let page = pagesByID[link.sourcePageID] else { return nil }
            return ReviewItem(linkID: link.id, pageID: page.id, pageNumber: page.index + 1,
                              anchor: CGRect(x: link.anchorX, y: link.anchorY, width: link.anchorWidth, height: link.anchorHeight),
                              pageSize: PageGeometry.contentSize(for: page))
        }
    }

    // MARK: Backlinks

    /// Pages that link to `pageID`, each once, never the page itself.
    static func incomingSourceIDs(to pageID: UUID, links: [Link]) -> [UUID] {
        Array(Set(links.lazy.filter { $0.destinationPageID == pageID && $0.sourcePageID != pageID }.map(\.sourcePageID)))
    }

    /// The box around a selection's corners (page coordinates, the same
    /// space as link anchors), at least 44pt each way so it stays tappable.
    static func linkAnchor(around corners: [CGPoint]) -> CGRect? {
        guard let minX = corners.map(\.x).min(), let maxX = corners.map(\.x).max(),
              let minY = corners.map(\.y).min(), let maxY = corners.map(\.y).max() else { return nil }
        return CGRect(x: minX, y: minY, width: max(44, maxX - minX), height: max(44, maxY - minY))
    }

    /// A new link starts pointing at its own page until a destination is
    /// picked. Cancelling the picker used to leave it there: an anchor that
    /// went nowhere, and a self-edge in the Page Map that synced.
    func removeUnfinishedLinks() {
        let unfinished = allLinks.filter(Links.isUnfinished)
        guard !unfinished.isEmpty else { return }
        unfinished.forEach(modelContext.delete)
        currentPage?.markModified()
        saveMetadata("Failed to remove an unfinished link")
    }

    func addLink(anchoredTo anchor: CGRect? = nil, strokeIDs: [String]? = nil) {
        guard let page = currentPage else { return }
        // Placeholder self-referencing destination — immediately prompting
        // the picker below means the user always ends up choosing a real
        // target right away.
        let link = Link(sourcePageID: page.id, destinationPageID: page.id)
        link.anchorX = anchor.map { Double($0.minX) } ?? 40
        link.anchorY = anchor.map { Double($0.minY) } ?? 40
        link.strokeIDs = strokeIDs
        if let anchor {
            link.anchorWidth = Double(anchor.width)
            link.anchorHeight = Double(anchor.height)
        }
        modelContext.insert(link)
        page.markModified()
        saveMetadata("Failed to save link")
        linkNeedingDestination = link
    }
}
