import Foundation
import HostdeckCore
import NIOCore
import NIOSSH
import Synchronization

/// Checks the server's host key against `KnownHostsStore` during key exchange, i.e. before
/// any authentication data is sent. Passed to Citadel via `SSHHostKeyValidator.custom`.
///
/// - `.trusted` → continue.
/// - `.revoked` → fail with `.hostKeyRevoked`, without asking.
/// - `.unknown` / `.mismatch` → `await decide(...)`; `true` → `knownHosts.trust`, continue;
///   `false` → fail with `.hostKeyRejected`.
///
/// The NIO thread is never blocked: the decision runs in a `Task` that completes the promise.
/// While the user is deciding, the connect timeout is paused (`ConnectAttempt`).
final class HostKeyValidator: NIOSSHClientServerAuthenticationDelegate, Sendable {
    private let host: String
    private let port: Int
    private let knownHosts: KnownHostsStore
    private let decide: HostKeyDecision
    private let attempt: ConnectAttempt
    /// The key accepted for this connection; re-key exchanges must present the same key.
    private let accepted = Mutex<HostKey?>(nil)

    init(host: String, port: Int, knownHosts: KnownHostsStore, decide: @escaping HostKeyDecision, attempt: ConnectAttempt) {
        self.host = host
        self.port = port
        self.knownHosts = knownHosts
        self.decide = decide
        self.attempt = attempt
    }

    func validateHostKey(hostKey: NIOSSHPublicKey, validationCompletePromise: EventLoopPromise<Void>) {
        let key = HostKey(hostKey)
        if let accepted = accepted.withLock({ $0 }) {
            // Re-key on an established connection: no questions, only the same key is fine.
            if accepted == key {
                validationCompletePromise.succeed(())
            } else {
                attempt.record(.hostKeyRejected)
                validationCompletePromise.fail(HostKeyRefused())
            }
            return
        }
        let task = Task { [self] in
            let result = await evaluate(key)
            switch result {
            case .success:
                accepted.withLock { $0 = key }
                validationCompletePromise.succeed(())
            case .failure(let error):
                attempt.record(error)
                validationCompletePromise.fail(HostKeyRefused())
            }
        }
        attempt.setDecisionTask(task)
    }

    private func evaluate(_ key: HostKey) async -> Result<Void, RemoteError> {
        let check = knownHosts.check(host: host, port: port, key: key)
        switch check {
        case .trusted:
            return .success(())
        case .revoked(let fingerprint):
            return .failure(.hostKeyRevoked(fingerprint: fingerprint))
        case .unknown, .mismatch:
            attempt.pauseClock()
            let approved = await decide(check, key)
            attempt.resumeClock()
            // The connection may have ended while the user was deciding; then the answer is moot.
            guard approved, !Task.isCancelled else { return .failure(.hostKeyRejected) }
            do {
                try knownHosts.trust(host: host, port: port, key: key)
            } catch {
                return .failure(.other(loc("Could not save the server key to known_hosts: \(error.localizedDescription)")))
            }
            return .success(())
        }
    }
}

struct ConnectAborted: Error {}

/// Error used to fail NIOSSH's validation promise; the precise reason lives in `ConnectAttempt`.
struct HostKeyRefused: Error {}

extension HostKey {
    /// Algorithm name and base64 blob of the key as sent by the server.
    init(_ key: NIOSSHPublicKey) {
        var buffer = ByteBufferAllocator().buffer(capacity: 600)
        _ = key.write(to: &buffer)
        let blob = Array(buffer.readableBytesView)
        var algorithm = "unknown"
        if blob.count >= 4 {
            let length = blob[0..<4].reduce(0) { $0 << 8 | Int($1) }
            if blob.count >= 4 + length {
                algorithm = String(decoding: blob[4..<(4 + length)], as: UTF8.self)
            }
        }
        self.init(algorithm: algorithm, base64: Data(blob).base64EncodedString())
    }
}

/// Shared state of the sign-in to one server: the definitive failure reason, the channel to
/// close on failure, the pending decision of the user (about the host key, then the answers to
/// the server's questions) and the timeout budget, which is paused while the user decides.
final class ConnectAttempt: Sendable {
    private struct State {
        var failure: RemoteError?
        var channel: Channel?
        var pendingConnect: EventLoopPromise<Channel>?
        var decisionTask: Task<Void, Never>?
        var finished = false
        var authRejected = false
        /// The first bytes the server sent (up to `greetingLimit`), until an SSH line was seen.
        var greeting: [UInt8] = []
        var sawSSHGreeting = false
        // Timeout clock.
        var spent: Duration = .zero
        var runningSince: ContinuousClock.Instant?
    }

    private let budget: Duration
    private let state: Mutex<State>
    private static let clock = ContinuousClock()
    /// The connection's own event loop, if it has one; kept running while anything of this
    /// attempt (its pipeline handlers, a pending decision) may still schedule work on it.
    let dedicatedLoop: DedicatedEventLoop?

    init(timeout: Duration, dedicatedLoop: DedicatedEventLoop? = nil) {
        budget = timeout
        state = Mutex(State(runningSince: Self.clock.now))
        self.dedicatedLoop = dedicatedLoop
    }

    /// The first recorded reason wins; recording also tears the connection attempt down.
    var failure: RemoteError? { state.withLock { $0.failure } }

    var authRejected: Bool { state.withLock { $0.authRejected } }

    static let greetingLimit = 8 * 1024

    /// Records bytes from the server until its SSH version line (`SSH-…`, possibly after other
    /// lines) is seen. Returns true once it has been seen (nothing more needs to be recorded).
    func noteServerBytes(_ bytes: some Collection<UInt8>) -> Bool {
        state.withLock { state in
            guard !state.sawSSHGreeting else { return true }
            let room = Self.greetingLimit - state.greeting.count
            if room > 0 { state.greeting += bytes.prefix(room) }
            state.sawSSHGreeting = Self.containsSSHLine(state.greeting)
            return state.sawSSHGreeting
        }
    }

    /// The server sent something, and none of it (within the first `greetingLimit` bytes) was an
    /// SSH version line: it is not an SSH server (a web server, a mail server…).
    var receivedNonSSHGreeting: Bool {
        state.withLock { !$0.greeting.isEmpty && !$0.sawSSHGreeting }
    }

    /// A line that starts with `SSH-` (also the current, unterminated line).
    static func containsSSHLine(_ bytes: [UInt8]) -> Bool {
        let prefix = Array("SSH-".utf8)
        var lineStart = 0
        while lineStart < bytes.count {
            let rest = bytes[lineStart...]
            if rest.starts(with: prefix) { return true }
            // An incomplete line that could still become `SSH-`.
            if rest.count < prefix.count, prefix.starts(with: rest), !rest.contains(10) { return true }
            guard let newline = rest.firstIndex(of: 10) else { return false }
            lineStart = newline + 1
        }
        return false
    }

    func markAuthRejected() { state.withLock { $0.authRejected = true } }

    /// Records a definitive reason and aborts: closes the channel and cancels a pending decision.
    func record(_ reason: RemoteError) {
        let (channel, connect, task) = state.withLock { state -> (Channel?, EventLoopPromise<Channel>?, Task<Void, Never>?) in
            guard !state.finished else { return (nil, nil, nil) }
            if state.failure == nil { state.failure = reason }
            return (state.channel, state.pendingConnect, state.decisionTask)
        }
        connect?.fail(ConnectAborted())
        task?.cancel()
        channel?.close(promise: nil)
    }

    /// The promise `open` waits on during TCP connect; failed at once when the attempt is aborted.
    func setPendingConnect(_ promise: EventLoopPromise<Channel>) {
        let failed = state.withLock { state -> Bool in
            state.pendingConnect = promise
            return state.failure != nil
        }
        if failed { promise.fail(ConnectAborted()) }
    }

    /// Tears the attempt down without recording a reason (the caller maps the error it saw).
    func abort() {
        let (channel, task) = state.withLock { state -> (Channel?, Task<Void, Never>?) in
            state.finished ? (nil, nil) : (state.channel, state.decisionTask)
        }
        task?.cancel()
        channel?.close(promise: nil)
    }

    /// Returns false (and closes the channel) when the attempt has already failed.
    func setChannel(_ channel: Channel) -> Bool {
        let failed = state.withLock { state -> Bool in
            state.channel = channel
            return state.failure != nil
        }
        if failed { channel.close(promise: nil) }
        return !failed
    }

    func setDecisionTask(_ task: Task<Void, Never>) {
        let failed = state.withLock { state -> Bool in
            state.decisionTask = task
            return state.failure != nil
        }
        if failed { task.cancel() }
    }

    /// Success: from now on nothing in this attempt may close the connection.
    /// Returns false when a failure (e.g. the timeout) was recorded first.
    func finish() -> Bool {
        state.withLock { state in
            guard state.failure == nil else { return false }
            state.finished = true
            return true
        }
    }

    func pauseClock() {
        state.withLock { state in
            if let since = state.runningSince {
                state.spent += Self.clock.now - since
                state.runningSince = nil
            }
        }
    }

    func resumeClock() {
        state.withLock { state in
            if state.runningSince == nil { state.runningSince = Self.clock.now }
        }
    }

    /// Gives the server at least `duration` from now on, or from `resumeClock` when the clock is
    /// paused; never less than was left.
    func allowAtLeast(_ duration: Duration) {
        state.withLock { state in
            if let since = state.runningSince {
                let now = Self.clock.now
                state.spent += now - since
                state.runningSince = now
            }
            state.spent = min(state.spent, budget - duration)
        }
    }

    /// nil while paused.
    var remaining: Duration? {
        state.withLock { state in
            guard let since = state.runningSince else { return nil }
            return budget - state.spent - (Self.clock.now - since)
        }
    }

    /// Sleeps until the running (unpaused) time exceeds the budget, then records `.timeout`.
    /// Ends silently when cancelled.
    func runWatchdog() async {
        while !Task.isCancelled {
            let remaining = self.remaining
            if let remaining, remaining <= .zero {
                record(.timeout)
                return
            }
            // While paused, poll; otherwise sleep for what is left of the budget.
            let nap = remaining.map { min($0, .milliseconds(250)) } ?? .milliseconds(100)
            do { try await Task.sleep(for: nap) } catch { return }
        }
    }
}
