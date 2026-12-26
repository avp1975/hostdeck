import CryptoKit
import Foundation
import Observation

/// How a tab opens remote files in other apps («Open With…»). The app sets it on
/// `SessionManager`; without it `Session.openInEditor` does nothing.
public struct ExternalEditing {
    /// Copies go to `<cacheRoot>/<session-id>/<uuid>/<name>`, each with a record beside its
    /// folder (`<uuid>.json`); in the app the root is
    /// `~/Library/Application Support/Hostdeck/Edit`.
    public var cacheRoot: URL
    public var watcher: FileWatcher
    /// A save is uploaded once the copy has been quiet this long.
    public var debounce: Duration
    /// Opens a local file in an app (nil = the system's default for its type). Returns a localized
    /// error message, nil on success.
    public var open: @MainActor (URL, URL?) async -> String?
    /// What the app shows: hints, alerts, the server-change question.
    public var report: @MainActor (Session, ExternalEditorEvent) -> Void

    public init(cacheRoot: URL, watcher: FileWatcher, debounce: Duration = .milliseconds(500),
                open: @escaping @MainActor (URL, URL?) async -> String?,
                report: @escaping @MainActor (Session, ExternalEditorEvent) -> Void) {
        self.cacheRoot = cacheRoot
        self.watcher = watcher
        self.debounce = debounce
        self.open = open
        self.report = report
    }
}

public enum ExternalEditorEvent {
    /// A first «Open With…» of the file: its copy is being downloaded.
    case downloading(RemoteItem)
    /// The copy could not be downloaded or opened (localized message).
    case openFailed(RemoteItem, String)
    /// `EditSession.state` changed.
    case stateChanged(EditSession)
}

/// A remote file opened in another app: a private local copy that is watched and written back
/// to the server after every save.
///
/// - A save is uploaded `debounce` after the copy last changed, and only if its content (hash)
///   differs from what was last downloaded or uploaded.
/// - After a write that may have been cut short, the copy counts as not uploaded whatever it
///   holds, and nothing is downloaded over it.
/// - Before writing, the server's size and date must still match `snapshot`; otherwise the state
///   is `.conflict` and nothing is written until `resolveConflict(overwrite: true)`.
/// - The file is written over in place (`openWrite(.overwrite)`), so its mode and owner stay.
/// - Without a connection the state is `.waitingForConnection`; the session calls
///   `connectionRestored()` after a reconnect and the copy is uploaded then.
/// - A record beside the copy's folder says where the copy came from (`EditRecord`); it is
///   removed with the copy. Failing to write it stops nothing.
/// - Another writer of the same file ends first (`FileWriteTurns`); then the server's file is
///   checked, also after «Overwrite», which was not about what that writer left.
/// - Checks, uploads and refreshes run one at a time; changes during an upload lead to one more
///   check after it.
@MainActor @Observable
public final class EditSession: Identifiable {
    public enum State: Equatable, Sendable {
        case idle, uploading
        case uploaded(Date)
        /// The file on the server is no longer the one downloaded (or last uploaded): `current`.
        case conflict(RemoteItem)
        case waitingForConnection
        case failed(String)
    }

    public let id = UUID()
    /// As listed when opened.
    public let item: RemoteItem
    public private(set) var state: State = .idle
    /// The copy, once `start()` has downloaded it.
    public private(set) var localURL: URL?
    /// The server's size and date at the download or the last upload.
    public private(set) var snapshot: RemoteFileSnapshot?
    /// An upload may have truncated the file and did not end completely: the server's copy may
    /// be cut short. The next upload still checks the server (and asks); the UI says why the
    /// file may differ.
    public private(set) var serverCopyMayBeIncomplete = false
    /// Checks, uploads or a refresh are running or queued.
    public var isBusy: Bool { pendingJobs > 0 }

    /// Called after every change of `state` (not after `stop()`).
    @ObservationIgnored var onStateChange: (@MainActor (EditSession) -> Void)?
    /// Checks that have ended (tests wait for them).
    @ObservationIgnored private(set) var completedChecks = 0

    @ObservationIgnored private weak var session: Session?
    private let sessionID: UUID
    private let local: LocalFileSystem
    private let watcher: FileWatcher
    private let cacheRoot: URL
    private let debounce: Duration
    /// What is checked and written: the item's path, or a symlink's target.
    @ObservationIgnored private var targetPath: String
    /// Hash of the copy's content as last downloaded or uploaded.
    @ObservationIgnored private var baseHash: Data?
    /// What the record beside the copy's folder says (or should say, if it could not be written).
    @ObservationIgnored private var record: EditRecord?
    @ObservationIgnored private var token: WatchToken?
    @ObservationIgnored private var debounceTask: Task<Void, Never>?
    /// The last queued job; each job waits for the one before it.
    @ObservationIgnored private var tail: Task<Void, Never>?
    private var pendingJobs = 0
    /// A check is queued and has not started yet: more changes need no other one.
    @ObservationIgnored private var checkQueued = false
    /// Automatic uploads wait while this is above 0 (close questions are open, one pause per
    /// review); `missedCheck`: a change came meanwhile.
    @ObservationIgnored private var pauses = 0
    @ObservationIgnored private var missedCheck = false
    /// `.connectionLost` while the tab said connected was already retried once since the copy
    /// started waiting (no loop on a channel that keeps failing); cleared by a reconnect or by
    /// an outcome other than `.waitingForConnection`.
    @ObservationIgnored private var retriedWhileConnected = false
    /// The re-download that is running or queued (`refreshFromServerIfUnchanged`). It is not a
    /// write, so closing (and a close question) cancels it instead of waiting for it.
    @ObservationIgnored private var refreshJob: Task<Void, Never>?
    /// `close()` was called: no new jobs start.
    @ObservationIgnored private var closing = false
    @ObservationIgnored private var stopped = false

    nonisolated static let blockSize = 256 * 1024
    /// Folders 0700 and the copy 0600: it may be a config with secrets.
    nonisolated static let folderMode: UInt16 = 0o700
    nonisolated static let fileMode: UInt16 = 0o600

    public init(item: RemoteItem, session: Session, local: LocalFileSystem, watcher: FileWatcher, cacheRoot: URL,
                debounce: Duration = .milliseconds(500)) {
        self.item = item
        self.session = session
        self.sessionID = session.id
        self.local = local
        self.watcher = watcher
        self.cacheRoot = cacheRoot
        self.debounce = debounce
        self.targetPath = item.path
    }

    /// The folder of the copy (`<cacheRoot>/<session-id>/<uuid>`), once started.
    private var folder: URL? { localURL?.deletingLastPathComponent() }

    private func setState(_ new: State) {
        guard new != state else { return }
        // An outcome other than "no connection" ends the wait (`.uploading` is part of a try).
        if new != .waitingForConnection, new != .uploading { retriedWhileConnected = false }
        state = new
        if !stopped, !closing { onStateChange?(self) }
    }

    // MARK: Start and stop

    /// Downloads the file (a symlink's target) into `<cacheRoot>/<session-id>/<uuid>/<name>`,
    /// remembers the server's size and date and the content's hash, and starts watching.
    /// Cancelling the calling task stops the download (`.cancelled`, nothing left behind).
    ///
    /// The file gets its name only when it is complete and its record is written: a crash before
    /// that leaves nothing that the next launch could take for an edit.
    public func start() async throws(RemoteError) -> URL {
        if let localURL { return localURL }
        guard let session, !stopped else { throw .cancelled }
        // The copy gets this name. A path would put it over another file, and `stop()` would remove that file's folder.
        guard RemotePath.isEntryName(item.name) else { throw .other(TransferPlanner.noFileName) }
        let fs = try await session.editingFileSystem()
        var target = item.path
        var current = try await fs.stat(target)
        if case .symlink(target: .file?) = current.kind {
            target = try await fs.realpath(item.path)
            current = try await fs.stat(target)
        }
        guard current.kind == .file else { throw .notRegularFile(item.path) }

        let sessionFolder = cacheRoot.appendingPathComponent(sessionID.uuidString, isDirectory: true)
        let folder = sessionFolder.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let url = folder.appendingPathComponent(item.name, isDirectory: false)
        let temporary = EditCopy.temporaryDownload(in: folder)
        let hash: Data
        do {
            try EditCopy.makeFolder(cacheRoot, local)
            try EditCopy.makeFolder(sessionFolder, local)
            try EditCopy.makeFolder(folder, local)
        } catch {
            throw .other(error.message)
        }
        do {
            hash = try await EditCopy.download(target, from: fs, to: temporary, local: local)
        } catch {
            try? local.removeItem(folder)
            throw error
        }
        let server = session.server
        let record = EditRecord(
            serverID: server.id, serverName: server.displayName, address: server.address, proto: server.proto,
            path: item.path, targetPath: target, name: item.name, size: current.size, modified: current.modified,
            hash: hash, opened: Date(), writeStarted: false)
        if !stopped { await EditCopy.write(record, to: EditRecord.url(forCopyFolder: folder), local: local) }
        guard !stopped else {
            removeCopy(folder)
            throw .cancelled
        }
        do {
            try local.moveItem(temporary, to: url, replacing: true)
        } catch {
            removeCopy(folder)
            throw .other(error.message)
        }
        self.record = record
        targetPath = target
        snapshot = RemoteFileSnapshot(current)
        baseHash = hash
        localURL = url
        token = watcher.watch(folder) { [weak self] in
            Task { @MainActor [weak self] in self?.localChanged() }
        }
        return url
    }

    private func removeCopy(_ folder: URL) {
        try? local.removeItem(folder)
        try? local.removeItem(EditRecord.url(forCopyFolder: folder))
    }

    /// Changes the record and writes it. A failure is not reported: the copy and its upload do
    /// not depend on it.
    private func updateRecord(_ change: (inout EditRecord) -> Void) async {
        guard !stopped, var changed = record, let folder else { return }
        change(&changed)
        record = changed
        let url = EditRecord.url(forCopyFolder: folder)
        await EditCopy.write(changed, to: url, local: local)
        // Stopped while it was being written: it must not come back.
        if stopped { try? local.removeItem(url) }
    }

    /// Stops watching and removes the copy's folder and record. A job that is running finishes
    /// (its write is never cut off); `close()` waits for it first.
    public func stop() {
        guard !stopped else { return }
        stopped = true
        debounceTask?.cancel()
        debounceTask = nil
        token?.cancel()
        token = nil
        if let folder { removeCopy(folder) }
    }

    /// The tab is closing: no new job starts, a re-download is cancelled (the copy stays as it
    /// was), a running check or upload ends (its write is never cut off), then `stop()`.
    func close() async {
        closing = true
        debounceTask?.cancel()
        cancelRefresh()
        await waitUntilIdle()
        stop()
    }

    private func cancelRefresh() {
        refreshJob?.cancel()
        refreshJob = nil
    }

    // MARK: Changes

    private func localChanged() {
        guard !stopped, !closing else { return }
        debounceTask?.cancel()
        let delay = debounce
        debounceTask = Task { [weak self] in
            if delay > .zero {
                do { try await Task.sleep(for: delay) } catch { return }
            }
            guard !Task.isCancelled else { return }
            self?.requestCheck()
        }
    }

    private func requestCheck() {
        guard !stopped, !closing else { return }
        if pauses > 0 {
            missedCheck = true
            return
        }
        guard !checkQueued else { return }
        checkQueued = true
        enqueue { [self] in
            checkQueued = false
            await check(force: false)
        }
    }

    /// Runs `job` after every job queued before it.
    @discardableResult
    private func enqueue(_ job: @escaping @MainActor () async -> Void) -> Task<Void, Never> {
        let previous = tail
        pendingJobs += 1
        let task = Task { @MainActor [self] in
            await previous?.value
            await job()
            pendingJobs -= 1
        }
        tail = task
        return task
    }

    private func waitUntilIdle() async {
        while pendingJobs > 0, let tail { await tail.value }
    }

    /// The tab reconnected: a copy waiting for the connection is uploaded now.
    func connectionRestored() {
        guard state == .waitingForConnection else { return }
        retriedWhileConnected = false
        requestCheck()
    }

    /// The content differs from what was last downloaded or uploaded (waits for a running
    /// upload first). After a write that may have been cut short this is true whatever the copy
    /// holds. A copy that is gone counts as unchanged; one that cannot be read, as changed.
    public func hasUnuploadedChanges() async -> Bool {
        await waitUntilIdle()
        guard !stopped, let url = localURL else { return false }
        switch await EditCopy.hash(url, local: local) {
        case .hash(let hash): return serverCopyMayBeIncomplete || hash != baseHash
        case .missing: return false
        case .unreadable: return true
        }
    }

    /// What `uploadNow()` ended with. The caller shows it: when the state did not change (the
    /// copy was already waiting, the same failure again) no `onStateChange` comes.
    public enum UploadOutcome: Equatable, Sendable {
        /// Nothing is left to upload.
        case done
        case waitingForConnection
        /// The server's file changed; the server-change question decides (`resolveConflict`).
        case conflict(RemoteItem)
        case failed(String)
    }

    static var keepsChangingMessage: String { loc("The file keeps changing — save it in the editor again.") }

    /// «Upload and Close»: checks and uploads the copy now (no debounce, also while uploads
    /// are paused). A copy that changed again during the upload is checked again (up to 3 times).
    public func uploadNow() async -> UploadOutcome {
        guard !stopped else { return .done }
        debounceTask?.cancel()
        for _ in 0..<3 {
            await enqueue { [self] in await check(force: false) }.value
            guard await hasUnuploadedChanges() else { return .done }
            switch state {
            case .waitingForConnection: return .waitingForConnection
            case .conflict(let current): return .conflict(current)
            case .failed(let message): return .failed(message)
            case .idle, .uploading, .uploaded: continue
            }
        }
        return .failed(Self.keepsChangingMessage)
    }

    /// The answer to `.conflict`: «Overwrite» uploads the copy as it is now without the server
    /// check; «Cancel» leaves the server alone (the next save asks again).
    public func resolveConflict(overwrite: Bool) async {
        guard case .conflict = state, !stopped else { return }
        guard overwrite else {
            setState(.idle)
            return
        }
        await enqueue { [self] in await check(force: true) }.value
    }

    /// While a close question is open: changes are noted but not uploaded on their own. Pauses
    /// are counted: each one needs its own `resumeUploads()`. A re-download is cancelled (the
    /// question must not wait for a big file to download again) and none starts while paused.
    public func pauseUploads() {
        pauses += 1
        cancelRefresh()
    }

    /// Ends one pause; with the last one, a change noted meanwhile is checked now. An extra call
    /// does nothing.
    public func resumeUploads() {
        guard pauses > 0 else { return }
        pauses -= 1
        if pauses == 0, missedCheck {
            missedCheck = false
            requestCheck()
        }
    }

    // MARK: Upload

    private func check(force: Bool) async {
        defer { completedChecks += 1 }
        guard !stopped, !closing, let url = localURL, let session else { return }
        if !force, case .conflict = state { return }  // its question is open; the answer uploads

        let hash: Data
        switch await EditCopy.hash(url, local: local) {
        case .hash(let value): hash = value
        case .missing: return  // between an editor's write and rename; its rename comes next
        case .unreadable(let message):
            setState(.failed(message))
            return
        }
        // The old text is not on the server any more after a write that was cut short.
        guard hash != baseHash || serverCopyMayBeIncomplete else {
            switch state {
            case .waitingForConnection, .conflict, .failed: setState(.idle)
            default: break
            }
            return
        }

        let turns = session.manager?.fileWriteTurns
        let turn = await turns?.take(server: session.server.id, path: targetPath)
        defer { if let turn { turns?.end(turn) } }
        guard !stopped else { return }

        let fs: RemoteFileSystem
        do {
            fs = try await session.editingFileSystem()
        } catch {
            fail(error)
            return
        }
        setState(.uploading)
        if !force || turn?.waited == true {
            let current: RemoteItem
            do {
                current = try await fs.stat(targetPath)
            } catch {
                fail(error)
                return
            }
            guard let snapshot, snapshot.matches(current) else {
                setState(.conflict(current))
                return
            }
        }

        let result = await EditCopy.upload(
            url, local: local, to: targetPath, on: fs, wasStarted: record?.writeStarted ?? false
        ) { started in
            await updateRecord { $0.writeStarted = started }
        }
        if !result.truncationRuledOut { serverCopyMayBeIncomplete = result.failure != nil }
        switch result.failure {
        case .remote(let error)?:
            fail(error)
            return
        case .local(let message)?:
            setState(.failed(message))
            return
        case nil:
            break
        }
        let written: RemoteFileSnapshot
        switch await EditCopy.written(result, at: targetPath, on: fs) {
        case .upload(let snapshot): written = snapshot
        case .another(let current):
            // The edit did not get there: it stays one, whatever it holds.
            serverCopyMayBeIncomplete = true
            setState(.conflict(current))
            return
        }
        baseHash = result.hash
        snapshot = written
        await updateRecord { $0.noteUploaded(result, as: written) }
        setState(.uploaded(Date()))
        session.noteRemoteChange(in: RemotePath.parent(item.path))
    }

    /// `.connectionLost` → `.waitingForConnection`. If the tab still (or again) says connected,
    /// no reconnect signal may come (the drop is not noticed yet, or `establish` already ran
    /// before this write failed): one retry, then it waits for the next reconnect or save.
    private func fail(_ error: RemoteError) {
        guard error == .connectionLost else {
            setState(.failed(error.userMessage))
            return
        }
        setState(.waitingForConnection)
        if session?.state == .connected, !retriedWhileConnected {
            retriedWhileConnected = true
            requestCheck()
        }
    }

    // MARK: Reopen

    /// «Open With…» again: when the copy has no un-uploaded edits and the server's file changed,
    /// it is downloaded again into the same path (replaced atomically). Edits are never
    /// downloaded over; without a connection nothing happens. Closing or a close question
    /// cancels it: the copy stays as it was, the temporary download is removed.
    func refreshFromServerIfUnchanged() async {
        guard !stopped, !closing, pauses == 0 else { return }
        let job = enqueue { [self] in await refresh() }
        refreshJob = job
        await job.value
        if refreshJob == job { refreshJob = nil }
    }

    private func refresh() async {
        guard !Task.isCancelled, !stopped, !closing, pauses == 0, !serverCopyMayBeIncomplete,
              let url = localURL, let folder, let session,
              case .hash(let before) = await EditCopy.hash(url, local: local), before == baseHash,
              let fs = try? await session.editingFileSystem(),
              let current = try? await fs.stat(targetPath), current.kind == .file,
              let snapshot, !snapshot.matches(current) else { return }
        let temporary = EditCopy.temporaryDownload(in: folder)
        let hash: Data
        do {
            hash = try await EditCopy.download(targetPath, from: fs, to: temporary, local: local)
        } catch {
            try? local.removeItem(temporary)
            return
        }
        // Cancelled (closing), or edited during the download (the edit wins): dropped.
        guard !Task.isCancelled, !stopped, !closing, pauses == 0, case .hash(let now) = await EditCopy.hash(url, local: local), now == baseHash else {
            try? local.removeItem(temporary)
            return
        }
        do {
            try local.moveItem(temporary, to: url, replacing: true)
        } catch {
            try? local.removeItem(temporary)
            return
        }
        baseHash = hash
        self.snapshot = RemoteFileSnapshot(current)
        // After the copy is replaced: with a crash in between, the copy counts as edited.
        await updateRecord {
            $0.hash = hash
            $0.size = current.size
            $0.modified = current.modified
            $0.writeStarted = false
        }
    }
}

/// The file work on a copy, off the main actor; also for copies left by an earlier run
/// (`LeftoverEdits`).
enum EditCopy {
    enum Hash {
        case hash(Data)
        case missing
        case unreadable(String)
    }

    enum Failure {
        case remote(RemoteError)
        case local(String)
    }

    struct Upload {
        /// `openWrite` returned a writer (the server's file was truncated).
        var opened = false
        var failure: Failure?
        var hash: Data?
        var size: UInt64 = 0
        let path: String

        /// The server's file is surely as it was: it was never asked to open it, or it said no.
        /// Without an answer (a lost connection, say) it may have truncated the file.
        var truncationRuledOut: Bool {
            guard !opened else { return false }
            switch failure {
            case .local?: return true
            case .remote(let error)?:
                switch error {
                case .permissionDenied, .notFound: return true
                // Not a case of its own, so compared as a whole.
                default: return error == .notRegularFile(path)
                }
            case nil: return false
            }
        }
    }

    /// Where a file is downloaded before it gets its name: never taken for a copy.
    static func temporaryDownload(in folder: URL) -> URL {
        folder.appendingPathComponent(".hostdeck-\(UUID().uuidString).download", isDirectory: false)
    }

    /// Creates `url` (and missing parents) with mode 0700; an existing folder is left as it is.
    static func makeFolder(_ url: URL, _ local: LocalFileSystem) throws(LocalFileError) {
        if local.exists(url) { return }
        let parent = url.deletingLastPathComponent()
        if parent.path(percentEncoded: false) != url.path(percentEncoded: false) { try makeFolder(parent, local) }
        do {
            try local.createDirectory(url)
        } catch where error.reason == .alreadyExists {
            return
        }
        try local.setPermissions(EditSession.folderMode, for: url)
    }

    @concurrent
    static func hash(_ url: URL, local: LocalFileSystem) async -> Hash {
        guard local.exists(url) else { return .missing }
        let reader: LocalFileReader
        do {
            reader = try local.openRead(url)
        } catch {
            return local.exists(url) ? .unreadable(error.message) : .missing
        }
        defer { reader.close() }
        var hasher = SHA256()
        while true {
            let chunk: Data
            do {
                chunk = try reader.read(upTo: EditSession.blockSize)
            } catch {
                return .unreadable(error.message)
            }
            if chunk.isEmpty { break }
            hasher.update(data: chunk)
        }
        return .hash(Data(hasher.finalize()))
    }

    /// A record that cannot be written is removed: a copy without one is always shown at the
    /// next launch, while a stale one could match the server's file by chance.
    @concurrent
    static func write(_ record: EditRecord, to url: URL, local: LocalFileSystem) async {
        do {
            try record.write(to: url, local: local)
        } catch {
            try? local.removeItem(url)
        }
    }

    /// A new file at `url` (mode 0600) with the remote file's content; returns its hash. A file
    /// left half-written is removed. Cancelling the calling task stops it (`.cancelled`); both
    /// streams are closed on every path.
    @concurrent
    static func download(_ path: String, from fs: RemoteFileSystem, to url: URL,
                         local: LocalFileSystem) async throws(RemoteError) -> Data {
        let writer: LocalFileWriter
        do {
            writer = try local.createFile(url)
            try local.setPermissions(EditSession.fileMode, for: url)
        } catch {
            try? local.removeItem(url)
            throw .other(error.message)
        }
        let reader: RemoteFileReader
        do {
            reader = try await fs.openRead(path)
        } catch {
            try? writer.close()
            try? local.removeItem(url)
            throw error
        }
        var hasher = SHA256()
        var failure: RemoteError?
        while true {
            // A reader may not stop on cancellation by itself (a reply already in flight).
            if Task.isCancelled {
                failure = .cancelled
                break
            }
            let chunk: Data
            do {
                chunk = try await reader.read(maxLength: EditSession.blockSize)
            } catch {
                failure = error
                break
            }
            if chunk.isEmpty { break }
            do {
                try writer.write(chunk)
            } catch {
                failure = .other(error.message)
                break
            }
            hasher.update(data: chunk)
        }
        await reader.close()
        do {
            try writer.close()
        } catch {
            if failure == nil { failure = .other(error.message) }
        }
        if let failure {
            try? local.removeItem(url)
            throw failure
        }
        return Data(hasher.finalize())
    }

    /// Writes the copy over the remote file in place. `note` keeps the record's `writeStarted`:
    /// true before the server's file may be truncated, so that it is known after a crash; back
    /// to `wasStarted` when it surely was not. After a complete write the caller updates the
    /// whole record (`EditRecord.noteUploaded`).
    @MainActor
    static func upload(_ url: URL, local: LocalFileSystem, to path: String, on fs: RemoteFileSystem,
                       wasStarted: Bool, note: @MainActor (Bool) async -> Void) async -> Upload {
        await note(true)
        let result = await write(url, local: local, to: path, on: fs)
        if result.truncationRuledOut { await note(wasStarted) }
        return result
    }

    /// What the server has after an upload that went through.
    enum Written {
        /// The file as uploaded: its size and date; only the size when the server does not say.
        case upload(RemoteFileSnapshot)
        /// A file of another size. The one that was written has lost its name meanwhile (a server goes
        /// on writing to an open file that is renamed or replaced), or not all of it was kept.
        case another(RemoteItem)
    }

    static func written(_ upload: Upload, at path: String, on fs: RemoteFileSystem) async -> Written {
        guard let there = try? await fs.stat(path) else {
            return .upload(RemoteFileSnapshot(size: upload.size, modified: nil))
        }
        return isAnother(there, than: upload.size) ? .another(there) : .upload(RemoteFileSnapshot(there))
    }

    /// `there`, looked at after a complete upload of `size` bytes, is not what was uploaded. An unknown
    /// size says nothing.
    static func isAnother(_ there: RemoteItem, than size: UInt64) -> Bool {
        there.size.map { $0 != size } ?? false
    }

    /// Every stream is closed on every path.
    @concurrent
    private static func write(_ url: URL, local: LocalFileSystem, to path: String,
                              on fs: RemoteFileSystem) async -> Upload {
        var result = Upload(path: path)
        let reader: LocalFileReader
        do {
            reader = try local.openRead(url)
        } catch {
            result.failure = .local(error.message)
            return result
        }
        defer { reader.close() }
        let writer: RemoteFileWriter
        do {
            writer = try await fs.openWrite(path, mode: .overwrite, permissions: nil)
        } catch {
            result.failure = .remote(error)
            return result
        }
        result.opened = true
        var hasher = SHA256()
        while result.failure == nil {
            let chunk: Data
            do {
                chunk = try reader.read(upTo: EditSession.blockSize)
            } catch {
                result.failure = .local(error.message)
                break
            }
            if chunk.isEmpty { break }
            hasher.update(data: chunk)
            do {
                try await writer.write(chunk)
            } catch {
                result.failure = .remote(error)
                break
            }
            result.size += UInt64(chunk.count)
        }
        do {
            // Also after a failure: waits for what was sent and closes the handle.
            try await writer.close()
        } catch {
            if result.failure == nil { result.failure = .remote(error) }
        }
        if result.failure == nil { result.hash = Data(hasher.finalize()) }
        return result
    }
}
