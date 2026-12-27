import Foundation
import Observation
import Synchronization

/// Uploads and downloads of one connection (a tab), and pastes, which have rules of their own
/// (`PasteEngine`): a list of jobs, at most `maxParallelFiles` files at a time over all of them.
/// Where the file system opens many small files at once (`opensManySmallFiles`), up to
/// `TransferEngine.smallFilesAtOnce` of those go on top of that, unless `maxParallelFiles` is 1; a
/// server that refuses so many gets fewer.
///
/// Rules: folders are expanded recursively (symlinks to folders are never followed: «Skipped:
/// link to a folder»; FIFOs, sockets, devices and broken links: «Skipped: not a regular file»).
/// A file whose name is taken at the destination is a conflict (`askConflict`, one question at
/// a time per job, before the destination is opened); a folder whose name is taken is merged.
/// Uploads write new files with `.createNew` under their own name (a partial new file is removed
/// on error or cancel) and replace with `.overwrite` (never delete + create; an interrupted
/// replacement is reported as «The file on the server was written partially: <path>»). Downloads write
/// `<name>.hostdeck-download` next to the destination and rename it when complete (the temporary
/// file is removed on error or cancel). A file on this Mac that has changed since the decision to
/// replace it stays, and the download takes the next free name (`TransferJob.savedAside`). An error in one
/// file does not stop the others.
///
/// When the connection is lost, uploads and downloads wait (`.waiting`) and go on over the tab's next one: files
/// that are done stay done, a file that was under way goes on where it stopped (`FileTransfer`). A job ends as
/// `.failed("Connection lost")` when several attempts in a row bring nothing, and when the tab is connected to
/// another server. Pastes end so at once.
@MainActor @Observable
public final class TransferManager {
    /// Active and finished jobs of this session, oldest first.
    public private(set) var jobs: [TransferJob] = []
    /// Asked for every file conflict (one at a time per job). nil cancels the whole job. If the
    /// job is cancelled while a question is open, its task is cancelled and the answer ignored.
    @ObservationIgnored
    public var askConflict: @MainActor (ConflictQuestion) async -> ConflictAnswer? = { _ in (.skip, true) }

    /// How many files may be open at once on this connection (small ones may go on top, see
    /// above; 1 always means one file at a time); values below 1 count as 1. A new
    /// value applies to files that start afterwards, running files are never interrupted.
    public var maxParallelFiles: Int {
        get { slots.limit }
        set { slots.setLimit(newValue) }
    }
    /// The connection, for uploads and downloads.
    @ObservationIgnored let link: TransferLink
    /// For pastes, which ask once.
    @ObservationIgnored private let fileSystem: @MainActor () async throws(RemoteError) -> RemoteFileSystem
    /// The server of the last connection.
    @ObservationIgnored private var route: ServerRoute?
    @ObservationIgnored let uploadPaths: UploadPaths
    /// Where uploads go, for `uploadPaths`.
    @ObservationIgnored var server: UploadPaths.Server { route.map { .route($0) } ?? .unknown(id) }
    @ObservationIgnored let id = UUID()
    /// The pauses of interrupted uploads and downloads.
    @ObservationIgnored var timing: TransferTiming {
        get { link.timing }
        set { link.timing = newValue }
    }
    /// For the removal of what pastes left: also while the tab is closing, when no job may start.
    @ObservationIgnored private let cleanupFileSystem: @MainActor () async throws(RemoteError) -> RemoteFileSystem
    /// The turns that pastes take at the server's files; nil: none (see `PasteEngine.turns`).
    @ObservationIgnored var pasteTurns: PasteTurns?
    @ObservationIgnored let local: LocalFileSystem
    @ObservationIgnored let slots: TransferSlots
    @ObservationIgnored let localPaths: LocalPathRegistry
    /// Held while a paste opens a file to read and one to write (`RemoteFileSystem.openToCopy`).
    @ObservationIgnored private let pairOpening = TransferSlots(1, small: 1)
    /// Called with the folder in which an item with a temporary name was taken care of (`leaveRenamed`).
    @ObservationIgnored var onRenamedCleared: (@MainActor (String) -> Void)?
    /// What pastes, stopped uploads and renames left on the server; kept until it could be removed.
    @ObservationIgnored private(set) var leftovers: [PasteLeftover] = []
    @ObservationIgnored private var cleaning: Task<Void, Never>?
    @ObservationIgnored private var cleansAgain = false
    /// The pause before a leftover that could not be removed is tried again, and how often the size
    /// of a copy on the server is asked for.
    @ObservationIgnored var leftoverPause: Duration = .seconds(2)
    @ObservationIgnored var copySizeInterval: Duration = .seconds(1)

    static var connectionLostMessage: String { loc("Connection lost") }

    /// `fileSystem` is asked at least once per connection (it must give the current connection's transfer
    /// file system, `.connectionLost` while there is none). `cleanupFileSystem`: the same for removing
    /// what was left on the server, as long as there is a connection; nil: `fileSystem`. `isConnected`: false when
    /// there is no connection yet; `connectionRestored` tells about the first one, too.
    public convenience init(fileSystem: @escaping @MainActor () async throws(RemoteError) -> RemoteFileSystem,
                            cleanupFileSystem: (@MainActor () async throws(RemoteError) -> RemoteFileSystem)? = nil,
                            local: LocalFileSystem, maxParallelFiles: Int = 3, isConnected: Bool = true) {
        self.init(fileSystem: fileSystem, cleanupFileSystem: cleanupFileSystem, local: local,
                  maxParallelFiles: maxParallelFiles, localPaths: .shared, isConnected: isConnected)
    }

    /// `localPaths`: the local files being written; shared by every manager of the app (tests
    /// with an in-memory disk use their own). `uploadPaths`: the same for files on servers.
    init(fileSystem: @escaping @MainActor () async throws(RemoteError) -> RemoteFileSystem,
         cleanupFileSystem: (@MainActor () async throws(RemoteError) -> RemoteFileSystem)? = nil,
         local: LocalFileSystem, maxParallelFiles: Int, localPaths: LocalPathRegistry,
         uploadPaths: UploadPaths = UploadPaths(), isConnected: Bool = true) {
        self.uploadPaths = uploadPaths
        self.fileSystem = fileSystem
        link = TransferLink(isUp: isConnected, fileSystem: fileSystem)
        self.cleanupFileSystem = cleanupFileSystem ?? fileSystem
        self.local = local
        self.slots = TransferSlots(maxParallelFiles, small: TransferEngine.smallFilesAtOnce)
        self.localPaths = localPaths
    }

    /// Jobs still preparing, running or waiting for the connection.
    public var activeCount: Int { jobs.count { $0.isActive } }

    /// Bytes done over bytes planned for the active uploads and downloads; nil when none is active.
    /// Pastes do not count: mostly the server does them, and how far it is it does not say.
    public var overallProgress: Double? {
        let active = jobs.filter { $0.isActive && !$0.direction.isPaste }
        guard !active.isEmpty else { return nil }
        let total = active.reduce(UInt64(0)) { $0.addingSaturated($1.totalBytes) }
        let done = active.reduce(UInt64(0)) { $0.addingSaturated($1.doneBytes) }
        guard total > 0 else { return 0 }
        return min(1, Double(done) / Double(total))
    }

    /// «Clear Completed».
    public func clearFinished() {
        jobs.removeAll { !$0.isActive }
    }

    /// Tells every job to stop, without waiting for it.
    public func cancelAll() {
        for job in jobs { job.cancel() }
    }

    /// Cancels every job and waits (at most `limit`) until they have stopped and cleaned up
    /// their partial files, e.g. before the tab closes its connection or the app quits.
    public func cancelAll(waitingAtMost limit: Duration) async {
        let tasks = jobs.compactMap(\.task)
        cancelAll()
        guard !tasks.isEmpty || cleaning != nil else { return }
        let done = ResumeOnce()
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            done.install(continuation)
            Task {
                for task in tasks { await task.value }
                await self.cleaning?.value
                done.fire()
            }
            Task {
                try? await Task.sleep(for: limit)
                done.fire()
            }
        }
    }

    /// The session lost its connection: uploads and downloads wait for the next one, pastes end as
    /// `.failed("Connection lost")`.
    func connectionLost() {
        for job in jobs {
            if job.direction.isPaste { job.stop(.connectionLost) } else { job.connectionLost() }
        }
        link.lost()
    }

    /// The session is connected (again): what waited for that goes on, and what was left behind on the server is
    /// removed. `route`: where the connection goes. If that is another server than before, nothing goes on there.
    func connectionRestored(to route: ServerRoute? = nil) {
        let isSame = route == nil || self.route == nil || route == self.route
        if let route { self.route = route }
        if !isSame {
            // Stopped before the link has the new connection, so none of them gets it.
            for job in jobs where !job.direction.isPaste { job.stop(.connectionLost) }
            for leftover in leftovers { if let part = leftover.upload { uploadPaths.forget(part.claim) } }
            for leftover in leftovers { if let text = leftover.outOfReachMessage { report(leftover, text) } }
            leftovers.removeAll { $0.upload != nil || $0.outOfReachMessage != nil }
        }
        link.restored(sameServer: isSame)
        for job in jobs { job.connectionRestored() }
        removeLeftovers()
    }

    /// The tab closes: every job ends, and none starts any more.
    func close() {
        // In this order: what waits for a connection ends as cancelled.
        cancelAll()
        link.close()
    }

    /// Takes over what an upload or a paste over connection number `connection` left on the server. The job of an upload
    /// says so until it is removed.
    private func leave(_ leftover: PasteLeftover, _ connection: Int) {
        if leftover.upload?.wasOpened == true {
            leftover.job.noteRemains(leftover.id, leftover.name, FileTransfer.partialMessage(leftover.path))
        }
        guard link.isSameServer(as: connection) else {
            if let part = leftover.upload { uploadPaths.forget(part.claim) }
            if let text = leftover.outOfReachMessage { report(leftover, text) }
            return
        }
        leftovers.append(leftover)
        removeLeftovers()
    }

    /// Takes over an item that a rename of several items over connection number `connection` has left, or may have,
    /// under a temporary name. A job shows up only if there is something to say.
    func leaveRenamed(_ item: MisnamedItem, over connection: Int) {
        let job = TransferJob(direction: .move, title: loc("Renaming “\(RemotePath.lastName(item.original))”"))
        job.finish(.finished)
        let leftover = PasteLeftover(path: item.path, kind: .renamed(item), job: job)
        guard link.isSameServer(as: connection) else { return report(leftover, item.stillMisnamedMessage) }
        leftovers.append(leftover)
        removeLeftovers()
    }

    /// The number of the current connection, or of the last one.
    var connectionNumber: Int { link.number }
    /// Such an item is being taken care of right now.
    var isGivingNamesBack: Bool { cleaning != nil && leftovers.contains { $0.misnamed != nil } }

    /// The person's own items that may have a temporary name on the server for as long as this tab does nothing about it.
    var hiddenItems: [HiddenItem] { leftovers.compactMap(\.hiddenItem) }

    /// A connection to `route` would leave `hiddenItems` behind.
    func isAnotherServer(_ route: ServerRoute) -> Bool { self.route.map { $0 != route } ?? false }

    private func report(_ leftover: PasteLeftover, _ text: String) {
        if leftover.misnamed != nil, !jobs.contains(where: { $0.id == leftover.job.id }) { jobs.append(leftover.job) }
        leftover.job.report(leftover.name, text)
    }

    private func removeLeftovers() {
        guard !leftovers.isEmpty else { return }
        cleansAgain = true
        guard cleaning == nil else { return }
        cleaning = Task {
            while cleansAgain {
                cleansAgain = false
                for leftover in leftovers where await isCleared(leftover) {
                    leftovers.removeAll { $0.id == leftover.id }
                }
            }
            cleaning = nil
        }
    }

    /// Tried a few times: the server may still be ending the copy itself.
    private func isCleared(_ leftover: PasteLeftover) async -> Bool {
        for attempt in 0..<5 {
            if attempt > 0 { try? await Task.sleep(for: leftoverPause) }
            var isCleared = false
            if let part = leftover.upload {
                // Another server by now.
                guard leftovers.contains(where: { $0.id == leftover.id }) else { return true }
                // Another upload has had the file: it is that one's now.
                guard uploadPaths.beginRemoval(part.claim) else {
                    leftover.job.noteRemoved(leftover.id)
                    return true
                }
            }
            // Another server by now: that was reported.
            if leftover.outOfReachMessage != nil, !leftovers.contains(where: { $0.id == leftover.id }) { return true }
            defer { if let part = leftover.upload { uploadPaths.endRemoval(part.claim, again: !isCleared) } }
            do throws(RemoteError) {
                let text = try await leftover.clear(on: try await cleanupFileSystem())
                leftover.job.noteRemoved(leftover.id)
                if let text { report(leftover, text) }
                isCleared = true
                if leftover.misnamed != nil { onRenamedCleared?(RemotePath.parent(leftover.path)) }
                return true
            } catch .connectionLost {
                return false
            } catch {}
        }
        if let part = leftover.upload {
            uploadPaths.forget(part.claim)
            // The server does not let go of it; the user should know what is there.
            leftover.job.noteRemoved(leftover.id)
            leftover.job.report(leftover.name, FileTransfer.partialMessage(leftover.path))
            return true
        }
        if let item = leftover.misnamed {
            if leftovers.contains(where: { $0.id == leftover.id }) { report(leftover, item.stillMisnamedMessage) }
            return true
        }
        return false
    }

    // MARK: Starting jobs

    /// Uploads files and folders into `remoteFolder` (absolute).
    @discardableResult
    public func upload(_ urls: [URL], to remoteFolder: String) -> TransferJob {
        let title = urls.count == 1
            ? loc("Uploading “\(urls[0].lastPathComponent)”")
            : loc("Uploading \(urls.count) objects to \(remoteFolder)")
        let job = TransferJob(direction: .upload, title: title)
        start(job, TransferEngine.Work(source: .upload(urls), remoteFolder: remoteFolder,
                                       localFolder: nil, exactName: nil))
        return job
    }

    /// Downloads remote files and folders into `localFolder`.
    @discardableResult
    public func download(_ items: [RemoteItem], to localFolder: URL) -> TransferJob {
        let title = items.count == 1
            ? loc("Downloading “\(items[0].name)”")
            : loc("Downloading \(items.count) objects to \(localFolder.lastPathComponent)")
        let job = TransferJob(direction: .download, title: title)
        start(job, TransferEngine.Work(source: .download(items), remoteFolder: nil,
                                       localFolder: localFolder, exactName: nil))
        return job
    }

    /// Downloads one file or folder tree to `url` (a file promise: Finder chose the path).
    /// Nothing is asked. With `.keepBoth` (the default) an existing item there is never touched:
    /// the download takes the next free name in that folder («name 2.ext», «name 2»), and nothing
    /// inside it is replaced or merged either. With `.replace` an existing file is replaced and a
    /// folder merged. Progress is shown as an ordinary job. Throws `.connectionLost`,
    /// `.cancelled` (also when the calling task is cancelled: the job is cancelled) or
    /// `.other(<first failure>)`; items left out by rule (symlinks to folders, special files)
    /// are not failures here.
    public func download(_ item: RemoteItem, toExactURL url: URL,
                         ifExists policy: ExistingItemPolicy = .keepBoth) async throws(RemoteError) {
        let job = TransferJob(direction: .download, title: loc("Downloading “\(item.name)”"))
        let folder = url.deletingLastPathComponent()
        var name = url.lastPathComponent
        if policy == .keepBoth {
            let local = local, localPaths = localPaths
            name = UniqueName.next(for: name) { candidate in
                let target = folder.appending(component: candidate, directoryHint: .notDirectory)
                return local.exists(target) || localPaths.isHeld(target)
            }
        }
        start(job, TransferEngine.Work(source: .download([item]), remoteFolder: nil,
                                       localFolder: folder, exactName: name, exactPolicy: policy))
        if let task = job.task {
            await withTaskCancellationHandler {
                await task.value
            } onCancel: {
                Task { @MainActor in job.cancel() }
            }
        }
        switch job.state {
        case .finished:
            if let failure = job.errors.first {
                throw .other(failure.message)
            }
        case .failed(let message):
            throw message == Self.connectionLostMessage ? .connectionLost : .other(message)
        case .cancelled, .preparing, .running, .waiting:
            throw .cancelled
        }
    }

    /// Copies or moves `items` (of any folders of this server) into `folder` (absolute). See
    /// `PasteEngine` for the rules. `copier`: copies on the server itself; nil when the server runs
    /// no commands for this account, and copies then go through this Mac.
    @discardableResult
    public func paste(_ items: [RemoteItem], to folder: String, move: Bool, via copier: ServerCopier?) -> TransferJob {
        let items = PasteEngine.withoutNested(items)
        let title: String
        if items.count == 1 {
            title = move ? loc("Moving “\(items[0].name)”") : loc("Copying “\(items[0].name)”")
        } else {
            title = move ? loc("Moving \(items.count) objects to \(folder)")
                : loc("Copying \(items.count) objects to \(folder)")
        }
        let job = TransferJob(direction: move ? .move : .copy, title: title)
        let connection = link.number
        let engine = PasteEngine(
            items: items, folder: folder, move: move, copier: copier, job: job, slots: slots,
            pairOpening: pairOpening, sizeInterval: copySizeInterval, turns: pasteTurns,
            ask: { [weak self] question in await self?.ask(question) ?? nil },
            // Not weak: what is left is removed even when the tab goes. The job lets go when it ends.
            leave: { leftover in self.leave(leftover, connection) })
        let provider = fileSystem
        start(job) { @MainActor in
            do throws(RemoteError) {
                return await engine.run(fs: try await provider())
            } catch .connectionLost {
                return .connectionLost
            } catch {
                return Task.isCancelled ? .cancelled : .failed(error.userMessage)
            }
        }
        return job
    }

    func start(_ job: TransferJob, _ work: TransferEngine.Work) {
        let link = link
        let engine = TransferEngine(
            work: work, job: job, local: local, localPaths: localPaths, slots: slots, link: link, uploadPaths: uploadPaths,
            server: server,
            // Not weak, as for pastes.
            leave: { leftover, connection in self.leave(leftover, connection) },
            ask: { [weak self] question in await self?.ask(question) ?? nil })
        // Only what has begun waits for a connection.
        let isOpen = link.isOpen
        start(job) { isOpen ? await engine.run() : .connectionLost }
    }

    func start(_ job: TransferJob, _ run: @escaping @Sendable () async -> TransferEngine.Outcome) {
        // What an earlier job learned about the server may no longer hold.
        if activeCount == 0 { slots.restoreSmallLimit(evenConfirmed: true) }
        jobs.append(job)
        job.startTicker()
        job.task = Task { @MainActor in
            let outcome = await run()
            switch job.progress.stop ?? (Task.isCancelled ? .cancelled : nil) {
            case .connectionLost?: job.finish(.failed(Self.connectionLostMessage))
            case .cancelled?: job.finish(outcome == .connectionLost ? .failed(Self.connectionLostMessage) : .cancelled)
            case nil:
                switch outcome {
                case .finished: job.finish(.finished)
                case .cancelled: job.finish(.cancelled)
                case .connectionLost: job.finish(.failed(Self.connectionLostMessage))
                case .failed(let message): job.finish(.failed(message))
                }
            }
        }
    }

    private func ask(_ question: ConflictQuestion) async -> ConflictAnswer? {
        await askConflict(question)
    }
}

// MARK: - Engine

/// Runs one job off the main actor: plans it, creates folders, settles conflicts and hands the
/// files to child tasks. The coordinator settles the next file's conflict and reserves its name,
/// then waits for a free slot of the connection before starting it, so a job is at most one file
/// ahead and jobs take turns.
struct TransferEngine: Sendable {
    enum Source: Sendable {
        case upload([URL])
        case download([RemoteItem])
    }

    struct Work: Sendable {
        var source: Source
        var remoteFolder: String?
        var localFolder: URL?
        /// `download(_:toExactURL:)`: the selected item's name at the destination; no questions.
        var exactName: String?
        /// `download(_:toExactURL:)`: what an existing item at the destination gets.
        var exactPolicy: ExistingItemPolicy = .replace
        /// `synchronize`: what is done, and the looks that are taken before it.
        var sync: SyncRun?
    }

    enum Outcome: Sendable, Equatable {
        case finished, cancelled, connectionLost
        case failed(String)
    }

    static let blockSize = 256 * 1024
    /// Planned size, in bytes, up to which a file counts as small.
    static let smallFile = 256 * 1024
    /// How many small files go at once where the file system allows it.
    static let smallFilesAtOnce = 32

    let work: Work
    let job: TransferJob
    let local: LocalFileSystem
    let localPaths: LocalPathRegistry
    let slots: TransferSlots
    let link: TransferLink
    let uploadPaths: UploadPaths
    let server: UploadPaths.Server
    let leave: @MainActor @Sendable (PasteLeftover, _ connection: Int) -> Void
    let ask: @Sendable (ConflictQuestion) async -> ConflictAnswer?

    var progress: TransferProgress { job.progress }

    @concurrent
    func run() async -> Outcome {
        if let sync = work.sync { return await synchronize(sync) }
        let fs: LinkedFolders
        do throws(RemoteError) {
            fs = try await LinkedFolders(link)
        } catch .connectionLost {
            return .connectionLost
        } catch {
            return Task.isCancelled ? .cancelled : .failed(error.userMessage)
        }
        let plan: TransferPlan
        switch work.source {
        case .upload(let urls):
            plan = TransferPlanner.planUpload(urls, local: local)
        case .download(let items):
            do throws(RemoteError) {
                plan = try await TransferPlanner.planDownload(items, fs: fs)
            } catch .connectionLost {
                return .connectionLost
            } catch {
                return .cancelled
            }
        }
        if Task.isCancelled { return .cancelled }
        progress.setPlan(totalBytes: plan.totalBytes, fileCount: plan.fileCount, skipped: plan.skipped)
        await job.markRunning()

        let destination: TransferDestination
        let direction: TransferDirection
        switch work.source {
        case .upload:
            direction = .upload
            destination = RemoteDestination(fs: fs, base: work.remoteFolder ?? "/", topName: work.exactName,
                                            matching: .macSpelling, connection: { fs.connection })
        case .download:
            direction = .download
            destination = LocalDestination(local: local, base: work.localFolder ?? URL(filePath: "/"),
                                           topName: work.exactName, paths: localPaths,
                                           exclusiveTop: work.exactName != nil && work.exactPolicy == .keepBoth)
        }
        return await execute(plan, destination: destination, direction: direction, fs: fs)
    }

    private static func key(_ relative: some Collection<String>) -> String { relative.joined(separator: "/") }

    func execute(_ plan: TransferPlan, destination: TransferDestination, direction: TransferDirection,
                         fs: LinkedFolders) async -> Outcome {
        let replacedFiles = ReplacedFiles()
        var lost = false
        var cancelled = false
        var failedFolders: Set<ExactText> = []
        var decisionForAll: ConflictDecision?
        var filesSeen = 0
        var pending = 0
        let exact = work.exactName != nil
        // Every path of the plan, folded: a download's temporary name never takes the name of
        // another file of the same job (`x` and `x.hostdeck-download`).
        let planPaths = Set(plan.entries.map { LocalPathRegistry.fold(Self.key($0.relative)) })

        await withTaskGroup(of: FileTransfer.Result.self) { group in
            entries: for entry in plan.entries {
                if Task.isCancelled || progress.stop != nil {
                    cancelled = true
                    break
                }
                let relative = entry.relative
                let display = Self.key(relative)
                let planned = Int64(clamping: entry.size)
                if !entry.isFolder { filesSeen += 1 }

                // Inside a folder that could not be created: left out (the folder is reported).
                if (1..<relative.count).contains(where: { failedFolders.contains(ExactText(Self.key(relative.prefix($0)))) }) {
                    if entry.isFolder { failedFolders.insert(ExactText(display)) } else { progress.skipFile(planned: planned) }
                    continue
                }

                if entry.isFolder {
                    do throws(RemoteError) {
                        if let sync = work.sync { try await sync.makeFolder(relative) } else { try await destination.makeFolder(relative) }
                    } catch .connectionLost {
                        lost = true
                        break entries
                    } catch .cancelled {
                        cancelled = true
                        break entries
                    } catch {
                        progress.fail(display, error.userMessage)
                        failedFolders.insert(ExactText(display))
                    }
                    continue
                }

                // Conflicts: settled before the destination is opened.
                let folder = Array(relative.dropLast())
                var name = relative[relative.count - 1]
                var replace = false
                var replaced: ExistingItem?
                var answered = false
                var decision: ConflictDecision? = exact ? (work.exactPolicy == .replace ? .replace : .keepBoth) : nil
                settling: do throws(RemoteError) {
                    if let settled = entry.settled {
                        replaced = settled.replaced
                        replace = replaced != nil
                        // Another transfer holds the name.
                        guard destination.reserve(in: folder, name, replace: replace) else {
                            progress.fail(display, SyncRun.changedMessage)
                            progress.skipFile(planned: planned)
                            continue entries
                        }
                        break settling
                    }
                    let original = try await destination.resolvedName(of: relative)
                    // Another transfer may take the name between the check and the reservation:
                    // then it is checked again (with the decision already made, if any).
                    while true {
                        name = original
                        replace = false
                        replaced = nil
                        if let existing = try await destination.existing(in: folder, name) {
                            if existing.isFolder {
                                progress.fail(display, RemoteError.alreadyExists(path: destination.display(folder, name)).userMessage)
                                progress.skipFile(planned: planned)
                                continue entries
                            }
                            if decision == nil { decision = decisionForAll }
                            if decision == nil {
                                let question = ConflictQuestion(
                                    jobID: job.id, jobTitle: job.title, direction: direction, name: name,
                                    existingSize: existing.size, existingModified: existing.modified,
                                    incomingSize: entry.size, incomingModified: entry.modified,
                                    remaining: plan.fileCount - filesSeen)
                                guard let answer = await Self.answer(to: question, ask), !Task.isCancelled else {
                                    cancelled = true
                                    break entries
                                }
                                decision = answer.decision
                                answered = true
                                if answer.applyToAll { decisionForAll = answer.decision }
                            }
                            switch decision ?? .skip {
                            case .skip:
                                progress.skipFile(planned: planned)
                                continue entries
                            case .replace where !answered && destination.isOwn(in: folder, name):
                                // Two sources can have one name at the destination (spelling, letter
                                // case): the second never replaces the first unless the person says so
                                // for that file. So "Replace" for all, repeated on two spellings that
                                // the Mac takes for one, adds a numbered copy every time: which of the
                                // files there came from which spelling is not known.
                                name = try await destination.freeName(in: folder, for: name)
                            case .replace where destination.isTemporary(in: folder, name):
                                // Another download's temporary file: never replaced; kept apart.
                                name = try await destination.freeName(in: folder, for: name)
                            case .replace:
                                replace = true
                                replaced = existing
                                if existing.connection == nil { replaced?.connection = fs.connection }
                                if case .symlink? = existing.listed?.kind {
                                    replaced?.behind = try await behind(
                                        destination.display(folder, name), fs, since: answered ? nil : existing.connection)
                                }
                            case .keepBoth:
                                name = try await destination.freeName(in: folder, for: name)
                            }
                        }
                        if destination.reserve(in: folder, name, replace: replace) { break }
                    }
                } catch .connectionLost {
                    lost = true
                    break entries
                } catch {
                    cancelled = true
                    break entries
                }

                let temporaryClash = planPaths.contains(
                    LocalPathRegistry.fold(Self.key(folder + [name + FileTransfer.temporarySuffix])))
                let small = fs.opensManySmallFiles && entry.size <= Self.smallFile
                let transfer = FileTransfer(
                    display: display, name: name, source: entry.source,
                    target: destination.target(in: folder, name), replace: replace, replaced: replaced,
                    replacedFiles: replacedFiles, plannedSize: entry.size, modified: entry.modified, permissions: entry.permissions,
                    link: link, local: local, progress: progress, slots: slots,
                    small: small, job: job, localPaths: localPaths, avoidPlainTemporary: temporaryClash,
                    uploadPaths: uploadPaths, server: server, leave: leave, settled: entry.settled)
                // The server may take this name and that of an earlier file for one, and may not refuse to write over it: once
                // that file is there, it shows.
                while entry.settled?.hasSimilar == true, let result = await group.next() {
                    pending -= 1
                    if result == .connectionLost { lost = true }
                }
                // Files of a comparison do not wait for one another's connection: whoever has waited lists the folder anew,
                // which for each of many files would take very long.
                while entry.settled != nil, let most = await link.filesAtOnce, pending >= max(1, most), let result = await group.next() {
                    pending -= 1
                    if result == .connectionLost { lost = true }
                }
                // The slot is taken only now, so this job waits in line with at most one file; a
                // finished or raised limit wakes it.
                let held = await slots.acquire(small: small, job: job.id)
                if !held || lost || progress.stop != nil || Task.isCancelled {
                    if held { slots.release(small: small) }
                    if case .local(let url) = transfer.target { localPaths.releaseFinal(url) }
                    cancelled = true
                    break entries
                }
                group.addTask { await transfer.run() }
                pending += 1
                progress.noteUndrained(pending)
                // Finished children are read as they come, so a job with very many files does not
                // keep every result. Beyond the limit at least one child has finished or waits for
                // another try, so this only waits after a limit was lowered or an open refused.
                while pending > slots.total(manySmall: fs.opensManySmallFiles) {
                    guard let result = await group.next() else { break }
                    pending -= 1
                    if result == .connectionLost {
                        lost = true
                        break entries
                    }
                }
            }
            if lost || cancelled { group.cancelAll() }
            for await result in group where result == .connectionLost {
                lost = true
                group.cancelAll()
            }
        }
        if lost || progress.stop == .connectionLost { return .connectionLost }
        if cancelled || Task.isCancelled || progress.stop != nil { return .cancelled }
        return .finished
    }

    /// What the link at `path`, which is to be replaced, leads to at the moment of that decision. When it was made
    /// earlier (`listedOver`: the connection its folder was listed over) and the connection is another one now, that
    /// is not known any more: nil.
    private func behind(_ path: String, _ fs: LinkedFolders, since listedOver: Int?) async throws(RemoteError) -> RemoteItem? {
        let item: RemoteItem
        do throws(RemoteError) {
            item = try await fs.file(behind: path)
        } catch {
            if error == .cancelled || error == .connectionLost { throw error }
            return nil
        }
        if let listedOver, fs.connection != listedOver { return nil }
        return item.ifComparable
    }

    /// Asks on the main actor; a cancelled job stops waiting at once (nil).
    static func answer(
        to question: ConflictQuestion, _ ask: @escaping @Sendable (ConflictQuestion) async -> ConflictAnswer?
    ) async -> ConflictAnswer? {
        let box = FirstResult<ConflictAnswer?>()
        let asking = Task { box.resolve(await ask(question)) }
        return await withTaskCancellationHandler {
            await box.value()
        } onCancel: {
            box.resolve(nil)
            asking.cancel()
        }
    }
}

/// Which files may be open at once over all jobs of a connection: at most `limit` larger ones and,
/// on top of them, `smallLimit` small ones. A limit of 1 means one file at a time, small ones
/// included. The limit can change while files run: a lower one waits for running files to finish,
/// a higher one admits waiters at once.
final class TransferSlots: Sendable {
    /// The files open besides one's own.
    struct Others: Sendable {
        var all: Int
        var small: Int
    }

    private struct Waiter {
        let id: Int
        let small: Bool
        let job: UUID
        /// `State.ended` when the server refused this file (nil: not refused).
        let refusedAt: Int?
        let continuation: CheckedContinuation<Bool, Never>
    }

    private struct State {
        var limit: Int
        let fullSmallLimit: Int
        /// Lowered when the server refuses to open small files.
        var smallLimit: Int
        /// A refused file opened on a later try, so the refusals were about how many are open.
        var lowerLimitConfirmed = false
        var used = 0
        var smallUsed = 0
        /// How many files have ended.
        var ended = 0
        var nextID = 0
        var waiters: [Waiter] = []
        var cancelledIDs: Set<Int> = []

        /// A refused file waits until another one has ended, and so given back its handle on the
        /// server; with nothing open there is nothing to wait for.
        func admits(small: Bool, refusedAt: Int?) -> Bool {
            if used + smallUsed == 0 { return true }
            if limit == 1 { return false }
            if let refusedAt, ended == refusedAt { return false }
            return small ? smallUsed < smallLimit : used < limit
        }

        mutating func take(small: Bool) {
            if small { smallUsed += 1 } else { used += 1 }
        }

        mutating func giveBack(small: Bool) {
            if small { smallUsed -= 1 } else { used -= 1 }
        }

        func others(small: Bool) -> Others {
            Others(all: used + smallUsed - 1, small: small ? smallUsed - 1 : smallUsed)
        }

        /// Hands free slots to waiting tasks, oldest first. The other waiters of a job that got one
        /// go to the end of the line, so many refused files of one job do not hold up another job.
        mutating func grant() -> [CheckedContinuation<Bool, Never>] {
            var granted: [CheckedContinuation<Bool, Never>] = []
            while let index = waiters.firstIndex(where: { admits(small: $0.small, refusedAt: $0.refusedAt) }) {
                let waiter = waiters.remove(at: index)
                take(small: waiter.small)
                granted.append(waiter.continuation)
                waiters = waiters.filter { $0.job != waiter.job } + waiters.filter { $0.job == waiter.job }
            }
            return granted
        }
    }

    private let state: Mutex<State>

    init(_ count: Int, small: Int) {
        state = Mutex(State(limit: max(1, count), fullSmallLimit: max(1, small), smallLimit: max(1, small)))
    }

    var limit: Int { state.withLock { $0.limit } }
    /// How many files wait for a slot.
    var waiting: Int { state.withLock { $0.waiters.count } }

    /// How many files may be open at once in all; `manySmall`: small ones have slots of their own.
    func total(manySmall: Bool) -> Int {
        state.withLock { manySmall && $0.limit > 1 ? $0.limit + $0.smallLimit : $0.limit }
    }

    func setLimit(_ value: Int) {
        let granted = state.withLock { s in
            s.limit = max(1, value)
            return s.grant()
        }
        for continuation in granted { continuation.resume(returning: true) }
    }

    /// true once a slot is held (give it back with `release` or `refused`, with the same `small`);
    /// false if the task was cancelled. `refusedAt`: what `refused` returned, for the next try.
    func acquire(small: Bool, job: UUID, refusedAt: Int? = nil) async -> Bool {
        let id = state.withLock { s in
            s.nextID += 1
            return s.nextID
        }
        let acquired = await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
                let immediate = state.withLock { s -> Bool? in
                    if s.cancelledIDs.remove(id) != nil { return false }
                    // Never ahead of a waiter that could go: those were let in already.
                    if s.admits(small: small, refusedAt: refusedAt) {
                        s.take(small: small)
                        return true
                    }
                    s.waiters.append(Waiter(id: id, small: small, job: job, refusedAt: refusedAt,
                                            continuation: continuation))
                    return nil
                }
                if let immediate { continuation.resume(returning: immediate) }
            }
        } onCancel: {
            let waiter = state.withLock { s -> CheckedContinuation<Bool, Never>? in
                if let index = s.waiters.firstIndex(where: { $0.id == id }) {
                    return s.waiters.remove(at: index).continuation
                }
                s.cancelledIDs.insert(id)  // not waiting yet: refused when it gets there
                return nil
            }
            waiter?.resume(returning: false)
        }
        state.withLock { _ = $0.cancelledIDs.remove(id) }
        if acquired, Task.isCancelled {
            release(small: small)
            return false
        }
        return acquired
    }

    /// The file has ended.
    func release(small: Bool) {
        let granted = state.withLock { s in
            s.giveBack(small: small)
            s.ended += 1
            return s.grant()
        }
        for continuation in granted { continuation.resume(returning: true) }
    }

    /// What is open besides the file that holds a slot of this kind.
    func others(small: Bool) -> Others { state.withLock { $0.others(small: small) } }

    /// The server refused to open the file while others were open. If it is a small one, at most
    /// half as many small ones go at once from now on: the server may allow fewer open files. That
    /// is a guess until `openedAfterRefusal`; `restoreSmallLimit` takes it back. Gives the slot back and returns
    /// what `acquire` needs for the next try; nil, with the slot still held, if no other file was
    /// open. `before`: the others when the file was about to be opened (they may have ended since).
    func refused(small: Bool, before: Others) -> Int? {
        let (refusedAt, granted) = state.withLock { s -> (Int?, [CheckedContinuation<Bool, Never>]) in
            let now = s.others(small: small)
            let others = now.all > 0 ? now : before
            guard others.all > 0 else { return (nil, []) }
            if small { s.smallLimit = min(s.smallLimit, max(1, others.small / 2)) }
            s.giveBack(small: small)
            return (s.ended, s.grant())
        }
        for continuation in granted { continuation.resume(returning: true) }
        return refusedAt
    }

    /// A refused file opened on a later try: a lowered small limit stays.
    func openedAfterRefusal() {
        state.withLock { if $0.smallLimit < $0.fullSmallLimit { $0.lowerLimitConfirmed = true } }
    }

    /// Allows as many small files as at first again; a confirmed lower limit only gives way with
    /// `evenConfirmed`.
    func restoreSmallLimit(evenConfirmed: Bool) {
        let granted = state.withLock { s -> [CheckedContinuation<Bool, Never>] in
            guard evenConfirmed || !s.lowerLimitConfirmed else { return [] }
            s.smallLimit = s.fullSmallLimit
            s.lowerLimitConfirmed = false
            return s.grant()
        }
        for continuation in granted { continuation.resume(returning: true) }
    }

    /// How often a file is opened at most when the server refuses.
    private static let openTries = 6

    /// Opens a remote file. Servers limit how many files are open, and SFTP reports that as a
    /// plain failure: such a refusal while other files are open is not final where many are opened
    /// at once (`retries`). The file then gives its slot back and is opened again in a new one.
    /// Nothing else has been done for the file by then that a new try would repeat. Without a slot
    /// (`holdsSlot == false`) it always throws `.cancelled`.
    func opening<Stream>(
        small: Bool, job: UUID, retries: Bool, holdsSlot: inout Bool, isStopped: () -> Bool,
        _ open: () async throws(RemoteError) -> Stream
    ) async throws(RemoteError) -> Stream {
        var tries = 1
        while true {
            let others = others(small: small)
            do throws(RemoteError) {
                let stream = try await open()
                if tries > 1 { openedAfterRefusal() }
                return stream
            } catch {
                guard case .other = error, retries else { throw error }
                guard tries < Self.openTries, let refusedAt = refused(small: small, before: others) else {
                    // Failed for good: the refusals may have had nothing to do with open files.
                    restoreSmallLimit(evenConfirmed: false)
                    throw error
                }
                holdsSlot = false
                holdsSlot = await acquire(small: small, job: job, refusedAt: refusedAt)
                guard holdsSlot, !isStopped() else { throw .cancelled }
                tries += 1
            }
        }
    }
}

// MARK: - Destinations

/// What is already at a destination name.
struct ExistingItem: Sendable {
    var isFolder: Bool
    var size: UInt64?
    var modified: Date?
    /// The item in the listing of its folder; nil on the Mac, and for what the job itself puts there.
    var listed: RemoteItem?
    /// When that is a link to be replaced: the file it leads to, as it was when that was decided; nil if not known.
    var behind: RemoteItem?
    /// The connection the listing came over.
    var connection: Int?
    /// The item on the Mac; nil for one on the server, and for a name that only another download has taken so far.
    var onMac: LocalItemAttributes?
}

extension ExistingItem {
    fileprivate init(_ item: RemoteItem, connection: Int? = nil) {
        self.init(isFolder: item.opensAsFolder, size: item.size, modified: item.modified, listed: item, connection: connection)
    }
}

/// Where a file goes.
enum TransferTarget: Sendable {
    case remote(String)
    case local(URL)
}

/// The destination side of a job: folders, conflict checks and free names. Used by the job's
/// coordinating task only.
protocol TransferDestination: AnyObject {
    /// The name at the destination of the item at `relative` (the selected item may be renamed).
    func name(of relative: [String]) -> String
    /// The name the item at `relative` goes under: `name(of:)`, or what the destination has it as.
    func resolvedName(of relative: [String]) async throws(RemoteError) -> String
    /// Creates the folder at `relative`, or merges into an existing one; an existing file with
    /// that name is `.alreadyExists`.
    func makeFolder(_ relative: [String]) async throws(RemoteError)
    /// What is at `name` inside `folder` (nil = free; a name given to another file being
    /// transferred counts as taken).
    func existing(in folder: [String], _ name: String) async throws(RemoteError) -> ExistingItem?
    func freeName(in folder: [String], for name: String) async throws(RemoteError) -> String
    /// `name` is a temporary file of a download in progress (it must not be replaced).
    func isTemporary(in folder: [String], _ name: String) -> Bool
    /// Gives `name` to a file of this job. A new name (`replace == false`) is taken only if no
    /// other transfer holds it (false: check again); a replacement may share it.
    func reserve(in folder: [String], _ name: String, replace: Bool) -> Bool
    func target(in folder: [String], _ name: String) -> TransferTarget
    /// `name` was given to a file of this job, which is there now or on its way (names compared as
    /// the destination does).
    func isOwn(in folder: [String], _ name: String) -> Bool
    /// The destination path, for messages.
    func display(_ folder: [String], _ name: String) -> String
}

extension TransferDestination {
    func resolvedName(of relative: [String]) async throws(RemoteError) -> String { name(of: relative) }

    /// `relative` with the selected item's name mapped to its destination name.
    func mapped(_ relative: [String]) -> [String] {
        guard let first = relative.first else { return relative }
        return [name(of: [first])] + relative.dropFirst()
    }
}

/// Values by name, byte for byte, that also finds a name's other spellings (composed, decomposed).
private struct SpelledNames<Value> {
    /// By the name as `String` compares it: all spellings together.
    private var bySpelling: [String: [(name: String, value: Value)]] = [:]

    subscript(name: String) -> Value? {
        bySpelling[name]?.first { ExactText($0.name) == ExactText(name) }?.value
    }

    /// The value of `name` in any spelling.
    func anySpelling(of name: String) -> Value? { bySpelling[name]?.first?.value }

    /// `name` as it is written here: itself, or its other spelling when there is exactly one.
    func written(_ name: String) -> String? {
        if self[name] != nil { return name }
        guard let spellings = bySpelling[name], spellings.count == 1 else { return nil }
        return spellings[0].name
    }

    mutating func set(_ name: String, _ value: Value) {
        bySpelling[name]?.removeAll { ExactText($0.name) == ExactText(name) }
        bySpelling[name, default: []].append((name, value))
    }

    /// A name that is there already keeps its value.
    mutating func add(_ name: String, _ value: Value) {
        if self[name] == nil { bySpelling[name, default: []].append((name, value)) }
    }
}

/// How `RemoteDestination` looks for a name on the server.
enum NameMatching {
    /// Byte for byte, as the server does. The one for names that came from a server.
    case bytes
    /// For uploads from the Mac, where a file URL always holds the decomposed spelling whatever the
    /// name was: a name the folder does not have, but has in exactly one other spelling, is that one.
    case macSpelling
}

final class RemoteDestination: TransferDestination {
    private let fs: RemoteFolders
    private let base: String
    private let topName: String?
    private let matching: NameMatching
    /// The server's paths of the job's folders, by their path in the job. A folder that has another
    /// spelling on the server changes the path of everything in it.
    private var folders: [ExactText: String] = [:]
    /// Known contents of destination folders (by path), filled by one listing per folder.
    private var listings: [ExactText: SpelledNames<RemoteItem>] = [:]
    /// The connections that `listings` came over.
    private var listedOver: [ExactText: Int] = [:]
    private let connection: () -> Int?
    /// Why a folder could not be listed.
    private var unlistable: [ExactText: RemoteError] = [:]
    /// Names given to files of the job, by folder path.
    private var reserved: [ExactText: SpelledNames<ExistingItem>] = [:]
    /// Those given with `landed`, in lower case.
    private var landedNames: Set<String> = []

    /// `connection`: the one that the latest answer of `fs` came over, if that matters.
    init(fs: RemoteFolders, base: String, topName: String?, matching: NameMatching = .bytes,
         connection: @escaping () -> Int? = { nil }) {
        self.fs = fs
        self.connection = connection
        self.base = base
        self.topName = topName
        self.matching = matching
    }

    func name(of relative: [String]) -> String {
        relative.count == 1 ? (topName ?? relative[0]) : relative[relative.count - 1]
    }

    func resolvedName(of relative: [String]) async throws(RemoteError) -> String {
        let name = name(of: relative)
        switch matching {
        case .bytes: return name
        case .macSpelling: return try await listing(path(Array(relative.dropLast()))).written(name) ?? name
        }
    }

    private func path(_ folder: [String]) -> String {
        guard !folder.isEmpty else { return base }
        if let known = folders[ExactText(folder.joined(separator: "/"))] { return known }
        return RemotePath.join(path(Array(folder.dropLast())), name(of: folder))
    }

    func display(_ folder: [String], _ name: String) -> String { RemotePath.join(path(folder), name) }

    func isOwn(in folder: [String], _ name: String) -> Bool {
        let path = ExactText(path(folder))
        guard let given = reserved[path] else { return false }
        // Another spelling given by this job is the same file, unless both are listed.
        return given[name] != nil || (given.anySpelling(of: name) != nil && listings[path]?[name] == nil)
    }

    func target(in folder: [String], _ name: String) -> TransferTarget { .remote(display(folder, name)) }

    /// A folder that cannot be listed counts as empty: a clash then shows up when writing.
    private func listing(_ path: String) async throws(RemoteError) -> SpelledNames<RemoteItem> {
        if let known = listings[ExactText(path)] { return known }
        var byName = SpelledNames<RemoteItem>()
        do {
            for item in try await fs.list(path) { byName.add(item.name, item) }
        } catch .connectionLost {
            throw .connectionLost
        } catch .cancelled {
            throw .cancelled
        } catch {
            unlistable[ExactText(path)] = error
        }
        listings[ExactText(path)] = byName
        listedOver[ExactText(path)] = connection()
        return byName
    }

    /// What is at `name` in the folder `path`. When only another spelling of the name is known
    /// there, the server says whether it takes both for one file; if it does not say, they count
    /// as one, so that the person is asked. So does a spelling this job is only about to write,
    /// where a new file could be written over it: the server may not have it yet.
    private func item(in path: String, _ name: String) async throws(RemoteError) -> ExistingItem? {
        let listed = try await listing(path)
        let given = reserved[ExactText(path)]
        if let item = given?[name] { return item }
        let number = listedOver[ExactText(path)]
        if let item = listed[name] { return ExistingItem(item, connection: number) }
        let listedOther = listed.anySpelling(of: name).map { ExistingItem($0, connection: number) }
        guard let other = listedOther ?? given?.anySpelling(of: name) else { return nil }
        if listedOther == nil, !fs.createsExclusively { return other }
        do {
            _ = try await fs.stat(RemotePath.join(path, name))
            return other
        } catch .notFound {
            return nil
        } catch .connectionLost {
            throw .connectionLost
        } catch .cancelled {
            throw .cancelled
        } catch {
            return other
        }
    }

    func makeFolder(_ relative: [String]) async throws(RemoteError) {
        let parent = path(Array(relative.dropLast()))
        let name = try await resolvedName(of: relative)
        let target = RemotePath.join(parent, name)
        folders[ExactText(relative.joined(separator: "/"))] = target
        if let existing = try await item(in: parent, name) {
            guard existing.isFolder else { throw .alreadyExists(path: target) }
            return  // merged; its listing is read when a file goes there
        }
        do throws(RemoteError) {
            try await fs.mkdir(target)
        } catch .alreadyExists {
            // The parent could not be listed, but the item is there: a folder is merged.
            do throws(RemoteError) {
                guard try await fs.stat(target).opensAsFolder else { throw RemoteError.alreadyExists(path: target) }
            } catch .connectionLost {
                throw .connectionLost
            } catch .cancelled {
                throw .cancelled
            } catch .alreadyExists {
                throw .alreadyExists(path: target)
            } catch {
                // Not even STAT works there: try the files (they report their own errors).
            }
            return
        }
        listings[ExactText(parent)]?.add(name, RemoteItem(path: target, name: name, kind: .directory))
        listings[ExactText(target)] = SpelledNames()
    }

    func existing(in folder: [String], _ name: String) async throws(RemoteError) -> ExistingItem? {
        try await item(in: path(folder), name)
    }

    func freeName(in folder: [String], for name: String) async throws(RemoteError) -> String {
        // A name taken in another spelling is not free either: the server may take both for one.
        let path = path(folder)
        let known = try await listing(path)
        let taken = reserved[ExactText(path)]
        return UniqueName.next(for: name) { known.anySpelling(of: $0) != nil || taken?.anySpelling(of: $0) != nil }
    }

    /// The server's `.notFound` when the base folder is not there.
    func missingBase() async throws(RemoteError) -> RemoteError? {
        _ = try await listing(base)
        if let error = unlistable[ExactText(base)], case .notFound = error { return error }
        return nil
    }

    /// The name for a copy of `name` in the folder it is in («name copy»).
    func copyName(for name: String) async throws(RemoteError) -> String {
        let known = try await listing(base)
        let taken = reserved[ExactText(base)]
        return UniqueName.copy(of: name) { known.anySpelling(of: $0) != nil || taken?.anySpelling(of: $0) != nil }
    }

    /// `name` in the base folder is now `item`, put there by this job.
    func landed(_ name: String, _ item: RemoteItem) {
        reserved[ExactText(base), default: SpelledNames()].add(name, ExistingItem(item))
        landedNames.insert(name.lowercased())
    }

    /// Whether this job put something there under `name`, in whatever case: the server may take
    /// `a.txt` and `A.txt` for one file.
    func hasLanded(_ name: String) -> Bool { landedNames.contains(name.lowercased()) }

    /// `item` turned out to be at `name` in the base folder, though the listing did not have it so.
    func found(_ name: String, _ item: RemoteItem) {
        listings[ExactText(base), default: SpelledNames()].set(name, item)
    }

    func isTemporary(in folder: [String], _ name: String) -> Bool { false }

    func reserve(in folder: [String], _ name: String, replace: Bool) -> Bool {
        reserved[ExactText(path(folder)), default: SpelledNames()].add(name, ExistingItem(isFolder: false))
        return true
    }
}

final class LocalDestination: TransferDestination {
    private let local: LocalFileSystem
    private let base: URL
    /// May change once, when `exclusiveTop` finds the chosen folder name taken.
    private var topName: String?
    private let paths: LocalPathRegistry
    /// The selected folder is always created new, never merged into an existing one (it takes
    /// the next free name instead).
    private let exclusiveTop: Bool
    private let distinguishesCase: Bool
    /// The files of this job, by `key`.
    private var own: Set<String> = []

    init(local: LocalFileSystem, base: URL, topName: String?, paths: LocalPathRegistry, exclusiveTop: Bool = false) {
        self.local = local
        self.base = base
        self.topName = topName
        self.paths = paths
        self.exclusiveTop = exclusiveTop
        distinguishesCase = local.distinguishesCase(base)
    }

    func name(of relative: [String]) -> String {
        relative.count == 1 ? (topName ?? relative[0]) : relative[relative.count - 1]
    }

    private func url(_ folder: [String]) -> URL {
        mapped(folder).reduce(base) { $0.appending(component: $1, directoryHint: .notDirectory) }
    }

    private func url(_ folder: [String], _ name: String) -> URL {
        url(folder).appending(component: name, directoryHint: .notDirectory)
    }

    func display(_ folder: [String], _ name: String) -> String { url(folder, name).path(percentEncoded: false) }

    func target(in folder: [String], _ name: String) -> TransferTarget { .local(url(folder, name)) }

    /// `name` in `folder` as the disk there compares it.
    private func key(_ folder: [String], _ name: String) -> String {
        let path = url(folder, name).path(percentEncoded: false)
        return distinguishesCase ? path.precomposedStringWithCanonicalMapping : LocalPathRegistry.fold(path)
    }

    func isOwn(in folder: [String], _ name: String) -> Bool { own.contains(key(folder, name)) }

    func makeFolder(_ relative: [String]) async throws(RemoteError) {
        if exclusiveTop, relative.count == 1 {
            try makeTopFolderExclusively(relative[0])
            return
        }
        let target = url(Array(relative.dropLast()), name(of: relative))
        do throws(LocalFileError) {
            if local.exists(target) {
                switch try local.attributes(target).kind {
                case .directory, .symlink(target: .directory?): return  // merged
                default: throw LocalFileError(RemoteError.alreadyExists(path: target.path(percentEncoded: false)).userMessage)
                }
            }
            try local.createDirectory(target)
        } catch {
            throw .other(error.message)
        }
    }

    /// Creates the selected folder under a name nothing has (on disk or reserved); a name
    /// taken in the meantime moves on to the next one.
    private func makeTopFolderExclusively(_ original: String) throws(RemoteError) {
        var name = topName ?? original
        for _ in 0..<100 {
            let target = url([], name)
            if !paths.isHeld(target), !local.exists(target) {
                do throws(LocalFileError) {
                    try local.createDirectory(target)
                    topName = name
                    return
                } catch {
                    guard local.exists(target) else { throw .other(error.message) }
                }
            }
            name = UniqueName.next(for: name) { candidate in
                let target = url([], candidate)
                return paths.isHeld(target) || local.exists(target)
            }
        }
        throw .alreadyExists(path: url([], name).path(percentEncoded: false))
    }

    func existing(in folder: [String], _ name: String) async throws(RemoteError) -> ExistingItem? {
        let target = url(folder, name)
        let held = paths.isHeld(target)
        guard local.exists(target) else { return held ? ExistingItem(isFolder: false) : nil }
        guard let attributes = try? local.attributes(target) else { return ExistingItem(isFolder: false) }
        switch attributes.kind {
        case .directory, .symlink(target: .directory?):
            return ExistingItem(isFolder: true)
        default:
            return ExistingItem(isFolder: false, size: attributes.size, modified: attributes.modified, onMac: attributes)
        }
    }

    func freeName(in folder: [String], for name: String) async throws(RemoteError) -> String {
        UniqueName.next(for: name) { candidate in
            let target = url(folder, candidate)
            return paths.isHeld(target) || local.exists(target)
        }
    }

    func isTemporary(in folder: [String], _ name: String) -> Bool {
        paths.isTemporary(url(folder, name))
    }

    func reserve(in folder: [String], _ name: String, replace: Bool) -> Bool {
        guard paths.reserveFinal(url(folder, name), sharing: replace) else { return false }
        own.insert(key(folder, name))
        return true
    }
}

/// Local files that downloads are writing, over all transfer managers of the app (two tabs
/// may download into the same folder). Paths are folded like the Mac's disk usually compares them
/// (case and Unicode normalization insensitive); on a disk that keeps letter case apart this only
/// holds more names than needed.
final class LocalPathRegistry: Sendable {
    static let shared = LocalPathRegistry()

    private struct Entry {
        /// Downloads that will move a finished file to this path.
        var finals = 0
        /// A temporary file is being written at this path.
        var temporary = false
        /// The files that downloads have moved, or are about to move, to this path.
        var landed: [LocalItemAttributes] = []
    }

    private let entries = Mutex<[String: Entry]>([:])

    static func fold(_ text: String) -> String {
        // Full case folding, as on the disk: `lowercased()` keeps a sharp s and "ss" apart.
        text.folding(options: .caseInsensitive, locale: nil).precomposedStringWithCanonicalMapping
    }

    static func key(_ url: URL) -> String { fold(url.path(percentEncoded: false)) }

    func isHeld(_ url: URL) -> Bool {
        entries.withLock { $0[Self.key(url)] != nil }
    }

    func isTemporary(_ url: URL) -> Bool {
        entries.withLock { $0[Self.key(url)]?.temporary == true }
    }

    /// `sharing` (a replacement): allowed unless a temporary file is there; otherwise only
    /// when nothing holds the path.
    func reserveFinal(_ url: URL, sharing: Bool) -> Bool {
        let key = Self.key(url)
        return entries.withLock { e in
            if let entry = e[key], !sharing || entry.temporary { return false }
            e[key, default: Entry()].finals += 1
            return true
        }
    }

    /// Only when nothing holds the path.
    func reserveTemporary(_ url: URL) -> Bool {
        let key = Self.key(url)
        return entries.withLock { e in
            guard e[key] == nil else { return false }
            e[key] = Entry(temporary: true)
            return true
        }
    }

    /// A download moves the finished file `item` to `url`, which it has reserved.
    func noteLanding(_ item: LocalItemAttributes, at url: URL) {
        entries.withLock { $0[Self.key(url)]?.landed.append(item) }
    }

    /// All such files, as long as a download still wants to go there.
    func landed(at url: URL) -> [LocalItemAttributes] {
        entries.withLock { $0[Self.key(url)]?.landed ?? [] }
    }

    func releaseFinal(_ url: URL) {
        let key = Self.key(url)
        entries.withLock { e in
            e[key]?.finals -= 1
            if let entry = e[key], entry.finals <= 0, !entry.temporary { e[key] = nil }
        }
    }

    func releaseTemporary(_ url: URL) {
        let key = Self.key(url)
        entries.withLock { e in
            e[key]?.temporary = false
            if let entry = e[key], entry.finals <= 0, !entry.temporary { e[key] = nil }
        }
    }
}

/// Resumes a continuation once, whoever calls `fire` first.
final class ResumeOnce: Sendable {
    private struct State {
        var fired = false
        var continuation: CheckedContinuation<Void, Never>?
    }

    private let state = Mutex(State())

    func install(_ continuation: CheckedContinuation<Void, Never>) {
        let fireNow = state.withLock { s in
            if s.fired { return true }
            s.continuation = continuation
            return false
        }
        if fireNow { continuation.resume() }
    }

    func fire() {
        let continuation = state.withLock { s -> CheckedContinuation<Void, Never>? in
            guard !s.fired else { return nil }
            s.fired = true
            defer { s.continuation = nil }
            return s.continuation
        }
        continuation?.resume()
    }
}
