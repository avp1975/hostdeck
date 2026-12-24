import Foundation
import Testing
@testable import HostdeckCore

/// The turns that writers of one file on a server take.
@MainActor @Suite(.timeLimit(.minutes(1))) struct FileWriteTurnsTests {
    private let turns = FileWriteTurns()
    private let server = UUID()

    @MainActor private final class Log { var names: [String] = [] }

    /// Waits for a turn at `path`, notes `name` when it has it and ends it.
    private func writer(_ name: String, _ path: String, _ log: Log) async -> Task<Void, Never> {
        let task = Task {
            let turn = await turns.take(server: server, path: path)
            log.names.append(name)
            await Task.yield()
            turns.end(turn)
        }
        for _ in 0..<5 { await Task.yield() }
        return task
    }

    @Test func writersComeInTheirOrder() async {
        let log = Log()
        let first = await turns.take(server: server, path: "/a/f")
        #expect(!first.waited)
        var tasks: [Task<Void, Never>] = []
        for name in ["1", "2", "3"] { tasks.append(await writer(name, "/a/f", log)) }
        #expect(log.names.isEmpty)
        turns.end(first)
        for task in tasks { await task.value }
        #expect(log.names == ["1", "2", "3"])
    }

    @Test func aFolderCoversWhatIsInIt() async {
        let log = Log()
        let folder = await turns.take(server: server, path: "/a")
        let inside = await writer("inside", "/a/b/f", log), beside = await writer("beside", "/ab", log)
        await beside.value
        #expect(log.names == ["beside"])
        let another = await turns.take(server: UUID(), path: "/a/b/f")
        #expect(!another.waited)
        turns.end(another)
        turns.end(folder)
        await inside.value

        let file = await turns.take(server: server, path: "/a/b/f")
        let whole = await writer("whole", "/a", log)
        #expect(log.names == ["beside", "inside"])
        turns.end(file)
        await whole.value
        #expect(log.names == ["beside", "inside", "whole"])
    }

    /// Whoever gives up in the queue does not keep those behind it.
    @Test func aCancelEndsTheWait() async {
        let log = Log()
        let file = await turns.take(server: server, path: "/a/f")
        let folder = Task { await turns.takeUnlessCancelled(server: server, path: "/a") == nil }
        for _ in 0..<5 { await Task.yield() }
        let other = await writer("other", "/a/g", log)
        #expect(log.names.isEmpty)
        folder.cancel()
        #expect(await folder.value)
        await other.value
        #expect(log.names == ["other"])
        turns.end(file)
        let free = await turns.take(server: server, path: "/a")
        #expect(!free.waited)
        turns.end(free)
    }

    /// A cancel and the end of the turn before at the same time: no turn is lost.
    @Test func aCancelAtTheLastMomentLosesNoTurn() async {
        for _ in 0..<200 {
            let first = await turns.take(server: server, path: "/a")
            let waiting = Task {
                if let turn = await turns.takeUnlessCancelled(server: server, path: "/a") { turns.end(turn) }
            }
            await Task.yield()
            waiting.cancel()
            turns.end(first)
            await waiting.value
            let next = await turns.take(server: server, path: "/a")
            turns.end(next)
        }
    }
}
