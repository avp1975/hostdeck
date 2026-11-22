import Synchronization

/// Shell output between the reader (off the main actor) and the main-actor drain.
///
/// The reader `append`s chunks; whenever that returns true it schedules one drain. Each drain
/// `take`s at most `batchLimit` bytes (chunks are merged, a large one is split) and, if `more`
/// is set, schedules the next drain — so at most one drain is pending at a time and the
/// output is fed in order, one bounded batch per turn.
final class TerminalOutputQueue: Sendable {
    struct Batch: Equatable {
        var batch: [UInt8]
        /// Bytes are still queued: the drain must schedule another turn.
        var more: Bool
        /// The stream has finished and everything was taken (reported once).
        var ended: Bool
    }

    private struct State {
        var chunks: [[UInt8]] = []
        var drainScheduled = false
        var finished = false
        var endReported = false
    }

    let batchLimit: Int
    private let state = Mutex(State())

    init(batchLimit: Int) {
        precondition(batchLimit > 0)
        self.batchLimit = batchLimit
    }

    /// Returns true when the caller must schedule a drain (none is pending).
    func append(_ chunk: [UInt8]) -> Bool {
        guard !chunk.isEmpty else { return false }
        return state.withLock { s in
            s.chunks.append(chunk)
            return Self.claimDrain(&s)
        }
    }

    /// The stream ended. Returns true when the caller must schedule a drain.
    func finish() -> Bool {
        state.withLock { s in
            s.finished = true
            return Self.claimDrain(&s)
        }
    }

    func take() -> Batch {
        let limit = batchLimit
        return state.withLock { s in
            var batch: [UInt8] = []
            var used = 0
            while used < s.chunks.count, batch.count < limit {
                let chunk = s.chunks[used]
                let room = limit - batch.count
                if chunk.count <= room {
                    if batch.isEmpty { batch = chunk } else { batch += chunk }
                    used += 1
                } else {
                    batch += chunk[..<room]
                    s.chunks[used] = Array(chunk[room...])
                }
            }
            s.chunks.removeFirst(used)
            let more = !s.chunks.isEmpty
            var ended = false
            if !more {
                s.drainScheduled = false
                if s.finished, !s.endReported {
                    s.endReported = true
                    ended = true
                }
            }
            return Batch(batch: batch, more: more, ended: ended)
        }
    }

    private static func claimDrain(_ s: inout State) -> Bool {
        guard !s.drainScheduled, !s.endReported else { return false }
        s.drainScheduled = true
        return true
    }
}
