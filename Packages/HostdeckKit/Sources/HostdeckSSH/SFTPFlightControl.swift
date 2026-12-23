import Synchronization

/// Decides how many READ and WRITE requests the file streams of one `SFTPFileSystem` keep on
/// their way.
///
/// The limit follows the delay: while the answers come back as fast as they ever did, the link
/// has room and the limit grows; once they come later, the requests only wait in a queue, which
/// would slow down everything else on the SSH connection, so it shrinks. The open streams share
/// the limit.
final class SFTPFlightControl: Sendable {
    /// The first limit, and the lowest.
    static let start = 8
    /// The most requests of one stream.
    static let perFile = 64
    /// The highest limit.
    static let total = 128

    private static let shortQueue = Duration.milliseconds(50)
    private static let longQueue = Duration.milliseconds(100)

    private struct State {
        var openStreams = 0
        var limit = SFTPFlightControl.start
        /// The limit doubles until a queue has built up for the first time.
        var doubling = true
        /// The smallest latency ever seen: what an answer takes without a queue.
        var base: Duration?
        // The current round: as many answers as the limit.
        var answers = 0
        var saturatedAnswers = 0
        var shortest: Duration?
    }

    private let state = Mutex(State())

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

    /// Requests all streams together should have in flight.
    var limit: Int { state.withLock { $0.limit } }

    /// An answer arrived `latency` after its request. `saturated`: the stream was at its
    /// allowance, so a higher one would have been used. Failed requests are not reported.
    func answered(latency: Duration, saturated: Bool) {
        state.withLock { state in
            let base = min(state.base ?? latency, latency)
            let shortest = min(state.shortest ?? latency, latency)
            state.base = base
            state.shortest = shortest
            state.answers += 1
            if saturated { state.saturatedAnswers += 1 }
            guard state.answers >= state.limit else { return }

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
        }
    }
}

/// Sends the requests of one file stream and reports their answers to the flight control.
///
/// A request counts as saturated if the stream had its whole allowance unanswered at some moment
/// while the request was on its way. Answers that wait for the caller do not count as unanswered,
/// so a slow disk does not raise the limit; and several answers arriving at once are all
/// saturated, although the stream is below its allowance after the first.
final class SFTPStreamFlight: Sendable {
    private struct State {
        /// Requests sent so far; also the number of the next one.
        var sent = 0
        var unanswered = 0
        /// Requests with a smaller number were sent before the stream was last at its allowance.
        var fullBefore = 0
    }

    private let control: SFTPFlightControl
    private let state = Mutex(State())

    /// Takes a share of the limit until `end()`.
    init(control: SFTPFlightControl) {
        self.control = control
        control.streamOpened()
    }

    var allowance: Int { control.allowance }

    func send<Answer: Sendable>(_ request: @escaping @Sendable () async throws -> Answer) -> Task<Answer, Error> {
        let allowance = control.allowance
        let number = state.withLock { state in
            let number = state.sent
            state.sent += 1
            state.unanswered += 1
            if state.unanswered >= allowance { state.fullBefore = state.sent }
            return number
        }
        let start = ContinuousClock.now
        return Task {
            let result: Result<Answer, Error>
            do { result = .success(try await request()) } catch { result = .failure(error) }
            let latency = ContinuousClock.now - start
            let saturated = state.withLock { state in
                state.unanswered -= 1
                return number < state.fullBefore
            }
            if case .success = result { control.answered(latency: latency, saturated: saturated) }
            return try result.get()
        }
    }

    /// The stream is over and none of its requests is on its way. Call it exactly once.
    func end() { control.streamClosed() }
}
