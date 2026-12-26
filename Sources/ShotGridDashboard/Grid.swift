import AppKit
import SwiftUI

/// A lightweight table drawn entirely by SwiftUI (rows in a LazyVStack).
///
/// SwiftUI's `Table` hosts a native view per cell; re-attaching hundreds of them
/// made switching lists and resizing the window slow. This grid draws rows as
/// plain SwiftUI content and only builds the rows on screen, while keeping the
/// features the dashboard relies on: per-list column order, visibility and
/// widths, drag-to-reorder and drag-to-resize headers, full-width group rows,
/// multi-selection, double-click and right-click menus.

struct GridColumn: Identifiable {
    let id: String
    let title: String
    let defaultWidth: CGFloat
    let minWidth: CGFloat
    /// The first column (the row's name) can't be hidden and soaks up spare width.
    var hideable = true
    /// Takes up spare width (and gives it back first when space is short).
    var flexible = false
    let cell: (FlatRow, Bool) -> AnyView
}

/// Saved per list: column order, hidden columns and widths.
struct GridLayout: Codable, Equatable {
    var order: [String] = []
    var hidden: Set<String> = []
    var widths: [String: Double] = [:]

    func visible(_ columns: [GridColumn]) -> [GridColumn] {
        let known = Dictionary(uniqueKeysWithValues: columns.map { ($0.id, $0) })
        var ordered = order.compactMap { known[$0] }
        // Columns added since the layout was saved go in after their default neighbour.
        for (index, column) in columns.enumerated() where !order.contains(column.id) {
            let after = index > 0 ? ordered.firstIndex { $0.id == columns[index - 1].id } : nil
            ordered.insert(column, at: after.map { $0 + 1 } ?? (index == 0 ? 0 : ordered.count))
        }
        return ordered.filter { !$0.hideable || !hidden.contains($0.id) }
    }

    func width(of column: GridColumn) -> CGFloat {
        max(widths[column.id].map { CGFloat($0) } ?? column.defaultWidth, column.minWidth)
    }
}

struct GridTable: View {
    let rows: [FlatRow]
    let columns: [GridColumn]
    @Binding var layout: GridLayout
    @Binding var selection: Set<String>
    let rowMenu: (Set<String>) -> AnyView
    let headerMenu: () -> AnyView
    let open: (Set<String>) -> Void
    /// Row id the grid should scroll to (keyboard navigation).
    var scrollTarget: String?
    /// Rows whose status was changed out of this list: faded until the next refresh drops them.
    var isLeaving: (FlatRow) -> Bool = { _ in false }
    /// What the cells show besides their row (the list, its grouping): a row redraws
    /// when this changes, as when its own row, width or selection does.
    var rowContext = ""

    @State private var resizing: (id: String, start: CGFloat)?
    @State private var actions = GridActions()
    /// Selection is accent while the window is active and grey when it isn't, as in Finder or Mail.
    @Environment(\.controlActiveState) private var activeState

    private var selectionFill: Color { RowTint.selected }

    // The mockup's list: 14 pt between columns, rows of a 50 pt thumbnail with 6 pt
    // above and below, the first column 20 pt in from the edge.
    private static let cellPadding: CGFloat = 7
    private static let itemHeight: CGFloat = 62
    static let leadInset: CGFloat = 13
    /// A date group has 12 pt of air above its label; an episode label 6 pt.
    private static func groupHeight(_ row: FlatRow) -> CGFloat { row.depth > 0 ? 20 : 30 }

    var body: some View {
        let _ = actions.update(rows: rows, selection: $selection, open: open, rowMenu: rowMenu)
        GeometryReader { geo in
            let visible = layout.visible(columns)
            let widths = resolvedWidths(visible, available: geo.size.width)
            let total = visible.reduce(0) { $0 + (widths[$1.id] ?? 0) }
            ScrollView(.horizontal) {
                ScrollViewReader { proxy in
                    ScrollView(.vertical) {
                        LazyVStack(alignment: .leading, spacing: 0, pinnedViews: [.sectionHeaders]) {
                            Section {
                                ForEach(rows) { row in
                                    rowView(row, visible: visible, widths: widths, total: total)
                                        .id(row.id)
                                }
                            } header: {
                                header(visible, widths: widths, total: total)
                            }
                        }
                    }
                    .onChange(of: scrollTarget) { _, target in
                        if let target { proxy.scrollTo(target) }
                    }
                }
                .frame(width: max(total, geo.size.width), height: geo.size.height)
            }
            .scrollDisabled(total <= geo.size.width)
        }
        .background(Color(nsColor: .controlBackgroundColor))
    }

    /// Saved widths fitted to the space. The flexible column (Note, or Next Step
    /// when Note is hidden) absorbs spare room so the grid always spans the
    /// window, and gives width back first when space is short; then the name
    /// column shrinks to its minimum. Every other column keeps its own width,
    /// so dragging any edge, including the name column's, takes effect.
    private func resolvedWidths(_ visible: [GridColumn], available: CGFloat) -> [String: CGFloat] {
        var widths = Dictionary(uniqueKeysWithValues: visible.map { ($0.id, layout.width(of: $0)) })
        var spare = available - widths.values.reduce(0, +)
        let flex = visible.last { $0.flexible } ?? visible.first
        if let flex, spare > 0 {
            widths[flex.id, default: 0] += spare
            return widths
        }
        for column in [flex, visible.first].compactMap({ $0 }) where spare < 0 {
            let current = widths[column.id] ?? 0
            let give = min(current - column.minWidth, -spare)
            if give > 0 {
                widths[column.id] = current - give
                spare += give
            }
        }
        return widths
    }

    // MARK: Header

    private func header(_ visible: [GridColumn], widths: [String: CGFloat], total: CGFloat) -> some View {
        HStack(spacing: 0) {
            ForEach(visible) { column in
                Text(column.title)
                    .font(Typo.column)
                    .foregroundStyle(.tertiary)
                    .lineLimit(1)
                    .padding(.horizontal, Self.cellPadding)
                    .padding(.leading, column.id == visible.first?.id ? Self.leadInset : 0)
                    .frame(width: widths[column.id] ?? 0, height: 24, alignment: .leading)
                    .contentShape(Rectangle())
                    .draggable(column.id)  // drag a header onto another to reorder
                    .dropDestination(for: String.self) { ids, _ in
                        guard let moved = ids.first, moved != column.id else { return false }
                        move(moved, before: column.id, visible: visible)
                        return true
                    }
                    .overlay(alignment: .trailing) { resizeHandle(column, widths: widths) }
            }
        }
        .frame(width: total, alignment: .leading)
        .background(.bar)
        .overlay(alignment: .bottom) { Divider() }
        .contextMenu { headerMenu() }
    }

    private func resizeHandle(_ column: GridColumn, widths: [String: CGFloat]) -> some View {
        Rectangle()
            .fill(Color(nsColor: .separatorColor))
            .frame(width: 1, height: 14)
            .frame(width: 9, height: 26)
            .contentShape(Rectangle())
            .resizeCursor()
            .gesture(
                DragGesture(minimumDistance: 1, coordinateSpace: .global)
                    .onChanged { value in
                        let start = resizing?.id == column.id ? resizing!.start : (widths[column.id] ?? column.defaultWidth)
                        resizing = (column.id, start)
                        layout.widths[column.id] = Double(max(start + value.translation.width, column.minWidth))
                    }
                    .onEnded { _ in resizing = nil }
            )
    }

    private func move(_ id: String, before target: String, visible: [GridColumn]) {
        var order = layout.order.isEmpty ? columns.map(\.id) : layout.order
        for column in columns where !order.contains(column.id) { order.append(column.id) }
        order.removeAll { $0 == id }
        order.insert(id, at: order.firstIndex(of: target) ?? order.endIndex)
        layout.order = order
    }

    // MARK: Rows

    @ViewBuilder
    private func rowView(_ row: FlatRow, visible: [GridColumn],
                         widths: [String: CGFloat], total: CGFloat) -> some View {
        let selected = selection.contains(row.id)
        if row.item == nil {
            // Group header: one full-width band, drawn by the name column (it
            // has the chevron and title) even when another column is dragged first.
            ((columns.first { !$0.hideable } ?? visible.first)?.cell(row, false) ?? AnyView(EmptyView()))
                .font(row.depth > 0 ? Typo.episode : Typo.group)
                .imageScale(.small)
                .padding(.horizontal, 14)
                .padding(.bottom, row.depth > 0 ? 2 : 4)
                .frame(width: total, height: Self.groupHeight(row), alignment: .bottomLeading)
                .background(GroupStyle.tint(for: row))
                .overlay {
                    if selected {
                        RoundedRectangle(cornerRadius: 9, style: .continuous).fill(selectionFill)
                            .padding(.horizontal, 6).allowsHitTesting(false)
                    }
                }
                .contentShape(Rectangle())
                .demoTarget("group:\(row.groupLabel ?? "")")
                .onTapGesture { actions.click(row) }
                .contextMenu { LazyMenu { actions.menu(for: row) } }
        } else {
            // Only rows whose own look changed redraw: a pick used to rebuild every
            // visible row of every list (each list keeps its table).
            GridItemRow(row: row, columns: visible, widths: widths, total: total, height: Self.itemHeight,
                        padding: Self.cellPadding, selected: selected,
                        single: selected && selection.count == 1, leaving: isLeaving(row),
                        fill: selectionFill, context: rowContext, actions: actions)
                .equatable()
        }
    }
}

/// What a row's clicks and menu act on, read when they happen rather than when the
/// row was last drawn (rows only redraw when their own look changes).
@MainActor
final class GridActions {
    private var rows: [FlatRow] = []
    private var selection: Binding<Set<String>> = .constant([])
    private var open: (Set<String>) -> Void = { _ in }
    private var rowMenu: (Set<String>) -> AnyView = { _ in AnyView(EmptyView()) }

    func update(rows: [FlatRow], selection: Binding<Set<String>>, open: @escaping (Set<String>) -> Void,
                rowMenu: @escaping (Set<String>) -> AnyView) {
        self.rows = rows
        self.selection = selection
        self.open = open
        self.rowMenu = rowMenu
    }

    /// The right-click menu: the selection when the row is in it, else the row.
    func menu(for row: FlatRow) -> AnyView {
        let current = selection.wrappedValue
        return rowMenu(current.contains(row.id) ? current : [row.id])
    }

    /// Click selects; ⌘ toggles, ⇧ extends; a double-click opens.
    func click(_ row: FlatRow) {
        // Clicking the list takes the keyboard back from the search field, as in
        // Finder, so Space and the arrow keys work on the list again.
        NSApp.keyWindow?.focusContent()
        let event = NSApp.currentEvent
        if event?.clickCount == 2 {
            selection.wrappedValue = [row.id]
            open([row.id])
            return
        }
        let flags = NSEvent.modifierFlags
        var picked = selection.wrappedValue
        if flags.contains(.command) {
            if picked.contains(row.id) { picked.remove(row.id) } else { picked.insert(row.id) }
        } else if flags.contains(.shift), let anchor = rows.firstIndex(where: { picked.contains($0.id) }),
                  let target = rows.firstIndex(where: { $0.id == row.id }) {
            picked = Set(rows[min(anchor, target)...max(anchor, target)].map(\.id))
        } else {
            picked = [row.id]
        }
        selection.wrappedValue = picked
    }
}

/// One shot or version row. Equatable on what it shows, so SwiftUI skips rows a
/// pick didn't change; what the cells read from the store still redraws them.
private struct GridItemRow: View, Equatable {
    let row: FlatRow
    let columns: [GridColumn]
    let widths: [String: CGFloat]
    let total: CGFloat
    let height: CGFloat
    let padding: CGFloat
    let selected: Bool
    /// Selected alone: the row's step shows as its button.
    let single: Bool
    let leaving: Bool
    let fill: Color
    let context: String
    let actions: GridActions
    @State private var hovering = false

    nonisolated static func == (a: Self, b: Self) -> Bool {
        a.row == b.row && a.selected == b.selected && a.single == b.single && a.leaving == b.leaving
            && a.total == b.total && a.widths == b.widths && a.fill == b.fill && a.context == b.context
            && a.columns.map(\.id) == b.columns.map(\.id) && a.columns.map(\.title) == b.columns.map(\.title)
    }

    var body: some View {
        HStack(spacing: 0) {
            ForEach(columns) { column in
                // Color.clear keeps an empty cell at its full width; an empty
                // view on its own takes no space and shifts later columns left.
                ZStack(alignment: .leading) {
                    Color.clear
                    column.cell(row, single)
                        .lineLimit(2)
                        .padding(.horizontal, padding)
                        .padding(.leading, column.id == columns.first?.id ? GridTable.leadInset : 0)
                }
                .frame(width: widths[column.id] ?? 0, height: height)
                .clipped()
            }
        }
        .frame(width: total, alignment: .leading)
        .opacity(leaving ? 0.4 : 1)
        // Selection sits behind the cells so thumbnails keep their real colours;
        // a rounded, inset highlight like Apple's lists. No striping: with group
        // labels between them every shot row landed on a tinted stripe.
        .background {
            if selected || hovering {
                RoundedRectangle(cornerRadius: 9, style: .continuous).fill(selected ? fill : RowTint.hover)
                    .padding(.horizontal, 6)
            }
        }
        .contentShape(Rectangle())
        .onHover { hovering = $0 }
        .demoTarget("row:\(row.item?.linkName ?? "")")
        .onTapGesture { actions.click(row) }
        .contextMenu { LazyMenu { actions.menu(for: row) } }
    }
}
