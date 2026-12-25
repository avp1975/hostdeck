import Dispatch
import HostdeckCore
import Synchronization

/// Decides how many READ and WRITE requests the file streams of one `SFTPFileSystem` keep on
/// their way.
///
/// The limit follows the delay: while the answers come back as fast as they ever did, the link
/// has room and the limit grows; once they come later, the requests only wait in a queue, which
/// would slow down everything else on the SSH connection, so it shrinks.
///
/// The open streams share the limit: each has an allowance, and as even the smallest one adds up
/// to more than the limit when many streams are open, every request also needs a permit. There
/// are as many permits as the limit; who finds none waits in line.
final class SFTPFlightControl: Sendable {
    /// The first limit, and the lowest.
    static let start = 8
    /// The most requests of one stream.
    static let perFile = 64
    /// The highest limit.
    static let total = 128

    private static let shortQueue = Duration.milliseconds(50)
    private static let longQueue = Duration.milliseconds(100)

    private struct Waiter {
        let stream: ObjectIdentifier
        let turn: @Sendable (Bool) -> Void
    }

    private struct State {
        var openStreams = 0
        /// Permits given out and not yet back.
        var permitsOut = 0
        /// Requests without a permit, the oldest first. Empty while there are permits left.
        var waiters: [Waiter] = []
        var limit = SFTPFlightControl.start
        /// The limit doubles until a queue has built up for the first time.
        var doubling = true
        /// The smallest latency ever seen: what an answer takes without a queue.
        var base: Duration?
        // The current round: as many answers as the limit.
        var answers = 0
        var saturatedAnswers = 0
        var shortest: Duration?

        /// Gives the free permits to the oldest waiters, who are to be told outside the lock.
        mutating func admit() -> [Waiter] {
            let count = min(limit - permitsOut, waiters.count)
            guard count > 0 else { return [] }
            permitsOut += count
            defer { waiters.removeFirst(count) }
            return Array(waiters.prefix(count))
        }
    }

    private let state = Mutex(State())
    /// Runs the requests of all streams, one at a time until they are on their way. `SFTPStreamFlight` keeps the order.
    fileprivate let sender = InOrder()

    func streamOpened() {
        state.withLock { $0.openStreams += 1 }
    }

    func streamClosed() {
        state.withLock {
            assert($0.openStreams > 0, "a stream was closed twice")
            $0.openStreams -= 1
        }
    }

    /// Streams opened and not yet closed (tests).
    var openStreams: Int { state.withLock { $0.openStreams } }

    /// Requests one stream may have in flight now.
    var allowance: Int {
        state.withLock { min(Self.perFile, max(2, $0.limit / max(1, $0.openStreams))) }
    }

    /// The most requests all streams together may have in flight. Those sent before it shrank
    /// may be more; then nothing is sent until enough of them are answered.
    var limit: Int { state.withLock { $0.limit } }

    /// Permits given out and not yet back (tests).
    var permitsOut: Int { state.withLock { $0.permitsOut } }
    /// Requests waiting for a permit (tests).
    var waiting: Int { state.withLock { $0.waiters.count } }

    /// Asks for the permit one request needs. true: it is given. false: `turn` is called later,
    /// exactly once, with true when the permit is given or false when `refuse` ended the wait.
    /// A permit that was given goes back with one `giveBack()`.
    func ask(for stream: ObjectIdentifier, turn: @escaping @Sendable (Bool) -> Void) -> Bool {
        state.withLock { state in
            if state.permitsOut < state.limit {
                state.permitsOut += 1
                return true
            }
            state.waiters.append(Waiter(stream: stream, turn: turn))
            return false
        }
    }

    func giveBack() {
        let admitted = state.withLock { state in
            assert(state.permitsOut > 0, "a permit was given back twice")
            state.permitsOut -= 1
            return state.admit()
        }
        for waiter in admitted { waiter.turn(true) }
    }

    /// Ends the wait of the stream's requests that have no permit yet.
    func refuse(_ stream: ObjectIdentifier) {
        let refused = state.withLock { state in
            let refused = state.waiters.filter { $0.stream == stream }
            state.waiters.removeAll { $0.stream == stream }
            return refused
        }
        for waiter in refused { waiter.turn(false) }
    }

    /// An answer arrived `latency` after its request got its permit. `saturated`: the stream was
    /// at its allowance or the request had to wait for the permit, so a higher limit would have
    /// been used. Failed requests are not reported.
    func answered(latency: Duration, saturated: Bool) {
        let admitted = state.withLock { state -> [Waiter] in
            let base = min(state.base ?? latency, latency)
            let shortest = min(state.shortest ?? latency, latency)
            state.base = base
            state.shortest = shortest
            state.answers += 1
            if saturated { state.saturatedAnswers += 1 }
            guard state.answers >= state.limit else { return [] }

            let queued = shortest - base
            if queued > Self.longQueue {
                state.limit = max(Self.start, state.limit * 3 / 4)
                state.doubling = false
            } else if queued < Self.shortQueue, state.saturatedAnswers * 2 >= state.answers {
                state.limit = min(Self.total, state.doubling ? state.limit * 2 : state.limit + 4)
            }
            state.answers = 0
            state.saturatedAnswers = 0
            state.shortest = nil
            return state.admit()
        }
        for waiter in admitted { waiter.turn(true) }
    }
}

/// Sends the requests of one file stream and reports their answers to the flight control.
///
/// A request counts as saturated if it had to wait for its permit, or if the stream had its whole
/// allowance unanswered at some moment while the request was on its way. Answers that wait for the
/// caller do not count as unanswered, so a slow disk does not raise the limit; and several answers
/// arriving at once are all saturated, although the stream is below its allowance after the first.
final class SFTPStreamFlight: Sendable {
    private struct State {
        /// Requests so far; also the number of the next one.
        var sent = 0
        /// Sent or waiting for a permit.
        var unanswered = 0
        /// Requests with a smaller number were sent before the stream was last at its allowance.
        var fullBefore = 0
        var stopped = false
        /// Ends when the latest request is on its way or has failed.
        var latest: AsyncStream<Never>?
    }

    private enum Permit { case given, awaited, refused }

    private let control: SFTPFlightControl
    private let state = Mutex(State())

    /// Takes a share of the limit until `end()`.
    init(control: SFTPFlightControl) {
        self.control = control
        control.streamOpened()
    }

    var allowance: Int { control.allowance }

    /// Sends `request` as soon as it has a permit, in the order of the calls, or fails it with
    /// `.cancelled` if the stream is stopped first. Never cancel the returned task: it takes care
    /// of the permit. `stop()` ends it early.
    func send<Answer: Sendable>(_ request: @escaping @Sendable () async throws -> Answer) -> Task<Answer, Error> {
        let allowance = control.allowance
        let (turns, turn) = AsyncStream.makeStream(of: Bool.self)
        let (sending, sent) = AsyncStream.makeStream(of: Never.self)
        let (number, previous, permit) = state.withLock { state -> (Int, AsyncStream<Never>?, Permit) in
            let number = state.sent, previous = state.latest
            state.latest = sending
            state.sent += 1
            state.unanswered += 1
            if state.unanswered >= allowance { state.fullBefore = state.sent }
            // Asked for under this lock, so that `stop()` finds every request that waits.
            if state.stopped { return (number, previous, .refused) }
            let given = control.ask(for: ObjectIdentifier(self)) { given in
                turn.yield(given)
                turn.finish()
            }
            return (number, previous, given ? .given : .awaited)
        }
        let asked = ContinuousClock.now
        // Requests that overtake each other on the way to the channel would leave gaps in a file on the server when the
        // connection is cut meanwhile. Permits come in the order of the calls, but the tasks may notice them in another
        // one, so each waits for the one before it. That one says so just before it sends: with this preference no other
        // task runs until it has sent and waits for the answer.
        return Task(executorPreference: control.sender) { [self] in
            let held = switch permit {
            case .given: true
            case .awaited: await turns.first { _ in true } ?? false
            case .refused: false
            }
            defer { if held { control.giveBack() } }
            // Never long: the one before has its permit, or was refused it, no later than this one.
            if let previous { for await _ in previous {} }
            sent.finish()
            guard held, !state.withLock({ $0.stopped }) else {
                state.withLock { $0.unanswered -= 1 }
                throw RemoteError.cancelled
            }
            let start = permit == .given ? asked : ContinuousClock.now
            let result: Result<Answer, Error>
            do { result = .success(try await request()) } catch { result = .failure(error) }
            let latency = ContinuousClock.now - start
            let saturated = state.withLock { state in
                state.unanswered -= 1
                return permit == .awaited || number < state.fullBefore
            }
            // Before the permit goes back: a limit that shrinks now already counts for the next one.
            if case .success = result { control.answered(latency: latency, saturated: saturated) }
            return try result.get()
        }
    }

    /// Nobody wants the answers any more: requests not yet sent fail instead, also later ones.
    /// Those on their way are still to be waited for.
    func stop() {
        state.withLock { $0.stopped = true }
        control.refuse(ObjectIdentifier(self))
    }

    /// The stream is over and none of its requests is on its way. Call it exactly once.
    func end() { control.streamClosed() }
}

/// Runs tasks one at a time, in the order in which they became ready. They give way whenever they wait.
private final class InOrder: TaskExecutor {
    private let queue = DispatchQueue(label: "SFTP requests", qos: .userInitiated)

    func enqueue(_ job: consuming ExecutorJob) {
        let job = UnownedJob(job)
        queue.async { job.runSynchronously(on: self.asUnownedTaskExecutor()) }
    }
}
