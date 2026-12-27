import Foundation
import Synchronization

/// An upload writes straight to the target, so after a lost connection a part of the file is there. Before anything
/// more is written, the server must show that this part is all there is: nobody else's change is ever written over.
extension FileTransfer {
    /// How often to look at a file that keeps growing, a second apart.
    private static let mostLooks = 30
    private static let smallestGap = 4096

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
        /// The file to be replaced had something in it and was last seen empty: the server has opened it without saying so.
        var emptied = false
        /// The connection was cut off after `asked`.
        var interrupted = false
        /// The whole file was sent once more because its size was wrong at the end.
        var repeated = false
        /// What was sent since the file was last known to be empty: it holds no more than that, unless somebody else
        /// writes to it.
        var sent = SentRecord()
        /// How long the file was when the upload last went on in it: what is after that place stays until it is
        /// written over.
        var found: UInt64 = 0
        /// The size of the whole file, once the server was asked to open it.
        var full: UInt64?
        /// Going on was refused, or led to a wrong size.
        var cannotGoOn = false
        /// The writer since the file was last opened; nil also while it is not known whether the file was emptied.
        var writer: ClosingWriter?
        /// Why the file starts over; said once the server let it happen.
        var notice: String?
        /// The file when it was last looked at after an interruption.
        var seen: RemoteItem?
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

    func upload(to path: String, _ claim: UploadPaths.Claim, planned: inout Int64, transferred: inout UInt64,
                holdsSlot: inout Bool) async -> (Result, Leftover?) {
        var state = UploadState(isNew: !replace)
        var attempts = TransferAttempts(link.timing)
        do throws(Failure) {
            try await repeating(&attempts) { calls, attempts throws(Failure) in
                state.calls = calls
                do throws(Failure) {
                    try await uploadOnce(to: path, calls, &state, &attempts, &planned, &transferred, &holdsSlot)
                } catch {
                    if case .remote(let reason) = error, reason.isInterruption(goingOn: true), state.asked {
                        state.interrupted = true
                    }
                    throw error
                }
            }
            return (.done, nil)
        } catch {
            return await uploadStopped(path, claim, error, state)
        }
    }

    private func uploadOnce(
        to path: String, _ calls: TransferCalls, _ state: inout UploadState, _ attempts: inout TransferAttempts,
        _ planned: inout Int64, _ transferred: inout UInt64, _ holdsSlot: inout Bool
    ) async throws(Failure) {
        var start = state.asked ? try await startAfterInterruption(path, calls, &state, &attempts, &holdsSlot)
            : try await startFirst(path, calls, &state)
        var lookedAgain = 0, wasComplete = false
        while true {
            if case .complete = start {
                wasComplete = true
                move(&transferred, to: state.source?.size ?? transferred)
                break
            }
            let offset: UInt64 = if case .goOn(let at) = start { at } else { 0 }
            // The record goes on with a block's beginning.
            let blockStart = offset - offset % UInt64(SentRecord.block)
            var piece = Data()
            // Looked at before the file is opened: a change after that shows.
            let attributes = try? local.attributes(sourceURL)
            let reader: LocalFileReader
            do {
                reader = try local.openRead(sourceURL, from: blockStart)
            } catch {
                throw .local(error)
            }
            defer { reader.close() }
            if case .goOn = start {
                do throws(LocalFileError) {
                    piece = try Self.read(Int(offset - blockStart), from: reader)
                } catch {
                    throw .local(error)
                }
                guard let source = state.source, isSourceUnchanged(source), piece.count == Int(offset - blockStart) else {
                    // The Mac file has changed since it was compared.
                    start = try await startAfterInterruption(path, calls, &state, &attempts, &holdsSlot)
                    continue
                }
            }

            let writer: RemoteFileWriter
            switch start {
            case .goOn:
                switch try await openToGoOn(path, at: offset, calls, &holdsSlot) {
                case .opened(let opened):
                    writer = opened
                    state.sent.cut(to: offset, endingWith: piece)
                case .refused:
                    state.cannotGoOn = true
                    state.notice = Self.cannotGoOnNotice
                    start = try await startAfterInterruption(path, calls, &state, &attempts, &holdsSlot)
                    continue
                case .otherSize:
                    // The size moved since it was looked at.
                    lookedAgain += 1
                    guard lookedAgain < 3 else { throw .targetChanged }
                    start = try await startAfterInterruption(path, calls, &state, &attempts, &holdsSlot)
                    continue
                }
            case .first, .over, .complete:
                state.full = attributes?.size
                writer = try await openFromStart(path, start, calls, &state, &holdsSlot)
                state.source = attributes
                if let size = attributes?.size {
                    progress.adjustTotal(Int64(clamping: size) - planned)
                    planned = Int64(clamping: size)
                }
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
            state.cannotGoOn = true
            start = try await startAfterInterruption(path, calls, &state, &attempts, &holdsSlot)
        }
        // The server's umask may have stripped bits of the requested permissions.
        if state.isNew, let permissions {
            _ = try? await remote(calls) { fs throws(RemoteError) in
                try await fs.chmod(path, Permissions(mode: permissions & 0o777))
            }
        }
        if wasComplete { await setDateAfterwards(path, calls, state) }
    }

    /// Of a file of a comparison: that of the Mac file that was sent. Without it the copy counts as newer, which is no
    /// difference.
    private func dateToSet(_ state: UploadState) -> Date? { settled == nil ? nil : state.source?.modified }

    /// The file was complete, but its writer could not set the date any more. Only while the file is the one that was
    /// found to be complete.
    private func setDateAfterwards(_ path: String, _ calls: TransferCalls, _ state: UploadState) async {
        guard let date = dateToSet(state), let seen = state.seen, seen.modified != nil else { return }
        _ = try? await remote(calls) { fs throws(RemoteError) in
            try await fs.holding { held throws(RemoteError) in
                let now = try await held.file(behind: path)
                guard now.size == seen.size, now.modified == seen.modified else { return }
                _ = try await held.setModified(path, date)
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
        // Right before every try, as a file may wait long for its turn.
        let check: SyncTransfer? = if case .first = start { settled } else { nil }
        let gate = OpeningGate(isOpen: check == nil), number = calls.number
        do throws(RemoteError) {
            let writer = try await opened(calls, &holdsSlot) { fs throws(RemoteError) in
                guard let check else { return try await fs.openWrite(path, mode: mode, permissions: permissions) }
                gate.close()
                try await check.prepare(fs, number)
                return try await fs.openWrite(path, mode: mode, permissions: permissions) { held throws(RemoteError) in
                    try await check.look(held, number)
                    guard gate.open() else { throw .cancelled }
                }
            }
            state.opened = true
            state.sent = SentRecord()
            state.found = 0
            state.cannotGoOn = false
            return writer
        } catch {
            // `.cancelled` means that the server was not asked (see `RemoteFileSystem.openWrite`; earlier tries, if
            // any, were refused by the server), and any other answer that it did nothing.
            if !error.isInterruption(goingOn: true) || !gate.lock() { state.asked = wasAsked }
            if settled != nil, case .alreadyExists = error { throw .changedSinceComparison }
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
            state.sent.add(chunk, at: transferred)
            try await remote(calls) { _ throws(RemoteError) in try await writer.write(chunk) }
            move(&transferred, to: end)
            if calls.fs.onlyAppends { attempts.handOver() }
        }
        // Only now is every byte written.
        let date = dateToSet(state)
        try await remote(calls) { _ throws(RemoteError) in
            if let date { try await writer.close(dated: date) } else { try await writer.close() }
        }
    }

    // MARK: Going on

    /// Before the server is asked for the first time. A file to be replaced may have changed when the decision was
    /// made over an earlier connection.
    private func startFirst(_ path: String, _ calls: TransferCalls,
                            _ state: inout UploadState) async throws(Failure) -> UploadStart {
        if settled == nil, !state.isNew, let replaced, replaced.connection != calls.number {
            try await lookAtReplaced(replaced, path, calls, &state, isFresh: false)
        }
        return .first
    }

    private func lookAtReplaced(_ replaced: ExistingItem, _ path: String, _ calls: TransferCalls,
                                _ state: inout UploadState, isFresh: Bool) async throws(Failure) {
        let answer: ReplacedFiles.Answer
        do throws(RemoteError) {
            answer = try await replacedFiles.look(at: replaced, in: RemotePath.parent(path), calls, isFresh: isFresh)
        } catch {
            throw .remote(error)
        }
        switch answer {
        case .unchanged: break
        case .changed where settled != nil, .gone where settled != nil: throw .changedSinceComparison
        case .changed: throw .targetChanged
        case .gone: state.isNew = true
        }
        // No question of this upload has done anything to it.
        state.asked = false
    }

    /// Looks at what is on the server and on the Mac and decides where to go on. `.targetChanged` when the file on
    /// the server is not known to be what this upload left there: then nothing is written.
    ///
    /// The first line that fits counts. "Goes on" means that the Mac file is unchanged and at least `smallestToGoOn`
    /// long, and that the server has not refused to continue it.
    ///
    ///     On the server                                         Result
    ///     ----------------------------------------------------  ------------------------------------------------
    ///     Nothing                                               `.first`, as a new file
    ///     No file, more than was sent, less than was confirmed  `.targetChanged`
    ///     Confirmed up to an offset above 0; goes on (not a
    ///     server that only appends: it confirms nothing)
    ///         the end is that of the Mac file                   `.goOn` at that offset, or `.complete`
    ///         it is not                                         `.targetChanged`
    ///
    ///     From here on the size has to be the same twice, `sizeCheck` apart
    ///     The size changes as it could not by this upload,
    ///     or never stops changing                               `.targetChanged`
    ///     No new byte, and no attempt is left                   the error of the last interruption
    ///     The server only appends; not empty; goes on
    ///         the end is that of the Mac file                   `.goOn` at the size, or `.complete`
    ///         it is not                                         `.targetChanged`
    ///     A file to be replaced, never opened, not empty        `.first` if it is still the one that was to be
    ///                                                           replaced, or gone; else `.targetChanged`
    ///     Empty                                                 `.over`
    ///     What was sent: compared with the Mac file, or, if
    ///     that has changed, with the record of what was sent    `.over`
    ///     Anything else                                         `.targetChanged`
    ///
    /// A file that the server does not let be read counts as the same. If the Mac file changes during a comparison, all
    /// of this begins again.
    private func startAfterInterruption(
        _ path: String, _ calls: TransferCalls, _ state: inout UploadState, _ attempts: inout TransferAttempts,
        _ holdsSlot: inout Bool
    ) async throws(Failure) -> UploadStart {
        // What the server confirmed is only known for certain once the old writer is closed.
        let confirmed = await state.writer?.confirmed()
        if Task.isCancelled { throw .remote(.cancelled) }
        if let confirmed { attempts.reach(confirmed) }
        guard let found = try await target(path, state, calls) else { return startAsNew(&state) }
        state.seen = found
        guard var size = partSize(found, state, confirmed: confirmed) else { throw .targetChanged }
        noteEmptied(size, &state)

        var source = state.source.flatMap { isSourceUnchanged($0) ? $0 : nil }
        let goesOn = source.map { $0.size >= Self.smallestToGoOn } == true && !state.cannotGoOn
        if goesOn, !calls.fs.onlyAppends, let confirmed, confirmed > 0 {
            return try await startToGoOn(path, at: confirmed, size: size, calls, &state, &attempts, &holdsSlot)
        }

        // Before anything is written over or added to the end: the server may still be storing what the lost
        // connection had brought.
        var looks = 0
        while true {
            guard looks < Self.mostLooks else { throw .targetChanged }
            looks += 1
            do throws(RemoteError) {
                try await calls.link.sleep(link.timing.sizeCheck, on: calls.number)
            } catch {
                throw .remote(error)
            }
            guard let again = try await target(path, state, calls) else { return startAsNew(&state) }
            state.seen = again
            guard let next = partSize(again, state, confirmed: confirmed) else { throw .targetChanged }
            if next == size { break }
            // Nothing was sent to a file that was never opened: it is not this upload that makes it longer.
            guard next < size || state.opened || state.isNew else { throw .targetChanged }
            // Only an open that comes late makes a file shorter.
            guard next > size || !state.opened || state.writer == nil else { throw .targetChanged }
            size = next
            noteEmptied(size, &state)
        }
        guard attempts.settle(serverHas: size) else { throw .remote(attempts.reason) }
        if goesOn, calls.fs.onlyAppends, size > 0 {
            return try await startToGoOn(path, at: size, size: size, calls, &state, &attempts, &holdsSlot)
        }

        if size > 0, !state.opened, !state.isNew, let replaced {
            // The question to open the file never arrived: it must still be the one to be replaced.
            try await lookAtReplaced(replaced, path, calls, &state, isFresh: true)
            return .first
        }
        if size > 0 {
            var answer = Comparison.sourceChanged
            if let known = source {
                answer = try await compareWithSource(path, known, upTo: size, confirmed: confirmed, calls, &holdsSlot)
            }
            if answer == .sourceChanged {
                source = nil
                answer = try await compareWithRecord(path, state.sent, ofFirst: size, calls, &holdsSlot)
            }
            guard answer == .ours else { throw .targetChanged }
        }

        if let old = state.source, source == nil {
            attempts.forgetContent()
            if old.size >= Self.smallestToGoOn { state.notice = Self.localChangedNotice }
        } else if goesOn, state.writer != nil, confirmed == nil, !calls.fs.onlyAppends {
            // Requests go out many at a time, so what is there may have gaps: not a place to go on.
            state.notice = Self.cannotGoOnNotice
        }
        return .over
    }

    private func noteEmptied(_ size: UInt64, _ state: inout UploadState) {
        guard let replaced else { return }
        // A listing has the size of a link itself, not of the file behind it.
        let isLink = if case .symlink? = replaced.listed?.kind { true } else { false }
        let before = isLink ? replaced.behind?.size : replaced.size
        state.emptied = size == 0 && before ?? 0 > 0
    }

    private func startToGoOn(_ path: String, at position: UInt64, size: UInt64, _ calls: TransferCalls,
                             _ state: inout UploadState, _ attempts: inout TransferAttempts,
                             _ holdsSlot: inout Bool) async throws(Failure) -> UploadStart {
        let answer = if let source = state.source {
            try await compareWithSource(path, source, upTo: size, confirmed: position, calls, &holdsSlot)
        } else {
            Comparison.sourceChanged
        }
        switch answer {
        case .ours: break
        case .foreign: throw .targetChanged
        // Looks at everything anew, and then starts over.
        case .sourceChanged: return try await startAfterInterruption(path, calls, &state, &attempts, &holdsSlot)
        }
        state.found = size
        return position == state.source?.size && size == position ? .complete : .goOn(at: position)
    }

    /// The file is not on the server (any more).
    private func startAsNew(_ state: inout UploadState) -> UploadStart {
        if state.opened, state.source?.size ?? 0 >= Self.smallestToGoOn, state.sent.length > 0 {
            state.notice = Self.remoteChangedNotice
        }
        state.isNew = true
        state.asked = false
        state.opened = false
        state.sent = SentRecord()
        state.found = 0
        state.writer = nil
        return .first
    }

    /// What the upload writes to; nil when nothing is at `path`. For a link that is replaced, with the size of the file
    /// behind it, which `stat` may not tell.
    private func target(_ path: String, _ state: UploadState, _ calls: TransferCalls) async throws(Failure) -> RemoteItem? {
        guard var item = try await item(at: path, calls) else { return nil }
        guard !state.isNew, item.kind == .symlink(target: .file), item.size == nil else { return item }
        do throws(Failure) {
            item.size = try await remote(calls) { fs throws(RemoteError) in try await fs.file(behind: path) }.size
        } catch {
            // Without a size it is not taken for ours.
            guard case .remote(.notFound) = error else { throw error }
        }
        return item
    }

    /// The size of the file when it can be what this upload left there, or found there.
    private func partSize(_ item: RemoteItem, _ state: UploadState, confirmed: UInt64?) -> UInt64? {
        // A file that the upload has made is no link.
        guard item.kind == .file || (!state.isNew && item.kind == .symlink(target: .file)), let size = item.size
        else { return nil }
        // Not known to be emptied: `ReplacedFiles` tells.
        if !state.opened, !state.isNew { return size }
        return size <= max(state.sent.length, state.found) && size >= confirmed ?? 0 ? size : nil
    }

    private func isSourceUnchanged(_ source: LocalItemAttributes) -> Bool {
        guard let now = try? local.attributes(sourceURL) else { return false }
        return now.kind == source.kind && now.size == source.size && now.modified == source.modified
    }

    /// Whether what is on the server is what was sent.
    private enum Comparison {
        case ours, foreign
        /// The Mac file is not the one any more that the bytes came from: only the record can tell.
        case sourceChanged
    }

    /// Compares the first `size` bytes on the server with the Mac file, `source`: of a small one all of them, of a
    /// larger one the end. `size` is that of the file there. What comes after the `confirmed` bytes is all compared, and
    /// may have gaps, since requests that were sent later may have been stored earlier. nil: that is not known, and a gap
    /// counts as a difference. `.ours` also when the server does not let the file be read.
    private func compareWithSource(
        _ path: String, _ source: LocalItemAttributes, upTo size: UInt64, confirmed: UInt64?,
        _ calls: TransferCalls, _ holdsSlot: inout Bool
    ) async throws(Failure) -> Comparison {
        let end = confirmed ?? size
        let range = (source.size < Self.smallestToGoOn ? 0 : end - min(end, Self.overlap))..<size
        guard let there = try await part(of: path, range, calls, &holdsSlot) else { return .ours }
        let here: Data
        do throws(LocalFileError) {
            let reader = try local.openRead(sourceURL, from: range.lowerBound)
            defer { reader.close() }
            here = try Self.read(Int(range.upperBound - range.lowerBound), from: reader)
        } catch {
            throw .local(error)
        }
        // Looked at after reading: else these may be the bytes of another version.
        guard isSourceUnchanged(source) else { return .sourceChanged }
        return Self.isSame(there, here, gapsFrom: Int(end - range.lowerBound)) ? .ours : .foreign
    }

    private func compareWithRecord(_ path: String, _ sent: SentRecord, ofFirst size: UInt64, _ calls: TransferCalls,
                                   _ holdsSlot: inout Bool) async throws(Failure) -> Comparison {
        let range = sent.rangeToCompare(ofFirst: size)
        guard let there = try await part(of: path, range, calls, &holdsSlot) else { return .ours }
        guard UInt64(there.count) == range.upperBound - range.lowerBound else { return .foreign }
        return sent.matches(there, at: range.lowerBound) ? .ours : .foreign
    }

    /// The bytes on the server; nil when it does not let the file be read. An answer that may be another one the next
    /// time ends the attempt, as a lost connection does.
    private func part(of path: String, _ range: Range<UInt64>, _ calls: TransferCalls,
                      _ holdsSlot: inout Bool) async throws(Failure) -> Data? {
        let part: PartOfFile
        do throws(RemoteError) {
            part = try await opened(calls, &holdsSlot) { fs throws(RemoteError) in try await fs.readPart(of: path, range) }
        } catch {
            throw .remote(error)
        }
        switch part {
        case .data(let data): return data
        case .notReadable: return nil
        case .failed(.cancelled): throw .remote(.cancelled)
        case .failed(.dataConnectionFailed(let reply)): throw .remote(.dataConnectionFailed(reply: reply))
        case .failed: throw .remote(.connectionLost)
        }
    }

    /// Whether `there`, which ends where the file on the server ends, is `here`, except for ranges of zeros from
    /// `gapsFrom` on: there the server has stored nothing yet. A single zero is no gap: requests have several kilobytes.
    /// Nor are zeros up to the end: the file is only as long as it is because something was stored behind every gap.
    static func isSame(_ there: Data, _ here: Data, gapsFrom: Int) -> Bool {
        guard there.count == here.count else { return false }
        if there == here { return true }
        return there.withUnsafeBytes { there in
            here.withUnsafeBytes { here in
                guard there[..<gapsFrom].elementsEqual(here[..<gapsFrom]) else { return false }
                var i = gapsFrom
                while i < there.count {
                    if there[i] == here[i] {
                        i += 1
                        continue
                    }
                    var start = i, end = i
                    while start > gapsFrom, there[start - 1] == 0 { start -= 1 }
                    while end < there.count, there[end] == 0 { end += 1 }
                    guard end > i, end < there.count, end - start >= smallestGap else { return false }
                    i = end
                }
                return true
            }
        }
    }

    /// Up to `count` bytes, fewer only at the end of the file.
    private static func read(_ count: Int, from reader: LocalFileReader) throws(LocalFileError) -> Data {
        var data = Data()
        while data.count < count {
            let chunk = try reader.read(upTo: count - data.count)
            if chunk.isEmpty { break }
            data.append(chunk)
        }
        return data
    }

    /// After an interrupted upload has ended: nil when the server has the whole file, else why it starts over.
    private func whatIsWrong(_ path: String, size: UInt64, _ calls: TransferCalls,
                             _ state: UploadState) async throws(Failure) -> String? {
        guard let item = try await target(path, state, calls), item.size == size else { return Self.remoteChangedNotice }
        // Half of the old file and half of the new one.
        guard let source = state.source, source.size == size, isSourceUnchanged(source) else { return Self.localChangedNotice }
        return nil
    }

    // MARK: The end

    /// The upload did not complete (a `.cancelled` from `close()` may still have written it all: unknown). A new file
    /// is removed, or left for the next connection; a replaced one cannot be restored and is reported.
    private func uploadStopped(_ path: String, _ claim: UploadPaths.Claim, _ failure: Failure,
                               _ state: UploadState) async -> (Result, Leftover?) {
        let result = failure.result
        func report() { if result == .failed { progress.fail(display, failure.message) } }
        let undated = settled == nil ? Self.partialMessage(path) : Self.incompleteMessage(path)
        func reportPartial(isDated: Bool) {
            let text = isDated ? Self.partialMessage(path) : undated
            guard case .remote(.dataConnectionFailed) = failure else { return progress.fail(display, text) }
            // The connection to the server is in order, so nothing else shows why the file was given up.
            guard state.opened || state.emptied || isDated else { return report() }
            progress.fail(display, text + (text.hasSuffix(".") ? " " : ". ") + failure.message)
        }
        switch failure {
        case .targetChanged, .changedSinceComparison:
            report()
            return (result, nil)
        case .remote, .local: break
        }
        guard state.asked, let calls = state.calls else {
            report()
            return (result, nil)
        }
        guard state.isNew else {
            reportPartial(isDated: await dateBack(path, claim, state))
            return (result, nil)
        }

        let part = UploadPart(name: display, confirmed: await state.writer?.confirmed() ?? 0, sent: state.sent,
                              full: state.full, wasOpened: state.opened, claim: claim, message: undated)
        // Another upload has had the file meanwhile: it is that one's now.
        guard uploadPaths.beginRemoval(claim) else {
            report()
            return (result, nil)
        }
        // While the connection was gone somebody else may have written to the file; otherwise it is just removed.
        let looksFirst = state.interrupted
        // A task of its own: the cleanup must run even though this one is cancelled.
        let removal = await Task { () -> Swift.Result<String?, RemoteError> in
            do throws(RemoteError) {
                let fs = calls.fs
                return .success(try await calls.call { () async throws(RemoteError) in
                    if looksFirst { return try await part.remove(path, on: fs) }
                    try await fs.remove(path)
                    return nil
                })
            } catch {
                return .failure(error)
            }
        }.value
        uploadPaths.endRemoval(claim)
        switch removal {
        case .success(.some):
            // Not known to be this upload's.
            reportPartial(isDated: false)
        case .success(nil), .failure(.notFound):
            report()
        case .failure(let error):
            let isLost = error.isInterruption(goingOn: true)
            if isLost, result == .cancelled, progress.stop != .connectionLost {
                return (result, (PasteLeftover(path: path, kind: .upload(part), job: job), calls.number))
            }
            // An open that nobody answered says nothing about a file.
            guard state.opened || !isLost else {
                report()
                break
            }
            reportPartial(isDated: await dateBack(path, claim, state))
        }
        return (result, nil)
    }

    /// The part that a synchronization left has the date of its last byte, so the next comparison would take it for the
    /// newer file: it would not be replaced, or even replace the whole one on the Mac. It gets the date of a day before the
    /// Mac file, as far as that can be done at once. Returns whether it has it.
    private func dateBack(_ path: String, _ claim: UploadPaths.Claim, _ state: UploadState) async -> Bool {
        guard let settled, let calls = state.calls, calls.fs.listsExactDates, link.isCurrent(calls.number),
              let sent = state.source?.modified ?? settled.entry.mac?.modified,
              // Other uploads to this path wait until nothing more happens to the file.
              uploadPaths.beginRemoval(claim) else { return false }
        // Once this is known, nothing more is changed.
        let isDated = FirstResult<Bool>()
        // A task of its own: it must run even though this one is cancelled.
        let work = Task {
            let answer = try? await calls.call { () async throws(RemoteError) in
                try await dateBack(path, to: sent.addingTimeInterval(-86_400), calls, state) { isDated.current != nil }
            }
            uploadPaths.endRemoval(claim)
            isDated.resolve(answer ?? false)
        }
        // Nobody who stops a transfer or closes a tab waits for longer.
        let limit = Task {
            guard (try? await Task.sleep(for: link.timing.dating)) != nil else { return }
            isDated.resolve(false)
            work.cancel()
        }
        defer { limit.cancel() }
        return await isDated.value()
    }

    @concurrent
    private func dateBack(_ path: String, to date: Date, _ calls: TransferCalls, _ state: UploadState,
                          isOver: @escaping @Sendable () -> Bool) async throws(RemoteError) -> Bool {
        let fs = calls.fs, isNew = state.isNew
        // A file that the upload has made is no link.
        @Sendable func look(_ looks: any RemoteLooks) async throws(RemoteError) -> RemoteItem {
            isNew ? try await looks.stat(path) : try await looks.file(behind: path)
        }
        while !isOver() {
            let found = try await look(fs)
            guard !isOver(), found.modified != nil, try await isPart(found, path, fs, state), !isOver() else { return false }
            // nil: it has changed since.
            let isSet = try await fs.holding { held throws(RemoteError) -> Bool? in
                let now = try await look(held)
                guard now.kind == found.kind, now.size == found.size, now.modified == found.modified, !isOver() else { return nil }
                return try await held.setModified(path, date)
            }
            if isSet == false { return false }
            // The server may still be storing what the closed connection had brought, and date the file once more.
            if isSet == true, !fs.onlyAppends { return true }
            try await calls.link.sleep(link.timing.dateCheck, on: calls.number)
            guard isSet == true else { continue }
            let later = try await look(fs)
            if later.size == found.size, let modified = later.modified, abs(modified.timeIntervalSince(date)) < 2 { return true }
        }
        return false
    }

    /// Whether the file is certainly what this upload has left there.
    private func isPart(_ item: RemoteItem, _ path: String, _ fs: RemoteFileSystem, _ state: UploadState) async throws(RemoteError) -> Bool {
        guard item.kind == .file, let size = item.size else { return false }
        guard state.opened else {
            // The question to open it was not answered: only that it is empty now shows that it was opened.
            let before = settled?.entry.behind?.size ?? settled?.entry.server?.size
            return !state.isNew && size == 0 && before ?? 0 > 0
        }
        let confirmed = await state.writer?.confirmed() ?? 0
        if confirmed > 0, size == confirmed { return true }
        guard size >= confirmed, size <= state.sent.length else { return false }
        let range = state.sent.rangeToCompare(ofFirst: size)
        guard case .data(let there) = try await fs.readPart(of: path, range) else { return false }
        return UInt64(there.count) == range.upperBound - range.lowerBound && state.sent.matches(there, at: range.lowerBound)
    }

    private var sourceURL: URL { URL(filePath: source, directoryHint: .notDirectory) }
}

/// Tells whether a question that comes after a look was asked, or never will be, when the look may go on unwatched.
final class OpeningGate: Sendable {
    private enum State { case closed, open, locked }
    private let state: Mutex<State>

    init(isOpen: Bool) { state = Mutex(isOpen ? .open : .closed) }

    func close() { state.withLock { if $0 == .open { $0 = .closed } } }

    /// false: too late, nobody waits for it any more.
    func open() -> Bool {
        state.withLock {
            if $0 == .closed { $0 = .open }
            return $0 == .open
        }
    }

    /// For good, unless it is open. Returns whether it is.
    func lock() -> Bool {
        state.withLock {
            if $0 == .closed { $0 = .locked }
            return $0 == .open
        }
    }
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

    /// Closes the writer and returns its `confirmedOffset`. On a connection that is gone the closing may never end:
    /// then nil, after a while. It goes on meanwhile, so another call may find out later.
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
        let isCancelled = Mutex(false)
        let watching = Task {
            do throws(RemoteError) {
                first.resolve(try await calls.link.call(on: calls.number) { () async throws(RemoteError) in await result.value() })
            } catch {
                // The connection is gone. A stopped transfer does not wait for that.
                if isCancelled.withLock({ $0 }) { return first.resolve(nil) }
                Task { first.resolve(await result.value()) }
                guard (try? await Task.sleep(for: calls.link.timing.closing)) != nil else { return }
                first.resolve(nil)
            }
        }
        defer { watching.cancel() }
        return await withTaskCancellationHandler {
            await first.value()
        } onCancel: {
            isCancelled.withLock { $0 = true }
            if !calls.link.isCurrent(calls.number) { first.resolve(nil) }
        }
    }
}
