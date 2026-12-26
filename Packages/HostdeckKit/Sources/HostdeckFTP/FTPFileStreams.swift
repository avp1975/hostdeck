import Foundation
import HostdeckCore

/// What a stream says when it is used after `close()`.
private func closedError(_ path: String) -> RemoteError {
    .other(loc("The file \(path) is already closed."))
}

// MARK: - Reader

/// `RETR` on a leased connection, held until `close()`. The end of the data counts as the end of the file only
/// with the server's `226`, and not when fewer bytes have come than the server gave as the size: a firewall or proxy
/// may have ended the data early, which looks like a proper end. More bytes are fine, as a file may grow. If the data
/// connection fails, all bytes of a known size must have come, too.
/// Cancelling a read, a stall or a drop closes the connection (it is not lent again, so
/// no `ABOR`); `close()` before the end aborts the transfer (`ABOR`) and keeps the connection.
actor FTPFileReader: RemoteFileReader {
    nonisolated let size: UInt64?
    private let channel: FTPDataChannel
    private let lease: FTPLease
    private let path: String
    /// How many bytes are to come; nil: not known.
    private let expected: UInt64?

    private var received: UInt64 = 0
    private var failure: RemoteError?
    private var atEnd = false
    private var reading = false
    private var released = false

    /// `offset`: where in the file the transfer starts.
    init(channel: FTPDataChannel, lease: FTPLease, size: UInt64?, path: String, from offset: UInt64 = 0) {
        self.channel = channel
        self.lease = lease
        self.size = size
        self.path = path
        expected = size.flatMap { $0 >= offset ? $0 - offset : nil }
    }

    deinit {
        guard !released else { return }
        let channel = channel, lease = lease
        Task {
            await channel.abort()
            await lease.release(broken: false)
        }
    }

    func read(maxLength: Int) async throws(RemoteError) -> Data {
        precondition(maxLength > 0, "read(maxLength:) needs a positive length")
        if let failure { throw failure }
        if atEnd { return Data() }
        guard !released else { throw closedError(path) }
        guard !reading else { throw .other(loc("\(path) is already being read.")) }
        reading = true
        defer { reading = false }
        if Task.isCancelled { throw await fail(.cancelled) }
        do throws(RemoteError) {
            let data: Data
            do throws(RemoteError) {
                data = try await channel.read(maxLength: maxLength)
            } catch {
                if Task.isCancelled || error == .timeout || error == .cancelled { throw error }
                try await endAfterLoss()
                return Data()
            }
            received += UInt64(data.count)
            if data.isEmpty {
                _ = try await channel.finish()
                if let expected, received < expected { throw .dataConnectionFailed(reply: nil) }
                atEnd = true
                await release(broken: false)
            }
            return data
        } catch {
            throw await fail(Task.isCancelled ? .cancelled : error)
        }
    }

    /// The data connection failed. Returns only if the file is complete all the same.
    private func endAfterLoss() async throws(RemoteError) {
        let channel = channel, control = lease.control
        // `FTPControl` does not cut a wait for a reply short: a cancel closes the connection, which ends it.
        let loss = await withTaskCancellationHandler {
            await channel.finishAfterLoss(keepsControl: false)
        } onCancel: {
            Task { await control.close() }
        }
        switch loss {
        case .sent where received == expected && !Task.isCancelled:
            atEnd = true
            await release(broken: false)
        case .refused(let error), .cutOff(let error): throw error
        case .sent: throw .dataConnectionFailed(reply: nil)
        case .silent: throw .connectionLost
        }
    }

    func close() async {
        guard !released else { return }
        await channel.abort()
        await release(broken: false)
    }

    /// Poisons the reader with `error` (the first one wins), ends the transfer and returns the lease.
    private func fail(_ error: RemoteError) async -> RemoteError {
        if failure == nil { failure = error }
        await end(channel, error)
        await release(broken: FTPFileSystem.breaksConnection(error))
        return failure ?? error
    }

    private func release(broken: Bool) async {
        guard !released else { return }
        released = true
        await lease.release(broken: broken)
    }
}

/// A file opened at its end or past it.
final class FTPNothingToRead: RemoteFileReader {
    let size: UInt64?

    init(size: UInt64) { self.size = size }

    func read(maxLength: Int) async throws(RemoteError) -> Data {
        if Task.isCancelled { throw .cancelled }
        return Data()
    }

    func close() async {}
}

// MARK: - Writer

/// `STOR` or `APPE` on a leased connection, held until `close()`, which succeeds only on the server's `226`: then every
/// byte is written. `permissions` (a file this writer created) are set after that with `SITE CHMOD`, silently
/// skipped where the server cannot. Cancelling a write (or `close()` while it waits for `226`), a stall or a drop
/// closes the connection, which is not lent again.
actor FTPFileWriter: RemoteFileWriter {
    /// FTP confirms an upload only as a whole, at its end.
    nonisolated var confirmedOffset: UInt64? { nil }
    typealias SettingDate = @Sendable (Date, any FTPControlling) async throws(RemoteError) -> Void

    private let setsDate: SettingDate
    private let channel: FTPDataChannel
    private let lease: FTPLease
    private let path: String
    private let permissions: Permissions?

    private var failure: RemoteError?
    private var closed = false
    private var writing = false
    private var released = false

    init(channel: FTPDataChannel, lease: FTPLease, path: String, permissions: Permissions?, setsDate: @escaping SettingDate) {
        self.setsDate = setsDate
        self.channel = channel
        self.lease = lease
        self.path = path
        self.permissions = permissions
    }

    deinit {
        guard !released else { return }
        let channel = channel, lease = lease
        Task {
            await channel.abort()
            await lease.release(broken: true)
        }
    }

    func write(_ data: Data) async throws(RemoteError) {
        if let failure { throw failure }
        guard !closed else { throw closedError(path) }
        guard !writing else { throw .other(loc("\(path) is already being written.")) }
        writing = true
        defer { writing = false }
        if Task.isCancelled { throw await fail(.cancelled) }
        do throws(RemoteError) {
            try await channel.write(data)
        } catch {
            if Task.isCancelled { throw await fail(.cancelled) }
            if error == .timeout { throw await fail(error) }
            // The server closed the data connection: its reply says why (no space, quota…).
            throw await fail(await serverReason() ?? error)
        }
    }

    func close() async throws(RemoteError) { try await close(date: nil) }
    func close(dated date: Date) async throws(RemoteError) { try await close(date: date) }

    private func close(date: Date?) async throws(RemoteError) {
        if let failure { throw failure }
        guard !closed else { return }
        if Task.isCancelled { throw await fail(.cancelled) }
        closed = true
        // `FTPControl` does not cut a wait for a reply short: a cancel closes the connection, which ends it.
        let channel = channel, control = lease.control
        let finished = await withTaskCancellationHandler { () async -> Result<FTPReply, RemoteError> in
            do throws(RemoteError) {
                return .success(try await channel.finish())
            } catch {
                return .failure(error)
            }
        } onCancel: {
            Task { await control.close() }
        }
        if case var .failure(error) = finished {
            if Task.isCancelled { error = .cancelled }
            failure = error
            await release(broken: FTPFileSystem.breaksConnection(error))
            throw error
        }
        if let permissions {
            _ = try? await FTPFileSystem.siteChmod(path, permissions, on: lease.control)
        }
        var isBroken = false
        if let date {
            do throws(RemoteError) {
                try await setsDate(date, lease.control)
            } catch {
                // The file is complete all the same.
                isBroken = error == .connectionLost || error == .timeout
            }
        }
        await release(broken: isBroken)
    }

    /// The final reply of a transfer that was cut short, as an error; nil when none came. A server that takes the file
    /// for complete all the same does not have all of it.
    private func serverReason() async -> RemoteError? {
        do throws(RemoteError) {
            _ = try await channel.finish()
            return .dataConnectionFailed(reply: nil)
        } catch {
            switch error {
            case .serverRefused, .dataConnectionFailed: return error
            default: return nil
            }
        }
    }

    private func fail(_ error: RemoteError) async -> RemoteError {
        if failure == nil { failure = error }
        closed = true
        await end(channel, error)
        await release(broken: FTPFileSystem.breaksConnection(error))
        return failure ?? error
    }

    private func release(broken: Bool) async {
        guard !released else { return }
        released = true
        await lease.release(broken: broken)
    }
}

/// A transfer cut short by `error`: when the connection will not be lent again (`breaksConnection`) it is closed
/// at once; otherwise `ABOR` brings it back in step for the next user.
private func end(_ channel: FTPDataChannel, _ error: RemoteError) async {
    if FTPFileSystem.breaksConnection(error) {
        await channel.discard()
    } else {
        await channel.abort()
    }
}
