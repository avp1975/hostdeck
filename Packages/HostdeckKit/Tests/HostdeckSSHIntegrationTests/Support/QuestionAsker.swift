import HostdeckCore
import Synchronization

/// Stands in for the question window: records the questions, hands out the answers a test gives
/// and notes when a question is withdrawn. A withdrawn question can still be answered (late).
final class QuestionAsker: Sendable {
    let asked = Recorder<ServerQuestion>()
    let waiting = Recorder<Bool>()
    let withdrawn = Recorder<ServerQuestion>()
    /// What no window has shown, after each change.
    let unseen = Recorder<String>()
    private let open = Mutex<[CheckedContinuation<[String]?, Never>]>([])

    var questions: ServerQuestions {
        ServerQuestions(
            ask: { [self] question in
                await withTaskCancellationHandler {
                    await withCheckedContinuation { continuation in
                        open.withLock { $0.append(continuation) }
                        asked.append(question)
                    }
                } onCancel: {
                    withdrawn.append(question)
                }
            },
            waiting: { [self] in waiting.append($0) },
            unseenMessage: { [self] in unseen.append($0) })
    }

    /// Answers the oldest open question (waiting for one to appear); nil cancels.
    func answer(_ answers: [String]?) async throws {
        var next: CheckedContinuation<[String]?, Never>?
        try await eventually {
            next = self.open.withLock { $0.isEmpty ? nil : $0.removeFirst() }
            return next != nil
        }
        next?.resume(returning: answers)
    }
}

struct NeverHappened: Error {}

/// Waits (up to 5 seconds) until `condition` holds.
func eventually(_ condition: () async throws -> Bool) async throws {
    for _ in 0..<2500 {
        if try await condition() { return }
        try await Task.sleep(for: .milliseconds(2))
    }
    throw NeverHappened()
}
