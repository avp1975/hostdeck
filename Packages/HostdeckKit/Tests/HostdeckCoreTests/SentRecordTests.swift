import Foundation
import Testing
@testable import HostdeckCore

@Suite struct SentRecordTests {
    private let data = Data((0..<300_000).map { UInt8(truncatingIfNeeded: ($0 &* 2_654_435_761) >> 13) })

    private func record(_ count: Int, chunk: Int) -> SentRecord {
        var record = SentRecord()
        var at = 0
        while at < count {
            let end = min(at + chunk, count)
            record.add(data[at..<end], at: UInt64(at))
            at = end
        }
        return record
    }

    /// Whether what the record wants to see of `there` is what was sent.
    private func accepts(_ record: SentRecord, _ there: Data) -> Bool {
        let range = record.rangeToCompare(ofFirst: UInt64(there.count))
        return record.matches(there.subdata(in: Int(range.lowerBound)..<Int(range.upperBound)), at: range.lowerBound)
    }

    @Test func countsWhatWasSent() {
        #expect(SentRecord().length == 0)
        #expect(record(200_000, chunk: 7001).length == 200_000)
    }

    @Test func whichBytesAreCompared() {
        let block: UInt64 = 65_536
        var record = SentRecord()
        record.add(Data(count: 1_200_000), at: 0)
        #expect(record.rangeToCompare(ofFirst: 0) == 0..<0)
        #expect(record.rangeToCompare(ofFirst: 100) == 0..<100)
        #expect(record.rangeToCompare(ofFirst: block - 1) == 0..<(block - 1))
        // Under 1 MB every full block, then the last one.
        #expect(record.rangeToCompare(ofFirst: block) == 0..<block)
        #expect(record.rangeToCompare(ofFirst: 1_048_575) == 0..<(15 * block))
        #expect(record.rangeToCompare(ofFirst: 1_048_576) == (15 * block)..<(16 * block))
        #expect(record.rangeToCompare(ofFirst: 1_150_000) == (16 * block)..<(17 * block))
    }

    @Test(arguments: [1, 1000, 65_536, 65_537, 262_144]) func knowsItsOwnBytes(chunk: Int) {
        let count = chunk == 1 ? 70_000 : 300_000
        let record = record(count, chunk: chunk)
        for size in [0, 1, 65_535, 65_536, 65_537, 70_000, 200_000, 300_000] where size <= count {
            #expect(accepts(record, data.prefix(size)))
            guard size > 0 else { continue }
            for position in [0, size / 65_536 * 65_536 - 1] where position >= 0 {
                var other = Data(data.prefix(size))
                other[position] ^= 1
                #expect(!accepts(record, other))
            }
        }
    }

    @Test func fewerBytesThanAskedForDoNotMatch() {
        let record = record(200_000, chunk: 5000)
        #expect(!record.matches(data.subdata(in: 0..<65_535), at: 65_536))
        #expect(!record.matches(data.subdata(in: 0..<70_000), at: 0))
        #expect(!record.matches(data, at: 0))
    }

    @Test func bytesSentAgainCountOnce() {
        var record = record(150_000, chunk: 10_000)
        record.add(data[100_000..<140_000], at: 100_000)
        #expect(record.length == 150_000)
        record.add(data[140_000..<300_000], at: 140_000)
        #expect(record.length == 300_000)
        #expect(accepts(record, data))
    }
}
