import AppKit
import HostdeckCore
import SwiftUI

/// The servers table: an `NSOutlineView` with the columns Name, Address, Protocol and Last used,
/// section headers, groups as disclosure rows (their expansion is saved in the catalog), context
/// menus, ↩ / double-click, and drag and drop of servers and groups into groups and to the root.
/// The search field above drives `selection` with ↑/↓; the table scrolls to it.
struct ServersTable: NSViewRepresentable {
    let content: ServersTableContent
    @Binding var selection: ServersRow?
    let model: AppModel
    /// ↩ or a double click; the flag is ⌥ (a new tab even if one is open).
    let activate: (ServersRow, _ forceNew: Bool) -> Void
    /// "Delete" in a context menu: asks first.
    let requestDelete: (ServerNode) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(parent: self) }

    func makeNSView(context: Context) -> NSScrollView {
        context.coordinator.makeScrollView()
    }

    func updateNSView(_ view: NSScrollView, context: Context) {
        context.coordinator.parent = self
        context.coordinator.update()
    }
}

// MARK: - Columns

extension ServersTable {
    enum Column: String, CaseIterable {
        case name, address, proto, lastUsed

        var identifier: NSUserInterfaceItemIdentifier { NSUserInterfaceItemIdentifier(rawValue) }

        var title: String {
            switch self {
            case .name: String(localized: "Name")
            case .address: String(localized: "Address")
            case .proto: String(localized: "Protocol")
            case .lastUsed: String(localized: "Last used")
            }
        }

        var width: CGFloat {
            switch self {
            case .name: 240
            case .address: 260
            case .proto: 80
            case .lastUsed: 140
            }
        }

        var minWidth: CGFloat {
            switch self {
            case .name: 120
            case .address: 100
            case .proto: 50
            case .lastUsed: 70
            }
        }

        var maxWidth: CGFloat {
            switch self {
            case .name, .address: 10_000
            case .proto: 110
            case .lastUsed: 220
            }
        }
    }

    /// ↩ / ⌥↩ act on the selected row; everything else is the outline view's own (arrows,
    /// → / ← to expand and collapse a group, type to select).
    final class OutlineView: NSOutlineView {
        weak var coordinator: Coordinator?

        /// Plain background below the last row: the rows' own views draw the alternating colours,
        /// so the stripes end with the rows instead of filling the empty area.
        override func drawBackground(inClipRect clipRect: NSRect) {
            backgroundColor.setFill()
            clipRect.fill()
        }

        override func keyDown(with event: NSEvent) {
            let flags = event.modifierFlags.intersection([.command, .shift, .option, .control])
            if event.keyCode == 36 || event.keyCode == 76, flags.isEmpty || flags == .option {
                coordinator?.activateSelection(forceNew: flags == .option)
                return
            }
            super.keyDown(with: event)
        }
    }

    /// A section header's row: no alternating stripe behind it.
    final class HeaderRowView: NSTableRowView {
        override func drawBackground(in dirtyRect: NSRect) {}
    }

    /// One row of the outline. A row that is still shown after the rows change keeps its
    /// object, so the outline view keeps its expansion and the scroll position stays put.
    final class Node: NSObject {
        var item: ServersTableContent.Item
        var children: [Node] = []

        init(_ item: ServersTableContent.Item) {
            self.item = item
        }

        var row: ServersRow { item.row }

        var folderID: UUID? {
            if case .folder(let folder, _) = item.kind { return folder.id }
            return nil
        }

        /// Whether `node` is this node or below it.
        func contains(_ node: Node) -> Bool {
            node === self || children.contains { $0.contains(node) }
        }
    }
}

// MARK: - Coordinator

extension ServersTable {
    @MainActor
    final class Coordinator: NSObject, NSOutlineViewDataSource, NSOutlineViewDelegate, NSMenuDelegate {
        var parent: ServersTable
        private weak var outline: OutlineView?
        private weak var scrollView: NSScrollView?
        private var shown: ServersTableContent?
        private var roots: [Node] = []
        private var nodes: [ServersRow: Node] = [:]
        /// The selection last applied to or read from the outline.
        private var appliedSelection: ServersRow?
        /// Set while the outline changes for a reason other than the user (reload, expansion
        /// from the catalog), so its notifications are not taken as the user's.
        private var isApplying = false
        private let rowMenu = NSMenu()

        static let dragType = NSPasteboard.PasteboardType("io.github.avp1975.hostdeck.server-node")

        init(parent: ServersTable) {
            self.parent = parent
        }

        func makeScrollView() -> NSScrollView {
            let outline = OutlineView()
            outline.coordinator = self
            for column in Column.allCases {
                let tableColumn = NSTableColumn(identifier: column.identifier)
                tableColumn.title = column.title
                tableColumn.width = column.width
                tableColumn.minWidth = column.minWidth
                tableColumn.maxWidth = column.maxWidth
                outline.addTableColumn(tableColumn)
                if column == .name { outline.outlineTableColumn = tableColumn }
            }
            outline.style = .fullWidth
            outline.rowHeight = 24
            outline.usesAlternatingRowBackgroundColors = true
            outline.gridStyleMask = []
            outline.allowsMultipleSelection = false
            outline.allowsEmptySelection = true
            outline.allowsColumnReordering = false
            outline.allowsColumnResizing = true
            outline.columnAutoresizingStyle = .uniformColumnAutoresizingStyle
            outline.autoresizesOutlineColumn = false
            outline.indentationPerLevel = 20
            outline.allowsTypeSelect = true
            outline.dataSource = self
            outline.delegate = self
            outline.target = self
            outline.doubleAction = #selector(doubleClicked(_:))
            outline.registerForDraggedTypes([Self.dragType])
            outline.setDraggingSourceOperationMask(.move, forLocal: true)
            outline.setDraggingSourceOperationMask([], forLocal: false)
            outline.draggingDestinationFeedbackStyle = .regular
            rowMenu.delegate = self
            rowMenu.autoenablesItems = false
            outline.menu = rowMenu
            // Column widths are remembered between launches.
            outline.autosaveName = "HostdeckServersTable"
            outline.autosaveTableColumns = true
            self.outline = outline

            let scroll = NSScrollView()
            scroll.documentView = outline
            scroll.hasVerticalScroller = true
            scroll.hasHorizontalScroller = true
            scroll.autohidesScrollers = true
            scroll.borderType = .noBorder
            scrollView = scroll
            update()
            return scroll
        }

        // MARK: Updates from SwiftUI

        func update() {
            let content = parent.content
            if content.items != shown?.items {
                reload(content)
            } else if content.expanded != shown?.expanded {
                shown = content
                isApplying = true
                applyExpansion(roots)
                isApplying = false
            } else {
                shown = content
            }
            if parent.selection != appliedSelection { select(parent.selection, scroll: true) }
        }

        private func reload(_ content: ServersTableContent) {
            shown = content
            let old = nodes
            nodes = [:]
            func makeNodes(_ items: [ServersTableContent.Item]) -> [Node] {
                items.map { item in
                    let node = old[item.row] ?? Node(item)
                    node.item = item
                    node.children = makeNodes(item.children)
                    nodes[item.row] = node
                    return node
                }
            }
            roots = makeNodes(content.items)
            guard let outline else { return }
            // The scroll position and whether the selected row was in sight, to restore after the
            // reload (rows above may have come or gone while groups were briefly collapsed).
            let clip = scrollView?.contentView
            let origin = clip?.bounds.origin
            let selectedWasVisible = outline.selectedRow >= 0
                && outline.rows(in: outline.visibleRect).contains(outline.selectedRow)
            isApplying = true
            outline.reloadData()
            applyExpansion(roots)
            isApplying = false
            if let clip, let origin, let scrollView {
                clip.setBoundsOrigin(clip.constrainBoundsRect(NSRect(origin: origin, size: clip.bounds.size)).origin)
                scrollView.reflectScrolledClipView(clip)
            }
            select(parent.selection, scroll: false)
            if selectedWasVisible, outline.selectedRow >= 0 { outline.scrollRowToVisible(outline.selectedRow) }
        }

        /// Expands and collapses groups as the catalog says; children of a collapsed group get
        /// their state when it is expanded.
        private func applyExpansion(_ nodes: [Node]) {
            guard let outline, let expanded = shown?.expanded else { return }
            for node in nodes {
                guard let id = node.folderID else { continue }
                let want = expanded.contains(id)
                if want != outline.isItemExpanded(node) {
                    if want { outline.expandItem(node) } else { outline.collapseItem(node) }
                }
                if want { applyExpansion(node.children) }
            }
        }

        /// Shows `row` as the outline's selection (nil if it is not shown or cannot be selected)
        /// and tells SwiftUI when that differs from what it asked for.
        private func select(_ row: ServersRow?, scroll: Bool) {
            guard let outline else { return }
            let index = row.flatMap { nodes[$0] }.map { outline.row(forItem: $0) } ?? -1
            isApplying = true
            if index >= 0, row?.isSelectable == true {
                outline.selectRowIndexes(IndexSet(integer: index), byExtendingSelection: false)
                if scroll { outline.scrollRowToVisible(index) }
                appliedSelection = row
            } else {
                outline.deselectAll(nil)
                appliedSelection = nil
            }
            isApplying = false
            if appliedSelection != parent.selection {
                // After SwiftUI's update pass, and only if nothing chose another row meanwhile.
                let selection = parent.$selection, requested = parent.selection, applied = appliedSelection
                Task { @MainActor in
                    if selection.wrappedValue == requested { selection.wrappedValue = applied }
                }
            }
        }

        // MARK: Data source

        func outlineView(_ outlineView: NSOutlineView, numberOfChildrenOfItem item: Any?) -> Int {
            (item as? Node)?.children.count ?? roots.count
        }

        func outlineView(_ outlineView: NSOutlineView, child index: Int, ofItem item: Any?) -> Any {
            (item as? Node)?.children[index] ?? roots[index]
        }

        func outlineView(_ outlineView: NSOutlineView, isItemExpandable item: Any) -> Bool {
            (item as? Node)?.folderID != nil
        }

        // MARK: Rows and cells

        // Section headers are ordinary rows, not group rows: the system puts about 20 pt of
        // extra space before every group row but the first, which left a wide empty band.

        /// The first header sits at the top; a later one gets a little room above its text.
        func outlineView(_ outlineView: NSOutlineView, heightOfRowByItem item: Any) -> CGFloat {
            guard let node = item as? Node, case .header = node.row else { return outlineView.rowHeight }
            return node === roots.first ? 26 : 30
        }

        func outlineView(_ outlineView: NSOutlineView, rowViewForItem item: Any) -> NSTableRowView? {
            if case .header? = (item as? Node)?.row { return HeaderRowView() }
            return nil
        }

        /// Headers and the "Specify a user" row cannot be selected. A click on one keeps the
        /// selection; ↑/↓ step over it to the next row that can be.
        func outlineView(
            _ outlineView: NSOutlineView, selectionIndexesForProposedSelection proposed: IndexSet
        ) -> IndexSet {
            guard let index = proposed.first else { return proposed }
            if (outlineView.item(atRow: index) as? Node)?.row.isSelectable == true { return proposed }
            guard NSApp.currentEvent?.type == .keyDown else { return outlineView.selectedRowIndexes }
            let step = index >= outlineView.selectedRow ? 1 : -1
            var row = index + step
            while row >= 0, row < outlineView.numberOfRows {
                if (outlineView.item(atRow: row) as? Node)?.row.isSelectable == true { return IndexSet(integer: row) }
                row += step
            }
            return outlineView.selectedRowIndexes
        }

        func outlineView(_ outlineView: NSOutlineView, viewFor tableColumn: NSTableColumn?, item: Any) -> NSView? {
            guard let node = item as? Node else { return nil }
            if case .header(let title) = node.item.kind {
                guard tableColumn?.identifier == Column.name.identifier else { return nil }
                let cell = reuse(outlineView, "header") { ServersTableCells.HeaderCell() }
                cell.textField?.stringValue = title
                return cell
            }
            guard let tableColumn, let column = Column(rawValue: tableColumn.identifier.rawValue) else { return nil }
            if column == .name {
                let cell = reuse(outlineView, column.rawValue) { ServersTableCells.NameCell() }
                configure(cell, node.item.kind)
                return cell
            }
            let cell = reuse(outlineView, column.rawValue) { ServersTableCells.TextCell() }
            configure(cell, column, node.item.kind)
            return cell
        }

        private func reuse<Cell: NSView>(_ outline: NSOutlineView, _ id: String, make: () -> Cell) -> Cell {
            let identifier = NSUserInterfaceItemIdentifier(id)
            if let cell = outline.makeView(withIdentifier: identifier, owner: nil) as? Cell { return cell }
            let cell = make()
            cell.identifier = identifier
            return cell
        }

        private func configure(_ cell: ServersTableCells.NameCell, _ kind: ServersTableContent.Item.Kind) {
            typealias Style = ServersTableCells.Style
            switch kind {
            case .server(let server, let path, let isConnected, _):
                cell.configure(
                    icon: Style.server, tint: .secondaryLabelColor, name: server.displayName,
                    detail: path, isConnected: isConnected)
            case .folder(let folder, _):
                cell.configure(icon: Style.folder, tint: .controlAccentColor, name: folder.name, font: Style.groupFont)
            case .quick(_, _, let help):
                cell.configure(icon: Style.quick, tint: .controlAccentColor, name: String(localized: "Quick Connect"))
                cell.toolTip = help
                cell.textField?.setAccessibilityLabel(help)
            case .quickNeedsUser:
                let text = String(localized: "Specify a user: user@host")
                cell.configure(icon: Style.needsUser, tint: .secondaryLabelColor, name: text, nameColor: .secondaryLabelColor)
                cell.toolTip = text
            case .header:
                break
            }
        }

        private func configure(_ cell: ServersTableCells.TextCell, _ column: Column, _ kind: ServersTableContent.Item.Kind) {
            switch (column, kind) {
            case (.address, .server(let server, _, _, _)):
                cell.configure(server.address)
            case (.address, .folder(_, let servers)):
                cell.configure(String(localized: "\(servers) servers"), color: .secondaryLabelColor)
            case (.address, .quick(let address, _, _)):
                cell.configure(address)
            case (.proto, .server(let server, _, _, _)):
                cell.configure(server.proto.displayName, color: .secondaryLabelColor)
            case (.proto, .quick(_, let proto, _)):
                cell.configure(proto, color: .secondaryLabelColor)
            case (.lastUsed, .server(_, _, _, let lastUsed)):
                cell.configure(lastUsed, color: .secondaryLabelColor)
            default:
                cell.configure("")
            }
        }

        func outlineView(_ outlineView: NSOutlineView, typeSelectStringFor tableColumn: NSTableColumn?, item: Any) -> String? {
            guard tableColumn?.identifier == Column.name.identifier, let node = item as? Node else { return nil }
            switch node.item.kind {
            case .server(let server, _, _, _): return server.displayName
            case .folder(let folder, _): return folder.name
            default: return nil
            }
        }

        // MARK: Selection, expansion, activation

        func outlineViewSelectionDidChange(_ notification: Notification) {
            guard !isApplying, let outline else { return }
            let row = (outline.item(atRow: outline.selectedRow) as? Node)?.row
            appliedSelection = row
            if parent.selection != row { parent.selection = row }
        }

        func outlineViewItemDidExpand(_ notification: Notification) {
            expansionChanged(notification, expanded: true)
        }

        func outlineViewItemDidCollapse(_ notification: Notification) {
            expansionChanged(notification, expanded: false)
        }

        /// The user opened or closed a group (click, → / ←, double click): saved in the catalog.
        private func expansionChanged(_ notification: Notification, expanded: Bool) {
            guard !isApplying, let node = notification.userInfo?["NSObject"] as? Node, let id = node.folderID else { return }
            if expanded { shown?.expanded.insert(id) } else { shown?.expanded.remove(id) }
            if expanded {
                isApplying = true
                applyExpansion(node.children)
                isApplying = false
            }
            parent.model.setExpanded(id, expanded)
        }

        @objc func doubleClicked(_ sender: NSOutlineView) {
            let row = sender.clickedRow
            guard let node = sender.item(atRow: row) as? Node, node.row.isSelectable else { return }
            // A double click on a group's disclosure triangle already opened and closed it.
            if let event = NSApp.currentEvent,
               sender.frameOfOutlineCell(atRow: row).contains(sender.convert(event.locationInWindow, from: nil)) {
                return
            }
            parent.activate(node.row, NSEvent.modifierFlags.contains(.option))
        }

        func activateSelection(forceNew: Bool) {
            guard let outline, let node = outline.item(atRow: outline.selectedRow) as? Node else { return }
            parent.activate(node.row, forceNew)
        }

        // MARK: Drag and drop

        /// Servers and groups of the tree (not Recent, not search results) go out as their id.
        func outlineView(_ outlineView: NSOutlineView, pasteboardWriterForItem item: Any) -> (any NSPasteboardWriting)? {
            guard shown?.allowsMoving == true, parent.model.canEditCatalog,
                  let node = item as? Node, case .node(let id) = node.row else { return nil }
            let pasteboardItem = NSPasteboardItem()
            pasteboardItem.setString(id.uuidString, forType: Self.dragType)
            return pasteboardItem
        }

        /// Onto a group: into it. Onto a server: just before it. Between rows of the tree: there.
        /// Below the last row: to the end of the root. The Recent section takes no drops.
        func outlineView(
            _ outlineView: NSOutlineView, validateDrop info: any NSDraggingInfo,
            proposedItem item: Any?, proposedChildIndex index: Int
        ) -> NSDragOperation {
            guard let dragged = draggedNode(info) else { return [] }
            guard let target = item as? Node else {
                // Between the Recent rows: nowhere. The empty area: the end of the root.
                let firstTreeRow = roots.firstIndex { if case .node = $0.row { true } else { false } } ?? roots.count
                if index != NSOutlineViewDropOnItemIndex, index < firstTreeRow { return [] }
                return .move
            }
            // A header or a Recent row is no place for a server.
            guard case .node = target.row else { return [] }
            if target.folderID != nil {
                return dragged.contains(target) ? [] : .move
            }
            // A server: before it, in its group.
            let parentNode = outlineView.parent(forItem: target) as? Node
            if let parentNode, dragged.contains(parentNode) { return [] }
            guard let position = (parentNode?.children ?? roots).firstIndex(of: target) else { return [] }
            outlineView.setDropItem(parentNode, dropChildIndex: position)
            return .move
        }

        func outlineView(
            _ outlineView: NSOutlineView, acceptDrop info: any NSDraggingInfo, item: Any?, childIndex index: Int
        ) -> Bool {
            guard let dragged = draggedNode(info), case .node(let id) = dragged.row else { return false }
            let target = item as? Node
            if let target, target.folderID == nil { return false }
            if let target, dragged.contains(target) { return false }
            let siblings = target?.children ?? roots
            // The position among the group's other servers and groups (headers and Recent rows
            // are not in the tree; the dragged node is taken out first).
            let position = index == NSOutlineViewDropOnItemIndex
                ? Int.max
                : siblings.prefix(index).filter { if case .node = $0.row { $0 !== dragged } else { false } }.count
            parent.model.move(id, toParent: target?.folderID, index: position)
            return true
        }

        /// The dragged node, when the drag is one of this table's rows.
        private func draggedNode(_ info: any NSDraggingInfo) -> Node? {
            guard let source = info.draggingSource as AnyObject?, source === outline,
                  shown?.allowsMoving == true, parent.model.canEditCatalog,
                  let text = info.draggingPasteboard.string(forType: Self.dragType),
                  let id = UUID(uuidString: text) else { return nil }
            return nodes[.node(id)]
        }

        // MARK: Context menu

        func menuNeedsUpdate(_ menu: NSMenu) {
            menu.removeAllItems()
            guard let outline else { return }
            let model = parent.model
            let row = (outline.item(atRow: outline.clickedRow) as? Node)?.row
            switch row {
            case .quick?:
                menu.addItem(action(String(localized: "Connect")) { [parent] in parent.activate(.quick, false) })
            case .recent(let id)?, .node(let id)?:
                switch model.tree.node(id) {
                case .server(let server)?: buildServerMenu(menu, server)
                case .folder(let folder, _)?: buildFolderMenu(menu, folder)
                case nil: break
                }
            case nil:
                let canEdit = model.canEditCatalog
                menu.addItem(action(String(localized: "New Server…"), enabled: canEdit) { model.newServer(parent: nil) })
                menu.addItem(action(String(localized: "New Group"), enabled: canEdit) { model.newFolder(parent: nil) })
            case .header?, .quickNeedsUser?:
                break
            }
        }

        private func buildServerMenu(_ menu: NSMenu, _ server: Server) {
            let model = parent.model, canEdit = model.canEditCatalog, requestDelete = parent.requestDelete
            menu.addItem(action(String(localized: "Connect")) { model.connect(server, forceNew: false) })
            menu.addItem(action(String(localized: "Connect in New Tab")) { model.connect(server, forceNew: true) })
            menu.addItem(.separator())
            menu.addItem(action(String(localized: "Edit…"), enabled: canEdit) { model.editServer(server) })
            menu.addItem(action(String(localized: "Duplicate"), enabled: canEdit) { model.duplicate(server) })
            menu.addItem(.separator())
            menu.addItem(action(String(localized: "Delete"), enabled: canEdit) { requestDelete(.server(server)) })
        }

        private func buildFolderMenu(_ menu: NSMenu, _ folder: Folder) {
            let model = parent.model, canEdit = model.canEditCatalog, requestDelete = parent.requestDelete
            let servers = model.tree.servers(inFolder: folder.id)
            menu.addItem(action(String(localized: "Connect to All"), enabled: !servers.isEmpty) { model.connectAll(servers) })
            menu.addItem(.separator())
            menu.addItem(action(String(localized: "New Server…"), enabled: canEdit) { model.newServer(parent: folder.id) })
            menu.addItem(action(String(localized: "New Group"), enabled: canEdit) { model.newFolder(parent: folder.id) })
            menu.addItem(action(String(localized: "Rename"), enabled: canEdit) { model.renameFolder(folder) })
            menu.addItem(.separator())
            menu.addItem(action(String(localized: "Delete"), enabled: canEdit) {
                if let node = model.tree.node(folder.id) { requestDelete(node) }
            })
        }

        private func action(_ title: String, enabled: Bool = true, perform: @escaping @MainActor () -> Void) -> NSMenuItem {
            let item = NSMenuItem(title: title, action: #selector(performMenuAction(_:)), keyEquivalent: "")
            item.target = self
            item.isEnabled = enabled
            item.representedObject = FileTableView.MenuAction(perform)
            return item
        }

        @objc private func performMenuAction(_ sender: NSMenuItem) {
            (sender.representedObject as? FileTableView.MenuAction)?.perform()
        }
    }
}
