import Citadel
import Foundation
import HostdeckCore
import NIOCore

/// Request pipelining for file streams: several READ or WRITE requests are in flight on the SFTP
/// channel at once (they are matched to answers by request id), so a transfer is not paced by one
/// round trip per chunk. How many is up to `SFTPFlightControl`; these are their sizes.
enum SFTPPipeline {
    /// Bytes asked for by one READ (servers may answer with less).
    static let readChunk: UInt32 = 32 * 1024
    /// Bytes sent by one WRITE. Citadel's `SFTPFile.write` cuts its data into 32 000-byte
    /// requests that it sends one after another; staying at that size keeps it to one request
    /// per call, so the pipeline decides what is in flight.
    static let writeChunk = 32_000
}

/// Citadel's `SFTPFile` is not `Sendable`. Its requests only read immutable state (handle,
/// client) and `isActive`, which only `close()` writes; the streams call `close()` only after
/// every request task on the file has finished, so concurrent requests are safe.
struct SFTPOpenFile: @unchecked Sendable {
    let file: SFTPFile
}

typealias SFTPLease = SFTPClientPool<SFTPClient>.Lease

/// What a stream says when it is used after `close()`.
private func closedError(_ path: String) -> RemoteError {
    .other(loc("The file \(path) is already closed."))
}

// MARK: - Reader

/// Reads a file through a long pool lease, keeping as many READ requests in flight ahead of the
/// caller as the flight control allows. Answers are consumed in file order; a short answer is
/// followed by a request for the rest of its range, and only an empty answer (EOF) ends the file.
/// It holds at most the answers of those requests and the rest of one that was partly returned.
actor SFTPFileReader: RemoteFileReader {
    private struct Request {
        let offset: UInt64
        let length: UInt32
        let task: Task<ByteBuffer, Error>
    }

    nonisolated let size: UInt64?
    private let file: SFTPOpenFile
    private let lease: SFTPLease
    private let flight: SFTPStreamFlight
    private let path: String
    private let user: String

    /// In file order: each one starts where the previous one ends.
    private var requests: [Request] = []
    private var nextOffset: UInt64
    /// Received but not yet returned (a chunk larger than what the caller asked for).
    private var leftover = Data()
    private var atEnd = false
    private var reading = false
    private var failure: RemoteError?
    /// Closing the file and returning the lease; set once.
    private var shutdown: Task<Void, Never>?
    /// The most READ requests that were in flight or waiting for a permit at once (tests: the
    /// pipeline is used).
    private(set) var peakInFlight = 0

    init(file: SFTPOpenFile, lease: SFTPLease, control: SFTPFlightControl, size: UInt64?, path: String, user: String,
         from offset: UInt64) {
        self.file = file
        self.lease = lease
        self.flight = SFTPStreamFlight(control: control)
        self.size = size
        nextOffset = offset
        self.path = path
        self.user = user
    }

    deinit {
        // Dropped without close(): finish in the background so the handle and lease are freed.
        guard shutdown == nil else { return }
        flight.stop()
        let pending = requests.map(\.task), file = file, lease = lease, flight = flight
        Task {
            for task in pending { _ = await task.result }
            flight.end()
            try? await file.file.close()
            await lease.release()
        }
    }

    func read(maxLength: Int) async throws(RemoteError) -> Data {
        precondition(maxLength > 0, "read(maxLength:) needs a positive length")
        if let failure { throw failure }
        guard shutdown == nil else { throw closedError(path) }
        guard !reading else { throw .other(loc("\(path) is already being read.")) }
        reading = true
        defer { reading = false }

        // Every Data built here is a fresh buffer (startIndex 0), never a slice of another.
        var out = Data()
        if !leftover.isEmpty {
            let count = min(maxLength, leftover.count)
            out = Data(leftover.prefix(count))
            leftover = Data(leftover.dropFirst(count))
        }
        while out.count < maxLength, !atEnd {
            if Task.isCancelled { throw await fail(.cancelled, cause: nil) }
            fill()
            let head = requests[0], flight = flight
            // Cancelled, the requests that still wait for a permit end at once.
            let result = await withTaskCancellationHandler { await head.task.result } onCancel: { flight.stop() }
            if let failure { throw failure }
            guard shutdown == nil else { throw closedError(path) }
            requests.removeFirst()
            let buffer: ByteBuffer
            switch result {
            case .success(let value):
                if Task.isCancelled { throw await fail(.cancelled, cause: nil) }
                buffer = value
            case .failure(let error):
                let mapped = Task.isCancelled
                    ? RemoteError.cancelled : SFTPFileSystem.map(error, action: .read, path: path, user: user)
                throw await fail(mapped, cause: error)
            }
            let count = min(buffer.readableBytes, Int(head.length))  // never more than asked for
            if count == 0 {
                atEnd = true
                break
            }
            if count < Int(head.length) {
                // Not EOF: ask again for the rest of this range before anything later.
                let offset = head.offset + UInt64(count), length = head.length - UInt32(count)
                requests.insert(Request(offset: offset, length: length, task: issue(offset, length)), at: 0)
            }
            buffer.withUnsafeReadableBytes { bytes in
                let base = bytes.baseAddress!.assumingMemoryBound(to: UInt8.self)
                let take = min(count, maxLength - out.count)
                out.append(base, count: take)
                if take < count { leftover = Data(bytes: base + take, count: count - take) }
            }
        }
        return out
    }

    func close() async {
        leftover = Data()
        await finish(cause: nil)
    }

    /// Tops the pipeline up. With a known size it stops one request past the end (the request
    /// that sees EOF); a file that has grown is then read one request at a time.
    private func fill() {
        while requests.count < flight.allowance, !atEnd {
            if let size, nextOffset > size, !requests.isEmpty { break }
            let offset = nextOffset
            nextOffset += UInt64(SFTPPipeline.readChunk)
            requests.append(Request(offset: offset, length: SFTPPipeline.readChunk,
                                    task: issue(offset, SFTPPipeline.readChunk)))
        }
        peakInFlight = max(peakInFlight, requests.count)
    }

    private func issue(_ offset: UInt64, _ length: UInt32) -> Task<ByteBuffer, Error> {
        let file = self.file
        return flight.send { try await file.file.read(from: offset, length: length) }
    }

    /// Poisons the reader with `error` (the first one wins), closes it and returns the error.
    private func fail(_ error: RemoteError, cause: Error?) async -> RemoteError {
        if failure == nil { failure = error }
        await finish(cause: cause)
        return failure ?? error
    }

    /// Drops the requests not yet sent, waits for those in flight, closes the handle and returns
    /// the lease (once; later calls wait for the first). `cause` lets the pool retire a client
    /// whose channel died.
    private func finish(cause: Error?) async {
        if let shutdown {
            await shutdown.value
            return
        }
        flight.stop()
        let pending = requests.map(\.task), file = file, lease = lease, flight = flight
        requests = []
        let task = Task {
            for task in pending { _ = await task.result }
            flight.end()
            try? await file.file.close()
            await lease.release(failure: cause)
        }
        shutdown = task
        await task.value
    }
}

// MARK: - Writer

/// Writes a file through a long pool lease, keeping as many WRITE requests (each at its own
/// offset) in flight as the flight control allows. `write` returns once its data is sent or
/// queued; the oldest answer is awaited only when the window is full, and `close()` awaits all
/// of them.
actor SFTPFileWriter: RemoteFileWriter {
    private let file: SFTPOpenFile
    private let lease: SFTPLease
    private let flight: SFTPStreamFlight
    private let path: String
    private let user: String

    /// Oldest first.
    private var inFlight: [Task<Void, Error>] = []
    /// Where the next request goes.
    private var offset: UInt64
    private let confirmed: SFTPConfirmedRun
    private var writing = false
    private var failure: RemoteError?
    /// Draining, closing the file and returning the lease; set once. Its value is the first
    /// error a write or the close met.
    private var shutdown: Task<Error?, Never>?
    /// The most WRITE requests that were in flight or waiting for a permit at once (tests: the
    /// pipeline is used).
    private(set) var peakInFlight = 0
    /// Follows the answers as they come, not as they are awaited.
    nonisolated var confirmedOffset: UInt64? { confirmed.end }

    init(file: SFTPOpenFile, lease: SFTPLease, control: SFTPFlightControl, path: String, user: String,
         from offset: UInt64 = 0) {
        self.file = file
        self.lease = lease
        self.flight = SFTPStreamFlight(control: control)
        self.path = path
        self.user = user
        self.offset = offset
        confirmed = SFTPConfirmedRun(from: offset)
    }

    deinit {
        guard shutdown == nil else { return }
        // What `write` took is still sent, also what waits for a permit.
        let pending = inFlight, file = file, lease = lease, flight = flight
        Task {
            for task in pending { _ = await task.result }
            flight.end()
            try? await file.file.close()
            await lease.release()
        }
    }

    func write(_ data: Data) async throws(RemoteError) {
        if let failure { throw failure }
        guard shutdown == nil else { throw closedError(path) }
        guard !writing else { throw .other(loc("\(path) is already being written.")) }
        writing = true
        defer { writing = false }

        var start = data.startIndex
        while start < data.endIndex {
            if Task.isCancelled { throw await fail(.cancelled, cause: nil) }
            if inFlight.count >= flight.allowance {
                let oldest = inFlight[0], flight = flight
                // Cancelled, the requests that still wait for a permit end at once.
                let result = await withTaskCancellationHandler { await oldest.result } onCancel: { flight.stop() }
                if let failure { throw failure }
                guard shutdown == nil else { throw closedError(path) }
                inFlight.removeFirst()
                if case .failure(let error) = result {
                    let mapped = Task.isCancelled
                        ? RemoteError.cancelled : SFTPFileSystem.map(error, action: .write, path: path, user: user)
                    throw await fail(mapped, cause: error)
                }
                continue
            }
            let end = data.index(start, offsetBy: SFTPPipeline.writeChunk, limitedBy: data.endIndex) ?? data.endIndex
            let chunk = ByteBuffer(bytes: data[start..<end])
            let at = offset
            offset += UInt64(end - start)
            let range = at..<offset
            let file = self.file, confirmed = self.confirmed
            inFlight.append(flight.send {
                try await file.file.write(chunk, at: at)
                confirmed.confirm(range)
            })
            peakInFlight = max(peakInFlight, inFlight.count)
            start = end
        }
    }

    func close() async throws(RemoteError) { try await close(date: nil) }
    func close(dated date: Date) async throws(RemoteError) { try await close(date: date) }

    private func close(date: Date?) async throws(RemoteError) {
        if let failure {
            _ = await finish(cause: nil)
            throw failure
        }
        if shutdown == nil, Task.isCancelled { throw await fail(.cancelled, cause: nil) }
        if let error = await finish(cause: nil, date: date) {
            let mapped = failure ?? SFTPFileSystem.map(error, action: .write, path: path, user: user)
            failure = mapped
            throw mapped
        }
    }

    private func fail(_ error: RemoteError, cause: Error?) async -> RemoteError {
        if failure == nil { failure = error }
        flight.stop()  // the file is incomplete anyway
        _ = await finish(cause: cause)
        return failure ?? error
    }

    /// Waits for every write in flight or queued, closes the handle and returns the lease (once;
    /// later calls wait for the first). Returns the first error of a write or of the close.
    private func finish(cause: Error?, date: Date? = nil) async -> Error? {
        if let shutdown { return await shutdown.value }
        let pending = inFlight, file = file, lease = lease, flight = flight
        let confirmed = confirmed, path = path, user = user
        inFlight = []
        let task = Task<Error?, Never> {
            var first: Error?
            for task in pending {
                if case .failure(let error) = await task.result, first == nil { first = error }
            }
            flight.end()
            do { try await file.file.close() } catch {
                // A server that stores late (a network disk, a quota) says only now that not all of it could be
                // stored, not which bytes. A lost connection says nothing about them.
                if SFTPFileSystem.map(error, action: .write, path: path, user: user) != .connectionLost {
                    confirmed.withdraw()
                }
                if first == nil { first = error }
            }
            // A refusal changes nothing about the file.
            if first == nil, let date { _ = try? await SFTPFileSystem.setModified(path, date, on: lease.client) }
            await lease.release(failure: cause ?? first)
            return first
        }
        shutdown = task
        return await task.value
    }
}

// MARK: - Opening

extension SFTPFileSystem {
    public func openRead(_ path: String) async throws(RemoteError) -> RemoteFileReader {
        try await openRead(path, from: 0)
    }

    public func openRead(_ path: String, from offset: UInt64) async throws(RemoteError) -> RemoteFileReader {
        try Self.requireAbsolute(path)
        let (lease, file, attributes) = try await open(path, action: .read, flags: .read, attributes: .none,
                                                       check: .mustBeRegular)
        return SFTPFileReader(file: file, lease: lease, control: flight, size: attributes?.size, path: path, user: user,
                              from: offset)
    }

    public func openWrite(_ path: String, mode: WriteMode, permissions: Permissions?) async throws(RemoteError) -> RemoteFileWriter {
        try await openWrite(path, mode: mode, permissions: permissions, after: nil)
    }

    public func openWrite(_ path: String, mode: WriteMode, permissions: Permissions?,
                          after check: @escaping @Sendable (any RemoteLooks) async throws(RemoteError) -> Void) async throws(RemoteError) -> RemoteFileWriter {
        try await openWrite(path, mode: mode, permissions: permissions, after: .some(check))
    }

    private typealias Precondition = @Sendable (any RemoteLooks) async throws(RemoteError) -> Void

    private func openWrite(_ path: String, mode: WriteMode, permissions: Permissions?,
                           after precondition: Precondition?) async throws(RemoteError) -> RemoteFileWriter {
        try Self.requireAbsolute(path)
        var attributes = SFTPFileAttributes.none
        if let permissions { attributes.permissions = UInt32(permissions.mode) }
        switch mode {
        case .createNew:
            // O_EXCL: an existing file (or FIFO, or link) fails the open instead of being opened.
            do {
                let (lease, file, _) = try await open(path, action: .write, flags: [.write, .create, .forceCreate],
                                                      attributes: attributes, check: .none, after: precondition)
                return SFTPFileWriter(file: file, lease: lease, control: flight, path: path, user: user)
            } catch {
                // SFTP v3 has no "already exists" status; OpenSSH answers a plain failure.
                if case .other = error, await exists(path) { throw .alreadyExists(path: path) }
                throw error
            }
        case .overwrite:
            // O_TRUNC on the existing inode keeps its permissions and owner.
            let (lease, file, _) = try await open(path, action: .write, flags: [.write, .create, .truncate],
                                                  attributes: attributes, check: .regularIfExists, after: precondition)
            return SFTPFileWriter(file: file, lease: lease, control: flight, path: path, user: user)
        }
    }

    /// Another connection may still be writing what it had received of the same file: that lands at its
    /// own offsets, so it changes nothing here.
    public func openWrite(_ path: String, continuingAt offset: UInt64) async throws(RemoteError) -> RemoteFileWriter {
        try Self.requireAbsolute(path)
        let (lease, file, _) = try await open(path, action: .write, flags: .write, attributes: .none,
                                              check: .regularWithAtLeast(offset))
        return SFTPFileWriter(file: file, lease: lease, control: flight, path: path, user: user, from: offset)
    }

    enum OpenCheck: Equatable {
        case none, mustBeRegular, regularIfExists
        /// Regular, and of this size or more.
        case regularWithAtLeast(UInt64)
    }

    /// Opens `path` on a long lease (released here on failure; afterwards by the stream).
    ///
    /// The check stats the path first and refuses anything but a regular file (a symlink to one
    /// is fine): open(2) on a FIFO blocks until the other end opens it, and the single-threaded
    /// SFTP server would hang with it. Its attributes (STAT, like Citadel's `readAttributes`)
    /// are returned for the size.
    private func open(
        _ path: String, action: RemoteAction, flags: SFTPOpenFileFlags, attributes: SFTPFileAttributes,
        check: OpenCheck, after precondition: Precondition? = nil
    ) async throws(RemoteError) -> (SFTPLease, SFTPOpenFile, SFTPFileAttributes?) {
        let lease: SFTPLease
        do { lease = try await pool.lease() } catch {
            throw Self.map(error, action: action, path: path, user: user)
        }
        do {
            // With the lease in hand: getting one may take a new SFTP session.
            var known: SFTPFileAttributes?
            if let precondition {
                let held = SFTPHeldClient(self, lease)
                try await precondition(held)
                known = held.lastAskedFor(path)
            }
            var stat: SFTPFileAttributes?
            if check != .none {
                do {
                    stat = if let known { known } else { try await lease.client.getAttributes(at: path) }
                } catch let status as SFTPMessage.Status where status.errorCode == .noSuchFile && check == .regularIfExists {
                    stat = nil
                }
                if let stat, stat.permissions != nil, Self.kind(mode: stat.permissions) != .file {
                    throw RemoteError.notRegularFile(path)
                }
                // A size the server does not say is not enough either.
                if case .regularWithAtLeast(let least) = check, stat?.size.map({ $0 < least }) ?? true {
                    throw RemoteError.unexpectedSize(path)
                }
            }
            if Task.isCancelled { throw RemoteError.cancelled }
            // From here the server may create or truncate the file, so a cancel is no longer
            // reported by the open (the caller could not tell what happened): the stream throws
            // `.cancelled` on its first call and closes the handle.
            let file = try await lease.client.openFile(filePath: path, flags: flags, attributes: attributes)
            return (lease, SFTPOpenFile(file: file), stat)
        } catch {
            await lease.release(failure: error)
            throw Self.map(error, action: action, path: path, user: user)
        }
    }
}
