import Foundation

/// A download goes to a temporary file next to its destination, which stays there while the connection is gone.
extension FileTransfer {
    /// What is known about a download while it goes on.
    private struct DownloadState {
        var temporary: URL?
        /// The bytes in the temporary file.
        var written: UInt64 = 0
        /// The server's file as it was before it was first opened; nil: not known, or a small one.
        var original: RemoteItem?
        /// Of a file of a comparison: its date before it was opened, which may be a later one than was compared.
        var date: Date?
        var size: UInt64?
        /// The end differs from the beginning in its connection: the file is looked at once more when it is complete.
        var wentOn = false
        var repeated = false
        /// The server was asked for the file more than once from its start.
        var startedOver = false
        /// Why the file starts over; said once the server sends it again.
        var notice: String?
    }

    private enum DownloadStart {
        case fromStart
        /// The reader has just read what the temporary file ends with.
        case goOn(RemoteFileReader)
    }

    func download(to url: URL, planned: inout Int64, transferred: inout UInt64, holdsSlot: inout Bool) async -> Result {
        if let settled, !settled.mayBePlaced() {
            progress.fail(display, SyncRun.changedMessage)
            return .failed
        }
        var state = DownloadState()
        var attempts = TransferAttempts(link.timing)
        defer {
            if let temporary = state.temporary { localPaths.releaseTemporary(temporary) }
        }
        do throws(Failure) {
            try await repeating(&attempts) { calls, attempts throws(Failure) in
                try await downloadOnce(to: url, calls, &state, &attempts, &planned, &transferred, &holdsSlot)
            }
        } catch {
            if let temporary = state.temporary { try? local.removeItem(temporary) }
            if error.result == .failed { progress.fail(display, error.message) }
            return error.result
        }
        return .done
    }

    private func downloadOnce(
        to url: URL, _ calls: TransferCalls, _ state: inout DownloadState, _ attempts: inout TransferAttempts,
        _ planned: inout Int64, _ transferred: inout UInt64, _ holdsSlot: inout Bool
    ) async throws(Failure) {
        var start = try await downloadStart(calls, &state, &attempts, &holdsSlot)
        while true {
            let reader: RemoteFileReader
            switch start {
            case .goOn(let going):
                reader = going
                state.wentOn = true
            case .fromStart:
                reader = try await openFromStart(calls, &state, &holdsSlot)
                state.wentOn = false
                if let size = reader.size {
                    progress.adjustTotal(Int64(clamping: size) - planned)
                    planned = Int64(clamping: size)
                    state.size = size
                }
            }
            do throws(Failure) {
                let writer = try openTemporary(for: url, &state)
                move(&transferred, to: state.written)
                if let notice = state.notice { progress.setNotice(notice) }
                state.notice = nil
                try await receive(reader, writer, calls, &state, &attempts, &transferred)
            } catch {
                await close(reader, calls)
                throw error
            }
            await close(reader, calls)
            if Task.isCancelled { throw .remote(.cancelled) }
            guard state.wentOn else { break }
            // Half of an old file and half of a new one is no file.
            if let now = try await item(at: source, calls), now.size == state.written,
               let original = state.original, Self.isSame(now, original) { break }
            guard !state.repeated else { throw .remote(.unexpectedSize(source)) }
            state.repeated = true
            state.notice = Self.remoteChangedNotice
            state.written = 0
            start = .fromStart
        }
        guard let temporary = state.temporary else { return }
        // After a start over the file is not the one that was listed.
        let date = settled != nil ? state.date : state.original?.modified ?? (state.startedOver ? nil : modified)
        if let date { try? local.setModificationDate(date, for: temporary) }
        do {
            try putInPlace(temporary, url)
        } catch {
            throw .local(error)
        }
    }

    // MARK: Its place

    /// Moves the finished file to `url`. What is there is only replaced while it is still the file that the person has
    /// decided to replace, or one that another download has put there since. Otherwise it stays, and the download goes
    /// next to it under a free name.
    private func putInPlace(_ temporary: URL, _ url: URL) throws(LocalFileError) {
        if let finished = try? local.attributes(temporary) { localPaths.noteLanding(finished, at: url) }
        if let settled { return try settled.place(temporary, at: url) }
        guard replace else { return try local.moveItem(temporary, to: url, replacing: false) }
        if local.exists(url) {
            let known = localPaths.landed(at: url) + [replaced?.onMac].compactMap(\.self)
            guard let now = try? local.attributes(url), known.contains(where: { Self.isSame(now, $0) }) else {
                return try saveNextTo(url, temporary)
            }
            return try local.moveItem(temporary, to: url, replacing: true)
        }
        do {
            try local.moveItem(temporary, to: url, replacing: false)
        } catch where error.reason == .alreadyExists {
            try saveNextTo(url, temporary)
        }
    }

    private func saveNextTo(_ url: URL, _ temporary: URL) throws(LocalFileError) {
        let folder = url.deletingLastPathComponent()
        var tries = 0
        while true {
            let name = UniqueName.next(for: url.lastPathComponent) { candidate in
                let other = folder.appending(component: candidate, directoryHint: .notDirectory)
                // Its own name is held by this download.
                return localPaths.isHeld(other) || local.exists(other)
            }
            let free = folder.appending(component: name, directoryHint: .notDirectory)
            tries += 1
            guard localPaths.reserveFinal(free, sharing: false) else { continue }
            defer { localPaths.releaseFinal(free) }
            do {
                try local.moveItem(temporary, to: free, replacing: false)
            } catch where error.reason == .alreadyExists && tries < 100 {
                continue
            }
            return progress.noteSavedAside(display, loc("The file on this Mac has changed since “Replace” was chosen, so it stays as it is. The download is called “\(name)”."))
        }
    }

    private static func isSame(_ now: LocalItemAttributes, _ before: LocalItemAttributes) -> Bool {
        now.kind == before.kind && now.size == before.size && now.modified == before.modified
    }

    // MARK: Where to start

    /// Whether the server's file is still the one that was begun, and the temporary file what was written.
    private func downloadStart(_ calls: TransferCalls, _ state: inout DownloadState, _ attempts: inout TransferAttempts,
                               _ holdsSlot: inout Bool) async throws(Failure) -> DownloadStart {
        guard state.written > 0, let temporary = state.temporary else { return .fromStart }
        let written = state.written
        state.written = 0
        guard max(state.size ?? 0, plannedSize) >= Self.smallestToGoOn else { return .fromStart }
        // Kept for the next attempt when this one is cut off, too.
        func cutOff(_ error: Failure) -> Failure {
            state.written = written
            return error
        }
        func startOver(_ notice: String) -> DownloadStart {
            state.notice = notice
            return .fromStart
        }
        guard let original = state.original else { return startOver(Self.cannotGoOnNotice) }

        let now: RemoteItem
        do throws(Failure) {
            now = try await remote(calls) { [source] fs throws(RemoteError) in try await fs.stat(source) }
        } catch {
            guard case .remote(let reason) = error, !Self.isFinal(reason) else { throw cutOff(error) }
            return startOver(Self.cannotGoOnNotice)
        }
        guard Self.isSame(now, original) else {
            forgetContent(&attempts)
            return startOver(Self.remoteChangedNotice)
        }
        guard let there = try? local.attributes(temporary), there.kind == .file, there.size == written else {
            return startOver(Self.localChangedNotice)
        }

        let count = min(written, Self.overlap), offset = written - count
        let reader: RemoteFileReader
        do throws(RemoteError) {
            reader = try await opened(calls, &holdsSlot) { [source] fs throws(RemoteError) in
                try await fs.openRead(source, from: offset)
            }
        } catch {
            if Self.isFinal(error) { throw cutOff(.remote(error)) }
            return startOver(Self.cannotGoOnNotice)
        }
        let again: Data
        do throws(Failure) {
            again = try await read(Int(count), from: reader, calls)
        } catch {
            await close(reader, calls)
            guard case .remote(let reason) = error, !Self.isFinal(reason) else { throw cutOff(error) }
            return startOver(Self.cannotGoOnNotice)
        }
        let before: Data
        do {
            let file = try local.openRead(temporary, from: offset)
            defer { file.close() }
            before = try file.read(upTo: Int(count))
        } catch {
            await close(reader, calls)
            return startOver(Self.localChangedNotice)
        }
        guard again == before, reader.size == original.size else {
            await close(reader, calls)
            forgetContent(&attempts)
            return startOver(Self.remoteChangedNotice)
        }
        state.written = written
        return .goOn(reader)
    }

    /// The server's file is another one, so all its bytes are new; but not when the last attempt found the file shorter
    /// than its size: one that keeps shrinking would be begun for ever.
    private func forgetContent(_ attempts: inout TransferAttempts) {
        if attempts.reason != .dataConnectionFailed(reply: nil) { attempts.forgetContent() }
    }

    /// Not the server's refusal to go on, but the end of this attempt or of the file.
    private static func isFinal(_ error: RemoteError) -> Bool {
        if case .notFound = error { return true }
        return error == .cancelled || error.isInterruption(goingOn: true)
    }

    private func openFromStart(_ calls: TransferCalls, _ state: inout DownloadState,
                               _ holdsSlot: inout Bool) async throws(Failure) -> RemoteFileReader {
        state.original = nil
        state.startedOver = state.temporary != nil
        if state.startedOver || max(state.size ?? 0, plannedSize) >= Self.smallestToGoOn {
            // Looked at before it is opened: a change after that shows.
            do throws(Failure) {
                state.original = try await item(at: source, calls)
            } catch {
                if case .remote(let reason) = error, Self.isFinal(reason) { throw error }
            }
        }
        if settled != nil { state.date = try await dateOfSource(state.original, calls) }
        do throws(RemoteError) {
            return try await opened(calls, &holdsSlot) { [source] fs throws(RemoteError) in try await fs.openRead(source) }
        } catch {
            throw .remote(error)
        }
    }

    /// nil: the server does not tell. The file then has the date of its download and counts as the newer one.
    private func dateOfSource(_ item: RemoteItem?, _ calls: TransferCalls) async throws(Failure) -> Date? {
        if let item, item.kind == .file { return item.modified }
        do throws(Failure) {
            return try await remote(calls) { [source] fs throws(RemoteError) in try await fs.file(behind: source) }.modified
        } catch {
            if case .remote(let reason) = error, Self.isFinal(reason) { throw error }
            return nil
        }
    }

    // MARK: The temporary file

    /// Open for appending to what is there (`written` bytes), or new and empty.
    private func openTemporary(for url: URL, _ state: inout DownloadState) throws(Failure) -> LocalFileWriter {
        do throws(LocalFileError) {
            if let temporary = state.temporary {
                if state.written > 0 { return try local.openAppend(temporary, size: state.written) }
                // Not truncated: something else may be there by now, which is not to be written to.
                if local.exists(temporary) { try local.removeItem(temporary) }
                return try local.createFile(temporary)
            }
            let (temporary, writer) = try createTemporary(for: url)
            state.temporary = temporary
            return writer
        } catch {
            throw .local(error)
        }
    }

    /// A new temporary file next to `url`, created exclusively (never over an existing item, never
    /// through a symlink): `<name>.hostdeck-download`, or `<name>.<random>.hostdeck-download` when
    /// that is taken (another download, a leftover, a file of the same job with that name).
    private func createTemporary(for url: URL) throws(LocalFileError) -> (URL, LocalFileWriter) {
        let folder = url.deletingLastPathComponent()
        var names = avoidPlainTemporary ? [] : [url.lastPathComponent + Self.temporarySuffix]
        for _ in 0..<8 {
            let random = String(format: "%06x", Int.random(in: 0..<0x100_0000))
            names.append("\(url.lastPathComponent).\(random)\(Self.temporarySuffix)")
        }
        for name in names {
            let candidate = folder.appending(component: name, directoryHint: .notDirectory)
            guard localPaths.reserveTemporary(candidate) else { continue }
            do {
                return (candidate, try local.createFile(candidate))
            } catch where error.reason == .alreadyExists {
                localPaths.releaseTemporary(candidate)
            } catch {
                localPaths.releaseTemporary(candidate)
                throw error
            }
        }
        throw LocalFileError(loc("Could not create a temporary file in \(folder.path(percentEncoded: false))."))
    }

    private func receive(
        _ reader: RemoteFileReader, _ writer: LocalFileWriter, _ calls: TransferCalls, _ state: inout DownloadState,
        _ attempts: inout TransferAttempts, _ transferred: inout UInt64
    ) async throws(Failure) {
        var failure: Failure?
        while failure == nil {
            if Task.isCancelled {
                failure = .remote(.cancelled)
                break
            }
            do throws(Failure) {
                let chunk = try await remote(calls) { _ throws(RemoteError) in
                    try await reader.read(maxLength: TransferEngine.blockSize)
                }
                if chunk.isEmpty { break }
                do { try writer.write(chunk) } catch { throw .local(error) }
                state.written += UInt64(chunk.count)
                attempts.reach(state.written)
                move(&transferred, to: state.written)
            } catch {
                failure = error
            }
        }
        do {
            try writer.close()
        } catch {
            if failure == nil || failure?.result == .connectionLost { failure = .local(error) }
        }
        if let failure { throw failure }
    }
}
