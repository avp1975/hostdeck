import Foundation
import Synchronization
import Testing
@testable import HostdeckSSH

/// How many requests SFTP keeps on their way, with made-up latencies and a simulated link.
@Suite("SFTPFlightControl")
struct SFTPFlightControlTests {
    private func control(streams: Int = 1) -> SFTPFlightControl {
        let control = SFTPFlightControl()
        for _ in 0..<streams { control.streamOpened() }
        return control
    }

    /// One round: as many answers as the limit is now.
    private func round(_ control: SFTPFlightControl, _ milliseconds: Int, saturated: Bool = true) {
        for _ in 0..<control.limit { control.answered(latency: .milliseconds(milliseconds), saturated: saturated) }
    }

    @Test func steadyLatencyDoublesToTheTotal() {
        let control = control()
        var limits = [control.limit]
        for _ in 0..<5 {
            round(control, 30)
            limits.append(control.limit)
        }
        #expect(limits == [8, 16, 32, 64, 128, 128])
    }

    @Test func limitChangesOnlyAtTheEndOfARound() {
        let control = control()
        for _ in 0..<7 { control.answered(latency: .milliseconds(30), saturated: true) }
        #expect(control.limit == 8)
        control.answered(latency: .milliseconds(30), saturated: true)
        #expect(control.limit == 16)
    }

    @Test func unsaturatedStreamNeverGrows() {
        let control = control()
        for _ in 0..<20 { round(control, 30, saturated: false) }
        #expect(control.limit == 8)
        // Three of eight are not half of the round; four are.
        for index in 0..<8 { control.answered(latency: .milliseconds(30), saturated: index < 3) }
        #expect(control.limit == 8)
        for index in 0..<8 { control.answered(latency: .milliseconds(30), saturated: index < 4) }
        #expect(control.limit == 16)
    }

    @Test func aJumpInLatencyShrinksButNotBelowTheStart() {
        let control = control()
        for _ in 0..<4 { round(control, 30) }
        var limits: [Int] = []
        for _ in 0..<12 {
            round(control, 230)
            limits.append(control.limit)
        }
        #expect(limits == [96, 72, 54, 40, 30, 22, 16, 12, 9, 8, 8, 8])
        // Doubling is over: from here it grows by four.
        round(control, 30)
        #expect(control.limit == 12)
        round(control, 30)
        #expect(control.limit == 16)
    }

    @Test func aModerateQueueChangesNothing() {
        let control = control()
        round(control, 30)
        for latency in [80, 100, 130] {
            round(control, latency)
            #expect(control.limit == 16)
        }
        // The queue was never long enough to end the doubling.
        round(control, 79)
        #expect(control.limit == 32)
    }

    /// One late answer says nothing about the queue: the smallest latency of the round counts.
    @Test func aSingleLateAnswerDoesNotShrink() {
        let control = control()
        for index in 0..<8 { control.answered(latency: .milliseconds(index == 3 ? 900 : 30), saturated: true) }
        #expect(control.limit == 16)
    }

    @Test func allowanceIsSharedByOpenStreams() {
        let control = control()
        #expect(control.allowance == 8)
        for _ in 0..<4 { round(control, 30) }
        #expect(control.limit == 128)
        #expect(control.allowance == 64)  // one stream never gets it all
        for _ in 0..<2 { control.streamOpened() }
        #expect(control.allowance == 42)
        for _ in 0..<37 { control.streamOpened() }
        #expect(control.allowance == 3)
        for _ in 0..<37 { control.streamClosed() }
        #expect(control.allowance == 42)
        #expect(self.control(streams: 3).allowance == 2)
        #expect(self.control(streams: 40).allowance == 2)
    }

    // MARK: Permits

    /// What `turn` was called with, by request, in the order of the calls.
    private final class Turns: Sendable {
        private let list = Mutex<[(request: Int, given: Bool)]>([])
        func add(_ request: Int, _ given: Bool) { list.withLock { $0.append((request, given)) } }
        /// The calls since the last time.
        func take() -> [(request: Int, given: Bool)] {
            list.withLock { list in
                defer { list = [] }
                return list
            }
        }
        var given: [Int] { take().filter(\.given).map(\.request) }
    }

    private final class Stream {}

    @Test func permitsAreGivenInTheOrderOfTheRequests() {
        let control = control(), turns = Turns(), one = Stream(), two = Stream()
        for request in 0..<12 {
            let given = control.ask(for: ObjectIdentifier(request < 10 ? one : two)) { turns.add(request, $0) }
            #expect(given == (request < 8))
        }
        #expect(control.permitsOut == 8 && control.waiting == 4)
        control.giveBack()
        #expect(turns.given == [8])
        for _ in 0..<3 { control.giveBack() }
        #expect(turns.given == [9, 10, 11])
        #expect(control.permitsOut == 8 && control.waiting == 0)
        for _ in 0..<8 { control.giveBack() }
        #expect(control.permitsOut == 0)
        #expect(turns.take().isEmpty)
    }

    @Test func aHigherLimitLetsWaitersInAtOnce() {
        let control = control(), turns = Turns(), stream = Stream()
        for request in 0..<20 { _ = control.ask(for: ObjectIdentifier(stream)) { turns.add(request, $0) } }
        round(control, 30)
        #expect(control.limit == 16)
        #expect(turns.given == Array(8..<16))
        #expect(control.permitsOut == 16 && control.waiting == 4)
    }

    @Test func aLowerLimitGivesNothingUntilEnoughCameBack() {
        let control = control(), turns = Turns(), stream = Stream()
        round(control, 30)
        for request in 0..<20 { _ = control.ask(for: ObjectIdentifier(stream)) { turns.add(request, $0) } }
        round(control, 230)
        #expect(control.limit == 12)
        for _ in 0..<4 { control.giveBack() }
        #expect(control.permitsOut == 12)
        #expect(turns.take().isEmpty)
        control.giveBack()
        #expect(turns.given == [16])
    }

    @Test func refusingEndsTheWaitOfOneStreamOnly() {
        let control = control(), turns = Turns(), one = Stream(), two = Stream()
        for request in 0..<12 {
            _ = control.ask(for: ObjectIdentifier(request.isMultiple(of: 2) ? one : two)) { turns.add(request, $0) }
        }
        control.refuse(ObjectIdentifier(one))
        let refused = turns.take()
        #expect(refused.map(\.request) == [8, 10])
        #expect(refused.allSatisfy { !$0.given })
        #expect(control.permitsOut == 8 && control.waiting == 2)
        control.refuse(ObjectIdentifier(one))
        #expect(turns.take().isEmpty)
        for _ in 0..<2 { control.giveBack() }
        #expect(turns.given == [9, 11])
    }

    // MARK: Order of a stream

    /// A request that got its permit before its task had begun must not overtake an older one that already waits, when
    /// both get theirs at once.
    @Test func permitsGivenTogetherKeepTheOrder() async throws {
        let control = SFTPFlightControl(), order = Mutex<[Int]>([])
        let busy = SFTPStreamFlight(control: control), stream = SFTPStreamFlight(control: control)
        let stopped = SFTPStreamFlight(control: control)
        stopped.stop()
        /// Returns once the requests sent so far have run until they wait for something.
        func settle() async { _ = await stopped.send {}.result }

        // All permits are out; the last of these requests can hold up the thread that sends.
        let (answers, answer) = AsyncStream.makeStream(of: Void.self)
        let (holding, holds) = AsyncStream.makeStream(of: Void.self)
        let goOn = DispatchSemaphore(value: 0)
        let others = (1..<SFTPFlightControl.start).map { _ in
            busy.send { while control.limit == SFTPFlightControl.start { try await Task.sleep(for: .milliseconds(1)) } }
        }
        let last = busy.send {
            for await _ in answers {}
            holds.finish()
            Self.wait(for: goOn)
        }
        let first = stream.send { order.withLock { $0.append(1) } }
        await settle()
        #expect(control.waiting == 1)
        answer.finish()
        for await _ in holding {}
        let second = stream.send { order.withLock { $0.append(2) } }
        #expect(control.waiting == 2)
        round(control, 30)
        #expect(control.waiting == 0)
        goOn.signal()

        for task in others + [last, first, second] { try await task.value }
        #expect(order.withLock { $0 } == [1, 2])
        #expect(control.permitsOut == 0)
        for flight in [busy, stream, stopped] { flight.end() }
    }

    private static func wait(for semaphore: DispatchSemaphore) { semaphore.wait() }

    // MARK: Simulated link

    enum Link: CaseIterable {
        /// Answers leave the server one after another, each taking its share of the bandwidth, and
        /// then travel for 30 ms: a request waits only for what is still queued before it.
        case queue
        /// 30 ms plus the time the link needs for everything on its way.
        case sum
    }

    /// One stream that keeps its allowance on its way for `end` simulated seconds.
    /// `queued`: the longest wait beyond the shortest latency in the second half.
    private func run(_ link: Link, megabits: Double, seconds end: Double) -> (limit: Int, queued: Double) {
        let base = 0.030, perAnswer = 32_768 * 8 / (megabits * 1_000_000)
        let control = control()
        var now = 0.0, linkFree = 0.0, shortest = Double.infinity, queued = 0.0
        var inFlight: [(issued: Double, answered: Double)] = []
        while now < end {
            while inFlight.count < control.allowance {
                switch link {
                case .queue:
                    linkFree = max(now + base, linkFree) + perAnswer
                    inFlight.append((now, linkFree))
                case .sum:
                    inFlight.append((now, now + base + Double(inFlight.count + 1) * perAnswer))
                }
            }
            let next = inFlight.indices.min { inFlight[$0].answered < inFlight[$1].answered }!
            let saturated = inFlight.count >= control.allowance
            let request = inFlight.remove(at: next)
            now = request.answered
            let latency = request.answered - request.issued
            shortest = min(shortest, latency)
            if now > end / 2 { queued = max(queued, latency - shortest) }
            control.answered(latency: .seconds(latency), saturated: saturated)
        }
        return (control.limit, queued)
    }

    /// Many streams that ask for a permit whenever they are below their allowance. `excess`: the
    /// most requests on their way above the limit, in the second half like `queued`.
    private func runMany(_ link: Link, streams count: Int, megabits: Double,
                         seconds end: Double) -> (limit: Int, queued: Double, excess: Int) {
        let base = 0.030, perAnswer = 32_768 * 8 / (megabits * 1_000_000)
        let control = control(streams: count), turns = Turns()
        let streams = (0..<count).map { _ in Stream() }
        var unanswered = Array(repeating: 0, count: count)  // sent or waiting
        var now = 0.0, linkFree = 0.0, shortest = Double.infinity, queued = 0.0, excess = 0
        var inFlight: [(stream: Int, issued: Double, answered: Double)] = []

        func send(_ stream: Int) {
            switch link {
            case .queue:
                linkFree = max(now + base, linkFree) + perAnswer
                inFlight.append((stream, now, linkFree))
            case .sum:
                inFlight.append((stream, now, now + base + Double(inFlight.count + 1) * perAnswer))
            }
        }
        while now < end {
            for stream in turns.given { send(stream) }
            let allowance = control.allowance
            while let stream = streams.indices.min(by: { unanswered[$0] < unanswered[$1] }),
                  unanswered[stream] < allowance {
                unanswered[stream] += 1
                if control.ask(for: ObjectIdentifier(streams[stream]), turn: { turns.add(stream, $0) }) { send(stream) }
            }
            if now > end / 2 { excess = max(excess, inFlight.count - control.limit) }
            let next = inFlight.indices.min { inFlight[$0].answered < inFlight[$1].answered }!
            let request = inFlight.remove(at: next)
            unanswered[request.stream] -= 1
            now = request.answered
            let latency = request.answered - request.issued
            shortest = min(shortest, latency)
            if now > end / 2 { queued = max(queued, latency - shortest) }
            // Every stream is at its allowance all the time.
            control.answered(latency: .seconds(latency), saturated: true)
            control.giveBack()
        }
        return (control.limit, queued, excess)
    }

    @Test(arguments: Link.allCases) func manyStreamsKeepASlowLinkResponsive(_ link: Link) {
        let result = runMany(link, streams: 32, megabits: 20, seconds: 60)
        #expect(result.queued <= 0.100, "limit \(result.limit)")
        #expect(result.excess <= 0)
    }

    @Test(arguments: Link.allCases) func manyStreamsFillAFastLink(_ link: Link) {
        #expect(runMany(link, streams: 32, megabits: 1000, seconds: 3).limit >= 64)
    }

    @Test(arguments: Link.allCases) func slowLinkSettlesWithAShortQueue(_ link: Link) {
        let result = run(link, megabits: 20, seconds: 60)
        #expect(result.queued <= 0.100, "limit \(result.limit)")
    }

    @Test(arguments: Link.allCases) func fastLinkIsFilled(_ link: Link) {
        #expect(run(link, megabits: 1000, seconds: 3).limit >= 64)
    }
}
