import SwiftUI

// Page sidebar reordering (rewritten Nov 3, 2026).
//
// A `List` with `.onMove`: hold a page and drag it, the system's own reorder
// (as in Files or Reminders). It replaced a hand-built press-and-hold drag
// on a scroll view that never lifted a page on the iPad. The hover "+"
// between pages went with it; the Add page menu at the end remains.
//
// The cell has no `.contextMenu`: the list's long press is the lift. The
// page actions sit behind the ellipsis `Menu` (`sidebarCellMenu`).

struct PageSidebarReorderList<Cell: View, Footer: View>: View {
    let pages: [Page]
    let currentIndex: Int
    /// A page id and its zero-based index after the move.
    let onMove: (UUID, Int) -> Void
    let scrollToCurrent: (ScrollViewProxy) -> Void
    let cell: (Int, Page) -> Cell
    let footer: Footer

    init(pages: [Page], currentIndex: Int,
         onMove: @escaping (UUID, Int) -> Void,
         scrollToCurrent: @escaping (ScrollViewProxy) -> Void,
         @ViewBuilder cell: @escaping (Int, Page) -> Cell,
         @ViewBuilder footer: () -> Footer) {
        self.pages = pages
        self.currentIndex = currentIndex
        self.onMove = onMove
        self.scrollToCurrent = scrollToCurrent
        self.cell = cell
        self.footer = footer()
    }

    var body: some View {
        ScrollViewReader { proxy in
            List {
                ForEach(Array(pages.enumerated()), id: \.element.id) { index, page in
                    cell(index, page)
                        .accessibilityActions {
                            if index > 0 {
                                Button("Move up") { onMove(page.id, index - 1) }
                            }
                            if index < pages.count - 1 {
                                Button("Move down") { onMove(page.id, index + 1) }
                            }
                        }
                        .sidebarRow()
                }
                .onMove { source, destination in
                    guard let from = source.first, pages.indices.contains(from) else { return }
                    onMove(pages[from].id, Self.finalIndex(from: from, destination: destination))
                }
                footer.sidebarRow()
            }
            .listStyle(.plain)
            .scrollContentBackground(.hidden)
            .scrollIndicators(.hidden)
            .onAppear { scrollToCurrent(proxy) }
            .onChange(of: currentIndex) { _, _ in scrollToCurrent(proxy) }
        }
    }

    /// `.onMove` gives the slot to insert before, counted in the list as it
    /// was; `movePage(withID:to:)` wants where the page ends up.
    nonisolated static func finalIndex(from: Int, destination: Int) -> Int {
        destination > from ? destination - 1 : destination
    }
}

private extension View {
    func sidebarRow() -> some View {
        listRowInsets(EdgeInsets(top: 7, leading: 8, bottom: 7, trailing: 8))
            .listRowSeparator(.hidden)
            .listRowBackground(Color.clear)
    }
}

/// The page strip's add-page control (Nov 2, 2026): a menu rather than one
/// fixed action. New Page Like This first - what the button used to do -
/// then the built-in papers, the user's own templates, and Manage Templates.
/// It takes plain values and closures; the notebook view wires the actions.
struct PageAddMenu: View {
    var canCopyCurrent: Bool
    var templates: [Page]
    var onBlank: () -> Void
    var onLikeThis: () -> Void
    var onPaper: (String) -> Void
    var onWhiteboard: () -> Void
    var onTemplate: (Page) -> Void
    var onSaveCurrent: () -> Void

    @State private var managingTemplates = false

    var body: some View {
        Menu {
            Button(action: onBlank) { Label("Blank Page", systemImage: "doc") }
            if canCopyCurrent {
                Button(action: onLikeThis) { Label("New Page Like This", systemImage: "doc.badge.plus") }
            }
            Section("Paper") {
                ForEach(PageTemplate.options, id: \.id) { option in
                    Button(option.label) { onPaper(option.id) }
                }
                Button("Whiteboard", action: onWhiteboard)
            }
            Section("Templates") {
                ForEach(templates, id: \.id) { template in
                    Button(PageTemplates.displayName(template)) { onTemplate(template) }
                }
                if canCopyCurrent {
                    Button(action: onSaveCurrent) {
                        Label("Save Page as Template", systemImage: "square.and.arrow.down")
                    }
                }
                Button {
                    managingTemplates = true
                } label: {
                    Label("Manage Templates…", systemImage: "square.grid.2x2")
                }
            }
        } label: {
            VStack(spacing: Space.xs) {
                Image(systemName: "plus")
                    .font(.title3)
                    .frame(maxWidth: .infinity, minHeight: Metrics.minHitTarget)
                    .background(RoundedRectangle(cornerRadius: Radius.s, style: .continuous)
                        .strokeBorder(Color.gray.opacity(0.4), style: StrokeStyle(lineWidth: 1, dash: [4])))
                Text("Add page").font(.caption2).foregroundStyle(.secondary)
            }
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Add page")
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
}

// MARK: - Cell menu

/// The ellipsis menu that replaced the thumbnail's `.contextMenu` (see the
/// design notes at the top). Shown on the current page's cell and while a
/// pointer hovers; always with VoiceOver on, which has no hover.
struct SidebarCellMenu<MenuContent: View>: ViewModifier {
    let isCurrent: Bool
    @ViewBuilder let menu: () -> MenuContent
    @State private var hovering = false
    @Environment(\.accessibilityVoiceOverEnabled) private var voiceOver

    func body(content: Content) -> some View {
        content
            .onHover { hovering = $0 }
            .overlay(alignment: .topTrailing) {
                if isCurrent || hovering || voiceOver {
                    Menu {
                        menu()
                    } label: {
                        Image(systemName: "ellipsis")
                            .font(.footnote.weight(.semibold))
                            .foregroundStyle(.primary)
                            .frame(width: 28, height: 28)
                            .background(Circle().fill(.regularMaterial))
                            .overlay(Circle().strokeBorder(Palette.separator, lineWidth: Metrics.hairline))
                            .frame(width: Metrics.minHitTarget, height: Metrics.minHitTarget)
                            .contentShape(Rectangle())
                    }
                    .accessibilityLabel("Page actions")
                    .transition(.opacity)
                }
            }
            .animation(Motion.quick, value: hovering)
    }
}

extension View {
    func sidebarCellMenu<MenuContent: View>(isCurrent: Bool,
                                            @ViewBuilder _ menu: @escaping () -> MenuContent) -> some View {
        modifier(SidebarCellMenu(isCurrent: isCurrent, menu: menu))
    }
}
