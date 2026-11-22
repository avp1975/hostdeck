import Testing
@testable import HostdeckCore

@Suite(.english)
struct TerminalOutputQueueTests {
    @Test func firstAppendSchedulesOneDrain() {
        let queue = TerminalOutputQueue(batchLimit: 10)
        #expect(queue.append([1, 2]))
        #expect(!queue.append([3]))
        #expect(!queue.append([4]))
        #expect(queue.take() == .init(batch: [1, 2, 3, 4], more: false, ended: false))
        #expect(queue.append([5])) // the drain finished: the next chunk schedules again
    }

    @Test func batchesAreBoundedAndOrdered() {
        let queue = TerminalOutputQueue(batchLimit: 4)
        _ = queue.append([1, 2, 3])
        _ = queue.append([4, 5, 6, 7, 8, 9, 10])
        _ = queue.append([11])
        #expect(queue.take() == .init(batch: [1, 2, 3, 4], more: true, ended: false))
        #expect(!queue.append([12])) // a drain is still pending
        #expect(queue.take() == .init(batch: [5, 6, 7, 8], more: true, ended: false))
        #expect(queue.take() == .init(batch: [9, 10, 11, 12], more: false, ended: false))
    }

    @Test func endIsReportedOnceAfterTheLastByte() {
        let queue = TerminalOutputQueue(batchLimit: 2)
        _ = queue.append([1, 2, 3])
        #expect(!queue.finish()) // a drain is pending; it will see the end
        #expect(queue.take() == .init(batch: [1, 2], more: true, ended: false))
        #expect(queue.take() == .init(batch: [3], more: false, ended: true))
        #expect(!queue.finish())
        #expect(!queue.append([4]))
    }

    @Test func finishWithoutOutputSchedulesTheEnd() {
        let queue = TerminalOutputQueue(batchLimit: 2)
        #expect(queue.finish())
        #expect(queue.take() == .init(batch: [], more: false, ended: true))
    }
}
