import Synchronization

/// How far a file is confirmed by the server without a gap.
///
/// The answers to requests in flight come in any order. One that comes early is kept until the bytes
/// before it are confirmed too; one that never comes, or is a refusal, holds the end back for good.
final class SFTPConfirmedRun: Sendable {
    private struct State {
        var end: UInt64
        /// Confirmed, but after a gap: the end of each range by its start.
        var ahead: [UInt64: UInt64] = [:]
    }

    private let start: UInt64
    private let state: Mutex<State>

    init(from start: UInt64) {
        self.start = start
        state = Mutex(State(end: start))
    }

    /// Every byte from the start to here was confirmed.
    var end: UInt64 { state.withLock { $0.end } }

    /// The server confirmed the bytes in `range`, those of one request (no two requests overlap).
    func confirm(_ range: Range<UInt64>) {
        state.withLock { state in
            state.ahead[range.lowerBound] = range.upperBound
            while let next = state.ahead.removeValue(forKey: state.end) { state.end = next }
        }
    }

    /// What was confirmed does not hold after all: back to the start.
    func withdraw() {
        state.withLock { $0 = State(end: start) }
    }
}
