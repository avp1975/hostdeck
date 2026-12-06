import HostdeckCore
import NIOCore
import NIOSSH
import Synchronization

/// One server command (`exec`, no PTY) in its own session channel on an authenticated SSH
/// connection: input written and then closed (end of input), standard output and standard error
/// collected apart, and the way the command ended.
///
/// Why not Citadel's `withExec`: it cannot close the command's input, it throws after every
/// command that ends normally (it closes the channel the server has already closed), and it
/// reports a command killed by a signal as exit status 0. So the session channel is opened
/// through NIOSSH directly, like `SSHShell`'s.
///
/// - The channel is created on the connection's event loop, and everything about it happens
///   there (`ExecChannelHandler`).
/// - `exec` is sent with `want_reply`; a refusal (of the channel or of `exec`) is
///   `.other("The server refused to run the command.")`.
/// - Once `exec` is accepted, `input` is written and the channel's output is closed (EOF), queued
///   behind the input. A command that ends without reading its input is not an error.
/// - The result comes when the server closes the channel: `exit-status` gives that status,
///   `exit-signal` gives 128 + the signal's number (255 for a signal whose number differs
///   between systems, or is unknown). A channel closed with neither while the connection stays
///   up gives 255 with the output so far; if the connection dropped, `.connectionLost`.
/// - More than `outputLimit` bytes on either stream ends the command early with `.other`.
/// - The timeout (`.timeout`) and the caller's cancellation (`.cancelled`) close the channel at
///   once; the server then hangs the command's channel up.
/// - Errors never carry the command's input or output.
enum SSHCommand {
    static var refusedMessage: String { loc("The server refused to run the command.") }
    static var tooMuchOutputMessage: String { loc("The command wrote too much output (more than 1 MB).") }

    /// `dedicatedLoop`: the connection's own event loop, if it has one: kept running until the
    /// command is over.
    static func run(
        _ command: String, input: [UInt8], on parent: Channel, timeout: Duration, outputLimit: Int,
        keeping dedicatedLoop: DedicatedEventLoop? = nil
    ) async throws(RemoteError) -> CommandResult {
        guard parent.isActive else { throw .connectionLost }
        let attempt = CommandAttempt(eventLoop: parent.eventLoop)
        let deadline = parent.eventLoop.scheduleTask(in: TimeAmount(timeout)) { attempt.abandon(.timeout) }
        defer { deadline.cancel() }

        let ending: ExecEnding
        do {
            ending = try await withTaskCancellationHandler {
                start(command, input: input, on: parent, attempt: attempt, outputLimit: outputLimit)
                return try await attempt.ended.futureResult.get()
            } onCancel: {
                attempt.abandon(.cancelled)
            }
        } catch {
            attempt.abandon(nil)  // closes the channel if it is still open
            throw map(error, parentActive: parent.isActive)
        }
        _ = dedicatedLoop

        if let status = ending.status {
            return CommandResult(exitStatus: status, stdout: ending.stdout, stderr: ending.stderr)
        }
        guard parent.isActive else { throw .connectionLost }
        return CommandResult(exitStatus: 255, stdout: ending.stdout, stderr: ending.stderr)
    }

    private static func start(_ command: String, input: [UInt8], on parent: Channel, attempt: CommandAttempt,
                              outputLimit: Int) {
        // A failed creation (refused channel, closed connection, abandoned attempt) ends the run.
        attempt.created.futureResult.whenFailure { attempt.ended.fail($0) }
        // NIOSSHHandler is not thread-safe: create the channel on the connection's event loop.
        // The initializer runs at once, before the server confirms the channel, so `attempt`
        // knows the channel and can close it on timeout or cancellation.
        parent.eventLoop.execute {
            do {
                let ssh = try parent.pipeline.syncOperations.handler(type: NIOSSHHandler.self)
                ssh.createChannel(attempt.created, channelType: .session) { child, _ in
                    attempt.setChannel(child)
                    // The server's EOF must not close the channel before the exit status came.
                    return child.setOption(ChannelOptions.allowRemoteHalfClosure, value: true).flatMapThrowing {
                        try child.pipeline.syncOperations.addHandler(ExecChannelHandler(
                            command: command, input: input, outputLimit: outputLimit, ended: attempt.ended))
                    }
                }
            } catch {
                attempt.created.fail(error)
            }
        }
    }

    static func map(_ error: Error, parentActive: Bool) -> RemoteError {
        if let abandoned = error as? CommandAbandoned { return abandoned.reason }
        guard parentActive else { return .connectionLost }
        switch error {
        case is ExecRefused:
            return .other(refusedMessage)
        case let error as NIOSSHError where error.type == .channelSetupRejected:
            return .other(refusedMessage)
        case let error as NIOSSHError where error.type == .creatingChannelAfterClosure || error.type == .tcpShutdown:
            return .connectionLost
        case is ExecOutputTooLarge:
            return .other(tooMuchOutputMessage)
        default:
            return .other(loc("The server did not run the command."))
        }
    }

    /// The status for an `exit-signal`: 128 + the signal's number, as shells report it, for the
    /// signals whose number is the same on every system; 255 for the others.
    static func status(forSignal name: String) -> Int {
        let numbers = ["HUP": 1, "INT": 2, "QUIT": 3, "ILL": 4, "ABRT": 6, "FPE": 8, "KILL": 9,
                       "SEGV": 11, "PIPE": 13, "ALRM": 14, "TERM": 15]
        return numbers[name].map { 128 + $0 } ?? 255
    }
}

/// How the command's channel ended: the status (nil: neither `exit-status` nor `exit-signal`
/// came) and everything it wrote.
struct ExecEnding: Sendable {
    var status: Int?
    var stdout: [UInt8]
    var stderr: [UInt8]
}

/// The server answered `exec` with failure.
struct ExecRefused: Error {}

/// The command wrote more than the limit on one stream.
struct ExecOutputTooLarge: Error {}

/// The run was given up (timeout, cancellation): `reason` is what the caller gets.
struct CommandAbandoned: Error {
    let reason: RemoteError
}

/// State of one `SSHCommand.run`: the channel once created and whether a timeout or
/// cancellation gave the run up (which closes the channel and fails both promises).
final class CommandAttempt: Sendable {
    let created: EventLoopPromise<Channel>
    let ended: EventLoopPromise<ExecEnding>
    private let state = Mutex<State>(State())

    private struct State {
        var channel: Channel?
        var isAbandoned = false
    }

    init(eventLoop: EventLoop) {
        created = eventLoop.makePromise(of: Channel.self)
        ended = eventLoop.makePromise(of: ExecEnding.self)
    }

    func setChannel(_ channel: Channel) {
        let close = state.withLock { state -> Bool in
            state.channel = channel
            return state.isAbandoned
        }
        if close { channel.close(promise: nil) }
    }

    /// Gives the run up with `reason` (nil: a failure already being reported) and closes the
    /// channel; a close issued before the server confirmed the channel is carried out once it is
    /// confirmed. Completing an already completed promise does nothing, so a run that has ended
    /// keeps its result.
    func abandon(_ reason: RemoteError?) {
        let channel = state.withLock { state -> Channel? in
            state.isAbandoned = true
            return state.channel
        }
        if let reason {
            created.fail(CommandAbandoned(reason: reason))
            ended.fail(CommandAbandoned(reason: reason))
        }
        channel?.close(promise: nil)
    }
}

/// Event-loop-confined handler of the command's session channel: sends `exec` once the channel
/// is open, writes the input and closes the output once `exec` is accepted, collects both
/// streams and the exit status, and completes `ended` when the channel goes away.
final class ExecChannelHandler: ChannelDuplexHandler {
    typealias InboundIn = SSHChannelData
    typealias OutboundIn = SSHChannelData
    typealias OutboundOut = SSHChannelData

    private let command: String
    private var input: [UInt8]
    private let outputLimit: Int
    private let ended: EventLoopPromise<ExecEnding>
    private var ending = ExecEnding(status: nil, stdout: [], stderr: [])
    private var execSent = false
    private var execAnswered = false

    init(command: String, input: [UInt8], outputLimit: Int, ended: EventLoopPromise<ExecEnding>) {
        self.command = command
        self.input = input
        self.outputLimit = outputLimit
        self.ended = ended
    }

    func handlerAdded(context: ChannelHandlerContext) {
        if context.channel.isActive { sendExec(context: context) }
    }

    func channelActive(context: ChannelHandlerContext) {
        sendExec(context: context)
        context.fireChannelActive()
    }

    private func sendExec(context: ChannelHandlerContext) {
        guard !execSent else { return }
        execSent = true
        context.triggerUserOutboundEvent(SSHChannelRequestEvent.ExecRequest(command: command, wantReply: true),
                                         promise: nil)
    }

    func userInboundEventTriggered(context: ChannelHandlerContext, event: Any) {
        switch event {
        case is ChannelSuccessEvent where !execAnswered:
            execAnswered = true
            if !input.isEmpty {
                let data = SSHChannelData(type: .channel, data: .byteBuffer(ByteBuffer(bytes: input)))
                input = []
                // Fails when the command ends without reading it all: not an error.
                context.writeAndFlush(wrapOutboundOut(data), promise: nil)
            }
            // Queued behind the input: the command sees end of input after the last byte.
            context.close(mode: .output, promise: nil)
        case is ChannelFailureEvent where !execAnswered:
            execAnswered = true
            ended.fail(ExecRefused())
            context.close(promise: nil)
        case let status as SSHChannelRequestEvent.ExitStatus:
            ending.status = status.exitStatus
        case let signal as SSHChannelRequestEvent.ExitSignal:
            ending.status = SSHCommand.status(forSignal: signal.signalName)
        default:
            context.fireUserInboundEventTriggered(event)
        }
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        let message = unwrapInboundIn(data)
        guard case .byteBuffer(let buffer) = message.data else { return }
        switch message.type {
        case .channel: append(buffer, to: &ending.stdout, context: context)
        case .stdErr: append(buffer, to: &ending.stderr, context: context)
        default: break
        }
    }

    private func append(_ buffer: ByteBuffer, to bytes: inout [UInt8], context: ChannelHandlerContext) {
        guard bytes.count + buffer.readableBytes <= outputLimit else {
            ended.fail(ExecOutputTooLarge())
            context.close(promise: nil)
            return
        }
        bytes.append(contentsOf: buffer.readableBytesView)
    }

    func channelInactive(context: ChannelHandlerContext) {
        end()
        context.fireChannelInactive()
    }

    func handlerRemoved(context: ChannelHandlerContext) {
        end()
    }

    func errorCaught(context: ChannelHandlerContext, error: Error) {
        // E.g. a write the server no longer takes; the channel's end reports the outcome.
        context.close(promise: nil)
    }

    /// Completes `ended` with what came; does nothing if it already failed (refusal, too much
    /// output, abandoned).
    private func end() {
        ended.succeed(ending)
    }
}
