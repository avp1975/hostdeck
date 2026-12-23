import Foundation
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

    @Test(arguments: Link.allCases) func slowLinkSettlesWithAShortQueue(_ link: Link) {
        let result = run(link, megabits: 20, seconds: 60)
        #expect(result.queued <= 0.100, "limit \(result.limit)")
    }

    @Test(arguments: Link.allCases) func fastLinkIsFilled(_ link: Link) {
        #expect(run(link, megabits: 1000, seconds: 3).limit >= 64)
    }
}
