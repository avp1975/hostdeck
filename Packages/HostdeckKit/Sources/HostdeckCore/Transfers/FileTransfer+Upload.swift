import Foundation
import Synchronization

/// An upload writes straight to the target, so after a lost connection a part of the file is there. Before anything
/// more is written, the server must show that this part is all there is: nobody else's change is ever written over.
extension FileTransfer {
    /// What is known about the target while its upload goes on.
    struct UploadState {
        /// The Mac file as it was when it was last read from its start.
        var source: LocalItemAttributes?
        /// The upload made the file, or will.
        var isNew: Bool
        /// The server was asked to open the file for writing, and did not say no: it may be created or emptied.
        var asked = false
        /// It said yes, at least once.
        var opened = false
        /// The connection was cut off after `asked`.
        var interrupted = false
        /// The whole file was sent once more because its size was wrong at the end.
        var repeated = false
        /// The file holds at most this much of what was sent, unless somebody else writes to it.
        var sent: UInt64 = 0
        /// The writer since the file was last opened; nil also while it is not known whether the file was emptied.
        var writer: ClosingWriter?
        /// Why the file starts over; said once the server let it happen.
        var notice: String?
        /// The last connection used.
        var calls: TransferCalls?
    }

    /// Where an attempt begins.
    private enum UploadStart {
        /// Nothing of this upload is on the server.
        case first
        /// From the start, over what is there.
        case over
        case goOn(at: UInt64)
        /// All of it is there; only the answer got lost.
        case complete
    }

    func upload(to path: String, transferred: inout UInt64,
                holdsSlot: inout Bool) async -> (Result, Leftover?) {
        var state = UploadState(isNew: !replace)
        var attempts = TransferAttempts(link.timing)
        do throws(Failure) {
            try await repeating(&attempts) { calls, attempts throws(Failure) in
                state.calls = calls
                do throws(Failure) {
                    try await uploadOnce(to: path, calls, &state, &attempts, &transferred, &holdsSlot)
                } catch {
                    if case .remote(let reason) = error, reason.isInterruption(goingOn: true), state.asked {
                        state.interrupted = true
                    }
                    throw error
                }
            }
            return (.done, nil)
        } catch {
            return await uploadStopped(path, error, state)
        }
    }

    private func uploadOnce(
        to path: String, _ calls: TransferCalls, _ state: inout UploadState, _ attempts: inout TransferAttempts,
        _ transferred: inout UInt64, _ holdsSlot: inout Bool
    ) async throws(Failure) {
        var start = state.asked ? try await startAfterInterruption(path, calls, &state, &attempts) : .first
        var lookedAgain = 0
        while true {
            if case .complete = start {
                move(&transferred, to: state.source?.size ?? transferred)
                break
            }
            let offset: UInt64 = if case .goOn(let at) = start { at } else { 0 }
            // Looked at before the file is opened: a change after that shows.
            let attributes = try? local.attributes(sourceURL)
            let reader: LocalFileReader
            do {
                reader = try local.openRead(sourceURL, from: offset)
            } catch {
                throw .local(error)
            }
            defer { reader.close() }

            let writer: RemoteFileWriter
            switch start {
            case .goOn:
                switch try await openToGoOn(path, at: offset, calls, &holdsSlot) {
                case .opened(let opened):
                    writer = opened
                case .refused:
                    state.notice = Self.cannotGoOnNotice
                    start = .over
                    continue
                case .otherSize:
                    // The size moved since it was looked at.
                    lookedAgain += 1
                    guard lookedAgain < 3 else { throw .targetChanged }
                    start = try await startAfterInterruption(path, calls, &state, &attempts)
                    continue
                }
            case .first, .over, .complete:
                writer = try await openFromStart(path, start, calls, &state, &holdsSlot)
                state.source = attributes
                if let notice = state.notice { progress.setNotice(notice) }
                state.notice = nil
            }
            move(&transferred, to: offset)
            let closing = ClosingWriter(writer, calls)
            state.writer = closing
            do throws(Failure) {
                try await send(reader, to: writer, calls, &state, &attempts, &transferred)
            } catch {
                if let confirmed = await closing.confirmed() { attempts.reach(confirmed) }
                throw error
            }
            guard state.interrupted else { break }
            guard let wrong = try await whatIsWrong(path, size: transferred, calls, state) else { break }
            guard !state.repeated else { throw .remote(.unexpectedSize(path)) }
            state.repeated = true
            if transferred >= Self.smallestToGoOn { state.notice = wrong }
            start = .over
        }
        // The server's umask may have stripped bits of the requested permissions.
        if state.isNew, let permissions {
            _ = try? await remote(calls) { fs throws(RemoteError) in
                try await fs.chmod(path, Permissions(mode: permissions & 0o777))
            }
        }
    }

    // MARK: Opening

    private func openFromStart(
        _ path: String, _ start: UploadStart, _ calls: TransferCalls, _ state: inout UploadState, _ holdsSlot: inout Bool
    ) async throws(Failure) -> RemoteFileWriter {
        let mode: WriteMode = if case .first = start, state.isNew { .createNew } else { .overwrite }
        let permissions = state.isNew ? permissions.map { Permissions(mode: $0 & 0o777) } : nil
        let wasAsked = state.asked
        state.asked = true
        state.writer = nil
        do throws(RemoteError) {
            let writer = try await opened(calls, &holdsSlot) { fs throws(RemoteError) in
                try await fs.openWrite(path, mode: mode, permissions: permissions)
            }
            state.opened = true
            state.sent = 0
            return writer
        } catch {
            // `.cancelled` means that the server was not asked (see `RemoteFileSystem.openWrite`; earlier tries, if
            // any, were refused by the server), and any other answer that it did nothing.
            if !error.isInterruption(goingOn: true) { state.asked = wasAsked }
            throw .remote(error)
        }
    }

    private enum Continuation {
        case opened(RemoteFileWriter)
        case otherSize, refused
    }

    private func openToGoOn(_ path: String, at offset: UInt64, _ calls: TransferCalls,
                            _ holdsSlot: inout Bool) async throws(Failure) -> Continuation {
        do throws(RemoteError) {
            let writer = try await opened(calls, &holdsSlot) { fs throws(RemoteError) -> RemoteFileWriter? in
                do throws(RemoteError) {
                    return try await fs.openWrite(path, continuingAt: offset)
                } catch {
                    if error == .unexpectedSize(path) || error == .notFound(path: path) { return nil }
                    throw error
                }
            }
            return writer.map { .opened($0) } ?? .otherSize
        } catch {
            if error == .cancelled || error.isInterruption(goingOn: true) { throw .remote(error) }
            return .refused
        }
    }

    // MARK: Sending

    private func send(
        _ reader: LocalFileReader, to writer: RemoteFileWriter, _ calls: TransferCalls, _ state: inout UploadState,
        _ attempts: inout TransferAttempts, _ transferred: inout UInt64
    ) async throws(Failure) {
        while true {
            if Task.isCancelled { throw .remote(.cancelled) }
            let chunk: Data
            do {
                chunk = try reader.read(upTo: TransferEngine.blockSize)
            } catch {
                throw .local(error)
            }
            if chunk.isEmpty { break }
            let end = transferred + UInt64(chunk.count)
            state.sent = max(state.sent, end)
            try await remote(calls) { _ throws(RemoteError) in try await writer.write(chunk) }
            move(&transferred, to: end)
            if calls.fs.onlyAppends { attempts.handOver() }
        }
        // Only now is every byte written.
        try await remote(calls) { _ throws(RemoteError) in try await writer.close() }
    }

    // MARK: Going on

    /// Looks at what is on the server and on the Mac and decides where to go on. `.targetChanged` when the file on
    /// the server is not what this upload left there.
    private func startAfterInterruption(
        _ path: String, _ calls: TransferCalls, _ state: inout UploadState, _ attempts: inout TransferAttempts
    ) async throws(Failure) -> UploadStart {
        // What the server confirmed is only known for certain once the old writer is closed.
        let confirmed = await state.writer?.confirmed()
        if Task.isCancelled { throw .remote(.cancelled) }
        if let confirmed { attempts.reach(confirmed) }
        guard let found = try await item(at: path, calls) else { return startAsNew(&state) }
        // The question to open the file never arrived: it is still the one to be replaced.
        if !state.opened, !state.isNew, isUntouched(found) { return .first }
        guard var size = partSize(found, state, confirmed: confirmed) else { throw .targetChanged }
        if calls.fs.onlyAppends {
            // The server may still be storing what the lost connection had brought.
            while true {
                do throws(RemoteError) {
                    try await calls.link.sleep(link.timing.sizeCheck, on: calls.number)
                } catch {
                    throw .remote(error)
                }
                guard let again = try await item(at: path, calls) else { return startAsNew(&state) }
                guard let next = partSize(again, state, confirmed: confirmed), next >= size else { throw .targetChanged }
                if next == size { break }
                size = next
            }
            guard attempts.settle(serverHas: size) else { throw .remote(.connectionLost) }
        }

        guard let source = state.source, isSourceUnchanged(source) else {
            attempts.forgetContent()
            if state.source?.size ?? 0 >= Self.smallestToGoOn { state.notice = Self.localChangedNotice }
            return .over
        }
        if source.size < Self.smallestToGoOn { return .over }
        guard let position = calls.fs.onlyAppends ? size : confirmed else {
            // Requests go out many at a time, so what is there may have gaps: not a place to go on, but enough to
            // see whether it is this file at all.
            guard try await endsAlike(path, at: size, calls) else { throw .targetChanged }
            if state.writer != nil { state.notice = Self.cannotGoOnNotice }
            return .over
        }
        if position == 0 { return .over }
        guard try await endsAlike(path, at: position, calls) else { throw .targetChanged }
        if position == source.size, size == position { return .complete }
        return .goOn(at: position)
    }

    /// The file is not on the server (any more).
    private func startAsNew(_ state: inout UploadState) -> UploadStart {
        if state.opened, state.source?.size ?? 0 >= Self.smallestToGoOn, state.sent > 0 {
            state.notice = Self.remoteChangedNotice
        }
        state.isNew = true
        state.asked = false
        state.opened = false
        state.sent = 0
        state.writer = nil
        return .first
    }

    /// The size of the file when it can be what this upload left there.
    private func partSize(_ item: RemoteItem, _ state: UploadState, confirmed: UInt64?) -> UInt64? {
        // A file that the upload has made is no link.
        guard item.kind == .file || (!state.isNew && item.kind == .symlink(target: .file)), let size = item.size,
              size <= state.sent, size >= confirmed ?? 0 else { return nil }
        return size
    }

    private func isUntouched(_ item: RemoteItem) -> Bool {
        guard let replaced, let size = replaced.size, let modified = replaced.modified else { return false }
        return item.size == size && item.modified == modified
    }

    private func isSourceUnchanged(_ source: LocalItemAttributes) -> Bool {
        guard let now = try? local.attributes(sourceURL) else { return false }
        return now.kind == source.kind && now.size == source.size && now.modified == source.modified
    }

    /// Whether the last bytes before `position` are the same on both sides; true when the server does not let them
    /// be read.
    private func endsAlike(_ path: String, at position: UInt64, _ calls: TransferCalls) async throws(Failure) -> Bool {
        let count = min(position, Self.overlap), offset = position - count
        if count == 0 { return true }
        let there: Data
        do throws(Failure) {
            let reader = try await remote(calls) { fs throws(RemoteError) in try await fs.openRead(path, from: offset) }
            do throws(Failure) {
                there = try await read(Int(count), from: reader, calls)
            } catch {
                await close(reader, calls)
                throw error
            }
            await close(reader, calls)
        } catch {
            if case .remote(let reason) = error, reason == .cancelled || reason.isInterruption(goingOn: true) { throw error }
            return true
        }
        let here: Data
        do throws(LocalFileError) {
            let reader = try local.openRead(sourceURL, from: offset)
            defer { reader.close() }
            here = try reader.read(upTo: Int(count))
        } catch {
            throw .local(error)
        }
        return there == here
    }

    /// After an interrupted upload has ended: nil when the server has the whole file, else why it starts over.
    private func whatIsWrong(_ path: String, size: UInt64, _ calls: TransferCalls,
                             _ state: UploadState) async throws(Failure) -> String? {
        guard let item = try await item(at: path, calls), item.size == size else { return Self.remoteChangedNotice }
        // Half of the old file and half of the new one.
        guard let source = state.source, source.size == size, isSourceUnchanged(source) else { return Self.localChangedNotice }
        return nil
    }

    // MARK: The end

    /// The upload did not complete (a `.cancelled` from `close()` may still have written it all: unknown). A new file
    /// is removed, or left for the next connection; a replaced one cannot be restored and is reported.
    private func uploadStopped(_ path: String, _ failure: Failure, _ state: UploadState) async -> (Result, Leftover?) {
        let result = failure.result
        func report() { if result == .failed { progress.fail(display, failure.message) } }
        if case .targetChanged = failure {
            report()
            return (result, nil)
        }
        guard state.asked, let calls = state.calls else {
            report()
            return (result, nil)
        }
        guard state.isNew else {
            progress.fail(display, Self.partialMessage(path))
            return (result, nil)
        }

        let left = PasteLeftover(
            path: path, kind: .upload(name: display, confirmed: await state.writer?.confirmed() ?? 0, sent: state.sent),
            job: job)
        // While the connection was gone somebody else may have written to the file; otherwise it is just removed.
        let looksFirst = state.interrupted
        // A task of its own: the cleanup must run even though this one is cancelled.
        let removal = await Task { () -> RemoteError? in
            do throws(RemoteError) {
                let fs = calls.fs
                try await calls.call { () async throws(RemoteError) in
                    if looksFirst { _ = try await left.clear(on: fs) } else { try await fs.remove(path) }
                }
                return nil
            } catch {
                return error
            }
        }.value
        switch removal {
        case nil, .notFound?:
            report()
        case let error?:
            let isLost = error.isInterruption(goingOn: true)
            if isLost, result == .cancelled, progress.stop != .connectionLost {
                return (result, (left, calls.number))
            }
            // An open that nobody answered says nothing about a file.
            if state.opened || !isLost { progress.fail(display, Self.partialMessage(path)) }
        }
        return (result, nil)
    }

    private var sourceURL: URL { URL(filePath: source, directoryHint: .notDirectory) }
}

/// A writer whose transfer was cut off or is done. How much the server confirmed is only certain once it is closed.
final class ClosingWriter: Sendable {
    private let writer: RemoteFileWriter
    private let calls: TransferCalls
    private let isClosing = Mutex(false)
    private let result = FirstResult<UInt64?>()

    init(_ writer: RemoteFileWriter, _ calls: TransferCalls) {
        self.writer = writer
        self.calls = calls
    }

    /// Closes the writer and returns its `confirmedOffset`; nil also when the closing takes too long, which a dead
    /// connection may make it do. It goes on meanwhile, so another call may find out later.
    func confirmed() async -> UInt64? {
        let starts = isClosing.withLock { isClosing in
            defer { isClosing = true }
            return !isClosing
        }
        let writer = writer, calls = calls, result = result
        if starts {
            Task {
                await calls.waitForAbandoned()
                try? await writer.close()
                result.resolve(await writer.confirmedOffset)
            }
        }
        let first = FirstResult<UInt64?>()
        Task { first.resolve(await result.value()) }
        let limit = calls.link.timing.closing
        let timer = Task {
            guard (try? await Task.sleep(for: limit)) != nil else { return }
            first.resolve(nil)
        }
        defer { timer.cancel() }
        return await withTaskCancellationHandler {
            await first.value()
        } onCancel: {
            // A stopped transfer waits for its file to be closed, but not on a connection that is gone.
            if !calls.link.isCurrent(calls.number) { first.resolve(nil) }
        }
    }
}
