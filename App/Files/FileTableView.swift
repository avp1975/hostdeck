import AppKit
import HostdeckCore
import SwiftUI
import UniformTypeIdentifiers

/// What makes the table reload its rows. Cheap to compare: a new listing bumps the generation,
/// so SwiftUI updates that change nothing else never touch the 10 000 items.
struct FileListToken: Equatable {
    var path: ExactText
    var generation: Int
    var showHidden: Bool
    var nameFilter: String
    var reloadRequest: Int

    @MainActor init(_ browser: FileBrowserController) {
        path = ExactText(browser.session.path)
        generation = browser.session.listingGeneration
        showHidden = browser.session.showHidden
        nameFilter = browser.session.nameFilter
        reloadRequest = browser.reloadRequest
    }
}

/// The remote folder as an `NSTableView`: cell reuse, sorting by header, multiple selection,
/// inline rename, type-to-select, context menus, drag and drop with Finder (files dropped on
/// the table are uploaded, rows dragged out are downloaded through file promises). Rows are
/// always `session.path`'s items.
struct FileTableView: NSViewRepresentable {
    let browser: FileBrowserController
    /// These only make SwiftUI update the table when one of them changes.
    let token: FileListToken
    let selection: Set<RemoteItem.ID>
    let pendingEdit: RemoteItem.ID?
    let cutPaths: Set<ExactText>

    func makeCoordinator() -> Coordinator { Coordinator(browser: browser) }

    func makeNSView(context: Context) -> NSScrollView {
        context.coordinator.makeScrollView()
    }

    func updateNSView(_ view: NSScrollView, context: Context) {
        // What the panel holds now, not this view's values: SwiftUI may call with the ones of an
        // earlier pass, and a row selected since then would be deselected.
        context.coordinator.update(
            token: FileListToken(browser), selection: browser.selectedIDs, pendingEdit: browser.pendingEdit,
            cutPaths: browser.cutPaths)
    }

    static func dismantleNSView(_ view: NSScrollView, coordinator: Coordinator) {
        coordinator.finishEditing(commit: false)
    }
}

// MARK: - Columns and cells

extension FileTableView {
    enum Column: String, CaseIterable {
        case name, size, modified, permissions, owner

        var identifier: NSUserInterfaceItemIdentifier { NSUserInterfaceItemIdentifier(rawValue) }

        var title: String {
            switch self {
            case .name: String(localized: "Name")
            case .size: String(localized: "Size")
            case .modified: String(localized: "Modified")
            case .permissions: String(localized: "Permissions")
            case .owner: String(localized: "Owner")
            }
        }

        /// Only these can be hidden (from the header's context menu).
        var isHideable: Bool { self == .permissions || self == .owner }

        var width: CGFloat {
            switch self {
            case .name: 320
            case .size: 80
            case .modified: 150
            case .permissions: 90
            case .owner: 110
            }
        }

        var minWidth: CGFloat { self == .name ? 120 : 50 }
    }

    /// Formatters, icons and fonts shared by every cell (made once, not per row).
    @MainActor enum Style {
        static let locale = Locale(
            languageCode: Locale.LanguageCode(Bundle.main.preferredLocalizations.first ?? "en"),
            languageRegion: Locale.current.region)

        /// A file size in the UI language ("12 KB"); with `exact`, "12 KB (12,345 bytes)".
        static func sizeText(_ bytes: Int64, exact: Bool = false) -> String {
            sizeText(bytes, exact: exact, locale: locale)
        }

        static func sizeText(_ bytes: Int64, exact: Bool, locale: Locale) -> String {
            bytes.formatted(
                .byteCount(style: .file, allowedUnits: .all, spellsOutZero: false, includesActualByteCount: exact && bytes >= 1000)
                    .locale(locale))
        }

        static let dateFormatter: DateFormatter = {
            let formatter = DateFormatter()
            formatter.locale = locale
            formatter.dateStyle = .medium
            formatter.timeStyle = .short
            formatter.doesRelativeDateFormatting = true
            return formatter
        }()

        static let font = NSFont.systemFont(ofSize: NSFont.systemFontSize)
        static let italicFont = NSFontManager.shared.convert(font, toHaveTrait: .italicFontMask)
        static let monospacedFont = NSFont.monospacedSystemFont(ofSize: NSFont.smallSystemFontSize, weight: .regular)
        static let linkBadge = NSImage(systemSymbolName: "arrow.turn.up.right", accessibilityDescription: String(localized: "Link"))

        private static var iconCache: [String: NSImage] = [:]

        static func icon(for item: RemoteItem) -> NSImage {
            let type: UTType
            switch item.kind {
            case .directory, .symlink(target: .directory?):
                type = .folder
            case .other:
                type = .item
            case .file, .symlink:
                let ext = (item.name as NSString).pathExtension.lowercased()
                type = ext.isEmpty ? .data : (UTType(filenameExtension: ext) ?? .data)
            }
            if let cached = iconCache[type.identifier] { return cached }
            let icon = NSWorkspace.shared.icon(for: type)
            iconCache[type.identifier] = icon
            return icon
        }
    }

    /// The text field of a name. VoiceOver reads the value of its cell, not of the field.
    private final class NameField: NSTextField {
        final class Cell: NSTextFieldCell {
            var isCut = false

            override func accessibilityValue() -> Any? {
                isCut ? String(localized: "\(stringValue), cut") : super.accessibilityValue()
            }
        }

        override class var cellClass: AnyClass? {
            get { Cell.self }
            set {}
        }
    }

    /// The "Name" cell: icon, name, and an arrow for a symbolic link.
    final class NameCell: NSTableCellView {
        let badge = NSImageView()
        /// VoiceOver says so after the name.
        var isCut = false {
            didSet { (textField?.cell as? NameField.Cell)?.isCut = isCut }
        }

        init() {
            super.init(frame: .zero)
            let icon = NSImageView()
            icon.imageScaling = .scaleProportionallyDown
            let field = FileTableView.label(NameField(labelWithString: ""))
            badge.image = Style.linkBadge
            badge.contentTintColor = .secondaryLabelColor
            badge.symbolConfiguration = .init(pointSize: 10, weight: .regular)
            badge.setContentCompressionResistancePriority(.required, for: .horizontal)
            for view in [icon, field, badge] {
                view.translatesAutoresizingMaskIntoConstraints = false
                addSubview(view)
            }
            imageView = icon
            textField = field
            NSLayoutConstraint.activate([
                icon.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 2),
                icon.centerYAnchor.constraint(equalTo: centerYAnchor),
                icon.widthAnchor.constraint(equalToConstant: 16),
                icon.heightAnchor.constraint(equalToConstant: 16),
                field.leadingAnchor.constraint(equalTo: icon.trailingAnchor, constant: 5),
                field.centerYAnchor.constraint(equalTo: centerYAnchor),
                badge.leadingAnchor.constraint(equalTo: field.trailingAnchor, constant: 3),
                badge.centerYAnchor.constraint(equalTo: centerYAnchor),
                badge.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -2),
            ])
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) { fatalError("not used") }
    }

    /// A one-line text cell for the other columns.
    final class TextCell: NSTableCellView {
        init(alignment: NSTextAlignment) {
            super.init(frame: .zero)
            let field = FileTableView.label()
            field.alignment = alignment
            field.translatesAutoresizingMaskIntoConstraints = false
            addSubview(field)
            textField = field
            NSLayoutConstraint.activate([
                field.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 2),
                field.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -2),
                field.centerYAnchor.constraint(equalTo: centerYAnchor),
            ])
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) { fatalError("not used") }
    }

    static func label(_ field: NSTextField = NSTextField(labelWithString: "")) -> NSTextField {
        field.lineBreakMode = .byTruncatingTail
        field.cell?.usesSingleLineMode = true
        field.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        field.setContentHuggingPriority(.defaultLow, for: .horizontal)
        return field
    }
}

// MARK: - The table

extension FileTableView {
    /// ↩ opens the selected row, Space shows or hides its quick look; a click on the name of
    /// the only selected row renames it (after the double-click interval, so a double click
    /// opens instead). Cut, Copy and Paste of the Edit menu reach it while it has the keyboard;
    /// Esc ends a cut.
    final class FileTable: NSTableView {
        weak var coordinator: Coordinator?
        private var pendingRename: DispatchWorkItem?
        /// A drag of rows started during the current mouse-down (then the click is no rename).
        var startedDrag = false

        /// Plain background below the last row: the rows' own views draw the alternating colours,
        /// so the stripes end with the rows instead of filling the empty area.
        override func drawBackground(inClipRect clipRect: NSRect) {
            backgroundColor.setFill()
            clipRect.fill()
        }

        override func keyDown(with event: NSEvent) {
            let flags = event.modifierFlags.intersection([.command, .shift, .option, .control])
            if (event.keyCode == 36 || event.keyCode == 76), flags.isEmpty {
                // ↩ in the filter field brings the keyboard here: held a moment too long, it must
                // not open the first file as well.
                guard !event.isARepeat else { return }
                coordinator?.activateSelection()
                return
            }
            if event.keyCode == 49, flags.isEmpty {
                coordinator?.toggleQuickLook()
                return
            }
            if event.keyCode == 53, flags.isEmpty, coordinator?.browser.cancelCut() == true { return }
            super.keyDown(with: event)
        }

        /// Behind the palette, until its field has the cursor and keeps these keys itself: the
        /// main menu may not have lost its shortcuts yet. See `SearchField.keepsFileKeys`.
        override func performKeyEquivalent(with event: NSEvent) -> Bool {
            if coordinator?.browser.isBehindPalette == true, !(window?.firstResponder is NSText),
               FileShortcut.matches(event) { return true }
            return super.performKeyEquivalent(with: event)
        }

        @objc func cut(_ sender: Any?) {
            if canCutOrCopy { coordinator?.browser.cut() }
        }

        @objc func copy(_ sender: Any?) {
            if canCutOrCopy { coordinator?.browser.copy() }
        }

        @objc func paste(_ sender: Any?) {
            if canPaste { coordinator?.browser.paste() }
        }

        /// The menu also asks the main window behind the one with the keyboard: a key pressed in an
        /// image's window, say, is not meant for the files.
        private var hasKeyboard: Bool { window?.isKeyWindow == true && window?.firstResponder === self }
        private var canCutOrCopy: Bool { hasKeyboard && coordinator?.browser.canCutOrCopy == true }
        private var canPaste: Bool { hasKeyboard && coordinator?.browser.canPaste == true }

        override func validateUserInterfaceItem(_ item: any NSValidatedUserInterfaceItem) -> Bool {
            switch item.action {
            case #selector(cut(_:)), #selector(copy(_:)): canCutOrCopy
            case #selector(paste(_:)): canPaste
            default: super.validateUserInterfaceItem(item)
            }
        }

        /// Text may have been copied elsewhere in the app meanwhile.
        override func becomeFirstResponder() -> Bool {
            let becomes = super.becomeFirstResponder()
            if becomes { coordinator?.browser.refreshClipboard() }
            return becomes
        }

        override func mouseDown(with event: NSEvent) {
            cancelPendingRename()
            let point = convert(event.locationInWindow, from: nil)
            let row = self.row(at: point)
            let column = self.column(at: point)
            let wasOnlySelection = row >= 0 && selectedRowIndexes == IndexSet(integer: row)
                && window?.firstResponder === self
            startedDrag = false
            super.mouseDown(with: event)

            let flags = event.modifierFlags.intersection([.command, .shift, .option, .control])
            guard event.clickCount == 1, flags.isEmpty, wasOnlySelection, !startedDrag, column >= 0,
                  tableColumns[column].identifier == Column.name.identifier,
                  selectedRowIndexes == IndexSet(integer: row),
                  let cell = view(atColumn: column, row: row, makeIfNecessary: false) as? NSTableCellView,
                  let field = cell.textField,
                  field.frame.contains(cell.convert(point, from: self))
            else { return }
            let work = DispatchWorkItem { [weak self] in
                guard let self, self.selectedRowIndexes == IndexSet(integer: row) else { return }
                self.coordinator?.renameClickedRow(row)
            }
            pendingRename = work
            DispatchQueue.main.asyncAfter(deadline: .now() + NSEvent.doubleClickInterval, execute: work)
        }

        func cancelPendingRename() {
            pendingRename?.cancel()
            pendingRename = nil
        }

        // A click waits for its rename only while the keys go to the table. Once they go to the
        // filter field, the palette, another tab or window, a name field that opens would take
        // them, and what is typed there would become the file's name.

        override func resignFirstResponder() -> Bool {
            let resigns = super.resignFirstResponder()
            if resigns { cancelPendingRename() }
            return resigns
        }

        override func viewWillMove(toWindow newWindow: NSWindow?) {
            super.viewWillMove(toWindow: newWindow)
            cancelPendingRename()
            let center = NotificationCenter.default
            center.removeObserver(self, name: NSWindow.didResignKeyNotification, object: nil)
            if let newWindow {
                center.addObserver(
                    self, selector: #selector(windowResignedKey), name: NSWindow.didResignKeyNotification,
                    object: newWindow)
            }
        }

        @objc private func windowResignedKey(_ notification: Notification) { cancelPendingRename() }
    }
}

// MARK: - Coordinator

extension FileTableView {
    @MainActor
    final class Coordinator: NSObject, NSTableViewDataSource, NSTableViewDelegate, NSTextFieldDelegate, NSMenuDelegate {
        let browser: FileBrowserController
        private weak var table: FileTable?
        /// `session.visibleItems` as last loaded (name order) and the rows in table order.
        private var base: [RemoteItem] = []
        private var rows: [RemoteItem] = []
        private var shown: FileListToken?
        /// The selection last applied to or read from the table.
        private var appliedSelection: Set<RemoteItem.ID> = []
        private var isApplyingSelection = false
        /// The rows shown as cut, by path.
        private var cutPaths: Set<ExactText> = []
        private var editing: Editing?
        private let rowMenu = NSMenu()
        /// The folder row last highlighted as a drop target (its id), nil for the whole table.
        private var validatedDropFolder: RemoteItem.ID?
        private let headerMenu = NSMenu()

        private struct Editing {
            let item: RemoteItem
            let field: NSTextField
        }

        init(browser: FileBrowserController) {
            self.browser = browser
        }

        func makeScrollView() -> NSScrollView {
            let table = FileTable()
            table.coordinator = self
            browser.tableView = table
            for column in Column.allCases {
                let tableColumn = NSTableColumn(identifier: column.identifier)
                tableColumn.title = column.title
                tableColumn.width = column.width
                tableColumn.minWidth = column.minWidth
                tableColumn.sortDescriptorPrototype = NSSortDescriptor(key: column.rawValue, ascending: true)
                if column == .size { tableColumn.headerCell.alignment = .right }
                // "Owner" is off until shown from the header menu. Set before `autosaveName`,
                // which then applies what the user saved.
                tableColumn.isHidden = column == .owner
                table.addTableColumn(tableColumn)
            }
            table.style = .fullWidth
            table.rowHeight = 22
            table.usesAlternatingRowBackgroundColors = true
            table.allowsMultipleSelection = true
            table.allowsColumnReordering = true
            table.allowsColumnResizing = true
            table.columnAutoresizingStyle = .firstColumnOnlyAutoresizingStyle
            table.allowsTypeSelect = true
            table.dataSource = self
            table.delegate = self
            table.target = self
            table.doubleAction = #selector(doubleClicked(_:))
            // Files and folders from Finder are uploaded; rows go out as file promises (copy
            // only; a move inside the table is not offered).
            table.registerForDraggedTypes([.fileURL])
            table.setDraggingSourceOperationMask(.copy, forLocal: false)
            table.setDraggingSourceOperationMask([], forLocal: true)
            rowMenu.delegate = self
            rowMenu.autoenablesItems = false
            table.menu = rowMenu
            headerMenu.delegate = self
            headerMenu.autoenablesItems = false
            table.headerView?.menu = headerMenu
            // Widths, order and hidden columns are remembered between launches.
            // ".v3": column state saved while "Permissions" was hidden by default is ignored, so
            // it shows once for everyone (widths and order reset).
            table.autosaveName = "HostdeckFileTable.v3"
            table.autosaveTableColumns = true
            table.sortDescriptors = [NSSortDescriptor(key: browser.sort.key.rawValue, ascending: browser.sort.ascending)]
            self.table = table

            let scroll = NSScrollView()
            scroll.documentView = table
            scroll.hasVerticalScroller = true
            scroll.hasHorizontalScroller = true
            scroll.autohidesScrollers = true
            scroll.borderType = .noBorder
            return scroll
        }

        // MARK: Updates from SwiftUI

        func update(token: FileListToken, selection: Set<RemoteItem.ID>, pendingEdit: RemoteItem.ID?,
                    cutPaths: Set<ExactText>) {
            // First: also while a name is being edited, and for the rows a reload makes.
            if cutPaths != self.cutPaths {
                self.cutPaths = cutPaths
                showCutRows()
            }
            if token != shown {
                if editing != nil {
                    if token.path == shown?.path {
                        // Same folder: reloading now would close the field; do it when it closes.
                        return
                    }
                    finishEditing(commit: false)
                }
                // `selection` is already empty when the folder changed (it belongs to its folder).
                reload(token, keeping: selection)
            } else if selection != appliedSelection, editing == nil {
                select(selection)
            }
            if let pendingEdit {
                browser.pendingEdit = nil
                // After this update pass, so the row's view exists and focus can move.
                DispatchQueue.main.async { [weak self] in self?.beginEditing(pendingEdit) }
            }
        }

        private func reload(_ token: FileListToken, keeping selection: Set<RemoteItem.ID>) {
            let folderChanged = token.path != shown?.path
            let filterChanged = token.nameFilter != shown?.nameFilter
            shown = token
            base = browser.session.visibleItems
            rows = Self.arrange(base, by: browser.sort)
            table?.reloadData()
            select(selection)
            if folderChanged {
                table?.scrollRowToVisible(0)
            } else if filterChanged, !rows.isEmpty {
                // The old scroll position means nothing in the new rows.
                table?.scrollRowToVisible(table?.selectedRowIndexes.first ?? 0)
            }
        }

        /// Dims the cut rows on screen and brings the others back; the rest are done as they appear.
        private func showCutRows() {
            table?.enumerateAvailableRowViews { rowView, row in
                guard rows.indices.contains(row) else { return }
                for column in 0..<rowView.numberOfColumns {
                    (rowView.view(atColumn: column) as? NSTableCellView).map { showCut($0, rows[row]) }
                }
            }
        }

        private func showCut(_ cell: NSTableCellView, _ item: RemoteItem) {
            let isCut = cutPaths.contains(item.id)
            cell.alphaValue = isCut ? 0.5 : 1
            (cell as? NameCell)?.isCut = isCut
        }

        /// Shows `ids` as the table's selection (those still present) and tells the browser.
        private func select(_ ids: Set<RemoteItem.ID>) {
            guard let table else { return }
            var indexes = IndexSet()
            if !ids.isEmpty {
                for (index, item) in rows.enumerated() where ids.contains(item.id) { indexes.insert(index) }
            }
            isApplyingSelection = true
            table.selectRowIndexes(indexes, byExtendingSelection: false)
            isApplyingSelection = false
            pushSelection()
        }

        private func pushSelection() {
            guard let table, let shown else { return }
            let items = table.selectedRowIndexes.compactMap { rows.indices.contains($0) ? rows[$0] : nil }
            appliedSelection = Set(items.map(\.id))
            browser.setSelection(items, shownAs: shown)
        }

        /// The filter field hands the keyboard over: the first row is selected. With no rows
        /// nothing happens.
        func focusFirstRow() {
            // Text typed just before, whose rows SwiftUI has not asked for yet.
            let current = FileListToken(browser)
            if current != shown, editing == nil { reload(current, keeping: browser.selectedIDs) }
            guard let table, let first = rows.first else { return }
            table.window?.makeFirstResponder(table)
            select([first.id])
            table.scrollRowToVisible(0)
        }

        // MARK: Sorting

        /// `base` is in `Session.visibleItems` order (folders first, then names in Finder order).
        /// Other orders keep folders first and fall back to that order for equal keys.
        static func arrange(_ base: [RemoteItem], by sort: FileSort) -> [RemoteItem] {
            switch (sort.key, sort.ascending) {
            case (.name, true):
                return base
            case (.name, false):
                let folders: [RemoteItem] = base.filter(\.opensAsFolder).reversed()
                let files: [RemoteItem] = base.filter { !$0.opensAsFolder }.reversed()
                return folders + files
            default:
                return base.enumerated().sorted { a, b in
                    if a.element.opensAsFolder != b.element.opensAsFolder { return a.element.opensAsFolder }
                    let order = compare(a.element, b.element, by: sort.key)
                    if order != .orderedSame { return sort.ascending ? order == .orderedAscending : order == .orderedDescending }
                    return a.offset < b.offset
                }.map(\.element)
            }
        }

        private static func compare(_ a: RemoteItem, _ b: RemoteItem, by key: FileSort.Key) -> ComparisonResult {
            func order<T: Comparable>(_ x: T, _ y: T) -> ComparisonResult {
                x < y ? .orderedAscending : (x > y ? .orderedDescending : .orderedSame)
            }
            switch key {
            case .name: return a.name.localizedStandardCompare(b.name)
            case .size: return order(a.size ?? 0, b.size ?? 0)
            case .modified: return order(a.modified ?? .distantPast, b.modified ?? .distantPast)
            case .permissions: return order(a.permissions?.mode ?? 0, b.permissions?.mode ?? 0)
            case .owner:
                let x = ownerText(a), y = ownerText(b)
                return x == y ? .orderedSame : x.localizedStandardCompare(y)
            }
        }

        func tableView(_ tableView: NSTableView, sortDescriptorsDidChange oldDescriptors: [NSSortDescriptor]) {
            guard let descriptor = tableView.sortDescriptors.first,
                  let key = FileSort.Key(rawValue: descriptor.key ?? "") else { return }
            browser.sort = FileSort(key: key, ascending: descriptor.ascending)
            guard shown != nil else { return }
            if editing != nil { finishEditing(commit: true) }
            let selected = appliedSelection
            rows = Self.arrange(base, by: browser.sort)
            tableView.reloadData()
            select(selected)
            if let first = tableView.selectedRowIndexes.first { tableView.scrollRowToVisible(first) }
        }

        // MARK: Data source and cells

        func numberOfRows(in tableView: NSTableView) -> Int { rows.count }

        func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
            guard let tableColumn, let column = Column(rawValue: tableColumn.identifier.rawValue),
                  rows.indices.contains(row) else { return nil }
            let item = rows[row]
            switch column {
            case .name:
                let cell = tableView.makeView(withIdentifier: column.identifier, owner: nil) as? NameCell ?? {
                    let cell = NameCell()
                    cell.identifier = column.identifier
                    return cell
                }()
                configure(cell, item)
                showCut(cell, item)
                return cell
            default:
                let cell = tableView.makeView(withIdentifier: column.identifier, owner: nil) as? TextCell ?? {
                    let cell = TextCell(alignment: column == .size ? .right : .left)
                    cell.identifier = column.identifier
                    return cell
                }()
                configure(cell, column, item)
                showCut(cell, item)
                return cell
            }
        }

        private func configure(_ cell: NameCell, _ item: RemoteItem) {
            guard let field = cell.textField else { return }
            // The cell hosting the open name field is being reused for another row: commit first,
            // so the field never loses its delegate with `isEditing` stuck on.
            if let editing, editing.field === field { finishEditing(commit: true) }
            field.isEditable = false
            field.delegate = nil
            field.stringValue = FileBrowserController.displayName(item.name)
            cell.imageView?.image = Style.icon(for: item)
            switch item.kind {
            case .symlink(let target):
                field.font = Style.italicFont
                cell.badge.isHidden = false
                let broken = target == nil
                field.textColor = broken ? .secondaryLabelColor : .labelColor
                cell.imageView?.alphaValue = broken ? 0.45 : 1
                field.toolTip = broken ? String(localized: "The link points nowhere") : nil
            default:
                field.font = Style.font
                field.textColor = .labelColor
                cell.badge.isHidden = true
                cell.imageView?.alphaValue = 1
                field.toolTip = nil
            }
        }

        private func configure(_ cell: TextCell, _ column: Column, _ item: RemoteItem) {
            guard let field = cell.textField else { return }
            let broken = item.kind == .symlink(target: nil)
            field.textColor = broken ? .tertiaryLabelColor : .secondaryLabelColor
            switch column {
            case .size:
                field.font = Style.font
                if item.opensAsFolder || item.kind == .other {
                    field.stringValue = "—"
                } else {
                    field.stringValue = item.size.map { Style.sizeText(Int64(clamping: $0)) } ?? "—"
                }
            case .modified:
                field.font = Style.font
                field.stringValue = item.modified.map(Style.dateFormatter.string(from:)) ?? "—"
            case .permissions:
                field.font = Style.monospacedFont
                field.stringValue = item.permissions?.symbolic ?? "—"
            case .owner:
                field.font = Style.font
                field.stringValue = Self.ownerText(item).isEmpty ? "—" : Self.ownerText(item)
            case .name:
                break
            }
        }

        static func ownerText(_ item: RemoteItem) -> String {
            switch (item.owner, item.group) {
            case let (owner?, group?): "\(owner):\(group)"
            case let (owner?, nil): owner
            case let (nil, group?): ":\(group)"
            case (nil, nil): ""
            }
        }

        func tableView(_ tableView: NSTableView, typeSelectStringFor tableColumn: NSTableColumn?, row: Int) -> String? {
            guard tableColumn?.identifier == Column.name.identifier, rows.indices.contains(row) else { return nil }
            return FileBrowserController.displayName(rows[row].name)
        }

        /// The row with the open name field scrolled out (its views go back for reuse): commit.
        func tableView(_ tableView: NSTableView, didRemove rowView: NSTableRowView, forRow row: Int) {
            if let editing, editing.field.isDescendant(of: rowView) { finishEditing(commit: true) }
        }

        func tableViewSelectionDidChange(_ notification: Notification) {
            guard !isApplyingSelection else { return }
            table?.cancelPendingRename()
            pushSelection()
        }

        // MARK: Drag and drop

        /// Each row goes out as a file promise (see `FileDragSupport`), only while connected.
        func tableView(_ tableView: NSTableView, pasteboardWriterForRow row: Int) -> (any NSPasteboardWriting)? {
            guard editing == nil, browser.session.state == .connected, rows.indices.contains(row) else { return nil }
            return FileDragSupport.promise(for: rows[row], transfers: browser.session.transfers)
        }

        func tableView(
            _ tableView: NSTableView, draggingSession session: NSDraggingSession,
            willBeginAt screenPoint: NSPoint, forRowIndexes rowIndexes: IndexSet
        ) {
            table?.cancelPendingRename()
            table?.startedDrag = true
        }

        /// Onto a folder row (or a link to one): that row is highlighted and the files go into
        /// it. Anywhere else the whole table is the target: the shown folder.
        func tableView(
            _ tableView: NSTableView, validateDrop info: any NSDraggingInfo,
            proposedRow row: Int, proposedDropOperation dropOperation: NSTableView.DropOperation
        ) -> NSDragOperation {
            guard accepts(info) else { return [] }
            if dropOperation == .on, let folder = folderRow(row) {
                validatedDropFolder = folder.id
                return .copy
            }
            validatedDropFolder = nil
            tableView.setDropRow(-1, dropOperation: .on)
            return .copy
        }

        func tableView(
            _ tableView: NSTableView, acceptDrop info: any NSDraggingInfo,
            row: Int, dropOperation: NSTableView.DropOperation
        ) -> Bool {
            guard accepts(info) else { return false }
            let urls = FileDragSupport.fileURLs(on: info.draggingPasteboard)
            guard !urls.isEmpty else { return false }
            // The rows may have been reloaded since the drop was validated: only the folder that
            // was highlighted is a target, anything else goes to the shown folder.
            let target = dropOperation == .on ? folderRow(row) : nil
            let folder = target.flatMap { $0.id == validatedDropFolder ? $0.path : nil } ?? browser.session.path
            validatedDropFolder = nil
            browser.upload(urls, to: folder)
            return true
        }

        /// Files from outside the table (not our own rows) while the tab can take them.
        private func accepts(_ info: any NSDraggingInfo) -> Bool {
            guard browser.canAcceptDrop else { return false }
            if let source = info.draggingSource as AnyObject?, source === table { return false }
            return FileDragSupport.hasFileURLs(info.draggingPasteboard)
        }

        private func folderRow(_ row: Int) -> RemoteItem? {
            guard rows.indices.contains(row), rows[row].opensAsFolder else { return nil }
            return rows[row]
        }

        // MARK: Opening

        @objc func doubleClicked(_ sender: NSTableView) {
            table?.cancelPendingRename()
            let row = sender.clickedRow
            guard rows.indices.contains(row), editing == nil else { return }
            browser.activate(rows[row])
        }

        func activateSelection() {
            guard let table, editing == nil, table.selectedRowIndexes.count == 1,
                  let row = table.selectedRowIndexes.first, rows.indices.contains(row) else { return }
            browser.activate(rows[row])
        }

        func toggleQuickLook() {
            guard editing == nil else { return }
            browser.toggleQuickLook()
        }

        // MARK: Inline rename

        /// The second click of a slow double click on a name. Opened at once, not through
        /// `pendingEdit`: the keyboard could move elsewhere before that is seen.
        func renameClickedRow(_ row: Int) {
            guard browser.canRename, rows.indices.contains(row) else { return }
            beginEditing(rows[row].id)
        }

        private func beginEditing(_ id: RemoteItem.ID) {
            guard editing == nil, let table, browser.session.state == .connected,
                  let row = rows.firstIndex(where: { $0.id == id }) else { return }
            select([id])
            table.scrollRowToVisible(row)
            let column = table.column(withIdentifier: Column.name.identifier)
            guard column >= 0,
                  let cell = table.view(atColumn: column, row: row, makeIfNecessary: true) as? NameCell,
                  let field = cell.textField else { return }
            let item = rows[row]
            editing = Editing(item: item, field: field)
            browser.isEditing = true
            field.font = Style.font
            field.textColor = .labelColor
            // As a row that is not cut: neither pale nor read as cut while its name is typed.
            cell.alphaValue = 1
            cell.isCut = false
            cell.badge.isHidden = true
            field.isEditable = true
            field.delegate = self
            table.window?.makeFirstResponder(field)
            // Like Finder: the name without its extension is selected.
            if let editor = field.currentEditor() {
                let shown = field.stringValue as NSString
                let stem = item.opensAsFolder || item.name.hasPrefix(".")
                    ? shown.length : (shown.deletingPathExtension as NSString).length
                editor.selectedRange = NSRange(location: 0, length: stem)
            }
        }

        func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
            guard let editing, control === editing.field else { return false }
            switch selector {
            case #selector(NSResponder.cancelOperation(_:)):
                finishEditing(commit: false)
                return true
            case #selector(NSResponder.insertNewline(_:)):
                finishEditing(commit: true)
                return true
            default:
                return false
            }
        }

        /// Focus moved away (a click elsewhere, Tab): that commits, like Finder.
        func controlTextDidEndEditing(_ notification: Notification) {
            guard let editing, (notification.object as? NSTextField) === editing.field else { return }
            finishEditing(commit: true)
        }

        /// Closes the inline field. Return / focus loss commit; Esc does not. Empty or unchanged
        /// text changes nothing.
        func finishEditing(commit: Bool) {
            guard let state = editing else { return }
            editing = nil
            let typed = state.field.stringValue
            state.field.isEditable = false
            state.field.delegate = nil
            if state.field.currentEditor() != nil {
                state.field.abortEditing()
                state.field.stringValue = typed
                table?.window?.makeFirstResponder(table)
            }
            browser.isEditing = false
            let started = commit && browser.commitRename(state.item, to: typed, in: shown?.path.text ?? "")
            // Deferred: this may run inside the table's own callbacks (cell reuse, row removal),
            // where reloading rows is not safe.
            DispatchQueue.main.async { [weak self] in
                guard let self, let table = self.table, self.editing == nil else { return }
                if !started, let row = self.rows.firstIndex(where: { $0.id == state.item.id }) {
                    let column = table.column(withIdentifier: Column.name.identifier)
                    if column >= 0 { table.reloadData(forRowIndexes: [row], columnIndexes: [column]) }
                }
                // A listing that arrived while the field was open.
                let current = FileListToken(self.browser)
                if current != self.shown { self.reload(current, keeping: self.browser.selectedIDs) }
            }
        }

        // MARK: Menus

        func menuNeedsUpdate(_ menu: NSMenu) {
            menu.removeAllItems()
            if menu === headerMenu {
                buildHeaderMenu(menu)
                return
            }
            guard let table, editing == nil else { return }
            let row = table.clickedRow
            if rows.indices.contains(row) {
                if !table.selectedRowIndexes.contains(row) { select([rows[row].id]) }
                buildItemMenu(menu)
            } else {
                if !table.selectedRowIndexes.isEmpty { select([]) }
                buildFolderMenu(menu)
            }
        }

        private func buildItemMenu(_ menu: NSMenu) {
            let browser = browser
            let items = browser.selectedItems
            if items.count == 1, items[0].opensAsFolder {
                menu.addItem(action(String(localized: "Open"), enabled: browser.session.state == .connected) { browser.activate(items[0]) })
                let folder = items[0].path
                menu.addItem(terminalItem(folder))
                menu.addItem(.separator())
            } else if browser.canQuickLook {
                menu.addItem(action(String(localized: "Quick Look"), enabled: true) { browser.quickLook() })
                if let item = browser.openWithTarget {
                    let openWith = NSMenuItem(title: String(localized: "Open With"), action: nil, keyEquivalent: "")
                    openWith.submenu = OpenWithMenu.menu(for: item, preferred: browser.preferredEditor) { app in browser.openInEditor(app: app) }
                    menu.addItem(openWith)
                }
                menu.addItem(.separator())
            }
            menu.addItem(action(String(localized: "Cut"), key: "x", enabled: browser.canCutOrCopy) { browser.cut() })
            menu.addItem(action(String(localized: "Copy"), key: "c", enabled: browser.canCutOrCopy) { browser.copy() })
            menu.addItem(pasteItem())
            menu.addItem(.separator())
            menu.addItem(action(browser.renameTitle, enabled: browser.canRenameSelection) { browser.renameSelection() })
            menu.addItem(action(String(localized: "Permissions…"), key: "i", enabled: browser.canShowPermissions) { browser.showPermissions() })
            menu.addItem(action(String(localized: "Copy Path"), key: "c", modifiers: [.command, .option], enabled: browser.canCopyPath) {
                browser.copyPath()
            })
            if let snippets = snippetItem() {
                menu.addItem(.separator())
                menu.addItem(snippets)
            }
            menu.addItem(.separator())
            menu.addItem(action(String(localized: "Download To…"), key: "d", modifiers: [.command, .shift], enabled: browser.canDownload) {
                browser.chooseFolderAndDownload()
            })
            menu.addItem(syncItem())
            menu.addItem(.separator())
            menu.addItem(action(String(localized: "New Folder"), key: "n", modifiers: [.command, .shift], enabled: browser.canOperate) {
                browser.newFolder()
            })
            menu.addItem(action(String(localized: "New File"), key: "n", modifiers: [.command, .option], enabled: browser.canOperate) {
                browser.newFile()
            })
            menu.addItem(.separator())
            menu.addItem(action(String(localized: "Delete"), key: "\u{8}", enabled: browser.canDelete) { browser.requestDelete() })
        }

        private func buildFolderMenu(_ menu: NSMenu) {
            let browser = browser
            menu.addItem(pasteItem())
            menu.addItem(.separator())
            menu.addItem(action(String(localized: "New Folder"), key: "n", modifiers: [.command, .shift], enabled: browser.canOperate) {
                browser.newFolder()
            })
            menu.addItem(action(String(localized: "New File"), key: "n", modifiers: [.command, .option], enabled: browser.canOperate) {
                browser.newFile()
            })
            menu.addItem(action(String(localized: "Upload Here…"), key: "u", modifiers: [.command, .shift], enabled: browser.canUpload) {
                browser.chooseAndUpload()
            })
            menu.addItem(syncItem())
            menu.addItem(.separator())
            menu.addItem(action(String(localized: "Copy Path"), key: "c", modifiers: [.command, .option], enabled: browser.canCopyPath) {
                browser.copyPath()
            })
            menu.addItem(action(String(localized: "Go to Folder…"), key: "g", modifiers: [.command, .shift], enabled: browser.canOperate) {
                browser.goToFolder()
            })
            let folder = browser.session.path
            menu.addItem(terminalItem(folder))
            menu.addItem(.separator())
            let hidden = action(String(localized: "Show Hidden Files"), key: ".", modifiers: [.command, .shift], enabled: true) {
                browser.toggleHidden()
            }
            hidden.state = browser.session.showHidden ? .on : .off
            menu.addItem(hidden)
            menu.addItem(action(String(localized: "Refresh"), key: "r", enabled: browser.canOperate) { browser.refresh() })
        }

        /// The folder of the row, or the one shown now.
        private func syncItem() -> NSMenuItem {
            let browser = browser
            return action(String(localized: "Synchronize Folders…"), enabled: browser.canOperate) { browser.synchronizeFolders() }
        }

        /// Into the folder shown now, also from a folder's row.
        private func pasteItem() -> NSMenuItem {
            let browser = browser, folder = browser.session.path
            return action(String(localized: "Paste"), key: "v", enabled: browser.canPaste) { browser.paste(into: folder) }
        }

        private func buildHeaderMenu(_ menu: NSMenu) {
            guard let table else { return }
            for column in Column.allCases where column.isHideable {
                let index = table.column(withIdentifier: column.identifier)
                guard index >= 0 else { continue }
                let tableColumn = table.tableColumns[index]
                let item = action(column.title, enabled: true) { tableColumn.isHidden.toggle() }
                item.state = tableColumn.isHidden ? .off : .on
                menu.addItem(item)
            }
        }

        /// "Run Snippet ▸" with the tab's snippets that use `{selection}`; nil (no item) when
        /// there are none, which is always so on an FTP tab.
        private func snippetItem() -> NSMenuItem? {
            let browser = browser
            let snippets = browser.selectionSnippets
            guard !snippets.isEmpty else { return nil }
            let item = NSMenuItem(title: String(localized: "Run Snippet"), action: nil, keyEquivalent: "")
            let submenu = NSMenu()
            submenu.autoenablesItems = false
            for snippet in snippets {
                let title = snippet.name.isEmpty ? String(localized: "Untitled Snippet") : snippet.name
                submenu.addItem(action(title, enabled: browser.canRunSnippet) { browser.runSnippet(snippet) })
            }
            item.submenu = submenu
            item.isEnabled = browser.canRunSnippet
            return item
        }

        /// "Open in Terminal" `folder`; off on an FTP tab, with the reason as its tooltip.
        private func terminalItem(_ folder: String) -> NSMenuItem {
            let browser = browser
            let item = action(String(localized: "Open in Terminal"), enabled: browser.canOpenInTerminal) {
                browser.openInTerminal(folder)
            }
            if !browser.session.server.proto.supportsTerminal { item.toolTip = ServerProtocol.terminalUnsupportedReason }
            return item
        }

        private func action(
            _ title: String, key: String = "", modifiers: NSEvent.ModifierFlags = .command,
            enabled: Bool, perform: @escaping @MainActor () -> Void
        ) -> NSMenuItem {
            let item = NSMenuItem(title: title, action: #selector(performMenuAction(_:)), keyEquivalent: key)
            item.keyEquivalentModifierMask = key.isEmpty ? [] : modifiers
            item.target = self
            item.isEnabled = enabled
            item.representedObject = MenuAction(perform)
            return item
        }

        @objc private func performMenuAction(_ sender: NSMenuItem) {
            (sender.representedObject as? MenuAction)?.perform()
        }
    }

    /// A context menu item's closure.
    final class MenuAction: NSObject {
        let perform: @MainActor () -> Void
        init(_ perform: @escaping @MainActor () -> Void) { self.perform = perform }
    }
}
