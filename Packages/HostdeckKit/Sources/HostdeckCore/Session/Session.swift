import Foundation
import Observation

extension RemoteItem {
    /// A folder or a symlink to one: double-click enters it, sorts with folders.
    public var opensAsFolder: Bool {
        switch kind {
        case .directory, .symlink(target: .directory?): true
        default: false
        }
    }
}

/// What `Session.deliverSnippet` did with a snippet.
public enum SnippetDelivery: Sendable, Equatable {
    /// Pasted at a settled prompt, then Enter was pressed.
    case ran
    /// Pasted without Enter, as asked.
    case inserted
    /// Pasted without Enter although running it was asked: the shell was not known to wait at a
    /// settled prompt (a program runs, text is on the line, or the first prompt did not come in
    /// time).
    case insertedNotRun
    /// Nothing was pasted or typed: the paste route refused the text, which holds a line end
    /// while the program has not turned bracketed paste on (each line end would run the text
    /// before it).
    case refusedMultiline
    /// Nothing was pasted: the wait was ended (typing, a drop, the tab closed, another snippet,
    /// the task cancelled), or there is no shell or terminal view to paste into.
    case cancelled
}

/// One open connection (a tab): its state, the shown folder and file operations.
///
/// `path`, `items` and `history` always describe the same folder and change together,
/// only after a successful listing. `loadingPath` is the folder being loaded, if any.
@MainActor @Observable
public final class Session: Identifiable {
    public enum State: Equatable, Sendable {
        case connecting, connected, failed(RemoteError), disconnected
    }

    static var connectionLostNotice: String { loc("Connection lost. The terminal session has ended.") }
    static var reconnectingNotice: String { loc("Reconnecting…") }

    public let id = UUID()
    public let server: Server
    public private(set) var state: State = .connecting
    /// The running connection attempt sent an answer and a server of the chain has not reacted
    /// yet: it may wait for a confirmation on the person's phone. Always false without an attempt.
    public private(set) var isAwaitingConfirmation = false
    /// What a server of the chain said while signing in and no question window has shown: while
    /// the attempt runs, and then with the error it ended in, since it may be the reason. Gone
    /// with the next attempt (back with the error if that one is cancelled) and with a success.
    public private(set) var serverMessage: ServerMessage?
    /// With `.disconnected`: the tab stays down until «Reconnect», because signing in needs the
    /// person's answer and automatic attempts ask nobody. Set together with the state. A manual
    /// attempt keeps it while it runs and when it is cancelled, and clears it when it connects or
    /// fails.
    public private(set) var reconnectNeedsAnswer = false

    public private(set) var path = "" {
        didSet {
            if path != oldValue, !path.isEmpty { manager?.onFolderShown?(self) }
        }
    }
    public private(set) var items: [RemoteItem] = [] {
        didSet { listing = FilterListing(items) }
    }
    public private(set) var history = NavigationHistory("")
    public private(set) var loadingPath: String?
    /// Bumped whenever `items` is replaced by a new listing (also a refresh with the same
    /// names), so a view can tell "new list" from "same list" without comparing items.
    public private(set) var listingGeneration = 0
    public var showHidden = false
    /// What the person typed to narrow the listing by name; empty: no filter. It works on the
    /// names already loaded and never asks the server. Reset when another folder is shown.
    public var nameFilter = "" {
        didSet { if nameFilter != oldValue { parsedNameFilter = FileNameFilter(nameFilter) } }
    }
    /// `nameFilter` parsed once per change of the text, not once per file. Observed, so that a
    /// view reading only `visibleItems` updates while the text is typed.
    private var parsedNameFilter = FileNameFilter("")
    /// `items` sorted, and their names folded for the filter; a cache, not state anyone watches.
    @ObservationIgnored private var listing = FilterListing([])
    /// The login's home folder (absolute); resolves `~` in typed paths. Asked for at every connect, as another route may
    /// lead to another server; nil when that server has never told. Without a connection: as it was at the last one.
    public private(set) var homePath: String?
    /// Where the server that `homePath` is of was reached.
    @ObservationIgnored private var homeRoute: ServerRoute?
    /// The server's «Start Folder» (or a folder asked for with `showFolder` before the tab
    /// connected) could not be opened and another folder was shown instead; the UI shows it as
    /// a dismissible note. nil otherwise.
    public private(set) var startFolderNotice: String?
    /// A folder (absolute) asked for while not connected: the next connect that succeeds opens
    /// it in place of the shown or start folder (or right after it, if asked for while that
    /// folder was loading), then forgets it.
    @ObservationIgnored var pendingFolder: String?
    /// false: a drop leaves the tab `.disconnected` with no automatic attempt (also stops one
    /// already scheduled). The app clears it when the saved server was edited or deleted, so
    /// a reconnect never runs with stale host/user data.
    @ObservationIgnored public var allowsAutoReconnect = true

    // Terminal (one shell per tab, on the tab's SSH connection).
    /// The open shell; nil before the first terminal, after `exit`, a refusal or a drop.
    public internal(set) var shell: RemoteShell?
    /// Why there is no shell (refused, exited, connection lost); nil while one is open.
    public internal(set) var terminalNotice: String?
    /// Opening the shell failed (refused, or a command that cannot run): the notice then
    /// explains why, unlike the notice of a shell that simply ended.
    public var terminalOpenFailed: Bool {
        shell == nil && terminalNotice != nil && terminalNotice != Self.shellExitedNotice
    }
    /// A shell is being opened (`openTerminal` ignores further calls until it finishes).
    public private(set) var isOpeningTerminal = false
    /// The terminal panel is shown under the files.
    public var terminalVisible = false
    /// The terminal fills the tab (files hidden).
    public var terminalMaximized = false
    /// The terminal view is the window's first responder (set by the app's terminal view).
    public var terminalFocused = false
    /// The folder the running shell reported last («Show in Files»): from Hostdeck's prompt hook
    /// or the server's own OSC 7 / OSC 1337 reports. nil until the first report and without a
    /// shell. After `sudo -i`, `ssh` or `vim` it is still the folder of the last prompt.
    public private(set) var terminalFolder: String?
    /// The running shell waits at Hostdeck's prompt (a prompt mark with this shell's token was
    /// the last event, with no line typed ahead), nothing was typed since, and the prompt has
    /// been quiet for `TerminalFolderTracker.settleDelay` (`typeAheadSettleDelay` after lines
    /// typed ahead): «Open in Terminal» may type a `cd`.
    public var canTypeIntoTerminal: Bool {
        shell != nil && terminalAtPrompt && folderTracker?.canTypeCommand == true
    }
    /// Why «Show in Files» is off: nil once the folder is known.
    public var terminalFolderUnavailableReason: String? {
        guard terminalFolder == nil else { return nil }
        if manager?.trackTerminalFolder() == false {
            return loc("Turn on “Track the terminal's folder” in Settings → Terminal.")
        }
        return loc("The shell hasn't reported its folder yet.")
    }
    /// Receives every chunk of shell output on the main actor, in order. `Session` is the
    /// only reader of `shell.output`; output that arrives while this is nil is kept
    /// (up to `pendingOutputLimit` bytes) and delivered as soon as it is set.
    @ObservationIgnored public var onTerminalOutput: (@MainActor ([UInt8]) -> Void)? {
        didSet { flushPendingOutput() }
    }
    /// Called after a reconnect (automatic or manual) when a shell was running at the drop
    /// (not ended by `exit` before it): the terminal opens a new one in the shown folder.
    @ObservationIgnored public var onTerminalReopenNeeded: (@MainActor () -> Void)?
    /// Pastes text from the app (a snippet) into the terminal view the way the user's paste
    /// goes: bracketed when the program turned bracketed paste on, and counted as typing
    /// (`noteTerminalInput`) at once. The pasted bytes reach `sendToTerminal` from the main
    /// queue, before anything queued on it later. false, with nothing pasted or counted, when
    /// the text holds a line end and bracketed paste is off. Set by the terminal view's
    /// controller; nil without a terminal view.
    @ObservationIgnored public var terminalPaste: (@MainActor (String) -> Bool)?
    /// Bumped by every successful automatic reconnect; the app shows «Connection restored».
    public private(set) var connectionRestoredCount = 0

    /// The tab's port forwards (`ssh -L`), in the order of the rules: the saved server's when the
    /// tab opened, then as `setForwardRules` / `addTemporaryForward` changed them.
    public internal(set) var forwards: [ForwardStatus] = []
    /// The listeners of the installed connection, by rule.
    @ObservationIgnored var runningForwards: [UUID: RunningForward] = [:]
    /// The closes of retired listeners, chained; a bind waits for those begun before it.
    @ObservationIgnored var forwardCloses: Task<Void, Never>?

    /// The server refused a command on the installed connection (an account without a shell, such as
    /// an SFTP-only login): the owner and group cannot be changed here (`canChangeOwner`), and copies
    /// on the server go through this Mac (`paste`).
    var commandsRefused = false

    /// The sudo password, once sudo accepted it on the installed connection
    /// (`changeAttributesWithSudo`). Kept only here, in memory: never stored or logged, and
    /// forgotten whenever the connection goes (`detachConnection`: drop, close, failed attempt)
    /// and whenever a new one is installed.
    var sudoPassword: String?

    /// Uploads and downloads of this tab. They run on the current connection's transfer file
    /// system; after a drop they wait for the next connection and go on, closing the tab cancels them.
    @ObservationIgnored public let transfers: TransferManager

    /// Files opened in other apps («Open With…»), by remote path. Kept while the tab is open (a
    /// second «Open With…» reuses the copy); stopped, and their folder removed, when it closes.
    public private(set) var editSessions: [ExactText: EditSession] = [:]
    /// First downloads of «Open With…» still running, by remote path.
    @ObservationIgnored private var editorDownloads: [ExactText: Task<EditSession?, Never>] = [:]
    /// Writes that closing the tab waits for (`finishBeforeClosing`).
    @ObservationIgnored private var writes: [UUID: Task<Void, Never>] = [:]
    /// Renames of several items that are running.
    @ObservationIgnored private var renames: [UUID: (task: Task<RenameResult, Never>, closing: RenameClosing)] = [:]
    /// The tab's folder of copies and the disk it is on, once a copy was made.
    @ObservationIgnored private var editorFolder: (url: URL, local: LocalFileSystem)?

    /// Folders first, then Finder-like name order; hidden items only while `showHidden`, and
    /// only the names the filter lets through (it keeps the order, so it is applied to the
    /// sorted listing).
    public var visibleItems: [RemoteItem] {
        let filter = parsedNameFilter
        // Read for whoever observes this: `listing` is not watched.
        guard !items.isEmpty else { return [] }
        let folded = filter.isEmpty ? [] : listing.names
        var shown: [RemoteItem] = []
        for (index, item) in listing.sorted.enumerated() where showHidden || !item.isHidden {
            if filter.isEmpty || filter.matches(folded[index]) { shown.append(item) }
        }
        return shown
    }

    /// Those of `selected` that are in sight, in their order. A file the name filter hides, a
    /// hidden one while hidden files are off, or one no longer listed is left out: whatever acts
    /// on a selection must not touch a file the person does not see.
    public func inSight(_ selected: [RemoteItem]) -> [RemoteItem] {
        guard !selected.isEmpty else { return [] }
        let shown = Set(visibleItems.map(\.id))
        return selected.filter { shown.contains($0.id) }
    }

    /// A name filter is on. Text of spaces only is none.
    public var isFiltering: Bool { !parsedNameFilter.isEmpty }

    /// How many items the folder would show without the name filter (hidden ones only while
    /// they are shown).
    public var unfilteredCount: Int {
        showHidden ? items.count : items.count { !$0.isHidden }
    }

    /// Clears the filter when it is set and does not match `name`: a file just made or
    /// renamed must not vanish from the list.
    public func clearFilter(ifItHides name: String) {
        if !parsedNameFilter.isEmpty, !parsedNameFilter.matches(name) { nameFilter = "" }
    }

    // MARK: Internal state

    @ObservationIgnored weak var manager: SessionManager?
    @ObservationIgnored var connection: RemoteConnection?
    @ObservationIgnored var fileSystem: RemoteFileSystem?
    @ObservationIgnored private(set) var isClosed = false
    /// The closed tab's last writes are running (`closeEditors`): its connection is still checked.
    @ObservationIgnored private var isFinishingWrites = false
    /// The tab was the selected one when it closed.
    @ObservationIgnored public internal(set) var closedWhileSelected = false
    /// The secrets that last logged in (the target's and its jump servers'); RAM only, for
    /// reconnects during the tab's life.
    @ObservationIgnored private var rememberedSecrets: [CredentialKey: String] = [:]
    /// The servers whose last secret was refused as wrong: their next prompt says so
    /// (`retry: true`).
    @ObservationIgnored private var rejectedSecrets: Set<UUID> = []
    /// Bumped by every connect attempt, drop and close; a stale attempt stops at its next step.
    @ObservationIgnored private var attempt = 0
    /// Identifies the installed connection; disconnect callbacks from older ones are ignored.
    @ObservationIgnored private(set) var connectionID = 0
    @ObservationIgnored private var loadGeneration = 0
    @ObservationIgnored private var loadTask: Task<Result<LoadedFolder, RemoteError>, Never>?
    @ObservationIgnored private var connectTask: Task<ConnectOutcome, Never>?
    @ObservationIgnored private var autoReconnectTask: Task<Void, Never>?
    /// Checks the installed connection every `keepAliveInterval`; stops with it.
    @ObservationIgnored private var keepAliveTask: Task<Void, Never>?
    /// A shell was running when the connection dropped (not ended by `exit` before): the next
    /// successful connect asks the terminal to open a new one (`onTerminalReopenNeeded`).
    @ObservationIgnored private(set) var terminalWasOpenAtDrop = false
    /// When the last shell's output ended while connected, and on which connection.
    @ObservationIgnored private var lastShellEnd: (connectionID: Int, at: ContinuousClock.Instant)?
    /// A shell has run in this tab at some point (decides the notice after a reconnect).
    @ObservationIgnored private var hadShell = false
    /// Bumped whenever a shell is installed or detached; the old shell's readers stop.
    @ObservationIgnored private var shellGeneration = 0
    /// Keystrokes and resizes for the current shell, sent one after another by `shellWriter`.
    @ObservationIgnored private var shellInput: AsyncStream<TerminalInput>.Continuation?
    @ObservationIgnored private var shellWriter: Task<Void, Never>?
    @ObservationIgnored private var shellReader: Task<Void, Never>?
    /// What the running shell reported about its folder and prompt; nil without a shell.
    @ObservationIgnored private var folderTracker: TerminalFolderTracker?
    /// `folderTracker.isAtPrompt`, observable (changed only when it changes).
    private var terminalAtPrompt = false
    /// The time source of the terminal's prompt tracking (replaced in tests).
    @ObservationIgnored package var terminalClock: @Sendable () -> ContinuousClock.Instant = { .now }
    /// The question for the login shell of a connection (`connectionID`); its answer is nil when
    /// the shell is not one Hostdeck can set up or the question failed.
    @ObservationIgnored private var loginShellQuestion: (connectionID: Int, answer: Task<ShellKind?, Never>)?
    /// The running shell's login shell, when it was asked for (the typed `cd` and the paths in a
    /// snippet are quoted for it); nil without a shell or when it is not known.
    @ObservationIgnored public private(set) var terminalShellKind: ShellKind?
    /// The snippet waiting for the shell's prompt (`deliverSnippet`); at most one at a time.
    @ObservationIgnored private var snippetWait: SnippetWait?
    /// The running shell has Hostdeck's prompt hook and is still starting: its first prompt has
    /// not been reached, and no snippet has waited for it in vain.
    @ObservationIgnored private var shellAwaitsFirstPrompt = false
    /// How long a snippet waits for the first prompt of a terminal that is still opening.
    public static let snippetPromptWait: Duration = .seconds(10)
    /// Until when a refused multi-line snippet is offered again to the running shell: one opened
    /// without the prompt hook gives no sign of its first prompt, with which its line editor turns
    /// bracketed paste on. nil for a shell with the hook, or without a shell.
    @ObservationIgnored private var multilinePasteDeadline: ContinuousClock.Instant?
    /// How long after its opening a shell without the prompt hook may take to accept lines.
    public static let multilinePasteWait: Duration = .seconds(5)
    /// How often a waiting snippet looks at the prompt again: the prompt settles, and the wait
    /// runs out, on `terminalClock`, which gives no signal.
    static let snippetPollInterval: Duration = .milliseconds(20)
    /// Output is fed to `onTerminalOutput` in batches of at most this many bytes, one batch per
    /// main-actor turn, so keystrokes (Ctrl-C) are not queued behind a burst like `cat big.log`.
    static let outputBatchLimit = 256 * 1024
    @ObservationIgnored private var pendingOutput: [[UInt8]] = []
    @ObservationIgnored private var pendingOutputBytes = 0
    static let pendingOutputLimit = 1 << 20
    static var shellExitedNotice: String { loc("The terminal session has ended.") }
    /// Closing a tab waits this long at most for its transfers to clean up.
    static let transferShutdownLimit: Duration = .seconds(3)
    /// The same for its renames of several items, all together, counted from `stopRenames`.
    @ObservationIgnored var renameClosingLimit = Session.transferShutdownLimit
    /// A shell whose output ended this shortly before a drop died with the connection (the end
    /// of its output and the drop may reach the session in either order), not by `exit`.
    static let shellEndDropWindow: Duration = .milliseconds(500)

    /// `initialSecret`: the password to log in with first (from a typed address), kept in
    /// memory like a prompted one and never saved to Keychain.
    init(server: Server, manager: SessionManager, initialSecret: String? = nil) {
        self.server = server
        self.manager = manager
        forwards = server.portForwards.map { ForwardStatus(rule: $0, isEnabled: $0.startOnConnect) }
        if let initialSecret {
            let key = CredentialKey(serverID: server.id, kind: .password, identity: server.identity)
            rememberedSecrets[key] = initialSecret
        }
        let owner = WeakSession()
        transfers = TransferManager(fileSystem: { () async throws(RemoteError) -> RemoteFileSystem in
            guard let session = owner.session else { throw .connectionLost }
            return try await session.transferFileSystem()
        }, cleanupFileSystem: { () async throws(RemoteError) -> RemoteFileSystem in
            guard let session = owner.session else { throw .connectionLost }
            return try await session.cleanupFileSystem()
        }, local: manager.localFileSystem, maxParallelFiles: 3, localPaths: .shared, uploadPaths: manager.uploadPaths,
            isConnected: false)
        // Not over FTP: there every request may have to wait for one of the few connections, and a turn
        // must not be held meanwhile.
        if server.proto == .sftp { transfers.pasteTurns = PasteTurns(turns: manager.fileWriteTurns, server: server.id) }
        owner.session = self
        transfers.onRenamedCleared = { [weak self] in self?.noteNameGivenBack(in: $0) }
    }

    /// The installed connection's file system for transfers; `.connectionLost` unless connected.
    func transferFileSystem() async throws(RemoteError) -> RemoteFileSystem {
        guard state == .connected, !isClosed, let connection else { throw .connectionLost }
        return try await connection.transferFileSystem()
    }

    /// The same for removing what pastes left on the server: in a closing tab too, until its
    /// connection is detached.
    private func cleanupFileSystem() async throws(RemoteError) -> RemoteFileSystem {
        guard state == .connected, let connection else { throw .connectionLost }
        return try await connection.transferFileSystem()
    }

    /// The installed connection's file system for the editors' and Quick Look's file reads and
    /// writes (ahead of queued transfers); `.connectionLost` unless connected.
    public func editingFileSystem() async throws(RemoteError) -> RemoteFileSystem {
        guard state == .connected, !isClosed, let connection else { throw .connectionLost }
        return try await connection.editingFileSystem()
    }

    /// Whether `paste` has something to do: connected, and not only items cut from `folder` itself.
    public func canPaste(_ items: [RemoteItem], to folder: String, move: Bool) -> Bool {
        guard state == .connected, !isClosed, !items.isEmpty else { return false }
        return !move || items.contains { ExactText(RemotePath.parent($0.path)) != ExactText(folder) }
    }

    /// Copies or moves `items` of this server (from any folder and any of its tabs) into `folder`
    /// (absolute), as a job in `transfers`. Copies are made by the server itself where it runs
    /// commands for this account, otherwise they go through this Mac.
    @discardableResult
    public func paste(_ items: [RemoteItem], to folder: String, move: Bool) -> TransferJob {
        var copier: ServerCopier?
        if server.proto.supportsTerminal, !commandsRefused, let connection {
            copier = ServerCopier(connection) { [weak self, id = connectionID] in
                if let self, id == self.connectionID { self.commandsRefused = true }
            }
        }
        return transfers.paste(items, to: folder, move: move, via: copier)
    }

    // MARK: Navigation

    private enum Navigation {
        case go, refresh
        /// Like `go`, for a path that was typed.
        case typed
        /// Back/forward: the history to adopt once the listing succeeds.
        case history(NavigationHistory)
    }

    public func open(_ path: String) async throws(RemoteError) {
        try ensureConnected()
        try await load(path, .go)
    }

    /// Opens a folder whose path was typed: when the server has no folder of that name, but has it
    /// in another spelling (composed, decomposed), that one is opened.
    public func openTyped(_ path: String) async throws(RemoteError) {
        try ensureConnected()
        try await load(path, .typed)
    }

    /// How the server spells a path that was typed (composed, decomposed); nil when it has nothing like it, or
    /// does not tell.
    public func storedSpelling(of path: String) async -> String? {
        guard state == .connected, let fileSystem else { return nil }
        return try? await fileSystem.storedSpelling(of: path)
    }

    /// Shows `path` (absolute). Connected: opens it like `open` (errors are thrown). Otherwise
    /// the tab remembers it and the next successful connect opens it, once (also when asked
    /// for while that connect is already loading its start folder); if it cannot be opened
    /// then, the tab stays on the folder the connect showed, with `startFolderNotice`.
    public func showFolder(_ path: String) async throws(RemoteError) {
        guard state == .connected else {
            pendingFolder = path
            return
        }
        pendingFolder = nil
        try await open(path)
    }

    public func up() async throws(RemoteError) {
        try await open(RemotePath.parent(path))
    }

    public func back() async throws(RemoteError) {
        var moved = history
        guard let target = moved.back() else { return }
        try ensureConnected()
        try await load(target, .history(moved))
    }

    public func forward() async throws(RemoteError) {
        var moved = history
        guard let target = moved.forward() else { return }
        try ensureConnected()
        try await load(target, .history(moved))
    }

    public func refresh() async throws(RemoteError) {
        try ensureConnected()
        try await load(path, .refresh)
    }

    /// A file in `folder` was written (a save or an edit upload): the tab showing that folder
    /// lists it again, keeping its selection. The listing runs on its own task, so the write
    /// never waits for it. Other folders, a lost connection and a navigation in flight (it
    /// would be superseded) are left alone; a refresh error is not reported.
    public func noteRemoteChange(in folder: String) {
        guard state == .connected, path == folder, loadingPath == nil else { return }
        Task { [weak self] in try? await self?.refresh() }
    }

    private func ensureConnected() throws(RemoteError) {
        guard state == .connected, fileSystem != nil else { throw .connectionLost }
    }

    /// Lists `requested` and shows it; a newer load supersedes this one (`.cancelled`, nothing
    /// applied).
    private func load(_ requested: String, _ navigation: Navigation) async throws(RemoteError) {
        guard let fs = fileSystem else { throw .connectionLost }
        loadGeneration += 1
        let generation = loadGeneration
        loadTask?.cancel()
        let typed = if case .typed = navigation { true } else { false }
        let task = Task { () -> Result<LoadedFolder, RemoteError> in
            do throws(RemoteError) {
                return .success(try await Self.list(requested, typed: typed, on: fs))
            } catch {
                return .failure(error)
            }
        }
        loadTask = task
        loadingPath = requested

        let result = await withTaskCancellationHandler {
            await task.value
        } onCancel: {
            task.cancel()
        }

        guard generation == loadGeneration else { throw .cancelled }
        loadTask = nil
        loadingPath = nil
        let (target, listed) = try result.get()
        if path.isEmpty {
            history = NavigationHistory(target)
        } else {
            switch navigation {
            case .go, .typed: history.go(target)
            case .history(let moved): history = moved
            case .refresh: break
            }
        }
        // The filter belongs to the folder it was typed for; a refresh or a reconnect shows the
        // same folder and keeps it, and so does the first listing of a tab (text typed while it
        // connected).
        if !path.isEmpty, target != path { nameFilter = "" }
        path = target
        items = listed
        listingGeneration += 1
    }

    private typealias LoadedFolder = (path: String, items: [RemoteItem])

    /// The folder at `path`; one that is not there is looked for in another spelling if the path was
    /// `typed`. With the path of what was listed.
    private nonisolated static func list(_ path: String, typed: Bool,
                                         on fs: RemoteFileSystem) async throws(RemoteError) -> LoadedFolder {
        do throws(RemoteError) {
            return (path, try await fs.list(path))
        } catch {
            guard typed, case .notFound = error else { throw error }
            let stored: String?
            do throws(RemoteError) {
                stored = try await fs.storedSpelling(of: path)
            } catch .connectionLost {
                throw .connectionLost
            } catch .cancelled {
                throw .cancelled
            } catch {
                stored = nil  // a folder on the way cannot be listed
            }
            guard let stored, ExactText(stored) != ExactText(path) else { throw error }
            return (stored, try await fs.list(stored))
        }
    }

    // MARK: Operations (in the shown folder, then refresh)

    public func mkdir(_ name: String) async throws(RemoteError) {
        let fs = try connectedFileSystem()
        let target = RemotePath.join(path, name)
        try await thenRefresh { () async throws(RemoteError) in try await fs.mkdir(target) }
    }

    /// Creates an empty file in the shown folder, never replacing an existing item
    /// (`.alreadyExists`), then refreshes. Only a successful close means the file exists.
    public func createFile(_ name: String) async throws(RemoteError) {
        let fs = try connectedFileSystem()
        let target = RemotePath.join(path, name)
        try await thenRefresh { () async throws(RemoteError) in
            let writer = try await fs.openWrite(target, mode: .createNew, permissions: nil)
            try await writer.close()
        }
    }

    public func rename(_ item: RemoteItem, to newName: String) async throws(RemoteError) {
        let fs = try connectedFileSystem()
        let target = RemotePath.join(path, newName)
        try await thenRefresh { () async throws(RemoteError) in try await fs.rename(item.path, to: target) }
    }

    /// Gives the items of `plan` their new names (`BatchRename`), then lists the folder again if it is still the one
    /// shown. Only for a plan without problems: any other is not begun. `progress` counts the finished items.
    /// Cancelling the calling task stops before the next item, and so does closing the tab, which waits for that
    /// (`renameClosingLimit`). An item that a lost connection left under a temporary name gets its old name, or its
    /// new one, once the tab is connected again; if it cannot, `transfers` has a job that says so.
    public func rename(_ plan: RenamePlan, progress: @escaping @MainActor (Int) -> Void) async -> RenameResult {
        var result = RenameResult()
        guard plan.problemCount == 0, let first = plan.rows.first(where: \.changes) else { return result }
        guard !isClosed, state == .connected, let fs = fileSystem else {
            result.connectionLost = true
            return result
        }
        let id = UUID(), closing = RenameClosing(), transfers = transfers, connection = transfers.connectionNumber
        let rename = BatchRename(plan: plan, fs: fs, closing: closing,
                                 leave: { transfers.leaveRenamed($0, over: connection) }, progress: progress)
        let task = Task { await rename.run() }
        renames[id] = (task, closing)
        result = await withTaskCancellationHandler {
            await task.value
        } onCancel: {
            task.cancel()
        }
        renames[id] = nil
        // Also after a cancel. Somebody on the way to another folder is not held up.
        let folder = ExactText(RemotePath.parent(first.item.path))
        if !isClosed, ExactText(path) == folder, loadingPath.map({ ExactText($0) == folder }) ?? true {
            await Task { try? await refresh() }.value
        }
        return result
    }

    /// A rename of several items is running, or an item it has left under a temporary name is getting a proper one.
    public var isRenaming: Bool { !renames.isEmpty || transfers.isGivingNamesBack }

    /// Items that closing the tab, or connecting it to another server, may leave under a temporary name.
    public var hiddenItems: [HiddenItem] {
        var items = transfers.hiddenItems
        for item in renames.values.compactMap(\.closing.hidden) where !items.contains(item) { items.append(item) }
        return items
    }

    /// Whether the tab may be connected now: the jump servers may have been changed so that it would go to another server
    /// than before, out of reach of `hiddenItems`. Only the person can want that.
    private func mayLeaveHiddenItems(_ manager: SessionManager, interactive: Bool) async -> Bool {
        let items = hiddenItems
        guard !items.isEmpty, let jumps = try? manager.jumpServers(server),
              transfers.isAnotherServer(ServerRoute(to: server, via: jumps)) else { return true }
        return interactive ? await manager.confirmLeaving(items) : false
    }

    /// Tells the renames of several items to stop; the time that `closeEditors` waits for them begins now.
    public func stopRenames() {
        for rename in renames.values {
            rename.closing.begin(limit: renameClosingLimit)
            rename.task.cancel()
        }
    }

    /// An item has a proper name again: the folder is listed anew, after a listing that is under way and may lack it.
    private func noteNameGivenBack(in folder: String) {
        guard let loadTask else { return noteRemoteChange(in: folder) }
        Task { [weak self] in
            _ = await loadTask.value
            self?.noteNameGivenBack(in: folder)
        }
    }

    public func chmod(_ item: RemoteItem, _ permissions: Permissions) async throws(RemoteError) {
        let fs = try connectedFileSystem()
        try await thenRefresh { () async throws(RemoteError) in try await fs.chmod(item.path, permissions) }
    }

    /// One item at a time, in order. The first failure stops the rest:
    /// `.stoppedAt(path: <that item>, reason: <error>)`, after a refresh.
    public func delete(_ items: [RemoteItem]) async throws(RemoteError) {
        let fs = try connectedFileSystem()
        for item in items {
            do {
                try await fs.delete(item)
            } catch {
                try? await refresh()
                throw .stoppedAt(path: item.path, reason: error)
            }
        }
        try? await refresh()
    }

    func connectedFileSystem() throws(RemoteError) -> RemoteFileSystem {
        try ensureConnected()
        guard let fs = fileSystem else { throw .connectionLost }
        return fs
    }

    /// Refreshes after `operation` whether it succeeded or not; a refresh error is not reported.
    private func thenRefresh(_ operation: () async throws(RemoteError) -> Void) async throws(RemoteError) {
        do {
            try await operation()
        } catch {
            try? await refresh()
            throw error
        }
        try? await refresh()
    }

    // MARK: Connecting

    enum ConnectOutcome: Equatable {
        case connected
        /// The user cancelled a prompt (or the attempt was cancelled).
        case cancelled
        case failed(RemoteError)
        /// A drop, close or another attempt took over; this one changed nothing more.
        case superseded
    }

    /// Manual reconnect («Reconnect» / «Try Again»): may ask for a secret only if none is known
    /// or the known password is in doubt (`SessionManager.openConnection`), and puts the server's
    /// own questions to the person. Cancels a scheduled automatic attempt; ignored while
    /// connecting.
    public func reconnect() async {
        guard !isClosed, state != .connecting, state != .connected else { return }
        autoReconnectTask?.cancel()
        autoReconnectTask = nil
        if await runConnect(interactive: true) != .connected { releaseForwardClaims() }
    }

    /// Starts an attempt (state becomes `.connecting` synchronously) and waits for it.
    func runConnect(interactive: Bool) async -> ConnectOutcome {
        attempt += 1
        let current = attempt
        let previous = state
        state = .connecting
        let previousMessage = serverMessage
        setSignInProgress(isAwaiting: false, message: nil)
        // After a drop the terminal says what is going on; it goes back to the drop's notice
        // unless a new shell replaces it.
        if shell == nil, terminalNotice == Self.connectionLostNotice {
            terminalNotice = Self.reconnectingNotice
        }
        let task = Task { await self.establish(
            attempt: current, previous: previous, previousMessage: previousMessage, interactive: interactive) }
        connectTask = task
        let outcome = await withTaskCancellationHandler {
            await task.value
        } onCancel: {
            task.cancel()
        }
        if connectTask == task { connectTask = nil }
        if current == attempt { endReconnectingNotice() }  // e.g. superseded by a drop
        return outcome
    }

    /// The attempt is over without a connection: the panel says the connection is lost again.
    /// Done together with the state change, so the two are never seen out of step.
    private func endReconnectingNotice() {
        if terminalNotice == Self.reconnectingNotice { terminalNotice = Self.connectionLostNotice }
    }

    private func setSignInProgress(isAwaiting: Bool, message: ServerMessage?) {
        if isAwaitingConfirmation != isAwaiting { isAwaitingConfirmation = isAwaiting }
        if serverMessage != message { serverMessage = message }
    }

    /// The attempt failed. An error shown in the tab takes the place of the note that signing in
    /// needs an answer; an automatic attempt shows none and may be what finds that out.
    private func attemptFailed(_ error: RemoteError, interactive: Bool) {
        if interactive {
            reconnectNeedsAnswer = false
            state = .failed(error)
        } else {
            switch error {
            case .signInNeedsAnswer, .jumpFailed(_, _, .signInNeedsAnswer): reconnectNeedsAnswer = true
            default: break
            }
            state = .disconnected
        }
        endReconnectingNotice()
    }

    private func establish(attempt current: Int, previous: State, previousMessage: ServerMessage?,
                           interactive: Bool) async -> ConnectOutcome {
        guard let manager, !isClosed else { return .superseded }
        let mayConnect = await mayLeaveHiddenItems(manager, interactive: interactive)
        guard current == attempt, !isClosed else { return .superseded }
        guard mayConnect else {
            serverMessage = previousMessage
            state = previous
            endReconnectingNotice()
            return .cancelled
        }
        let opened = await manager.openConnection(
            server: server, memorySecrets: rememberedSecrets, rejected: rejectedSecrets, interactive: interactive,
            signInProgress: { [weak self] isAwaiting, message in
                guard let self, current == self.attempt, !self.isClosed else { return }
                self.setSignInProgress(isAwaiting: isAwaiting, message: message)
            })
        guard current == attempt, !isClosed else {
            if case .opened(let connection, _, _) = opened { await connection.close() }
            return .superseded
        }

        let connection: RemoteConnection
        let route: ServerRoute
        switch opened {
        case .cancelled:
            serverMessage = previousMessage
            state = previous
            endReconnectingNotice()
            return .cancelled
        case .failed(let error, let rejected, let refused):
            rememberedSecrets = rememberedSecrets.filter { !refused.contains($0.key.serverID) }
            rejectedSecrets = rejected
            attemptFailed(error, interactive: interactive)
            return .failed(error)
        case .opened(let c, let secrets, let r):
            route = r
            serverMessage = nil
            connection = c
            rememberedSecrets = secrets
            rejectedSecrets = []
        }

        connectionID += 1
        let id = connectionID
        sudoPassword = nil
        commandsRefused = false
        self.connection = connection
        connection.setOnDisconnect { [weak self] in
            Task { @MainActor [weak self] in self?.connectionDropped(id) }
        }

        do {
            let fs = try await connection.fileSystem()
            guard current == attempt, !isClosed else { return .superseded }
            fileSystem = fs
            let home = try? await fs.home()
            guard current == attempt, !isClosed else { return .superseded }
            // Without an answer, what this same server told before still holds.
            homePath = home ?? (route == homeRoute ? homePath : nil)
            homeRoute = route
            try await openStartFolder(fs)
        } catch {
            guard current == attempt, !isClosed else { return .superseded }
            let dead = detachConnection()
            await dead?.close()
            attemptFailed(error, interactive: interactive)
            return .failed(error)
        }
        guard current == attempt, !isClosed else { return .superseded }
        reconnectNeedsAnswer = false
        state = .connected
        startKeepAlive(connection, connectionID: id)
        startForwards()
        transfers.connectionRestored(to: route)
        for edit in editSessions.values { edit.connectionRestored() }
        // Connected again: the panel no longer says the connection is lost. A reopened shell
        // (below) clears the notice once it is installed.
        if shell == nil, terminalNotice == Self.connectionLostNotice || terminalNotice == Self.reconnectingNotice {
            terminalNotice = hadShell ? Self.shellExitedNotice : nil
        }
        if terminalWasOpenAtDrop {
            terminalWasOpenAtDrop = false
            onTerminalReopenNeeded?()
        }
        await openFolderAskedWhileConnecting()
        guard current == attempt, !isClosed else { return .superseded }
        return .connected
    }

    /// A folder asked for (`showFolder`) after this connect chose its start folder, while that
    /// was loading: opened now. If it cannot be, the tab stays where it is with
    /// `startFolderNotice`; a drop meanwhile keeps it for the next connect.
    private func openFolderAskedWhileConnecting() async {
        guard let folder = pendingFolder else { return }
        pendingFolder = nil
        do {
            try await open(folder)
            startFolderNotice = nil
        } catch .cancelled {
            // A newer navigation took over; a drop stopped the load and the folder waits for the
            // next connect.
            if state != .connected, pendingFolder == nil { pendingFolder = folder }
        } catch {
            if state == .connected, !isClosed {
                startFolderNotice = loc("The folder \(folder) is not available — showing \(path).")
            } else if pendingFolder == nil {
                pendingFolder = folder
            }
        }
    }

    /// A folder asked for while not connected (`pendingFolder`, canonicalised first), else the
    /// usual start folder. The asked-for folder is taken at once, so one asked for while this
    /// loads stays pending for `openFolderAskedWhileConnecting`; it is given back if the tab
    /// lands nowhere. If it could not be opened, `startFolderNotice` names it and the folder
    /// shown instead.
    private func openStartFolder(_ fs: RemoteFileSystem) async throws(RemoteError) {
        guard let folder = pendingFolder else {
            try await openShownOrInitialFolder(fs)
            return
        }
        pendingFolder = nil
        do {
            try await load(try await fs.realpath(folder), .go)
            startFolderNotice = nil
            return
        } catch .cancelled {
            if pendingFolder == nil { pendingFolder = folder }
            throw .cancelled
        } catch {}
        do {
            try await openShownOrInitialFolder(fs)
        } catch {
            if pendingFolder == nil { pendingFolder = folder }
            throw error
        }
        startFolderNotice = loc("The folder \(folder) is not available — showing \(path).")
    }

    /// Reconnect: the shown folder. First connect (or it is gone): the server's
    /// initial folder, then home.
    ///
    /// The initial folder may be absolute, `~`, `~/…` or relative to home; it is resolved and
    /// canonicalised (`realpath`) first, so every listed path is absolute. If it cannot be
    /// opened, home is shown with `startFolderNotice`.
    private func openShownOrInitialFolder(_ fs: RemoteFileSystem) async throws(RemoteError) {
        if !path.isEmpty {
            do {
                try await load(path, .refresh)
                return
            } catch .cancelled {
                throw .cancelled
            } catch {}
        }
        // It was not told before: now nothing can be shown without it, so its error counts.
        let home: String
        if let homePath {
            home = homePath
        } else {
            home = try await fs.home()
            homePath = home
        }
        if let initial = server.initialPath,
           let resolved = RemotePath.resolve(initial, relativeTo: home, home: home) {
            do {
                try await load(try await fs.realpath(resolved), .go)
                startFolderNotice = nil
                return
            } catch .cancelled {
                throw .cancelled
            } catch {
                startFolderNotice = loc("The start folder \(initial) is not available — showing the home folder.")
            }
        }
        try await load(home, .go)
    }

    public func dismissStartFolderNotice() {
        startFolderNotice = nil
    }

    /// Clears the installed connection; its late disconnect callback will be ignored. Every
    /// way a connection goes passes here (drop, close, a failed attempt), so the sudo password
    /// is forgotten here, and the port forwards' listeners are closed here.
    private func detachConnection() -> RemoteConnection? {
        let old = connection
        cancelSnippetWait()
        stopForwards()
        keepAliveTask?.cancel()
        keepAliveTask = nil
        connection = nil
        fileSystem = nil
        sudoPassword = nil
        loginShellQuestion = nil
        connectionID += 1
        return old
    }

    private func stopLoading() {
        loadGeneration += 1
        loadTask?.cancel()
        loadTask = nil
        loadingPath = nil
    }

    private func connectionDropped(_ id: Int) {
        guard id == connectionID, let connection else { return }
        if isClosed {
            // Nobody sees the tab any more; closing makes a write that waits for an answer fail,
            // so that closing the tab ends.
            if isFinishingWrites { Task { await connection.close() } }
            return
        }
        let needsAnswer = connection.signInNeededAnswer
        let wasConnected = state == .connected
        attempt += 1 // an attempt still opening the start folder stops here
        stopLoading()
        if shell != nil || shellEndedWithConnection(id) { terminalWasOpenAtDrop = true }
        let dead = detachConnection()
        let deadShell = detachShell()
        reconnectNeedsAnswer = needsAnswer
        state = .disconnected
        terminalNotice = Self.connectionLostNotice
        transfers.connectionLost()
        Task {
            await deadShell?.close()
            await dead?.close()
        }
        if wasConnected { scheduleAutoReconnect() }
    }

    /// Whether the last shell's output ended on connection `id` just before it dropped: then
    /// the drop ended it, not `exit` (see `shellEndDropWindow`).
    private func shellEndedWithConnection(_ id: Int) -> Bool {
        guard let end = lastShellEnd, end.connectionID == id else { return false }
        return ContinuousClock.now - end.at <= Self.shellEndDropWindow
    }

    /// Automatic attempts at the manager's schedule (counted from the drop) until one succeeds;
    /// they never ask for secrets or answers. They stop when the tab is closed, auto-reconnect is
    /// disallowed, signing in turns out to need an answer, or the tab is no longer `.disconnected`
    /// at an attempt's time (a manual reconnect cancels the waiting ones).
    ///
    /// There are none if the lost connection's sign-in needed an answer (`reconnectNeedsAnswer`):
    /// each would only fail, and could send one more request to the person's phone.
    ///
    /// When no attempt is left (none allowed, disallowed meanwhile, an answer is needed, or the
    /// schedule ran out) the tab's forwarded ports are released (`releaseForwardClaims`).
    private func scheduleAutoReconnect() {
        guard allowsAutoReconnect, !reconnectNeedsAnswer, let manager else {
            releaseForwardClaims()
            return
        }
        let schedule = manager.autoReconnectSchedule, wait = manager.autoReconnectWait
        autoReconnectTask?.cancel()
        let dropped = ContinuousClock.now
        autoReconnectTask = Task { [weak self] in
            for time in schedule {
                do { try await wait(time, dropped) } catch { return }
                guard let self, !Task.isCancelled, !self.isClosed, self.state == .disconnected else { return }
                guard self.allowsAutoReconnect else {
                    self.releaseForwardClaims()
                    return
                }
                if await self.runConnect(interactive: false) == .connected {
                    self.connectionRestoredCount += 1
                    return
                }
                if self.reconnectNeedsAnswer { break }
            }
            guard let self, !Task.isCancelled else { return }
            self.releaseForwardClaims()
        }
    }

    // MARK: Keepalive

    /// While connection `id` is installed and the tab connected: one `keepAlive` every
    /// `keepAliveInterval`, never two at once. `keepAliveMisses` misses in a row (`.timeout`
    /// without recent server traffic, `.connectionLost`; any other answer resets) count as a
    /// drop (`connectionDropped`, which closes the connection and schedules the automatic
    /// attempt). The loop ends with the connection (drop, close, reconnect); in a closed tab it
    /// goes on until the last writes have ended.
    private func startKeepAlive(_ connection: RemoteConnection, connectionID id: Int) {
        keepAliveTask?.cancel()
        guard let manager else { return }
        let interval = manager.keepAliveInterval
        let limit = manager.keepAliveMisses
        keepAliveTask = Task { [weak self] in
            var misses = 0
            while true {
                do { try await Task.sleep(for: interval) } catch { return }
                guard let self, self.isLive(id) else { return }
                var failure: RemoteError?
                do throws(RemoteError) {
                    try await connection.keepAlive()
                } catch {
                    failure = error
                }
                // A result for a connection that is gone by now is ignored.
                guard !Task.isCancelled, self.isLive(id) else { return }
                switch failure {
                case .timeout?:
                    // No answer in time, but the server sent something lately: a busy link
                    // (an upload ahead of the answer), not a dead one. Neither a miss nor proof.
                    if let last = connection.lastActivity, ContinuousClock.now - last < interval { continue }
                    misses += 1
                case .connectionLost?:
                    misses += 1
                default:
                    misses = 0  // an answer, even an error status, proves the server is alive
                }
                if misses >= limit {
                    self.connectionDropped(id)
                    return
                }
            }
        }
    }

    private func isLive(_ id: Int) -> Bool {
        id == connectionID && (!isClosed || isFinishingWrites) && state == .connected && connection != nil
    }

    /// Tab closed: cancels pending work and auto attempts, closes the shell and connection.
    func shutdown() async {
        guard !isClosed else { return }
        isClosed = true
        cancelSnippetWait()
        attempt += 1
        autoReconnectTask?.cancel()
        autoReconnectTask = nil
        connectTask?.cancel()
        connectTask = nil
        setSignInProgress(isAwaiting: false, message: nil)
        stopLoading()
        // The transfers are told to stop first: a write below may wait for a connection that one of
        // them holds. They remove their partial files from here on, while the connection is still open.
        transfers.close()
        // A copy's upload that is running ends (never cut off), on the open connection, unless that
        // connection turns out to be dead.
        isFinishingWrites = true
        await closeEditors()
        isFinishingWrites = false
        await transfers.cancelAll(waitingAtMost: Self.transferShutdownLimit)
        rememberedSecrets = [:]
        let oldShell = detachShell()
        let old = detachConnection()
        await oldShell?.close()
        await old?.close()
        // Every listener is closed (its port free) before another tab may claim the port.
        await forwardCloses?.value
        manager?.releaseForwardPorts(session: id)
    }

    // MARK: External editor

    /// «Open With…»: downloads the file into a private copy (first time only), opens it in `app`
    /// (nil = the system's default) and uploads every save (see `EditSession`). Opening the
    /// same file again reuses its copy: it is downloaded again only when it has no un-uploaded
    /// edits and the server's file changed. Failures are reported through
    /// `SessionManager.externalEditing`.
    public func openInEditor(_ item: RemoteItem, app: URL?) async {
        guard let manager, let editing = manager.externalEditing, !isClosed else { return }
        let edit: EditSession
        if let existing = editSessions[item.id] {
            await existing.refreshFromServerIfUnchanged()
            edit = existing
        } else if let download = editorDownloads[item.id] {
            guard let started = await download.value else { return }
            edit = started
        } else {
            let local = manager.localFileSystem
            let created = EditSession(item: item, session: self, local: local, watcher: editing.watcher,
                                      cacheRoot: editing.cacheRoot, debounce: editing.debounce)
            created.onStateChange = { [weak self] edit in
                guard let self, let report = self.manager?.externalEditing?.report else { return }
                report(self, .stateChanged(edit))
            }
            editorFolder = (editing.cacheRoot.appendingPathComponent(id.uuidString, isDirectory: true), local)
            editing.report(self, .downloading(item))
            let download = Task { [weak self] () -> EditSession? in
                do throws(RemoteError) {
                    _ = try await created.start()
                    return created
                } catch {
                    if error != .cancelled, let self { editing.report(self, .openFailed(item, error.userMessage)) }
                    return nil
                }
            }
            editorDownloads[item.id] = download
            let started = await download.value
            editorDownloads[item.id] = nil
            guard let started else { return }
            guard !isClosed else {
                started.stop()
                return
            }
            editSessions[item.id] = started
            edit = started
        }
        guard let url = edit.localURL, !isClosed else { return }
        if let message = await editing.open(url, app) {
            editing.report(self, .openFailed(item, message))
        }
    }

    /// `write` writes a file over this tab's connection from outside its own edits: closing the
    /// tab or quitting lets it end first, as it does an upload of a copy.
    public func finishBeforeClosing(_ write: Task<some Sendable, Never>) {
        let id = UUID()
        writes[id] = Task { [weak self] in
            _ = await write.value
            self?.writes[id] = nil
        }
    }

    /// Ends external editing in this tab (closing it, quitting): downloads stop, running uploads
    /// (also those given to `finishBeforeClosing`) end, every copy is stopped and the tab's folder
    /// of copies removed. Renames of several items stop, too; they are waited for `renameClosingLimit` at most.
    public func closeEditors() async {
        stopRenames()
        let downloads = Array(editorDownloads.values)
        for download in downloads { download.cancel() }
        for download in downloads { _ = await download.value }
        let edits = Array(editSessions.values)
        editSessions = [:]
        for edit in edits { await edit.close() }
        for write in Array(writes.values) { await write.value }
        for rename in Array(renames.values) { await rename.closing.wait(for: rename.task) }
        if let folder = editorFolder, folder.local.exists(folder.url) {
            try? folder.local.removeItem(folder.url)
        }
    }

    // MARK: Terminal

    private enum TerminalInput: Sendable {
        case bytes([UInt8])
        case resize(cols: Int, rows: Int)
    }

    /// The command «Open in Terminal» copies when a shell is already open (it never
    /// writes into the running program, which may be `vi`). nil when the path has control
    /// characters: nothing is copied, the UI shows `RemoteShellCommand.unsafeFolderNotice`.
    public func cdCommand(for path: String) -> String? {
        RemoteShellCommand.copyableCd(path)
    }

    /// The user closed the note shown over a running terminal.
    public func dismissTerminalNotice() {
        guard shell != nil else { return }
        terminalNotice = nil
    }

    /// Opens a shell on this tab's connection (no new login) and makes it `cd` into `path`,
    /// or the shown folder. Does nothing if a shell is open or being opened, or the tab is
    /// not connected. A refusal (`.shellUnavailable`) only sets `terminalNotice`; the files
    /// stay connected. A folder with control characters in its path is never typed into the
    /// PTY: the shell stays in its default folder and `terminalNotice` says why. An FTP tab
    /// never has a shell (`ServerProtocol.supportsTerminal`), so it is never reopened either.
    ///
    /// With «Track the terminal's folder» on, the login shell is asked for once per connection
    /// (while the shell opens; at most `runCommand`'s timeout); for bash, zsh and fish the
    /// prompt hook with a new session token is typed in the same write as the `cd`.
    public func openTerminal(at path: String? = nil, cols: Int, rows: Int) async {
        guard server.proto.supportsTerminal, shell == nil, !isOpeningTerminal, !isClosed, state == .connected,
              let connection else { return }
        let target = path ?? self.path
        let unsafeTarget = !target.isEmpty && !RemoteShellCommand.isSafeForTerminal(target)
        let cdTarget = target.isEmpty || unsafeTarget ? nil : target
        let id = connectionID
        isOpeningTerminal = true
        defer { isOpeningTerminal = false }
        let detection = manager?.trackTerminalFolder() == true ? loginShell(of: connection, connectionID: id) : nil

        let opened: RemoteShell
        do {
            opened = try await connection.openShell(cols: max(cols, 1), rows: max(rows, 1))
        } catch {
            reportTerminalFailure(error, connectionID: id)
            return
        }
        let token = ShellIntegration.makeToken()
        let kind = await detection?.value
        let setup = kind.map { ShellIntegration.setupLine($0, token: token) }
        let opening = RemoteShellCommand.openingLine(cd: cdTarget, setup: setup, shell: kind)
        do {
            // The opening line goes first, before any keystroke can be queued (none can: no
            // shell yet).
            if let opening { try await opened.write(Array(opening.utf8)) }
        } catch {
            await opened.close()
            reportTerminalFailure(error, connectionID: id)
            return
        }
        guard id == connectionID, !isClosed, state == .connected, shell == nil else {
            await opened.close()
            return
        }
        // The shell's first keyed prompt follows the setup line; any line after it is still
        // waiting to be read then.
        let pendingLines = max((opening?.filter { $0 == "\n" }.count ?? 0) - 1, 0)
        install(opened, token: setup == nil ? nil : token, shellKind: kind, pendingLines: pendingLines)
        if unsafeTarget { terminalNotice = RemoteShellCommand.unsafeFolderNotice }
    }

    /// The login shell of connection `id`, asked at most once per connection: every shell of the
    /// connection waits for the same answer, and a failed question (a restricted server, a
    /// timeout) is not repeated.
    private func loginShell(of connection: RemoteConnection, connectionID id: Int) -> Task<ShellKind?, Never> {
        if let asked = loginShellQuestion, asked.connectionID == id { return asked.answer }
        let answer = Task { () -> ShellKind? in
            do {
                return ShellKind(loginShellPath: try await connection.runCommand(ShellIntegration.detectCommand))
            } catch {
                return nil
            }
        }
        loginShellQuestion = (id, answer)
        return answer
    }

    /// A drop sets its own notice; a cancelled attempt says nothing.
    private func reportTerminalFailure(_ error: RemoteError, connectionID id: Int) {
        cancelSnippetWait()  // no shell for it to wait for
        guard id == connectionID, !isClosed, state == .connected else { return }
        if case .cancelled = error { return }
        terminalNotice = error.userMessage
    }

    /// Keystrokes from the terminal view; dropped when there is no shell.
    public func sendToTerminal(_ bytes: [UInt8]) {
        guard !bytes.isEmpty else { return }
        shellInput?.yield(.bytes(bytes))
    }

    /// An OSC sequence in the shell's output (7, 1337 or 133; `payload`: the bytes after
    /// `code;`), as the terminal view parses it. Ignored without a shell.
    public func noteTerminalOSC(code: Int, payload: ArraySlice<UInt8>) {
        updateFolderTracker { $0.handleOSC(code: code, payload: payload) }
    }

    /// The shell's OSC 7 report as the terminal view gives it (`file://host/path`).
    public func noteTerminalDirectory(_ url: String) {
        updateFolderTracker { $0.hostDirectory(url) }
    }

    /// The user typed or pasted `bytes` into the terminal (never the terminal's own answers to
    /// the program's queries): the shell is no longer known to wait at its prompt, and text left
    /// on the line keeps the next prompt from counting (`TerminalFolderTracker`).
    public func noteTerminalInput(_ bytes: [UInt8]) {
        cancelSnippetWait()
        updateFolderTracker { $0.userTyped(bytes) }
    }

    /// «Open in Terminal» while the shell waits at Hostdeck's prompt (`canTypeIntoTerminal`):
    /// types ` cd -- '<path>'` (quoted for the login shell) and Enter, which counts as typing (no second `cd` before the next
    /// prompt). false, with nothing typed, when it may not or the path is not safe for the
    /// terminal; the caller then copies the command instead.
    public func typeCdIntoTerminal(_ path: String) -> Bool {
        guard canTypeIntoTerminal, let command = RemoteShellCommand.copyableCd(path, shell: terminalShellKind) else {
            return false
        }
        let line = Array(" \(command)\r".utf8)
        sendToTerminal(line)
        noteTerminalInput(line)
        return true
    }

    /// A snippet waiting for the prompt (`deliverSnippet`); `cancelled` ends its wait.
    @MainActor private final class SnippetWait {
        var cancelled = false
    }

    /// Ends the wait of the snippet waiting for the prompt, if any.
    private func cancelSnippetWait() {
        snippetWait?.cancelled = true
        snippetWait = nil
    }

    /// Pastes `text` into the terminal through `terminalPaste`, so it counts as typing, and with
    /// `run` presses Enter after it only when the shell waited at a settled prompt
    /// (`canTypeIntoTerminal`, decided before the paste, which itself counts as typing).
    ///
    /// With no shell yet, one still opening (the caller has shown the terminal, which opens it)
    /// or one with Hostdeck's prompt hook that has not reached its first prompt, it first waits
    /// up to `snippetPromptWait` for the prompt; when that runs out the text is pasted without
    /// Enter (and later snippets no longer wait for that shell). A shell opened without the
    /// prompt hook ends the wait as soon as it is open (the text then goes without Enter). The wait is ended (`.cancelled`,
    /// nothing pasted) by the user's typing, a drop, closing the tab, a failure to open the
    /// shell, another snippet, or the task's cancellation. Without a shell or a paste route
    /// nothing is written (the text is never typed into the shell around the terminal view).
    /// Text with a line end while bracketed paste is off is refused by the paste route
    /// (`.refusedMultiline`, nothing written); to a shell without the prompt hook it is offered
    /// again until `multilinePasteWait` after the shell opened.
    public func deliverSnippet(_ text: String, run: Bool) async -> SnippetDelivery {
        cancelSnippetWait()
        guard server.proto.supportsTerminal, !isClosed, state == .connected else { return .cancelled }
        var wait = SnippetWait()
        snippetWait = wait
        defer { if snippetWait === wait { snippetWait = nil } }

        if shell == nil || isOpeningTerminal || shellAwaitsFirstPrompt {
            let start = terminalClock()
            // A shell without the prompt hook never reports a prompt: once it is open, waiting
            // longer cannot help.
            while !canTypeIntoTerminal, shell == nil || isOpeningTerminal || shellAwaitsFirstPrompt {
                if terminalClock() - start >= Self.snippetPromptWait {
                    shellAwaitsFirstPrompt = false
                    break
                }
                try? await Task.sleep(for: Self.snippetPollInterval)
                if wait.cancelled || Task.isCancelled { return .cancelled }
            }
        }
        guard !wait.cancelled, !Task.isCancelled, shell != nil, terminalPaste != nil else { return .cancelled }
        let pressReturn = run && canTypeIntoTerminal
        let generation = shellGeneration
        while true {
            // Read anew each time: the terminal view may go while the text waits.
            guard let terminalPaste else { return .cancelled }
            if terminalPaste(text) { break }
            guard text.contains(where: \.isNewline), let deadline = multilinePasteDeadline,
                  terminalClock() < deadline else { return .refusedMultiline }
            try? await Task.sleep(for: Self.snippetPollInterval)
            if wait.cancelled || Task.isCancelled { return .cancelled }
        }
        guard pressReturn else { return run ? .insertedNotRun : .inserted }

        // The paste's bytes are on their way; anything typed meanwhile, or a new shell, means
        // the line may no longer hold just the snippet: no Enter.
        wait = SnippetWait()
        snippetWait = wait
        await mainQueueTurn()
        guard !wait.cancelled, !Task.isCancelled, generation == shellGeneration, !isClosed else {
            return .insertedNotRun
        }
        let enter = Array("\r".utf8)
        sendToTerminal(enter)
        noteTerminalInput(enter)
        return .ran
    }

    /// Returns once the main queue has run what was queued on it before: the terminal view sends
    /// a paste's bytes to the shell from there, so a keystroke sent after this follows them.
    private func mainQueueTurn() async {
        await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
            DispatchQueue.main.async { done.resume() }
        }
    }

    /// Applies `change` to the running shell's tracker and publishes what changed.
    private func updateFolderTracker(_ change: (inout TerminalFolderTracker) -> Void) {
        guard var tracker = folderTracker else { return }
        change(&tracker)
        folderTracker = tracker
        if terminalFolder.map(ExactText.init) != tracker.folder.map(ExactText.init) { terminalFolder = tracker.folder }
        if terminalAtPrompt != tracker.isAtPrompt { terminalAtPrompt = tracker.isAtPrompt }
        if tracker.isAtPrompt { shellAwaitsFirstPrompt = false }
    }

    /// The terminal view's size changed; dropped when there is no shell.
    public func resizeTerminal(cols: Int, rows: Int) {
        guard cols > 0, rows > 0 else { return }
        shellInput?.yield(.resize(cols: cols, rows: rows))
    }

    /// `token`: the session token of the prompt hook typed into the shell; nil without one.
    /// `pendingLines`: lines already written that the shell reads after its first keyed prompt.
    private func install(_ newShell: RemoteShell, token: String?, shellKind: ShellKind? = nil, pendingLines: Int = 0) {
        shellGeneration += 1
        let generation = shellGeneration
        shell = newShell
        terminalShellKind = shellKind
        hadShell = true
        terminalNotice = nil
        folderTracker = TerminalFolderTracker(token: token, pendingLines: pendingLines, clock: terminalClock)
        shellAwaitsFirstPrompt = token != nil
        multilinePasteDeadline = token == nil ? terminalClock() + Self.multilinePasteWait : nil

        let (input, continuation) = AsyncStream.makeStream(of: TerminalInput.self)
        shellInput = continuation
        // One writer per shell keeps keystrokes and resizes in order.
        shellWriter = Task {
            for await item in input {
                switch item {
                case .bytes(let bytes): try? await newShell.write(bytes)
                case .resize(let cols, let rows): try? await newShell.resize(cols: cols, rows: rows)
                }
            }
        }
        // The only reader of `output` (an AsyncStream must not be iterated twice). It runs off
        // the main actor and only queues chunks; `drainOutput` feeds them in bounded batches.
        let queue = TerminalOutputQueue(batchLimit: Self.outputBatchLimit)
        let output = newShell.output
        let scheduleDrain: @Sendable () -> Void = { [weak self] in
            Task { @MainActor [weak self] in self?.drainOutput(queue, generation: generation) }
        }
        shellReader = Task.detached {
            for await chunk in output {
                if queue.append(chunk) { scheduleDrain() }
            }
            if queue.finish() { scheduleDrain() }
        }
    }

    /// One batch per main-actor turn; another turn is scheduled while output is queued. After
    /// the last byte of a finished stream, the shell's end is handled.
    private func drainOutput(_ queue: TerminalOutputQueue, generation: Int) {
        let next = queue.take()
        if !next.batch.isEmpty { deliverOutput(next.batch, generation: generation) }
        if next.more {
            Task { @MainActor [weak self] in self?.drainOutput(queue, generation: generation) }
        } else if next.ended {
            shellOutputEnded(generation: generation)
        }
    }

    private func deliverOutput(_ chunk: [UInt8], generation: Int) {
        guard generation == shellGeneration else { return }
        if let onTerminalOutput {
            onTerminalOutput(chunk)
            return
        }
        pendingOutput.append(chunk)
        pendingOutputBytes += chunk.count
        while pendingOutputBytes > Self.pendingOutputLimit, !pendingOutput.isEmpty {
            pendingOutputBytes -= pendingOutput.removeFirst().count
        }
    }

    private func flushPendingOutput() {
        guard let onTerminalOutput, !pendingOutput.isEmpty else { return }
        let chunks = pendingOutput
        pendingOutput = []
        pendingOutputBytes = 0
        for chunk in chunks { onTerminalOutput(chunk) }
    }

    /// `output` finished. With the connection still up, the shell exited (`exit`); a drop
    /// is handled (and its notice set) by `connectionDropped`, which may run before or after.
    private func shellOutputEnded(generation: Int) {
        guard generation == shellGeneration, shell != nil else { return }
        let ended = detachShell()
        if state == .connected {
            terminalNotice = Self.shellExitedNotice
            lastShellEnd = (connectionID, ContinuousClock.now)
        }
        Task { await ended?.close() }
    }

    /// Forgets the current shell and stops its writer; the caller closes it.
    private func detachShell() -> RemoteShell? {
        let old = shell
        cancelSnippetWait()
        shellGeneration += 1
        shell = nil
        terminalShellKind = nil
        folderTracker = nil
        terminalFolder = nil
        terminalAtPrompt = false
        shellAwaitsFirstPrompt = false
        multilinePasteDeadline = nil
        shellInput?.finish()
        shellInput = nil
        shellWriter = nil
        shellReader = nil
        return old
    }
}

/// Lets the transfer manager reach its session without keeping it alive.
@MainActor
private final class WeakSession {
    weak var session: Session?
}
