import HostdeckCore
import NIOCore
import NIOSSH
import Synchronization

/// An interactive shell with a PTY (`xterm-256color`) in its own SSH session channel on an
/// existing, already authenticated connection — the same login the SFTP file system uses.
///
/// Why not Citadel's `SSHClient.withPTY`: its channel handler swallows `ChannelSuccessEvent`, so
/// a caller cannot see that the server accepted the `pty-req` and `shell` requests. `openShell`
/// must return only after both were accepted (a refusal is thrown from `openShell`, never
/// delivered later as an empty stream), so we open the session channel through NIOSSH directly,
/// with the same requests `withPTY` sends (`pty-req` and `shell`, both `want_reply`, no `env`:
/// that would need `PermitUserEnvironment`) and wait for each reply.
///
/// - `output` yields stdout and stderr bytes in arrival order and finishes once: when the remote
///   shell ends (`exit`, EOF), on `close()`, or when the SSH connection drops. Buffering is
///   `.unbounded`: no byte is ever dropped, memory grows if nobody reads. Chunks are
///   yielded from a NIO event loop thread; iterate from any task.
/// - `write`/`resize` reach the server in the order they entered the actor: each one hands its
///   message to the channel synchronously, on the actor, before it suspends (NIOCore's `async`
///   `writeAndFlush`/`triggerUserOutboundEvent` would first hop off the actor and could swap two
///   calls). Each `write` is one channel write, so bytes of different writes never interleave.
///   After `output` finished they throw `.connectionLost` if the SSH connection is gone,
///   otherwise `.other("The terminal session has ended.")`.
public actor SSHShell: RemoteShell {
    public nonisolated let output: AsyncStream<[UInt8]>
    private nonisolated let channel: Channel
    private nonisolated let parent: Channel
    private nonisolated let continuation: AsyncStream<[UInt8]>.Continuation
    /// The connection's own event loop, if it has one: kept running while the shell exists.
    private nonisolated let dedicatedLoop: DedicatedEventLoop?

    static var finishedMessage: String { loc("The terminal session has ended.") }

    private init(channel: Channel, parent: Channel, output: AsyncStream<[UInt8]>,
                 continuation: AsyncStream<[UInt8]>.Continuation, dedicatedLoop: DedicatedEventLoop?) {
        self.channel = channel
        self.parent = parent
        self.output = output
        self.continuation = continuation
        self.dedicatedLoop = dedicatedLoop
    }

    deinit {
        channel.close(promise: nil)  // dropped without close(): end the remote shell
        continuation.finish()
    }

    // MARK: Opening

    /// Opens a session channel on `parent` (the SSH connection's channel), requests a PTY and a
    /// shell, and returns once the server accepted both. `timeout` bounds the whole exchange.
    /// `dedicatedLoop`: the connection's own event loop, kept running as long as the shell.
    static func open(on parent: Channel, cols: Int, rows: Int, timeout: Duration = .seconds(15),
                     keeping dedicatedLoop: DedicatedEventLoop? = nil) async throws(RemoteError) -> SSHShell {
        guard parent.isActive else { throw .connectionLost }

        let (output, continuation) = AsyncStream.makeStream(of: [UInt8].self, bufferingPolicy: .unbounded)
        let opening = ShellOpening(created: parent.eventLoop.makePromise(of: Channel.self))
        let deadline = parent.eventLoop.scheduleTask(in: TimeAmount(timeout)) { opening.abandon(.timeout) }
        defer { deadline.cancel() }

        do {
            let channel = try await withTaskCancellationHandler {
                try await establish(on: parent, opening: opening, cols: cols, rows: rows,
                                    continuation: continuation)
            } onCancel: {
                opening.abandon(.cancelled)
            }
            guard opening.finish() else { throw ShellChannelClosed() }  // abandoned just now
            return SSHShell(channel: channel, parent: parent, output: output, continuation: continuation,
                            dedicatedLoop: dedicatedLoop)
        } catch {
            opening.abandon(nil)  // closes the session channel; the connection and SFTP stay open
            continuation.finish()
            if let reason = opening.abandonedReason { throw reason }
            throw map(error, parentActive: parent.isActive)
        }
    }

    private static func establish(
        on parent: Channel, opening: ShellOpening, cols: Int, rows: Int,
        continuation: AsyncStream<[UInt8]>.Continuation
    ) async throws -> Channel {
        // NIOSSHHandler is not thread-safe: create the channel on the connection's event loop.
        // The initializer runs at once (before the server confirms the channel), so `opening`
        // knows the channel and can close it on timeout or cancellation.
        let created = opening.created
        parent.eventLoop.execute {
            do {
                let ssh = try parent.pipeline.syncOperations.handler(type: NIOSSHHandler.self)
                ssh.createChannel(created, channelType: .session) { child, _ in
                    opening.setChannel(child)
                    return child.eventLoop.makeCompletedFuture {
                        try child.pipeline.syncOperations.addHandler(ShellChannelHandler(output: continuation))
                    }
                }
            } catch {
                created.fail(error)
            }
        }
        let channel = try await created.futureResult.get()

        let pty = SSHChannelRequestEvent.PseudoTerminalRequest(
            wantReply: true, term: "xterm-256color",
            terminalCharacterWidth: max(cols, 1), terminalRowHeight: max(rows, 1),
            terminalPixelWidth: 0, terminalPixelHeight: 0,
            terminalModes: SSHTerminalModes([:]))
        guard try await request(.pty(pty), on: channel) else {
            throw ShellRequestRefused(reason: loc("pseudo-terminal (PTY) allocation is not allowed"))
        }
        guard try await request(.shell(.init(wantReply: true)), on: channel) else {
            throw ShellRequestRefused(reason: loc("starting a shell is not allowed"))
        }
        return channel
    }

    /// Sends a channel request with `want_reply` and waits for the server's answer.
    private static func request(_ request: ShellChannelHandler.Request.Kind, on channel: Channel) async throws -> Bool {
        let reply = channel.eventLoop.makePromise(of: Bool.self)
        let sent = channel.eventLoop.makePromise(of: Void.self)
        // If the handler is gone (channel closed), nothing would ever answer the reply.
        sent.futureResult.whenFailure { reply.fail($0) }
        channel.triggerUserOutboundEvent(ShellChannelHandler.Request(kind: request, reply: reply), promise: sent)
        return try await reply.futureResult.get()
    }

    static func map(_ error: Error, parentActive: Bool) -> RemoteError {
        guard parentActive else { return .connectionLost }
        switch error {
        case let refused as ShellRequestRefused:
            return .shellUnavailable(reason: refused.reason)
        case let error as NIOSSHError where error.type == .channelSetupRejected:
            return .shellUnavailable(reason: loc("the server did not open a session for the terminal"))
        case let error as NIOSSHError where error.type == .creatingChannelAfterClosure || error.type == .tcpShutdown:
            return .connectionLost
        case ChannelError.ioOnClosedChannel, ChannelError.alreadyClosed, ChannelError.eof,
             is ShellChannelClosed:
            return .shellUnavailable(reason: loc("the server closed the terminal channel"))
        default:
            return .other(loc("Could not open the terminal."))
        }
    }

    // MARK: RemoteShell

    public func write(_ bytes: [UInt8]) async throws(RemoteError) {
        try ensureOpen()
        guard !bytes.isEmpty else { return }
        // Enqueue on the actor (keeps call order), then await the flush (back-pressure, errors).
        let written = channel.eventLoop.makePromise(of: Void.self)
        channel.writeAndFlush(SSHChannelData(type: .channel, data: .byteBuffer(ByteBuffer(bytes: bytes))),
                              promise: written)
        do {
            try await written.futureResult.get()
        } catch {
            throw endedError()
        }
    }

    public func resize(cols: Int, rows: Int) async throws(RemoteError) {
        try ensureOpen()
        // Same ordering rule as `write`: hand the request over synchronously, then await it.
        let sent = channel.eventLoop.makePromise(of: Void.self)
        channel.triggerUserOutboundEvent(SSHChannelRequestEvent.WindowChangeRequest(
            terminalCharacterWidth: max(cols, 1), terminalRowHeight: max(rows, 1),
            terminalPixelWidth: 0, terminalPixelHeight: 0), promise: sent)
        do {
            try await sent.futureResult.get()
        } catch {
            throw endedError()
        }
    }

    /// Idempotent. Ends the remote shell (closes its session channel; the server hangs it up),
    /// waits for the channel to close (bounded), and finishes `output`. The connection stays open.
    public func close() async {
        if channel.isActive {
            let done = channel.eventLoop.makePromise(of: Void.self)
            channel.closeFuture.cascade(to: done)
            // A server that never confirms the close must not block us.
            let bound = channel.eventLoop.scheduleTask(in: .seconds(5)) { done.succeed(()) }
            channel.close(promise: nil)
            try? await done.futureResult.get()
            bound.cancel()
        }
        continuation.finish()
    }

    private func ensureOpen() throws(RemoteError) {
        if !channel.isActive { throw endedError() }
    }

    private func endedError() -> RemoteError {
        parent.isActive ? .other(Self.finishedMessage) : .connectionLost
    }
}

/// A `pty-req` or `shell` request that the server answered with failure.
struct ShellRequestRefused: Error {
    let reason: String
}

/// The session channel closed while a request was waiting for its reply.
struct ShellChannelClosed: Error {}

/// State of one `SSHShell.open`: the channel once created, and whether a timeout or cancellation
/// abandoned the attempt (which closes the channel and fails the pending creation).
final class ShellOpening: Sendable {
    let created: EventLoopPromise<Channel>
    private let state = Mutex<State>(State())

    private struct State {
        var channel: Channel?
        var abandoned: RemoteError?
        var isAbandoned = false
        var finished = false
    }

    init(created: EventLoopPromise<Channel>) {
        self.created = created
    }

    var abandonedReason: RemoteError? { state.withLock { $0.abandoned } }

    func setChannel(_ channel: Channel) {
        let close = state.withLock { state -> Bool in
            state.channel = channel
            return state.isAbandoned
        }
        if close { channel.close(promise: nil) }
    }

    /// Ends the attempt: records `reason` (timeout/cancel; nil = failure already being handled)
    /// unless it already finished, fails a pending creation and closes the channel. A close
    /// issued before the server confirmed the channel is carried out once it is confirmed.
    func abandon(_ reason: RemoteError?) {
        let (act, channel) = state.withLock { state -> (Bool, Channel?) in
            guard !state.finished else { return (false, nil) }
            if !state.isAbandoned {
                state.isAbandoned = true
                state.abandoned = reason
            }
            return (true, state.channel)
        }
        guard act else { return }
        created.fail(reason ?? ShellChannelClosed())  // no-op if the channel was already created
        channel?.close(promise: nil)
    }

    /// Marks success; false if the attempt was abandoned first.
    func finish() -> Bool {
        state.withLock { state in
            guard !state.isAbandoned else { return false }
            state.finished = true
            return true
        }
    }
}

/// Event-loop-confined handler of the shell's session channel: forwards stdout/stderr to the
/// output stream, matches `want_reply` answers to our requests (in order, as RFC 4254 requires),
/// and finishes the stream when the channel goes away.
final class ShellChannelHandler: ChannelDuplexHandler {
    typealias InboundIn = SSHChannelData
    typealias OutboundIn = SSHChannelData
    typealias OutboundOut = SSHChannelData

    /// Outbound user event: send `kind` and complete `reply` with the server's yes/no.
    struct Request: Sendable {
        enum Kind: Sendable {
            case pty(SSHChannelRequestEvent.PseudoTerminalRequest)
            case shell(SSHChannelRequestEvent.ShellRequest)
        }
        let kind: Kind
        let reply: EventLoopPromise<Bool>
    }

    private let output: AsyncStream<[UInt8]>.Continuation
    private var pendingReplies = CircularBuffer<EventLoopPromise<Bool>>()

    init(output: AsyncStream<[UInt8]>.Continuation) {
        self.output = output
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        let message = unwrapInboundIn(data)
        guard case .byteBuffer(let buffer) = message.data else { return }
        switch message.type {
        case .channel, .stdErr:
            if buffer.readableBytes > 0 { output.yield(Array(buffer.readableBytesView)) }
        default:
            break
        }
    }

    func userInboundEventTriggered(context: ChannelHandlerContext, event: Any) {
        switch event {
        case is ChannelSuccessEvent:
            pendingReplies.popFirst()?.succeed(true)
        case is ChannelFailureEvent:
            pendingReplies.popFirst()?.succeed(false)
        default:
            context.fireUserInboundEventTriggered(event)
        }
    }

    func triggerUserOutboundEvent(context: ChannelHandlerContext, event: Any, promise: EventLoopPromise<Void>?) {
        guard let request = event as? Request else {
            context.triggerUserOutboundEvent(event, promise: promise)
            return
        }
        pendingReplies.append(request.reply)
        let sent = context.eventLoop.makePromise(of: Void.self)
        sent.futureResult.assumeIsolated().whenComplete { [weak self] result in
            if case .failure(let error) = result {
                // Never sent, so never answered: drop it from the queue.
                if let self, let index = self.pendingReplies.firstIndex(where: { $0.futureResult === request.reply.futureResult }) {
                    self.pendingReplies.remove(at: index)
                }
                request.reply.fail(error)
            }
            promise?.completeWith(result)
        }
        switch request.kind {
        case .pty(let pty): context.triggerUserOutboundEvent(pty, promise: sent)
        case .shell(let shell): context.triggerUserOutboundEvent(shell, promise: sent)
        }
    }

    func channelInactive(context: ChannelHandlerContext) {
        end()
        context.fireChannelInactive()
    }

    func handlerRemoved(context: ChannelHandlerContext) {
        end()
    }

    func errorCaught(context: ChannelHandlerContext, error: Error) {
        // E.g. the server rejected the channel; the creation promise reports it. Make sure the
        // channel goes away so the stream finishes.
        context.close(promise: nil)
    }

    private func end() {
        while let reply = pendingReplies.popFirst() {
            reply.fail(ShellChannelClosed())
        }
        output.finish()
    }
}
