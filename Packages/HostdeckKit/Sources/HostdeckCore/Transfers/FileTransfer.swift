import Foundation
import Synchronization

/// Transfers one file; failures are recorded in `progress`. When its connection is cut off it waits for the next one
/// and goes on where it stopped, once it is sure that both files are still the ones it began with.
struct FileTransfer: Sendable {
    enum Result: Sendable, Equatable {
        case done, failed, cancelled, connectionLost
    }

    static let temporarySuffix = ".hostdeck-download"
    /// Smaller files start over: that is quicker than comparing them.
    static let smallestToGoOn: UInt64 = 1_048_576
    /// How much of the end of what was transferred is compared before going on.
    static let overlap: UInt64 = 65_536

    static func partialMessage(_ path: String) -> String { loc("The file on the server was written partially: \(path)") }
    static var changedMessage: String { loc("The file on the server changed while the connection was lost.") }
    static var remoteChangedNotice: String { loc("Started over: the file on the server changed") }
    static var localChangedNotice: String { loc("Started over: the file on this Mac changed") }
    static var cannotGoOnNotice: String { loc("Started over: the server cannot continue a file") }

    let display: String
    let name: String
    let source: String
    let target: TransferTarget
    let replace: Bool
    /// The file that is replaced, as it was when the conflict was settled.
    let replaced: ExistingItem?
    let plannedSize: UInt64
    let modified: Date?
    let permissions: UInt16?
    let link: TransferLink
    let local: LocalFileSystem
    let progress: TransferProgress
    let slots: TransferSlots
    /// Which kind of slot the file takes.
    let small: Bool
    let job: TransferJob
    /// Holds the download's destination (reserved by the coordinator) and its temporary file.
    let localPaths: LocalPathRegistry
    /// `<name>.hostdeck-download` is the name of another file of the job: use a unique variant.
    let avoidPlainTemporary: Bool
    /// Holds the upload's target.
    let uploadPaths: UploadPaths
    /// Hands over a partial new file that could not be removed from the server.
    let leave: @MainActor @Sendable (PasteLeftover, _ connection: Int) -> Void

    @concurrent
    func run() async -> Result {
        // The destination was reserved for this file; free once it is moved there (or not).
        defer { if case .local(let url) = target { localPaths.releaseFinal(url) } }
        // The coordinator took the slot for this file; it is given back when the file ends. It is kept while the
        // file waits for a connection: nobody else could use it.
        var holdsSlot = true
        defer { if holdsSlot { slots.release(small: small) } }
        let id = progress.fileStarted(name)
        var planned = Int64(clamping: plannedSize)
        var transferred: UInt64 = 0
        defer { progress.fileEnded(id, planned: planned, transferred: Int64(clamping: transferred)) }
        let result: Result
        switch target {
        case .remote(let path):
            await uploadPaths.hold(path)
            let left: Leftover?
            (result, left) = await upload(to: path, transferred: &transferred, holdsSlot: &holdsSlot)
            uploadPaths.release(path)
            // Only now: a file that is being uploaded is never removed.
            if let left, uploadPaths.leave(path) { await leave(left.file, left.connection) }
        case .local(let url):
            result = await download(to: url, planned: &planned, transferred: &transferred, holdsSlot: &holdsSlot)
        }
        if result == .done { progress.fileTransferred() }
        if result == .connectionLost {
            // Known before the slot is given back, so files queued behind this one do not start.
            progress.requestStop(.connectionLost)
            let job = job
            Task { @MainActor in job.stop(.connectionLost) }
        }
        return result
    }

    /// A partial new file on the server, and the connection it was written over.
    typealias Leftover = (file: PasteLeftover, connection: Int)

    /// What stopped a file.
    enum Failure: Error {
        case remote(RemoteError)
        case local(LocalFileError)
        /// What is at the target now is not (only) what this upload wrote: nothing touches it.
        case targetChanged

        var result: Result {
            switch self {
            case .remote(.cancelled): .cancelled
            case .remote(.connectionLost): .connectionLost
            default: .failed
            }
        }

        var message: String {
            switch self {
            case .remote(let error): error.userMessage
            case .local(let error): error.message
            case .targetChanged: FileTransfer.changedMessage
            }
        }
    }

    // MARK: Attempts

    /// Makes one attempt after another, each on the connection there is then, until one succeeds or fails for a
    /// reason other than the connection. `.connectionLost`: there is no point in going on.
    func repeating(
        _ attempts: inout TransferAttempts,
        _ attempt: (TransferCalls, inout TransferAttempts) async throws(Failure) -> Void
    ) async throws(Failure) {
        var failed: Int?
        var pause = Duration.zero
        while true {
            let calls: TransferCalls
            do throws(RemoteError) {
                let (number, fs) = try await link.connection(after: failed, pause: pause)
                calls = TransferCalls(link: link, number: number, fs: fs)
            } catch {
                throw .remote(error)
            }
            do throws(Failure) {
                return try await attempt(calls, &attempts)
            } catch {
                guard case .remote(let reason) = error, reason.isInterruption(goingOn: failed != nil) else { throw error }
                if Task.isCancelled { throw .remote(.cancelled) }
                guard let next = attempts.interrupted() else { throw .remote(.connectionLost) }
                failed = calls.number
                pause = next
            }
        }
    }

    /// A call whose error is the file's.
    func remote<T: Sendable>(
        _ calls: TransferCalls, _ work: @escaping @Sendable (RemoteFileSystem) async throws(RemoteError) -> T
    ) async throws(Failure) -> T {
        let fs = calls.fs
        do throws(RemoteError) {
            return try await calls.call { () async throws(RemoteError) in try await work(fs) }
        } catch {
            throw .remote(error)
        }
    }

    /// Opens a stream; see `TransferSlots.opening` for this file's slot.
    func opened<Stream: Sendable>(
        _ calls: TransferCalls, _ holdsSlot: inout Bool,
        _ open: @escaping @Sendable (RemoteFileSystem) async throws(RemoteError) -> Stream
    ) async throws(RemoteError) -> Stream {
        let fs = calls.fs
        return try await slots.opening(
            small: small, job: job.id, retries: fs.opensManySmallFiles, holdsSlot: &holdsSlot,
            isStopped: { progress.stop != nil }
        ) { () async throws(RemoteError) in
            try await calls.call { () async throws(RemoteError) in try await open(fs) }
        }
    }

    /// What is at `path`, or nil when nothing is.
    func item(at path: String, _ calls: TransferCalls) async throws(Failure) -> RemoteItem? {
        do throws(Failure) {
            return try await remote(calls) { fs throws(RemoteError) in try await fs.stat(path) }
        } catch {
            guard case .remote(.notFound) = error else { throw error }
            return nil
        }
    }

    /// Reads up to `count` bytes, fewer only at the end of the file.
    func read(_ count: Int, from reader: RemoteFileReader, _ calls: TransferCalls) async throws(Failure) -> Data {
        var data = Data()
        while data.count < count {
            let left = count - data.count
            let chunk = try await remote(calls) { _ throws(RemoteError) in try await reader.read(maxLength: left) }
            if chunk.isEmpty { break }
            data.append(chunk)
        }
        return data
    }

    /// Closes the reader. On a lost connection nobody waits for that.
    func close(_ reader: RemoteFileReader, _ calls: TransferCalls) async {
        let closing = Task {
            await calls.waitForAbandoned()
            await reader.close()
        }
        // A task of its own: also a cancelled transfer waits until its file is closed.
        _ = await Task {
            try await calls.call { () async throws(RemoteError) in await closing.value }
        }.result
    }

    /// Whether a server's file is still the one that was looked at before, as far as size and date tell.
    static func isSame(_ a: RemoteItem, _ b: RemoteItem) -> Bool {
        a.kind == b.kind && a.size != nil && a.size == b.size && a.modified == b.modified
    }

    /// The transfer of the file is at `position` now, not at `transferred`.
    func move(_ transferred: inout UInt64, to position: UInt64) {
        progress.add(Int(Int64(clamping: position) - Int64(clamping: transferred)))
        transferred = position
    }
}

/// The files of a server that uploads of this tab write to, and the partial ones they left there: what an upload
/// writes to is never removed as left over. Paths that differ only in letter case or spelling count as one, as they
/// are on some servers.
final class UploadPaths: Sendable {
    private struct State {
        var held: [String: Int] = [:]
        var left: Set<String> = []
        /// Being removed right now, with who waits for the end of that.
        var removing: [String: FirstResult<Void>] = [:]
    }

    private let state = Mutex(State())

    /// An upload begins to write to `path`. Waits until the file is not being removed.
    func hold(_ path: String) async {
        let key = LocalPathRegistry.fold(path)
        while !Task.isCancelled {
            let removal = state.withLock { s -> FirstResult<Void>? in
                if let removal = s.removing[key] { return removal }
                s.left.remove(key)
                s.held[key, default: 0] += 1
                return nil
            }
            guard let removal else { return }
            let ended = FirstResult<Void>()
            let waiting = Task { ended.resolve(await removal.value()) }
            await withTaskCancellationHandler { await ended.value() } onCancel: { ended.resolve(()) }
            waiting.cancel()
        }
        state.withLock { $0.held[key, default: 0] += 1 }
    }

    func release(_ path: String) {
        let key = LocalPathRegistry.fold(path)
        state.withLock { s in
            let count = s.held[key, default: 0] - 1
            s.held[key] = count > 0 ? count : nil
        }
    }

    /// An upload left a partial file at `path`. false when another one writes there.
    func leave(_ path: String) -> Bool {
        let key = LocalPathRegistry.fold(path)
        return state.withLock { s in
            guard s.held[key] == nil else { return false }
            s.left.insert(key)
            return true
        }
    }

    /// Whether the file left at `path` may be removed now; if so, `endRemoval` follows.
    func beginRemoval(_ path: String) -> Bool {
        let key = LocalPathRegistry.fold(path)
        return state.withLock { s in
            guard s.left.contains(key), s.held[key] == nil, s.removing[key] == nil else { return false }
            s.removing[key] = FirstResult()
            return true
        }
    }

    func endRemoval(_ path: String) {
        let key = LocalPathRegistry.fold(path)
        state.withLock { $0.removing.removeValue(forKey: key) }?.resolve(())
    }
}
