import AppKit
import HostdeckCore
import HostdeckEditor
import HostdeckSSH
import HostdeckTerminal
import Observation
import SwiftUI

/// The app's single model: saved servers, open sessions, prompts and what the window shows.
@MainActor @Observable
final class AppModel {
    enum SidebarItem: Hashable {
        /// The "Servers" row: the saved servers' screen.
        case connect
        case session(UUID)
    }

    /// How an open tab's server compares with the catalog.
    enum ServerFreshness {
        case current
        /// The saved server was edited; the tab still has the old copy.
        case edited(Server)
        /// The saved server was deleted.
        case deleted
    }

    enum SaveOutcome {
        case saved
        /// The server was saved; only writing the password to Keychain failed.
        case savedWithoutPassword(String)
        case failed(String)
    }

    let manager: SessionManager
    /// The settings window's values; `manager.showHiddenByDefault` follows `showHiddenFiles`.
    let preferences = Preferences()
    /// When each saved server was last connected to.
    let recentServers = RecentServers()
    /// The last folders shown for each saved server.
    let recentFolders = RecentFolders()
    /// What each folder of a saved server was last synchronized with.
    let syncPairs = SyncPairs()
    let prompts: PromptCenter
    /// FTPS certificates the user chose to trust ("Trust"), per `host:port`.
    let certificates: CertificateTrustStore
    /// Quick-look and editor windows of remote files (Space, ↩), one per file.
    let quickLooks = QuickLookWindows()
    /// The pasteboard as the file lists use it, and what is cut or copied there.
    let filePasteboard: SystemFilePasteboard
    let clipboard: FileClipboard
    /// Command snippets (Settings → Snippets), in `snippets.json` next to `servers.json`.
    let snippetStore = SnippetStore(directory: ServerStore.defaultFileURL.deletingLastPathComponent())
    /// nil when `servers.json` could not be read. Then nothing may change the catalog, so the
    /// file is never overwritten; quick connect (`user@host`) still works.
    let catalog: ServerCatalog?
    @ObservationIgnored private let credentials: any CredentialStore
    /// Quick-connect servers: never in the catalog, so never stale.
    @ObservationIgnored private var transientIDs: Set<UUID> = []
    /// Created on first use; a closed tab's entry is dropped when the next one is created.
    @ObservationIgnored private var browsers: [UUID: FileBrowserController] = [:]
    /// Each tab's terminal (its view and scrollback), kept while the tab is open, released on
    /// close (see `AppModel+Terminal`).
    @ObservationIgnored var terminalControllers: [UUID: TerminalController] = [:]
    /// Tabs being closed (see `shutdown`), until their cleanup has finished.
    @ObservationIgnored private var closingTabs: [UUID: Task<Void, Never>] = [:]
    /// Open server-change questions of files edited in other apps, by `EditSession.id`, with
    /// their tab (see `AppModel+ExternalEditing`).
    @ObservationIgnored var editorQuestions: [UUID: (session: UUID, task: Task<Void, Never>)] = [:]
    /// Un-uploaded edits of files open in other apps are being asked about (one review at a time).
    @ObservationIgnored var isReviewingExternalEdits = false
    /// Uploads paused by a quit review that said to go on, until quitting ends or is called off.
    @ObservationIgnored var quitUploadHold: [EditSession] = []
    /// Edits of files opened in other apps that an earlier run did not upload (see
    /// `AppModel+LeftoverEdits`).
    let leftoverEdits: LeftoverEdits
    /// Those being uploaded, from the click until it is over.
    var leftoverUploads: [LeftoverEdit.ID: LeftoverUpload] = [:]
    /// The app is about to quit, or asks whether to: no upload of such an edit starts.
    @ObservationIgnored var isQuitting = false
    /// The names of such edits whose upload was not begun because of that.
    @ObservationIgnored var uploadsStoppedByQuit: [String] = []
    /// A short non-modal message shown at the bottom of the tab; it hides itself.
    var hint: String?
    var hintSystemImage = "doc.on.clipboard"
    @ObservationIgnored var hintGeneration = 0

    /// The "Servers" row is selected (sessions may still be open).
    var showingConnect = false
    var connectQuery = ""
    /// Bumped by ⌘T so the servers screen focuses its filter again.
    var connectFocusRequest = 0
    /// The servers screen was chosen in the sidebar: the keyboard stays there, and the screen's
    /// filter does not take it as it appears (see `takeConnectFilterFocusOnAppear`).
    @ObservationIgnored var connectFilterSkipsFocus = false
    /// Where the servers screen would put a new server or group: the selected group, or the
    /// selected server's group; nil (the root) otherwise. Set by that screen from its selection.
    var serversContextFolder: UUID?
    /// Where File › New Server… and New Group… put the new item: as the servers screen's buttons
    /// would while it is shown; the root otherwise.
    var newItemParent: UUID? { shownSession == nil ? serversContextFolder : nil }
    var sheet: LocalSheet?
    var alert: AppAlert?
    /// The tab whose snippet list is open over its terminal header.
    var snippetPickerSessionID: UUID?
    /// The tab the settings window shows.
    var settingsTab: SettingsTab = .general
    /// Bumped by every snippet sent to a terminal: only the latest one reports how it went.
    @ObservationIgnored var snippetDeliveryGeneration = 0
    var columnVisibility: NavigationSplitViewVisibility = .all
    /// The search palette (⌘K) is over the window (see `AppModel+Palette`).
    var isPaletteShown = false
    /// What the palette searches: taken each time it is shown.
    var paletteInput: PaletteInput?
    /// A password typed into the palette's quick-connect address: kept for that connection only,
    /// forgotten when the palette hides.
    @ObservationIgnored var palettePassword = QuickConnectPassword()
    /// When the palette was asked for while the main window was not key (it shows once it is).
    @ObservationIgnored var paletteRequested: Date?
    /// Where the keyboard was in the main window when the palette was shown.
    @ObservationIgnored weak var paletteReturnFocus: NSResponder?
    /// The window `MainView` is in; nil while it is closed.
    @ObservationIgnored weak var mainWindow: NSWindow?

    init() {
        let credentials = KeychainCredentialStore(service: StorageNames.keychainService)
        LegacyHarborMigration.run(
            oldDirectory: URL.applicationSupportDirectory.appending(path: StorageNames.legacyFolderName),
            newDirectory: URL.applicationSupportDirectory.appending(path: StorageNames.folderName),
            oldSecrets: KeychainCredentialStore(service: StorageNames.legacyKeychainService),
            newSecrets: credentials, defaults: .standard)
        let knownHosts = KnownHostsStore(
            appFile: KnownHostsStore.defaultAppFile, userFile: KnownHostsStore.defaultUserFile)
        let prompts = PromptCenter()
        let certificates = CertificateTrustStore(file: CertificateTrustStore.defaultFile)

        let catalog: ServerCatalog?
        var alert: AppAlert?
        do {
            catalog = try ServerCatalog(
                store: ServerStore(fileURL: ServerStore.defaultFileURL), credentials: credentials)
        } catch {
            catalog = nil
            alert = AppAlert(
                title: String(localized: "Could not read the server list"),
                message: String(localized: "The file \(ServerStore.defaultFileURL.path) is damaged or unavailable: \(error.localizedDescription)")
                    + "\n\n"
                    + String(localized: "The file was not changed. Fix or delete it and restart Hostdeck. Until then the server list cannot be edited; quick connect with user@host still works."))
        }

        let factory = ServerAwareConnectionFactory(
            ssh: SSHConnectionFactory(), certificates: certificates,
            decideHostKey: { server, check, key in
                await prompts.decideHostKey(for: server, check: check, key: key)
            },
            decideCertificate: { server, check, certificate in
                await prompts.decideCertificate(for: server, check: check, certificate: certificate)
            })
        let manager = SessionManager(factory: factory, credentials: credentials, knownHosts: knownHosts)
        manager.askSecret = { request in
            // A server that is not in the catalog (quick connect) gets a new id every time, so a
            // secret saved for it could never be found or cleaned up: no "Save" for it.
            let saved = catalog?.tree.server(request.server.id) != nil
            guard let answer = await prompts.askSecret(request, canRemember: saved) else { return nil }
            return (answer.value, saved && answer.remember)
        }
        manager.askServerQuestion = { server, question in
            await prompts.askQuestion(question, server: server)
        }
        // Looked up at each connection attempt, so edits to the jump servers apply to the next one.
        manager.jumpServers = { (server: Server) throws(RemoteError) -> [Server] in
            try JumpChain.resolve(server) { catalog?.tree.server($0) }
        }
        manager.confirmLeaving = { TransferAbortConfirmation.connectElsewhere(hiddenItems: $0) }

        let filePasteboard = SystemFilePasteboard()
        self.filePasteboard = filePasteboard
        clipboard = FileClipboard(filePasteboard)
        self.credentials = credentials
        self.prompts = prompts
        self.certificates = certificates
        self.catalog = catalog
        self.manager = manager
        leftoverEdits = LeftoverEdits(
            root: Self.externalEditRoot, oldRoot: Self.legacyExternalEditRoot, local: RealLocalFileSystem(),
            turns: manager.fileWriteTurns,
            trash: { try FileManager.default.trashItem(at: $0, resultingItemURL: nil) })
        self.alert = alert
        manager.agentSocketPath = { [preferences] in
            preferences.sshAgent.socketPath(
                home: NSHomeDirectory(), environment: ProcessInfo.processInfo.environment,
                launchctlSocket: Self.launchdAgentSocket)
        }
        manager.agentSocketMissing = { [preferences] in preferences.sshAgent.missingSocketError }
        manager.trackTerminalFolder = { [preferences] in preferences.trackTerminalFolder }
        manager.onFolderShown = { [weak self] session in
            guard let self, let catalog = self.catalog,
                  !self.transientIDs.contains(session.server.id),
                  catalog.tree.server(session.server.id) != nil else { return }
            self.recentFolders.record(serverID: session.server.id, path: session.path)
        }
        setUpExternalEditing()
        findLeftoverEdits()
        quickLooks.preferredEditor = { [weak self] in self?.preferences.openWithAppURL }
        syncShowHiddenByDefault()
        syncTerminalFont()
        syncEditorFont()
        syncMaxParallelTransfers()
        quickLooks.editorFont = { [weak self] in self?.preferredEditorFont ?? CodeTextView.font }
        forgetMissingSnippetServers()
        autoImportSSHConfigIfNeeded()
    }

    /// Keeps `manager.showHiddenByDefault` equal to the setting, now and after each change.
    private func syncShowHiddenByDefault() {
        manager.showHiddenByDefault = withObservationTracking {
            preferences.showHiddenFiles
        } onChange: { [weak self] in
            Task { @MainActor in self?.syncShowHiddenByDefault() }
        }
    }

    /// The terminal font the settings ask for.
    var preferredTerminalFont: NSFont {
        TerminalController.preferredFont(name: preferences.terminalFontName, size: preferences.terminalFontSize)
    }

    /// Keeps every open terminal in the preferred font, now and after each change.
    private func syncTerminalFont() {
        let font = withObservationTracking {
            preferredTerminalFont
        } onChange: { [weak self] in
            Task { @MainActor in self?.syncTerminalFont() }
        }
        for terminal in terminalControllers.values where terminal.view.font != font {
            terminal.setFont(font)
        }
    }

    /// The editor font the settings ask for.
    var preferredEditorFont: NSFont {
        TerminalController.preferredFont(name: preferences.editorFontName, size: preferences.editorFontSize)
    }

    /// Keeps every open editor window in the preferred font, now and after each change.
    private func syncEditorFont() {
        let font = withObservationTracking {
            preferredEditorFont
        } onChange: { [weak self] in
            Task { @MainActor in self?.syncEditorFont() }
        }
        quickLooks.applyEditorFont(font)
    }

    /// Keeps the parallel-transfer limit of new and open connections equal to the setting,
    /// now and after each change.
    private func syncMaxParallelTransfers() {
        let limit = withObservationTracking {
            preferences.maxParallelTransfers
        } onChange: { [weak self] in
            Task { @MainActor in self?.syncMaxParallelTransfers() }
        }
        manager.maxParallelTransfers = limit
        for session in manager.sessions where session.transfers.maxParallelFiles != limit {
            session.transfers.maxParallelFiles = limit
        }
    }

    // MARK: What the window shows

    var tree: ServerTree { catalog?.tree ?? ServerTree() }
    var canEditCatalog: Bool { catalog != nil }
    var isPresentingSheet: Bool { sheet != nil || prompts.current != nil || isConfirmingDelete }
    /// The shown tab's "Delete N items?" dialog is up.
    var isConfirmingDelete: Bool { shownBrowser?.pendingDelete != nil }

    /// The session in the content area; nil = the connect screen.
    var shownSession: Session? { showingConnect ? nil : manager.selectedSession }

    /// The file panel of the shown tab (menu commands act on it).
    var shownBrowser: FileBrowserController? { shownSession.map(browser(for:)) }

    /// The shown tab has its files and their toolbar on screen, free for a list to open there.
    private var showsFileToolbar: Bool {
        guard let session = shownSession, !session.path.isEmpty, !isPresentingSheet else { return false }
        if case .failed = session.state { return false }
        return true
    }
    /// The Connections menu's "Transfers": the shown tab has jobs to list.
    var canShowTransfers: Bool { showsFileToolbar && shownSession?.transfers.jobs.isEmpty == false }
    /// The Connections menu's "Port Forwarding…": SFTP tabs only.
    var canShowForwards: Bool { showsFileToolbar && shownSession?.server.proto.supportsTerminal == true }

    /// Edit ▸ "Filter Files": the shown tab has its files on screen and ⌘F is not somebody else's
    /// (an editor window's Find, the terminal's, the palette's field).
    var canFilterFiles: Bool {
        showsFileToolbar && !isPaletteShown && quickLooks.keyController == nil
            && shownBrowser?.terminalOwnsKeyboard == false
    }

    /// The menu command opens the main window again if it was closed or minimized.
    func filterFiles() {
        guard canFilterFiles else { return }
        // Chosen while the settings window is in front, say: the cursor goes where it is seen.
        if let mainWindow, mainWindow.isVisible, !mainWindow.isKeyWindow { mainWindow.makeKeyAndOrderFront(nil) }
        shownBrowser?.focusFilter()
    }

    /// Each tab's file panel state, kept while the tab is open so its selection and sort
    /// survive switching tabs.
    func browser(for session: Session) -> FileBrowserController {
        if let browser = browsers[session.id] { return browser }
        browsers = browsers.filter { id, _ in manager.session(id) != nil }
        let browser = FileBrowserController(session: session, model: self)
        browsers[session.id] = browser
        // Every transfer starts from this tab's panel, so its conflicts are asked from here on.
        // The server is captured by value: the session owns `transfers`, which owns this closure.
        // A conflict action chosen in the settings answers without asking; it is read per question.
        let prompts = prompts, server = session.server, preferences = preferences
        session.transfers.askConflict = { question in
            if let decision = preferences.conflictAction(for: question.direction).decision { return (decision, true) }
            return await prompts.askConflict(question, server: server)
        }
        return browser
    }

    var sidebarSelection: SidebarItem? {
        get { shownSession.map { .session($0.id) } ?? .connect }
        set {
            switch newValue {
            case .connect:
                // Unlike ⌘T: the filter keeps its text and the keyboard stays in the sidebar.
                if shownSession != nil { connectFilterSkipsFocus = true }
                showingConnect = true
            case .session(let id): select(id)
            case nil: break
            }
        }
    }

    func showConnect() {
        showingConnect = true
        connectQuery = ""
        connectFocusRequest += 1
        connectFilterSkipsFocus = false
    }

    /// The servers screen's filter appeared in the window: whether it takes the keyboard focus
    /// (it does, unless the screen was just chosen in the sidebar).
    func takeConnectFilterFocusOnAppear() -> Bool {
        defer { connectFilterSkipsFocus = false }
        return !connectFilterSkipsFocus
    }

    func select(_ id: UUID) {
        guard manager.session(id) != nil else { return }
        showingConnect = false
        manager.selectedID = id
    }

    func select(index: Int) {
        guard manager.sessions.indices.contains(index) else { return }
        showingConnect = false
        manager.select(index: index)
    }

    func selectNext() {
        guard !manager.sessions.isEmpty else { return }
        if showingConnect, manager.selectedSession != nil { showingConnect = false; return }
        showingConnect = false
        manager.selectNext()
    }

    func selectPrevious() {
        guard !manager.sessions.isEmpty else { return }
        if showingConnect, manager.selectedSession != nil { showingConnect = false; return }
        showingConnect = false
        manager.selectPrevious()
    }

    func toggleSidebar() {
        columnVisibility = columnVisibility == .detailOnly ? .all : .detailOnly
    }

    // MARK: Sessions

    /// Without `forceNew`, an open tab is reused only if it has exactly this server's data;
    /// a tab opened before the server was edited is left alone and a new one is opened.
    /// A cancelled prompt or a rejected host key or certificate removes the new tab; then a user
    /// who started on the connect screen goes back there instead of landing on some other tab,
    /// unless they have gone to another tab meanwhile.
    /// `initialPassword`: quick connect's password from the address, for this tab only.
    /// `startFolder`: a new tab opens this folder in place of the server's start folder.
    /// The task ends with the first attempt of a new tab and gives the server's tab, if it is open.
    @discardableResult
    func connect(_ server: Server, forceNew: Bool, initialPassword: String? = nil,
                 startFolder: String? = nil) -> Task<Session?, Never> {
        let fromConnectScreen = shownSession == nil
        showingConnect = false
        return Task {
            let opened = await open(
                server, forceNew: forceNew, initialPassword: initialPassword, startFolder: startFolder)
            if fromConnectScreen, opened.closedWhileShown { showingConnect = true }
            return opened.tab
        }
    }

    /// One server after another, so prompts never overlap.
    func connectAll(_ servers: [Server]) {
        guard !servers.isEmpty else { return }
        let fromConnectScreen = shownSession == nil
        showingConnect = false
        Task {
            var opened = false, closedWhileShown = false
            for server in servers {
                let result = await open(server, forceNew: false)
                if result.tab != nil { opened = true }
                closedWhileShown = result.closedWhileShown
            }
            if fromConnectScreen, !opened, closedWhileShown { showingConnect = true }
        }
    }

    /// Selects a tab with exactly `server` (unless `forceNew`) or opens a new one.
    /// Returns that very tab, if it is still open afterwards, or whether it went away while it
    /// was the selected one.
    private func open(_ server: Server, forceNew: Bool, initialPassword: String? = nil,
                      startFolder: String? = nil) async -> (tab: Session?, closedWhileShown: Bool) {
        if !forceNew, let same = manager.sessions.first(where: { $0.server.sameConnection(as: server) }) {
            manager.selectedID = same.id
            return (same, false)
        }
        let opened = await manager.connect(
            server, forceNew: true, initialPassword: initialPassword, startFolder: startFolder)
        guard manager.session(opened.id) != nil else { return (nil, opened.closedWhileSelected) }
        // Only a connection the user started counts (not an automatic reconnect), and only for
        // saved servers: a quick connect has a new id every time.
        if opened.state == .connected, catalog?.tree.server(server.id) != nil {
            recentServers.record(server.id)
        }
        return (opened, false)
    }

    /// Quick connect from the search field: a server that is not saved anywhere, SFTP unless the
    /// address has a scheme. Its tab is named `user@host`; the address's password is used for
    /// this tab only (never saved, never shown).
    func connectQuick(_ address: ServerAddress) {
        guard let user = address.user else { return }
        let proto = address.proto ?? .sftp
        let server = Server(
            name: "\(user)@\(address.host)", proto: proto, host: address.host,
            port: address.port ?? proto.defaultPort, user: user, auth: .password, initialPath: address.path)
        transientIDs.insert(server.id)
        connect(server, forceNew: false, initialPassword: address.password)
    }

    /// `SSH_AUTH_SOCK` as launchd gives it to the user's processes (`launchctl getenv`), for when
    /// the app's own environment has none; nil when it is not set.
    nonisolated static func launchdAgentSocket() -> String? {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/launchctl")
        process.arguments = ["getenv", "SSH_AUTH_SOCK"]
        let output = Pipe()
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        do { try process.run() } catch { return nil }
        let data = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else { return nil }
        let path = String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        return path.isEmpty ? nil : path
    }

    func freshness(of session: Session) -> ServerFreshness {
        guard let catalog, !transientIDs.contains(session.server.id) else { return .current }
        guard let saved = catalog.tree.server(session.server.id) else { return .deleted }
        return saved.sameConnection(as: session.server) ? .current : .edited(saved)
    }

    /// A tab whose server was edited or deleted must not reconnect on its own with the old
    /// host/user (and its in-memory secret); called after every catalog change. An edit that is
    /// undone makes the tab current again.
    private func syncAutoReconnect() {
        for session in manager.sessions {
            if case .current = freshness(of: session) {
                session.allowsAutoReconnect = true
            } else {
                session.allowsAutoReconnect = false
            }
        }
    }

    /// Swaps a tab for a new one with `server`, at the same place in the sidebar. With
    /// transfers running in the old tab, "Transfers in progress (N). Abort and close the tab?" comes
    /// first; "Cancel" keeps it.
    func replace(_ old: Session, with server: Server) {
        guard confirmAbortingTransfers(in: old) else { return }
        showingConnect = false
        Task {
            // The old tab's windows go with it; unsaved edits are asked about first, then files
            // open in other apps whose saves are not uploaded yet.
            guard await quickLooks.closeAll(in: old.id), await confirmCloseExternalEdits(in: old.id) else { return }
            let index = manager.sessions.firstIndex { $0.id == old.id }
            await shutdown(old.id, forReplacement: true).value
            let before = Set(manager.sessions.map(\.id))
            let connecting = Task { await manager.connect(server, forceNew: true) }
            // `connect` appends the tab before its first suspension, and both tasks run on the
            // main actor in order, so after one yield the new tab is there (if not, it simply
            // stays last).
            await Task.yield()
            if let index, let added = manager.sessions.firstIndex(where: { !before.contains($0.id) }), added != index {
                manager.move(from: IndexSet(integer: added), to: index)
            }
            _ = await connecting.value
        }
    }

    /// Closes a tab and its quick-look windows. With transfers running, "Transfers in
    /// progress (N). Abort and close the tab?" comes first (as quitting asks; it changes nothing when
    /// answered "Cancel", so it is asked before the questions that save or close things).
    /// Then a window with unsaved edits asks "Save changes to “name”?", then a file open
    /// in another app whose saves are not uploaded yet asks "Changes to “name” have not been
    /// uploaded yet"; "Cancel" in any of them keeps the tab open.
    func close(_ id: UUID) {
        if let session = manager.session(id), !confirmAbortingTransfers(in: session) { return }
        guard quickLooks.hasUnsavedChanges(in: id) || hasExternalEditors(in: id) else {
            quickLooks.closeWithoutAsking(in: id)
            shutdown(id)
            return
        }
        Task {
            guard await quickLooks.closeAll(in: id), await confirmCloseExternalEdits(in: id),
                  manager.session(id) != nil else { return }
            shutdown(id)
        }
    }

    /// No transfers running in the tab and no item left under a temporary name, or the user chose
    /// "Abort and Close" ("Close Anyway").
    private func confirmAbortingTransfers(in session: Session) -> Bool {
        let count = session.transfers.activeCount, hidden = session.hiddenItems
        return count == 0 && hidden.isEmpty || TransferAbortConfirmation.closeTab(
            activeTransfers: count, hiddenItems: hidden, server: session.server.displayName)
    }

    /// Closes a tab (its transfers clean up first, then the shell and connection close). The
    /// task is kept until it ends, so quitting can wait for it: the tab has already left
    /// `manager.sessions` while its cleanup is still running. `forReplacement`: a new tab takes its
    /// place, so ending its sign-in does not lead back to the servers screen (see `connect`).
    @discardableResult
    private func shutdown(_ id: UUID, forReplacement: Bool = false) -> Task<Void, Never> {
        let token = UUID()
        withdrawEditorQuestions(in: id)
        let task = Task {
            await manager.close(id, forReplacement: forReplacement) // closes the shell and the files open in other apps too
            releaseTerminal(id)
            closingTabs[token] = nil
        }
        closingTabs[token] = task
        return task
    }

    /// ⌘W is off while a sheet the user opened (editor, folder name, go to folder, permissions, rename,
    /// synchronization, snippet questions) or the delete confirmation is up. A host-key/password prompt does not block
    /// it: closing the tab is how such a prompt is withdrawn.
    var canCloseShown: Bool { sheet == nil && !isConfirmingDelete }

    /// ⌘W: closes the shown session; on the connect screen it closes the window as usual.
    func closeShownSessionOrWindow() {
        guard canCloseShown else { return }
        if let session = shownSession {
            close(session.id)
        } else {
            NSApp.keyWindow?.performClose(nil)
        }
    }

    /// "Reconnect" / "Retry". A tab whose server was edited is replaced by one with
    /// the current data; a deleted server's tab is never reconnected with its old data.
    func reconnect(_ session: Session) {
        switch freshness(of: session) {
        case .current:
            Task { await session.reconnect() }
        case .edited(let server):
            replace(session, with: server)
        case .deleted:
            alert = AppAlert(
                title: String(localized: "The server was removed from the list"),
                message: String(localized: "This tab does not reconnect with the old data. Open the connection again via Connect (⌘T) or close the tab."))
        }
    }

    // MARK: Transfers

    /// Jobs still running in any tab (asked about on quit).
    var activeTransferCount: Int {
        manager.sessions.reduce(0) { $0 + $1.transfers.activeCount }
    }

    /// A closed tab is still cleaning up (its transfers removing partial files).
    var hasClosingTabs: Bool { !closingTabs.isEmpty }

    /// Before quitting: every tab's transfers are told to stop, without waiting, as an upload below
    /// may need a connection that one of them holds. Files open in other apps are closed (a running
    /// upload, also of an edit left by an earlier run, ends first, not bounded: it is never cut off)
    /// and their copies removed; renames of several items stop, too, and get 3 s for that, all tabs
    /// at once. Then every open tab waits (3 s at most, all tabs at once) until its jobs have stopped
    /// and their partial files are cleaned up; tabs already closing finish their cleanup. That wait
    /// is bounded by `limit`, in case a connection never closes.
    func prepareToQuit(limit: Duration = .seconds(5)) async {
        for session in manager.sessions { session.transfers.cancelAll() }
        manager.stopRenames()
        await closeAllExternalEditors()
        let waits = manager.sessions.map { session in
            let transfers = session.transfers
            return Task { await transfers.cancelAll(waitingAtMost: .seconds(3)) }
        } + closingTabs.values
        let all = Task { for wait in waits { await wait.value } }
        let first = FirstOf()
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            first.continuation = continuation
            Task { await all.value; first.fire() }
            Task { try? await Task.sleep(for: limit); first.fire() }
        }
    }

    func isSaved(_ server: Server) -> Bool {
        catalog?.tree.server(server.id) != nil
    }

    // MARK: Catalog

    static let catalogLockedMessage =
        String(localized: "The server list was not loaded because servers.json could not be read, so changes are not saved.")

    /// Applies a change; returns an error text on failure (nil on success).
    func tryMutateCatalog(_ body: (inout ServerTree) throws -> Void) -> String? {
        guard let catalog else { return Self.catalogLockedMessage }
        do {
            try catalog.mutate(body)
            syncAutoReconnect()
            return nil
        } catch {
            return UserFacing.message(error)
        }
    }

    /// Applies a change; a failure is shown as an alert titled `failureTitle`.
    func mutateCatalog(_ failureTitle: String, _ body: (inout ServerTree) throws -> Void) {
        if let message = tryMutateCatalog(body) {
            alert = AppAlert(title: failureTitle, message: message)
        }
    }

    func setExpanded(_ id: UUID, _ expanded: Bool) {
        mutateCatalog(String(localized: "Could not save the group state")) { $0.setExpanded(id, expanded) }
    }

    func newServer(parent: UUID?) {
        guard canEditCatalog, !isPresentingSheet else { return }
        sheet = .editor(EditorRequest(server: Server(host: "", user: ""), parent: parent, isNew: true))
    }

    func editServer(_ server: Server) {
        guard canEditCatalog, !isPresentingSheet, let saved = tree.server(server.id) else { return }
        sheet = .editor(EditorRequest(server: saved, parent: tree.parentID(of: saved.id), isNew: false))
    }

    /// "Edit Server…" on a session's error screen. A quick-connect server is offered
    /// for saving as a new one, with the forwards added in the tab ("Add Forward…"), which
    /// would otherwise be dropped when the saved rules replace the tab's.
    func editServer(from session: Session) {
        guard canEditCatalog, !isPresentingSheet else { return }
        if let saved = tree.server(session.server.id) {
            sheet = .editor(EditorRequest(
                server: saved, parent: tree.parentID(of: saved.id), isNew: false, replacingSession: session.id))
        } else {
            var server = session.server
            server.portForwards = session.forwards.map(\.rule)
            sheet = .editor(EditorRequest(
                server: server, parent: nil, isNew: true, replacingSession: session.id))
        }
    }

    /// Saves the server first (which drops old secrets if the identity or auth changed), then
    /// writes the typed password, so the new secret is never wiped by the save.
    /// An empty `password` keeps whatever Keychain has.
    func saveServer(_ server: Server, parent: UUID?, password: String, request: EditorRequest) -> SaveOutcome {
        if let message = tryMutateCatalog({ tree in
            if let parent, tree.folder(parent) == nil { throw ServerTreeError.notFound }
            if request.isNew {
                tree.addServer(server, parent: parent)
            } else {
                guard tree.server(server.id) != nil else { throw ServerTreeError.notFound }
                tree.update(server)
                if tree.parentID(of: server.id) != parent {
                    try tree.move(server.id, toParent: parent, index: .max)
                }
            }
        }) {
            return .failed(message)
        }

        var outcome = SaveOutcome.saved
        if case .password = server.auth, !password.isEmpty {
            do {
                try credentials.setSecret(
                    password, for: CredentialKey(serverID: server.id, kind: .password, identity: server.identity))
            } catch {
                outcome = .savedWithoutPassword(
                    String(localized: "The server was saved, but the password could not be written to Keychain: \(UserFacing.message(error)) It will be requested when connecting."))
            }
        }

        if request.isNew { transientIDs.remove(server.id) }
        if let sessionID = request.replacingSession, let old = manager.session(sessionID) {
            replace(old, with: server)
        }
        applyForwardRules(of: server)
        return outcome
    }

    /// The saved forward rules of `server` go to its open tabs at once (new rules start, removed
    /// ones close, changed ones restart), `first` first, so a new rule that starts on connect runs
    /// there and other tabs show it as active elsewhere. A tab whose server was edited otherwise
    /// keeps its rules: they would reach the old host.
    private func applyForwardRules(of server: Server, first: Session? = nil) {
        let tabs = manager.sessions.filter { session in
            guard session.server.id == server.id, case .current = freshness(of: session) else { return false }
            return true
        }
        if let first, tabs.contains(where: { $0 === first }) { first.setForwardRules(server.portForwards) }
        for tab in tabs where tab !== first { tab.setForwardRules(server.portForwards) }
    }

    /// Whether "Add Forward…" in `session` saves the rule into its server: not for a quick-connect
    /// tab, nor for one whose server was edited or removed (the rule lasts until the tab closes).
    func savesForwards(of session: Session) -> Bool {
        guard case .current = freshness(of: session) else { return false }
        return tree.server(session.server.id) != nil
    }

    /// "Add Forward…" in a tab: the rule is saved into the tab's server, given to its open tabs
    /// and started in this one now (also when it does not start on connect); see `savesForwards`
    /// for the tabs that keep it only until they close. Returns an error text when the server
    /// could not be saved (nothing was added then).
    func addForward(_ rule: PortForward, in session: Session) -> String? {
        guard savesForwards(of: session), var server = tree.server(session.server.id) else {
            session.addTemporaryForward(rule)
            return nil
        }
        server.portForwards.append(rule)
        if let message = tryMutateCatalog({ tree in
            guard tree.server(server.id) != nil else { throw ServerTreeError.notFound }
            tree.update(server)
        }) {
            return message
        }
        applyForwardRules(of: server, first: session)
        if !rule.startOnConnect { session.setForward(rule.id, enabled: true) }
        return nil
    }

    func duplicate(_ server: Server) {
        var copy = server
        copy.id = UUID()
        copy.name = String(localized: "\(server.displayName) copy")
        mutateCatalog(String(localized: "Could not duplicate the server")) { tree in
            let parent = tree.parentID(of: server.id)
            tree.addServer(copy, parent: parent)
            let siblings = tree.children(of: parent).map(\.id).filter { $0 != copy.id }
            let index = siblings.firstIndex(of: server.id).map { $0 + 1 } ?? siblings.count
            try tree.move(copy.id, toParent: parent, index: index)
        }
    }

    /// Also removes the server's secrets from Keychain (`ServerCatalog` does it).
    func deleteServer(_ id: UUID) {
        guard let catalog else { alert = AppAlert(title: String(localized: "Could not delete the server"), message: Self.catalogLockedMessage); return }
        do {
            try catalog.deleteServer(id)
            TerminalHeightStore(minimum: Double(TerminalSplitView.minPaneHeight)).forget(id)
            recentServers.forget(id)
            recentFolders.forget(serverID: id)
            syncPairs.forget(serverID: id)
            snippetStore.forgetServers([id])
            syncAutoReconnect()
        } catch {
            alert = AppAlert(title: String(localized: "Could not delete the server"), message: UserFacing.message(error))
        }
    }

    /// The folder's contents move one level up.
    func deleteFolder(_ id: UUID) {
        guard let catalog else { alert = AppAlert(title: String(localized: "Could not delete the group"), message: Self.catalogLockedMessage); return }
        do {
            try catalog.deleteFolder(id)
        } catch {
            alert = AppAlert(title: String(localized: "Could not delete the group"), message: UserFacing.message(error))
        }
    }

    func newFolder(parent: UUID?) {
        guard canEditCatalog, !isPresentingSheet else { return }
        sheet = .folderName(FolderNameRequest(mode: .create(parent: parent)))
    }

    func renameFolder(_ folder: Folder) {
        guard canEditCatalog, !isPresentingSheet else { return }
        sheet = .folderName(FolderNameRequest(mode: .rename(folderID: folder.id, currentName: folder.name)))
    }

    /// Drag & drop: moves the server or group into `parent` (nil = the root) at `index` among
    /// its other children (`.max` = last).
    func move(_ id: UUID, toParent parent: UUID?, index: Int) {
        guard tree.node(id) != nil else { return }
        mutateCatalog(String(localized: "Could not move")) { try $0.move(id, toParent: parent, index: index) }
    }
}

/// Resumes a continuation once: whichever of several waits ends first.
@MainActor private final class FirstOf {
    var continuation: CheckedContinuation<Void, Never>?

    func fire() {
        continuation?.resume()
        continuation = nil
    }
}
