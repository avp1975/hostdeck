import Foundation
import HostdeckCore
import Synchronization

/// A passive data connection opened by `FTPControl.openData`. End it with `finish()` (the transfer counts as
/// complete only on the server's `226`/`250`, never on the end of the data alone) or `abort()`; a channel
/// dropped without either is aborted.
final class FTPDataChannel: Sendable {
    /// Where the data connection went.
    let host: String
    /// No progress either way for this long → `.timeout`.
    static let stallTimeout: Duration = .seconds(30)
    /// Writes go out in pieces of at most this size, each with its own `stallTimeout`: a slow upload that keeps
    /// moving never times out, a stalled one does.
    static let writePiece = 65536
    /// How long the server may take to say how a transfer ended whose data connection failed.
    static let lossTimeout: Duration = .seconds(5)

    /// How a transfer ended whose data connection failed.
    enum Loss {
        /// The server says that it has sent everything. Whether everything arrived is another question.
        case sent
        /// The server stopped the transfer for a reason of its own.
        case refused(RemoteError)
        /// Only the connection for the data failed (`425`, `426`): in the server's words.
        case cutOff(RemoteError)
        /// The server says nothing: the connection for the commands may be gone as well.
        case silent
    }

    private let control: FTPControl
    private let stream: (any FTPByteStream)?
    /// The server's final reply came instead of `150` (an empty listing): no data, nothing to wait for.
    private let completed: FTPReply?
    private let action: RemoteAction
    private let path: String
    private let ended = Mutex(false)

    init(control: FTPControl, stream: any FTPByteStream, host: String, action: RemoteAction, path: String) {
        self.control = control
        self.stream = stream
        self.host = host
        self.action = action
        self.path = path
        completed = nil
    }

    init(completed reply: FTPReply, control: FTPControl, host: String) {
        self.control = control
        stream = nil
        self.host = host
        action = .list
        path = ""
        completed = reply
    }

    deinit {
        guard let stream, end() else { return }
        let control = control
        Task {
            await stream.close()
            await control.abortData()
        }
    }

    /// Up to `maxLength` bytes; empty at the end of the data (then call `finish()`).
    func read(maxLength: Int) async throws(RemoteError) -> Data {
        guard let stream else { return Data() }
        return try await withDeadline(Self.stallTimeout) { () async throws(RemoteError) -> Data in
            try await stream.receive(maxLength: maxLength)
        }
    }

    func write(_ data: Data) async throws(RemoteError) {
        guard let stream else { throw .other(loc("The transfer has already finished.")) }
        var offset = data.startIndex
        while offset < data.endIndex {
            let piece = data[offset..<min(offset + Self.writePiece, data.endIndex)]
            try await withDeadline(Self.stallTimeout) { () async throws(RemoteError) in
                try await stream.send(Data(piece))
            }
            offset = piece.endIndex
        }
    }

    /// Closes the data connection (for an upload: the end of the file) and waits for `226`/`250`.
    func finish() async throws(RemoteError) -> FTPReply {
        guard end() else { throw .other(loc("The transfer has already finished.")) }
        if let completed { return completed }
        await stream?.close()
        return try await control.finishData(action: action, path: path)
    }

    /// After `read` failed for another reason than a timeout or a cancel: what the server says about it. The control
    /// connection is usable afterwards if it still is open; without a reply it is brought back in step like after
    /// `abort()`, or closed if it is not to be kept.
    func finishAfterLoss(keepsControl: Bool) async -> Loss {
        guard let stream, end() else { return .silent }
        await stream.close()
        guard let reply = await control.finishLostData(within: Self.lossTimeout) else {
            if keepsControl { await control.abortData() } else { await control.discardData() }
            return .silent
        }
        let error = control.error(for: reply, action: action, path: path)
        switch reply.code {
        case 226, 250: return .sent
        case 425, 426: return .cutOff(error)
        default: return .refused(error)
        }
    }

    /// `ABOR`; the control connection is usable afterwards (or dropped if the server does not recover).
    /// Runs to the end even when the calling task is cancelled.
    func abort() async {
        guard let stream, end() else { return }
        let control = control
        await Task {
            await stream.close()
            await control.abortData()
        }.value
    }

    /// Closes the data connection and its control connection, without `ABOR`: for a transfer whose connection is
    /// not lent again anyway (cancelled, stalled, dropped). Runs to the end even when the calling task is cancelled.
    func discard() async {
        guard let stream, end() else { return }
        let control = control
        await Task {
            await stream.close()
            await control.discardData()
        }.value
    }

    /// True for the first caller only.
    private func end() -> Bool {
        ended.withLock { ended in
            defer { ended = true }
            return !ended
        }
    }
}

/// `operation`, or `.timeout` when it takes longer than `limit` (it is cancelled then; for a stream that closes
/// it). `.cancelled` when the calling task is. The limit is kept to within 100 ms: without a tolerance the system
/// may run a long timer seconds late.
func withDeadline<T: Sendable>(
    _ limit: Duration, _ operation: @escaping @Sendable () async throws(RemoteError) -> T
) async throws(RemoteError) -> T {
    let result = await withTaskGroup(of: Result<T, RemoteError>?.self) { group in
        group.addTask {
            do throws(RemoteError) {
                return .success(try await operation())
            } catch {
                return .failure(error)
            }
        }
        group.addTask {
            try? await Task.sleep(for: limit, tolerance: .milliseconds(100))
            return nil
        }
        let first = await group.next() ?? nil
        group.cancelAll()
        return first
    }
    guard let result else { throw Task.isCancelled ? .cancelled : .timeout }
    return try result.get()
}

/// `work`'s result, or `nil` after `limit` (the work then goes on in the background). For work that does not
/// stop on cancellation.
func waitAtMost<T: Sendable>(_ limit: Duration, _ work: @escaping @Sendable () async -> T) async -> T? {
    let first = FirstResult<T>()
    return await withCheckedContinuation { continuation in
        first.wait(continuation)
        Task { first.resume(await work()) }
        Task {
            try? await Task.sleep(for: limit, tolerance: .milliseconds(100))
            first.resume(nil)
        }
    }
}

private final class FirstResult<T: Sendable>: Sendable {
    private struct State {
        var continuation: CheckedContinuation<T?, Never>?
        var done = false
    }

    private let state = Mutex(State())

    func wait(_ continuation: CheckedContinuation<T?, Never>) {
        state.withLock { $0.continuation = continuation }
    }

    func resume(_ value: T?) {
        let waiting: CheckedContinuation<T?, Never>? = state.withLock { s in
            guard !s.done else { return nil }
            s.done = true
            defer { s.continuation = nil }
            return s.continuation
        }
        waiting?.resume(returning: value)
    }
}
