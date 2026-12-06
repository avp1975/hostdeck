import Foundation
import HostdeckCore
import NIOCore
import NIOPosix
import NIOSSH
import Synchronization

/// A local port forward (`ssh -L`) over an authenticated SSH connection: listens on
/// `127.0.0.1:localPort` (never another address) and carries each accepted connection to
/// `host:port`, as the server sees it, over a `direct-tcpip` channel of its own.
///
/// - The listener and every accepted socket run on the connection's event loop, the one its
///   channels use (also through jump servers and on a chain's own loop when the agent signs in),
///   so the bytes pass between the socket and its SSH channel without changing threads.
/// - The port is bound with `SO_REUSEADDR`, so it can be bound again at once after a close even
///   while connections it accepted linger in `TIME_WAIT`. Taken: `.portInUse`, also when another
///   app listens on every address of the port (`0.0.0.0`, or dual-stack `[::]`), which that
///   option would otherwise let a 127.0.0.1 bind slip past, taking that app's local clients.
/// - An accepted socket is not read until the server has opened its channel. The two are glued
///   both ways with back-pressure (a side is read only while the other takes writes), and
///   half-closes pass through: EOF from one side ends the other side's output after the bytes
///   already on their way.
/// - A channel the server refuses closes that socket only. When it refuses because forwarding is
///   off (`SSH_OPEN_ADMINISTRATIVELY_PROHIBITED`) the listener reports `.forwardingRefused` once
///   through `failures` and stays open.
/// - The SSH connection's end closes the listener and every socket.
final class PortForwarder: ForwardListener {
    let localPort: Int
    let connections: AsyncStream<Int>
    let failures: AsyncStream<RemoteError>
    private let connectionsContinuation: AsyncStream<Int>.Continuation
    private let failuresContinuation: AsyncStream<RemoteError>.Continuation
    private let host: String
    private let port: Int
    /// The SSH connection's channel.
    private let parent: Channel
    /// The connection's own event loop, if it has one: kept running while the listener exists.
    private let dedicatedLoop: DedicatedEventLoop?
    private let state = Mutex(State())

    private struct State {
        var listening: Channel?
        /// The accepted local sockets still open.
        var accepted: [ObjectIdentifier: Channel] = [:]
        var refusalReported = false
        var closed = false
    }

    private init(localPort: Int, host: String, port: Int, parent: Channel, dedicatedLoop: DedicatedEventLoop?) {
        self.localPort = localPort
        self.host = host
        self.port = port
        self.parent = parent
        self.dedicatedLoop = dedicatedLoop
        (connections, connectionsContinuation) = AsyncStream.makeStream(of: Int.self)
        (failures, failuresContinuation) = AsyncStream.makeStream(of: RemoteError.self)
    }

    deinit {
        let listening = state.withLock { $0.listening }
        listening?.close(promise: nil)
        connectionsContinuation.finish()
        failuresContinuation.finish()
    }

    /// Binds `127.0.0.1:localPort` on `parent`'s event loop and starts accepting.
    static func start(localPort: Int, host: String, port: Int, over parent: Channel,
                      keeping dedicatedLoop: DedicatedEventLoop?) async throws(RemoteError) -> PortForwarder {
        guard parent.isActive else { throw .connectionLost }
        if heldOnAllAddresses(localPort) { throw .portInUse(localPort) }
        let forwarder = PortForwarder(localPort: localPort, host: host, port: port, parent: parent,
                                      dedicatedLoop: dedicatedLoop)
        let bootstrap = ServerBootstrap(group: parent.eventLoop)
            .serverChannelOption(ChannelOptions.socketOption(.so_reuseaddr), value: 1)
            // Nothing is read from a socket until its SSH channel is open.
            .childChannelOption(ChannelOptions.autoRead, value: false)
            .childChannelOption(ChannelOptions.allowRemoteHalfClosure, value: true)
            .childChannelOption(ChannelOptions.socketOption(.tcp_nodelay), value: 1)
            .childChannelInitializer { local in forwarder.accept(local) }
        let listening: Channel
        do {
            listening = try await bootstrap.bind(host: "127.0.0.1", port: localPort).get()
        } catch let error as IOError where error.errnoCode == EADDRINUSE {
            forwarder.finishStreams()
            throw .portInUse(localPort)
        } catch {
            forwarder.finishStreams()
            throw .other(loc("Could not open port \(String(localPort)) on this Mac."))
        }
        forwarder.state.withLock { $0.listening = listening }
        // The connection's end ends the listener (also a connection that closed while binding).
        parent.closeFuture.whenComplete { [weak forwarder] _ in forwarder?.closeAll() }
        return forwarder
    }

    /// Whether another socket listens on every address of `port`: a probe bound to `0.0.0.0` with
    /// `SO_REUSEADDR` (never listening, closed at once) is refused only then. A listener on
    /// `[::]` with IPv4 too counts; one on 127.0.0.1 alone does not (the real bind reports it), nor
    /// do connections left in `TIME_WAIT`.
    static func heldOnAllAddresses(_ port: Int) -> Bool {
        guard (1...65535).contains(port) else { return false }
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { return false }
        defer { Darwin.close(fd) }
        var one: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &one, socklen_t(MemoryLayout<Int32>.size))
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = in_port_t(UInt16(port).bigEndian)
        address.sin_addr = in_addr(s_addr: INADDR_ANY)
        let bound = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        return bound != 0 && errno == EADDRINUSE
    }

    /// Idempotent. Stops listening, closes every forwarded connection and returns once the port
    /// is free and the sockets are closed.
    func close() async {
        let (listening, sockets) = closeAll()
        if let listening { try? await listening.closeFuture.get() }
        for socket in sockets { try? await socket.closeFuture.get() }
        finishStreams()
    }

    /// Closes the listener and the accepted sockets without waiting; returns them.
    @discardableResult
    private func closeAll() -> (Channel?, [Channel]) {
        let (listening, sockets) = state.withLock { state in
            state.closed = true
            return (state.listening, Array(state.accepted.values))
        }
        listening?.close(promise: nil)
        for socket in sockets { socket.close(promise: nil) }
        return (listening, sockets)
    }

    private func finishStreams() {
        connectionsContinuation.finish()
        failuresContinuation.finish()
    }

    // MARK: Accepted sockets (on the event loop)

    private func accept(_ local: Channel) -> EventLoopFuture<Void> {
        let key = ObjectIdentifier(local)
        let count = state.withLock { state -> Int? in
            guard !state.closed else { return nil }
            state.accepted[key] = local
            return state.accepted.count
        }
        guard let count else { return local.close() }
        connectionsContinuation.yield(count)
        local.closeFuture.whenComplete { [self] _ in
            let count = state.withLock { state in
                state.accepted[key] = nil
                return state.accepted.count
            }
            connectionsContinuation.yield(count)
        }

        let localGlue = GlueHandler(isSocket: true)
        do {
            try local.pipeline.syncOperations.addHandler(localGlue)
            let ssh = try parent.pipeline.syncOperations.handler(type: NIOSSHHandler.self)
            let originator = try local.remoteAddress ?? SocketAddress(ipAddress: "127.0.0.1", port: 0)
            let target = SSHChannelType.DirectTCPIP(targetHost: host, targetPort: port, originatorAddress: originator)
            let created = local.eventLoop.makePromise(of: Channel.self)
            // The channel runs on the socket's event loop (the connection's).
            let boundGlue = NIOLoopBound(localGlue, eventLoop: local.eventLoop)
            // The initializer runs at once, before the server answers: a socket closed meanwhile
            // closes the channel through the glue.
            ssh.createChannel(created, channelType: .directTCPIP(target)) { child, _ in
                child.setOption(ChannelOptions.allowRemoteHalfClosure, value: true).flatMapThrowing {
                    let remoteGlue = GlueHandler(isSocket: false)
                    GlueHandler.pair(boundGlue.value, remoteGlue)
                    try child.pipeline.syncOperations.addHandlers([SSHChannelBytes(), remoteGlue])
                }
            }
            created.futureResult.whenComplete { [weak self] result in
                switch result {
                case .success:
                    local.setOption(ChannelOptions.autoRead, value: true).whenFailure { _ in local.close(promise: nil) }
                case .failure(let error):
                    self?.channelRefused(error)
                    local.close(promise: nil)
                }
            }
        } catch {
            return local.close()
        }
        return local.eventLoop.makeSucceededVoidFuture()
    }

    /// The server refused a channel: forwarding being off is reported once; other refusals
    /// (the target cannot be reached) concern only that socket.
    private func channelRefused(_ error: Error) {
        guard let error = error as? NIOSSHError, error.type == .channelSetupRejected,
              // OpenSSH answers SSH_OPEN_ADMINISTRATIVELY_PROHIBITED (1) when forwarding is off;
              // the code is only in the error's description.
              String(describing: error).contains("Reason: 1 ") else { return }
        let first = state.withLock { state in
            defer { state.refusalReported = true }
            return !state.refusalReported
        }
        if first { failuresContinuation.yield(.forwardingRefused) }
    }
}

/// In a `direct-tcpip` channel: its data as plain bytes and plain bytes as its data.
final class SSHChannelBytes: ChannelDuplexHandler {
    typealias InboundIn = SSHChannelData
    typealias InboundOut = ByteBuffer
    typealias OutboundIn = ByteBuffer
    typealias OutboundOut = SSHChannelData

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        let message = unwrapInboundIn(data)
        guard message.type == .channel, case .byteBuffer(let bytes) = message.data else { return }
        context.fireChannelRead(wrapInboundOut(bytes))
    }

    func write(context: ChannelHandlerContext, data: NIOAny, promise: EventLoopPromise<Void>?) {
        let bytes = unwrapOutboundIn(data)
        context.write(wrapOutboundOut(SSHChannelData(type: .channel, data: .byteBuffer(bytes))), promise: promise)
    }
}

/// One of two handlers that pass bytes between two channels on the same event loop (a local
/// socket and its SSH channel): what one reads the other writes, a side reads only while the
/// other can take writes, an EOF ends the other side's output and a close closes the other.
///
/// On the socket's side the end of output and the close wait for the bytes already written to
/// it (a socket whose input already ended would otherwise close at once and drop them).
final class GlueHandler: ChannelDuplexHandler {
    typealias InboundIn = NIOAny
    typealias OutboundIn = NIOAny
    typealias OutboundOut = NIOAny

    private let isSocket: Bool
    private var partner: GlueHandler?
    private var context: ChannelHandlerContext?
    private var pendingRead = false
    private var outputEnded = false

    init(isSocket: Bool) {
        self.isSocket = isSocket
    }

    static func pair(_ first: GlueHandler, _ second: GlueHandler) {
        first.partner = second
        second.partner = first
    }

    // MARK: From the partner

    private func partnerWrite(_ data: NIOAny) {
        context?.write(data, promise: nil)
    }

    private func partnerFlush() {
        context?.flush()
    }

    private func partnerEndedInput() {
        guard let context, !outputEnded else { return }
        outputEnded = true
        afterPendingWrites(context) { $0.close(mode: .output, promise: nil) }
    }

    private func partnerClosed() {
        guard let context else { return }
        afterPendingWrites(context) { $0.close(promise: nil) }
    }

    private func partnerBecameWritable() {
        if pendingRead {
            pendingRead = false
            context?.read()
        }
    }

    private var partnerWritable: Bool { context?.channel.isWritable ?? false }

    /// Runs `action` once the bytes written so far are out (socket side; an SSH channel queues
    /// its EOF and close behind its data itself).
    private func afterPendingWrites(_ context: ChannelHandlerContext, _ action: @escaping (ChannelHandlerContext) -> Void) {
        guard isSocket else {
            action(context)
            return
        }
        let written = context.eventLoop.makePromise(of: Void.self)
        context.writeAndFlush(NIOAny(context.channel.allocator.buffer(capacity: 0)), promise: written)
        written.futureResult.assumeIsolated().whenComplete { _ in action(context) }
    }

    // MARK: ChannelDuplexHandler

    func handlerAdded(context: ChannelHandlerContext) {
        self.context = context
    }

    func handlerRemoved(context: ChannelHandlerContext) {
        self.context = nil
        partner = nil
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        partner?.partnerWrite(data)
    }

    func channelReadComplete(context: ChannelHandlerContext) {
        partner?.partnerFlush()
    }

    func channelInactive(context: ChannelHandlerContext) {
        partner?.partnerClosed()
        context.fireChannelInactive()
    }

    func userInboundEventTriggered(context: ChannelHandlerContext, event: Any) {
        if let event = event as? ChannelEvent, case .inputClosed = event {
            partner?.partnerEndedInput()
        }
        context.fireUserInboundEventTriggered(event)
    }

    func errorCaught(context: ChannelHandlerContext, error: Error) {
        context.close(promise: nil)
    }

    func channelWritabilityChanged(context: ChannelHandlerContext) {
        if context.channel.isWritable { partner?.partnerBecameWritable() }
        context.fireChannelWritabilityChanged()
    }

    func read(context: ChannelHandlerContext) {
        if let partner, partner.partnerWritable {
            context.read()
        } else {
            pendingRead = true
        }
    }
}
