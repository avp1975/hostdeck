import AppKit
import HostdeckCore
import Observation

/// How the file table is sorted (a view concern: `Session` lists in name order).
struct FileSort: Equatable {
    enum Key: String {
        case name, size, modified, permissions, owner
    }

    var key: Key
    var ascending: Bool

    static let `default` = FileSort(key: .name, ascending: true)
}

/// One tab's file panel: selection, inline editing, the delete confirmation and every file
/// action. The menu commands, the context menus and the toolbar all call into it.
///
/// Everything acts on `session.path`, the folder the table shows, even while another folder
/// is loading: the selection belongs to the folder it was made in and is empty for any other.
@MainActor @Observable
final class FileBrowserController {
    let session: Session
    @ObservationIgnored private weak var model: AppModel?

    /// Selected items, in table order, and the folder they were selected in.
    private var selection: [RemoteItem] = []
    private var selectionFolder = ""
    /// The filter text the selected rows were shown under. It only saves narrowing them again, so
    /// a change of it alone is nothing to observe.
    @ObservationIgnored private var selectionFilter = ""
    /// The selection narrowed to the rows shown under `filter`. The menus, the toolbar and the
    /// status line ask for it dozens of times before the table has reloaded.
    @ObservationIgnored private var narrowed: (filter: String, items: [RemoteItem])?
    /// A row to start inline editing on (after "New Folder" or "Rename"); the table clears it.
    var pendingEdit: String?
    /// An inline name field is open: commands stay off so ⌘⌫ etc. go to the text, not the files.
    var isEditing = false
    /// The cursor is in the filter field: the file commands stay on, but their shortcuts are
    /// off, so ⌘⌫, ⌘↑ … edit the text there and never act on the files.
    var filterHasKeyboard = false
    /// Waiting for "Delete" / "Cancel".
    private(set) var pendingDelete: DeleteRequest?
    /// Bumped to make the table reload its rows (e.g. to show the old name after a failed rename).
    private(set) var reloadRequest = 0
    var sort = FileSort.default
    /// The transfer list (popover of the toolbar indicator) is open.
    var isShowingTransfers = false
    /// The port forward list (popover of the toolbar indicator) is open.
    var isShowingForwards = false
    /// "Port Forwarding…" was chosen while the tab has no rules: the indicator is in the toolbar
    /// for its list to hang from, and opens it as it appears.
    private(set) var revealsForwards = false
    /// Finished jobs the user has seen in the transfer list.
    private var seenJobs: Set<UUID> = []

    struct DeleteRequest {
        let items: [RemoteItem]
        let folder: String
    }

    init(session: Session, model: AppModel) {
        self.session = session
        self.model = model
    }

    // MARK: Selection

    /// The selection, if it was made in the shown folder. Never an item the name filter hides,
    /// even before the table has reloaded its rows: whatever acts on the selection must not touch
    /// a file that is out of sight.
    var selectedItems: [RemoteItem] {
        guard selectionFolder == session.path else { return [] }
        let filter = session.nameFilter
        let selection = selection
        guard selectionFilter != filter, !selection.isEmpty else { return selection }
        if let narrowed, narrowed.filter == filter { return narrowed.items }
        let shown = Set(session.visibleItems.map(\.id))
        let items = selection.filter { shown.contains($0.id) }
        narrowed = (filter, items)
        return items
    }
    var selectedIDs: Set<String> { Set(selectedItems.map(\.id)) }

    /// `items` are rows shown for `folder` under `filter`.
    func setSelection(_ items: [RemoteItem], in folder: String, filter: String) {
        selectionFilter = filter
        narrowed = nil
        // The table reports after every reload, mostly the rows it had: setting them again would
        // have the whole panel drawn twice for each letter typed into the filter.
        if selection != items { selection = items }
        if selectionFolder != folder { selectionFolder = folder }
    }

    /// Selects an item just made or renamed, unless it is out of sight. Returns whether it is shown.
    @discardableResult
    private func selectIfShown(_ item: RemoteItem) -> Bool {
        let isShown = session.visibleItems.contains { $0.id == item.id }
        setSelection(isShown ? [item] : [], in: session.path, filter: session.nameFilter)
        return isShown
    }

    private var single: RemoteItem? {
        let items = selectedItems
        return items.count == 1 ? items[0] : nil
    }

    // MARK: What is allowed now

    /// The shown folder can be changed: connected, nothing being typed, no sheet or prompt up.
    var canOperate: Bool {
        session.state == .connected && !session.path.isEmpty && !isEditing
            && !(model?.isPresentingSheet ?? true)
    }

    var canRename: Bool { canOperate && single != nil }
    var canDelete: Bool { canOperate && !selectedItems.isEmpty }
    /// Needs one selected item that is not a symbolic link: a link's listed mode is its own
    /// (lstat, usually 0777), while SFTP SETSTAT follows the link and would change the target,
    /// possibly outside this folder. Links in a wider selection are left unchanged.
    var canShowPermissions: Bool {
        canOperate && selectedItems.contains { !$0.isSymbolicLink }
    }
    var canCopyPath: Bool { !session.path.isEmpty && !isEditing }
    var canGoBack: Bool { canOperate && session.history.canGoBack }
    var canGoForward: Bool { canOperate && session.history.canGoForward }
    var canGoUp: Bool { canOperate && session.path != "/" }
    var canOpenInTerminal: Bool { canOperate && session.server.proto.supportsTerminal }
    /// "Upload…" (⇧⌘U) into the shown folder.
    var canUpload: Bool { canOperate }
    /// "Download To…" (⇧⌘D) the selection.
    var canDownload: Bool { canOperate && !selectedItems.isEmpty }
    /// Files dragged from Finder can be dropped: connected, a folder shown, no sheet or prompt
    /// up (an inline rename may be open: the reload after the upload waits for it).
    var canAcceptDrop: Bool {
        session.state == .connected && !session.path.isEmpty && !(model?.isPresentingSheet ?? true)
    }
    /// The terminal has the keyboard (it is focused, or it fills the tab): the file menu
    /// commands and their shortcuts are off, so ⌘⌫, ⌘R, ⌘[ … go to the terminal and never
    /// act on a selection the user is not looking at.
    var terminalOwnsKeyboard: Bool {
        session.terminalVisible && (session.terminalMaximized || session.terminalFocused)
    }

    /// The search palette is over the files.
    var isBehindPalette: Bool { model?.isPaletteShown ?? false }

    /// The table view, so focus can come back to it (e.g. when the terminal is hidden).
    @ObservationIgnored weak var tableView: NSTableView?

    func focusTable() {
        guard let tableView else { return }
        tableView.window?.makeFirstResponder(tableView)
    }

    /// ↓ or ↩ in the filter field: the keyboard goes to the table, on its first row. With no
    /// rows it stays in the field.
    func focusFirstRow() {
        (tableView as? FileTableView.FileTable)?.coordinator?.focusFirstRow()
    }

    /// The field of the path line, so that ⌘F can put the cursor there at once.
    @ObservationIgnored weak var filterField: NSSearchField?
    /// ⌘F came while the field was not on screen: it takes the cursor as it appears.
    @ObservationIgnored private var focusesFilterOnAppear = false

    /// "Filter Files": the cursor goes into the filter field, with its text selected. Not a
    /// moment later, through a SwiftUI update: the keys typed next would still go to the table.
    func focusFilter() {
        if let filterField, let window = filterField.window {
            window.makeFirstResponder(filterField)
        } else {
            focusesFilterOnAppear = true
        }
    }

    func takeFilterFocusOnAppear() -> Bool {
        defer { focusesFilterOnAppear = false }
        return focusesFilterOnAppear
    }

    // MARK: Navigation

    func open(_ path: String) {
        navigate { (session: Session) async throws(RemoteError) in try await session.open(path) }
    }

    func goUp() {
        guard canGoUp else { return }
        navigate { (session: Session) async throws(RemoteError) in try await session.up() }
    }

    func goBack() {
        guard canGoBack else { return }
        navigate { (session: Session) async throws(RemoteError) in try await session.back() }
    }

    func goForward() {
        guard canGoForward else { return }
        navigate { (session: Session) async throws(RemoteError) in try await session.forward() }
    }

    func refresh() {
        guard canOperate else { return }
        navigate { (session: Session) async throws(RemoteError) in try await session.refresh() }
    }

    func toggleHidden() {
        session.showHidden.toggle()
    }

    /// ↩ or a double click: a folder (or a link to one) opens; a broken link says it is gone;
    /// a file opens in its quick-look window, which takes the keyboard (to edit right away).
    func activate(_ item: RemoteItem) {
        if item.opensAsFolder {
            open(item.path)
        } else if case .symlink(target: nil) = item.kind {
            report(.notFound(path: item.path), String(localized: "Could not open"))
        } else {
            model?.quickLooks.show(item, in: session, makeKey: true)
        }
    }

    /// The one selected item is a file (or a link to one) that quick look can show.
    var canQuickLook: Bool {
        guard !isEditing, !(model?.isPresentingSheet ?? true), let item = single, !item.opensAsFolder else { return false }
        if case .symlink(target: nil) = item.kind { return false }
        return true
    }

    /// Space in the table: opens the selected file's window without taking the keyboard, or
    /// closes it when it is already in front and unchanged (like Quick Look).
    func toggleQuickLook() {
        guard canQuickLook, let item = single else {
            NSSound.beep()
            return
        }
        model?.quickLooks.toggle(item, in: session, over: tableView?.window)
    }

    /// "Quick Look" in the menu: opens (or brings forward) the selected file's window.
    func quickLook() {
        guard canQuickLook, let item = single else { return }
        model?.quickLooks.show(item, in: session, makeKey: true)
    }

    /// "Open With" / ⌥⌘↓: the one selected file (not a folder or a broken link), connected.
    var openWithTarget: RemoteItem? {
        guard canQuickLook, session.state == .connected else { return nil }
        return single
    }

    var canOpenInEditor: Bool { openWithTarget != nil }

    /// Opens the selected file in `app` (nil = the default one) through a private copy that is
    /// uploaded back on every save.
    func openInEditor(app: URL?) {
        guard let item = openWithTarget else { return }
        model?.openInEditor(item, in: session, app: app)
    }

    /// The editor chosen in the settings, if any: what "default" means in "Open With".
    var preferredEditor: URL? { model?.preferences.openWithAppURL }

    /// "Other…": an app chosen in /Applications.
    func openInOtherApp() {
        guard let item = openWithTarget, let app = OpenWithMenu.chooseOtherApp() else { return }
        model?.openInEditor(item, in: session, app: app)
    }

    func goToFolder() {
        guard canOperate else { return }
        model?.sheet = .goToFolder(GoToFolderRequest(session: session))
    }

    private func navigate(_ action: @escaping @MainActor (Session) async throws(RemoteError) -> Void) {
        let session = session
        Task {
            do throws(RemoteError) {
                try await action(session)
            } catch {
                report(error, String(localized: "Could not open the folder"))
            }
        }
    }

    // MARK: Operations

    /// ⇧⌘N: "New Folder" ("New Folder 2", …), then its name is edited in place.
    func newFolder() {
        guard canOperate else { return }
        let folder = session.path
        let filter = session.nameFilter
        let name = UniqueName.next(for: String(localized: "New Folder"), existing: Set(session.items.map(\.name)))
        Task {
            do throws(RemoteError) {
                try await session.mkdir(name)
                editNameOfCreated(name, in: folder, filterBefore: filter)
            } catch {
                report(error, String(localized: "Could not create the folder"))
            }
        }
    }

    /// ⌥⌘N: an empty "untitled.txt" ("untitled 2.txt", …), then its name is edited in place. The
    /// file is not opened. The base name is plain ASCII so it is valid on any server encoding.
    func newFile() {
        guard canOperate else { return }
        let folder = session.path
        let filter = session.nameFilter
        let name = UniqueName.next(for: "untitled.txt", existing: Set(session.items.map(\.name)))
        Task {
            do throws(RemoteError) {
                try await session.createFile(name)
                editNameOfCreated(name, in: folder, filterBefore: filter)
            } catch {
                report(error, String(localized: "Could not create the file"))
            }
        }
    }

    /// Selects the item just made and opens its name for editing. The name filter it was made
    /// under is cleared: it would hide the new row, now or as soon as it has its real name. Text
    /// typed while the server was answering stays, unless it hides the row.
    private func editNameOfCreated(_ name: String, in folder: String, filterBefore filter: String) {
        let id = RemotePath.join(folder, name)
        guard session.path == folder, let created = session.items.first(where: { $0.id == id }) else { return }
        if session.nameFilter == filter { session.nameFilter = "" } else { session.clearFilter(ifItHides: name) }
        if selectIfShown(created) { pendingEdit = id }
    }

    func beginRename() {
        guard canRename, let item = single else { return }
        pendingEdit = item.id
    }

    /// The inline field closed with `typed`. Returns whether a rename was started; if not, the
    /// table shows the old name again.
    func commitRename(_ item: RemoteItem, to typed: String, in folder: String) -> Bool {
        guard folder == session.path, session.state == .connected else { return false }
        let name = Self.name(fromDisplayed: typed, original: item.name)
        guard !name.isEmpty, name != item.name else { return false }
        if name.contains("/") {
            model?.alert = AppAlert(title: String(localized: "Invalid name"), message: String(localized: "A name cannot contain /"))
            return false
        }
        if name == "." || name == ".." {
            model?.alert = AppAlert(title: String(localized: "Invalid name"), message: String(localized: "The names “.” and “..” are reserved by the system."))
            return false
        }
        let filter = session.nameFilter
        Task {
            do throws(RemoteError) {
                try await session.rename(item, to: name)
                let id = RemotePath.join(folder, name)
                if session.path == folder, let renamed = session.items.first(where: { $0.id == id }) {
                    // Text typed into the filter while the server was answering stays.
                    if session.nameFilter == filter { session.clearFilter(ifItHides: name) }
                    selectIfShown(renamed)
                }
            } catch {
                reloadRequest += 1
                report(error, String(localized: "Could not rename"))
            }
        }
        return true
    }

    /// ⌘⌫: asks first (there is no trash on a server).
    func requestDelete() {
        guard canDelete else { return }
        pendingDelete = DeleteRequest(items: selectedItems, folder: session.path)
    }

    func cancelDelete() {
        pendingDelete = nil
    }

    func confirmDelete(_ request: DeleteRequest) {
        pendingDelete = nil
        guard request.folder == session.path else {
            // A navigation finished while the dialog was open: the rows on screen are different now.
            model?.alert = AppAlert(
                title: String(localized: "Deletion cancelled"),
                message: String(localized: "The shown folder changed while the dialog was open. Select the items again."))
            return
        }
        Task {
            do throws(RemoteError) {
                try await session.delete(request.items)
            } catch {
                // `.stoppedAt` names the item it stopped at; the list is already refreshed.
                report(error, String(localized: "Could not delete"))
            }
        }
    }

    func showPermissions() {
        guard canShowPermissions else { return }
        model?.sheet = .permissions(PermissionsRequest(session: session, items: selectedItems))
    }

    /// ⌥⌘C: the selected paths, one per line; with nothing selected, the shown folder.
    func copyPath() {
        guard canCopyPath else { return }
        let paths = selectedItems.map(\.path)
        let text = paths.isEmpty ? session.path : paths.joined(separator: "\n")
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }

    /// "Open in Terminal" on a folder (see `AppModel.openInTerminal`).
    func openInTerminal(_ folder: String) {
        guard canOpenInTerminal else { return }
        model?.openInTerminal(folder, in: session)
    }

    /// "Run Snippet" in the context menu: the tab's snippets that use `{selection}` (none on
    /// an FTP tab).
    var selectionSnippets: [Snippet] { model?.selectionSnippets(in: session) ?? [] }
    var canRunSnippet: Bool { canOperate && !selectedItems.isEmpty && session.server.proto.supportsTerminal }

    /// Runs `snippet` on the selection in this tab's terminal (see `AppModel.runSnippet`).
    func runSnippet(_ snippet: Snippet) {
        // A connection lost while the menu was open goes through: the model reports it.
        guard canRunSnippet || session.state != .connected else { return }
        model?.runSnippet(snippet, in: session)
    }

    // MARK: Transfers

    /// ⇧⌘U, the toolbar, "Upload Here…": files and folders chosen on the Mac go into the
    /// shown folder.
    func chooseAndUpload() {
        guard canUpload else { return }
        let folder = session.path
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = true
        panel.canCreateDirectories = false
        panel.prompt = String(localized: "Upload")
        panel.message = String(localized: "Choose files and folders to upload to \(folder)")
        guard panel.runModal() == .OK, !panel.urls.isEmpty else { return }
        upload(panel.urls, to: folder)
    }

    /// Starts an upload (also from a drop). Uploading into the shown folder reloads it once,
    /// when the whole job is over.
    func upload(_ urls: [URL], to folder: String) {
        guard !urls.isEmpty, !folder.isEmpty else { return }
        follow(session.transfers.upload(urls, to: folder), refreshing: folder)
    }

    /// ⇧⌘D, "Download To…": the selection goes into a folder chosen on the Mac.
    func chooseFolderAndDownload() {
        guard canDownload else { return }
        let items = selectedItems
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        panel.canCreateDirectories = true
        panel.prompt = String(localized: "Download")
        panel.message = items.count == 1
            ? String(localized: "Choose a folder for “\(Self.displayName(items[0].name))”")
            : String(localized: "Choose a folder for \(items.count) items")
        guard panel.runModal() == .OK, let url = panel.url else { return }
        follow(session.transfers.download(items, to: url), refreshing: nil)
    }

    /// The toolbar has the port forward indicator: the tab has rules, or its list is open.
    /// Forwards ride on the SSH connection, so FTP tabs never have it.
    var showsForwards: Bool {
        session.server.proto.supportsTerminal
            && (!session.forwards.isEmpty || isShowingForwards || revealsForwards)
    }

    /// The menu's "Port Forwarding…".
    func showForwards() {
        if showsForwards { isShowingForwards = true } else { revealsForwards = true }
    }

    /// The indicator appeared in the toolbar.
    func forwardsIndicatorAppeared() {
        guard revealsForwards else { return }
        revealsForwards = false
        isShowingForwards = true
    }

    /// Something to show in the toolbar: a job runs, the list is open, or a job finished that
    /// the user has not seen in the list yet.
    var showsTransfers: Bool {
        let transfers = session.transfers
        return isShowingTransfers || transfers.activeCount > 0
            || transfers.jobs.contains { !$0.isActive && !seenJobs.contains($0.id) }
    }

    /// An unseen finished job failed or left files out (the indicator turns red).
    var hasUnseenFailure: Bool {
        session.transfers.jobs.contains { job in
            !job.isActive && !seenJobs.contains(job.id) && Self.isIncomplete(job)
        }
    }

    func markTransfersSeen() {
        seenJobs.formUnion(session.transfers.jobs.filter { !$0.isActive }.map(\.id))
    }

    /// Waits for the job's end: reloads `folder` if it is still the one shown (superseding a
    /// load of the same folder already in flight, which may predate the last files; a load of
    /// another folder is left alone), and hints at the transfer list if it did not complete.
    /// A whole-job error is not an alert: it is the red line in the list.
    private func follow(_ job: TransferJob, refreshing folder: String?) {
        let session = session
        Task { [weak self] in
            await job.waitUntilDone()
            if let folder, session.path == folder, session.loadingPath == nil || session.loadingPath == folder,
               session.state == .connected {
                try? await session.refresh()
            }
            guard let self, let model = self.model, Self.isIncomplete(job),
                  model.shownSession === session else { return }
            model.showHint(String(localized: "The transfer did not complete — see the transfers list"), systemImage: "exclamationmark.triangle")
        }
    }

    private static func isIncomplete(_ job: TransferJob) -> Bool {
        switch job.state {
        case .failed: true
        case .finished: !job.errors.isEmpty  // rule-based skips ("Skipped: …") are informational
        case .preparing, .running, .cancelled: false
        }
    }

    // MARK: Helpers

    private func report(_ error: RemoteError, _ title: String) {
        if case .cancelled = error { return } // superseded by a newer load: not a failure
        // One main-queue hop: an error that comes right after "Delete" (e.g. `.stoppedAt`) must
        // not be set while the confirmation dialog is still being dismissed, or SwiftUI may drop it.
        let alert = AppAlert(title: title, message: error.userMessage)
        DispatchQueue.main.async { [weak model] in model?.alert = alert }
    }

    /// A name as the table shows it: one line, a line break as `⏎`.
    static func displayName(_ name: String) -> String {
        guard name.contains(where: \.isNewline) else { return name }
        return String(name.map { $0.isNewline ? "⏎" : $0 })
    }

    /// The real name for what was typed in the inline field. Unchanged text keeps the original
    /// (which may contain line breaks); in a name that had line breaks, `⏎` stands for one.
    static func name(fromDisplayed typed: String, original: String) -> String {
        if typed == displayName(original) { return original }
        guard original.contains(where: \.isNewline) else { return typed }
        return typed.replacingOccurrences(of: "⏎", with: "\n")
    }
}
