import Foundation
import Synchronization

/// How several items get their new names.
public enum RenameRule: Equatable, Sendable {
    public enum Position: Sendable { case before, after }

    /// Every place in the whole name, its extension too. Letter by letter: case counts, the composed and the
    /// decomposed spelling of a letter are the same one, and a letter without its accent is another one.
    case replace(find: String, with: String)
    /// Text before the name, or after it and before its extension.
    case add(String, position: Position)
    /// `name` and a number that grows by one from item to item, with at least `digits` digits; the extension stays.
    case number(name: String, start: Int, digits: Int)

    /// The new name of the item that is number `index` in the list.
    func newName(for item: RemoteItem, index: Int) -> String {
        // A folder has no extension: the dot in "v1.2" is a part of its name.
        let (base, ext) = item.opensAsFolder ? (item.name, "") : UniqueName.split(item.name)
        switch self {
        case let .replace(find, replacement):
            return Self.replacing(find, with: replacement, in: item.name)
        case let .add(text, .before):
            return text + item.name
        case let .add(text, .after):
            return base + text + ext
        case let .number(name, start, digits):
            let number = String(start &+ index)
            // More zeros than a name can have are of no use.
            return name + String(repeating: "0", count: max(0, min(digits, 256) - number.count)) + number + ext
        }
    }

    /// Compares `Character`s, unlike `replacingOccurrences`, which can cut a letter off its accent.
    private static func replacing(_ find: String, with replacement: String, in name: String) -> String {
        guard !find.isEmpty else { return name }
        var result = "", rest = name[...]
        while !rest.isEmpty {
            if rest.starts(with: find) {
                result += replacement
                rest = rest.dropFirst(find.count)
            } else {
                result.append(rest.removeFirst())
            }
        }
        return result
    }
}

/// The new names of some items of one folder, and which of them cannot be given.
public struct RenamePlan: Sendable {
    public enum Problem: Equatable, Sendable { case taken, repeated, empty, slash, reserved, tooLong }

    public struct Row: Identifiable, Sendable {
        public let item: RemoteItem
        public let newName: String
        /// Never set for an item that keeps its name.
        public let problem: Problem?
        public var id: RemoteItem.ID { item.id }
        public var changes: Bool { ExactText(newName) != ExactText(item.name) }
    }

    /// In bytes of UTF-8, on nearly every server.
    private static let longestName = 255

    public let rows: [Row]
    public let changedCount: Int
    public let problemCount: Int

    /// `items` in the order of the list; `folder`: every item of the folder, hidden ones too.
    public init(items: [RemoteItem], folder: [RemoteItem], rule: RenameRule) {
        self.init(items: items, newNames: items.enumerated().map { rule.newName(for: $1, index: $0) }, folder: folder)
    }

    init(items: [RemoteItem], newNames: [String], folder: [RemoteItem]) {
        let changing = zip(items, newNames).filter { ExactText($0.name) != ExactText($1) }
        let leaving = Set(changing.map(\.0.id))
        var uses: [ExactText: Int] = [:]
        for (_, newName) in changing { uses[ExactText(newName), default: 0] += 1 }
        // The new names that something else has. This runs for every letter typed, also in a folder of thousands.
        var staying: Set<ExactText> = []
        for item in folder {
            let name = ExactText(item.name)
            if uses[name] != nil, !leaving.contains(item.id) { staying.insert(name) }
        }

        func problem(_ name: String) -> Problem? {
            if name.isEmpty { return .empty }
            if DisplayedName.hasSlash(name) { return .slash }
            if name == "." || name == ".." { return .reserved }
            if name.utf8.count > Self.longestName { return .tooLong }
            if staying.contains(ExactText(name)) { return .taken }
            return uses[ExactText(name), default: 0] > 1 ? .repeated : nil
        }
        rows = zip(items, newNames).map { item, newName in
            Row(item: item, newName: newName, problem: leaving.contains(item.id) ? problem(newName) : nil)
        }
        changedCount = changing.count
        problemCount = rows.count { $0.problem != nil }
    }

    /// Every path that may stop leading to its item, or lead to another one: those of the items that change, and those
    /// they are to get.
    public var changedPaths: [String] {
        rows.filter(\.changes).flatMap { [$0.item.path, RemotePath.join(RemotePath.parent($0.item.path), $0.newName)] }
    }
}

/// What a rename of several items has done. An item in neither list was not renamed: it was not reached before a cancel
/// or a lost connection, or was put back after a cancel.
public struct RenameResult: Sendable {
    public internal(set) var renamed: [(from: String, to: String)] = []
    /// By their old names. The message says so when it is not certain that an item still has that name.
    public internal(set) var failures: [(name: String, message: String)] = []
    public internal(set) var connectionLost = false
    /// Each item in `failures` still has its old name for certain.
    public internal(set) var failedKeepNames = true

    /// The paths of `items`, which are in `folder`, under the names they have now as far as that is known. An item that
    /// may have either name counts with its old one.
    public func paths(of items: [RemoteItem], in folder: String) -> Set<ExactText> {
        let newNames = Dictionary(renamed.map { (ExactText($0.from), $0.to) }) { first, _ in first }
        return Set(items.map { ExactText(RemotePath.join(folder, newNames[ExactText($0.name)] ?? $0.name)) })
    }
}

/// Gives the items of one folder their new names, never one that something else has.
///
/// - The folder is listed first: only what is there now counts, and an item that is gone frees its name.
/// - An item goes after the one that has its new name. Where they go round in a circle, the first one waits under a
///   temporary name.
/// - A circle is renamed as a whole or not at all: when a step is refused, or the rename is cancelled, its items get
///   their old names back. That is not possible once the connection is lost; then only the item with the temporary name
///   is taken care of, later (`leave`).
/// - A step whose answer did not come is never reported as done or not done, unless the folder tells.
struct BatchRename: Sendable {
    /// Has no problems.
    let plan: RenamePlan
    let fs: RemoteFileSystem
    var closing = RenameClosing()
    /// Hands over an item that may still have a temporary name.
    let leave: @MainActor @Sendable (MisnamedItem) -> Void
    /// Gets the number of items that are finished, whatever became of them.
    let progress: @MainActor (Int) -> Void

    static func stillHasNameMessage(_ name: String) -> String { loc("“\(name)” still has this name.") }
    static var unknownMessage: String { loc("No answer came from the server: the item may have its old or its new name.") }

    @concurrent
    func run() async -> RenameResult {
        await RenameRun(self).run()
    }
}

/// The item of a rename that waits under a temporary name. All paths are in one folder.
struct MisnamedItem: Sendable {
    enum Given: Sendable {
        /// Nothing has the temporary name.
        case nothing
        case original, new
        case free(String)
    }

    let path: String
    let original: String
    let new: String
    /// The same rename has given the old name to another item, and the new name is free.
    let prefersNew: Bool

    /// Gives it its old name, or its new one, whichever is free, or else a free one like the old one.
    @concurrent
    func giveName(on fs: RemoteFileSystem) async throws(RemoteError) -> Given {
        guard try await fs.look(at: path) != nil else { return .nothing }
        for isNew in [prefersNew, !prefersNew] {
            let target = isNew ? new : original
            guard try await fs.look(at: target) == nil else { continue }
            do throws(RemoteError) {
                try await fs.rename(path, to: target)
                return isNew ? .new : .original
            } catch .alreadyExists {}
        }
        return .free(try await fs.keepVisibly(path, original: original))
    }

    /// Said before anybody has tried.
    var mayBeCalledMessage: String {
        let name = RemotePath.lastName(path)
        return prefersNew
            ? loc("The item may now be called “\(name)”. While this tab stays open, Hostdeck gives it its new name as soon as it can.")
            : loc("The item may now be called “\(name)”. While this tab stays open, Hostdeck gives it its old name back as soon as it can, or another one if that is taken.")
    }

    var stillMisnamedMessage: String {
        loc("“\(RemotePath.lastName(original))” may still be called “\(RemotePath.lastName(path))”: Hostdeck could not give it another name.")
    }

    func freeNameMessage(_ name: String) -> String {
        loc("“\(RemotePath.lastName(original))” could not get its old name back and is now called “\(name)”.")
    }
}

/// Tells a rename that its tab is closing: it has only so long to put things back.
final class RenameClosing: Sendable {
    private struct Times {
        let undoing: ContinuousClock.Instant
        let end: ContinuousClock.Instant
    }

    private let times = Mutex<Times?>(nil)
    private let hiddenItem = Mutex<HiddenItem?>(nil)

    /// The item that may have a temporary name at this moment.
    var hidden: HiddenItem? {
        get { hiddenItem.withLock { $0 } }
        set { hiddenItem.withLock { $0 = newValue } }
    }

    /// Only the first call counts. Half of the time is for undoing, the rest for the item with the temporary name.
    func begin(limit: Duration) {
        times.withLock { if $0 == nil { $0 = Times(undoing: .now + limit / 2, end: .now + limit) } }
    }

    /// No item is put back any more.
    var isTimeUp: Bool { times.withLock { $0.map { $0.undoing <= .now } ?? false } }

    /// Returns when `task` has ended or the time is over, even if the server never answers.
    func wait(for task: Task<RenameResult, Never>) async {
        let end = times.withLock { $0?.end } ?? .now
        let done = ResumeOnce()
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            done.install(continuation)
            Task {
                _ = await task.value
                done.fire()
            }
            Task {
                try? await Task.sleep(until: end, clock: .continuous)
                done.fire()
            }
        }
    }
}

/// One step in the folder at `path`.
private struct RenameStep: Sendable {
    enum Outcome: Sendable {
        case done
        /// The server was not asked.
        case cancelled
        /// The item has its old name.
        case refused(RemoteError)
        /// There is no such item.
        case gone(RemoteError)
        /// Nobody knows which name it has.
        case unknown
        /// `asked`: the server may have renamed it.
        case lost(asked: Bool)
    }

    let folder: String
    let fs: RemoteFileSystem

    func names() async throws(RemoteError) -> Set<ExactText> {
        Set(try await fs.list(folder).map { ExactText($0.name) })
    }

    /// The new name is looked at right before, unless `fs` does that itself: some servers replace what has it.
    @concurrent
    func rename(_ from: String, to: String) async -> Outcome {
        let target = RemotePath.join(folder, to)
        if Task.isCancelled { return .cancelled }
        do throws(RemoteError) {
            if !fs.renameRefusesTaken, try await fs.look(at: target) != nil, try await !isOneItem(from, to) {
                return .refused(.alreadyExists(path: target))
            }
        } catch {
            switch error {
            case .cancelled: return .cancelled
            case .connectionLost: return .lost(asked: false)
            default: return .refused(error)
            }
        }
        if Task.isCancelled { return .cancelled }
        do throws(RemoteError) {
            try await fs.rename(RemotePath.join(folder, from), to: target)
            return .done
        } catch {
            switch error {
            case .cancelled: return .cancelled
            case .connectionLost: return .lost(asked: true)
            case .notFound: return .gone(error)
            case .timeout:
                guard let names = try? await names() else { return .unknown }
                if names.contains(ExactText(from)) { return .refused(error) }
                return names.contains(ExactText(to)) ? .done : .unknown
            default: return .refused(error)
            }
        }
    }

    /// `to` is there; whether it is `from` itself, on a server that ignores letter case or takes the composed and the
    /// decomposed spelling of a name for one. The list of the folder has only one of the names then.
    private func isOneItem(_ from: String, _ to: String) async throws(RemoteError) -> Bool {
        guard from.lowercased() == to.lowercased() else { return false }
        let names = try await names()
        return names.contains(ExactText(from)) && !names.contains(ExactText(to))
    }
}

/// One rename at work. Used by its task only.
private final class RenameRun {
    private struct Move {
        let from: String
        let to: String
    }

    private let work: BatchRename
    private let step: RenameStep
    private var moves: [Move]
    private var result = RenameResult()
    /// Names of items that should have given them up and have not.
    private var kept: Set<ExactText> = []
    private var finished = 0
    /// Cancelled, or the connection is lost.
    private var isOver = false

    init(_ work: BatchRename) {
        self.work = work
        let changing = work.plan.rows.filter(\.changes)
        step = RenameStep(folder: changing.first.map { RemotePath.parent($0.item.path) } ?? "/", fs: work.fs)
        moves = changing.map { Move(from: $0.item.name, to: $0.newName) }
    }

    func run() async -> RenameResult {
        guard !moves.isEmpty else { return result }
        var others: Set<ExactText>
        do throws(RemoteError) {
            others = try await step.names()
        } catch {
            switch error {
            case .cancelled: break
            case .connectionLost: result.connectionLost = true
            default: for move in moves { await fail(move, error.userMessage) }
            }
            return result
        }
        for move in moves where !others.contains(ExactText(move.from)) {
            await fail(move, RemoteError.notFound(path: path(move.from)).userMessage, keepsName: false)
        }
        moves.removeAll { !others.contains(ExactText($0.from)) }
        others.subtract(moves.map { ExactText($0.from) })

        let holders = Dictionary(moves.indices.map { (ExactText(moves[$0].from), $0) }) { first, _ in first }
        var seen: Set<Int> = []
        for first in moves.indices where !seen.contains(first) {
            // From an item to the one that has its new name, and so on.
            var line = [first]
            seen.insert(first)
            var holder = holders[ExactText(moves[first].to)]
            while let next = holder, seen.insert(next).inserted {
                line.append(next)
                holder = holders[ExactText(moves[next].to)]
            }
            if holder == first {
                await renameCircle(line.map { moves[$0] })
            } else {
                for index in line.reversed() where !isOver { await rename(moves[index], others) }
            }
            if isOver { break }
        }
        return result
    }

    /// `others`: the names of the items that are not renamed.
    private func rename(_ move: Move, _ others: Set<ExactText> = []) async {
        if kept.contains(ExactText(move.to)) {
            kept.insert(ExactText(move.from))
            return await fail(move, BatchRename.stillHasNameMessage(move.to))
        }
        if others.contains(ExactText(move.to)) {
            kept.insert(ExactText(move.from))
            return await fail(move, Self.message(.alreadyExists(path: path(move.to))))
        }
        switch await step.rename(move.from, to: move.to) {
        case .done:
            result.renamed.append((move.from, move.to))
            await finish()
        case .cancelled:
            isOver = true
        case .refused(let error):
            kept.insert(ExactText(move.from))
            await fail(move, Self.message(error))
        case .gone(let error):
            await fail(move, error.userMessage, keepsName: false)
        case .unknown:
            await fail(move, BatchRename.unknownMessage, keepsName: false)
        case .lost(let asked):
            await lost(during: asked ? move : nil)
        }
    }

    // MARK: Circles

    /// Each item of `circle` has the new name of the one before it, the first that of the last.
    private func renameCircle(_ circle: [Move]) async {
        let first = circle[0], rest = Array(circle.dropFirst().reversed())
        let temporary = RemotePath.lastName(PasteEngine.temporaryPath(nextTo: path(first.from)))
        // Whatever still has the name at the end of this has been handed over by then (`leave`).
        work.closing.hidden = HiddenItem(path: path(temporary), original: path(first.from))
        defer { work.closing.hidden = nil }
        switch await step.rename(first.from, to: temporary) {
        case .done:
            break
        case .cancelled:
            isOver = true
            return
        case .refused(let error):
            await fail(first, Self.message(error))
            return await failForNames(rest)
        case .gone(let error):
            await fail(first, error.userMessage, keepsName: false)
            for move in rest where !isOver { await rename(move) }
            return
        case .unknown:
            await leave(misnamed(first, temporary, after: []))
            return await failForNames(rest)
        case .lost(let asked):
            await lost(during: nil)
            if asked { await leave(misnamed(first, temporary, after: [])) }
            return
        }

        var done: [Move] = []
        for (index, move) in rest.enumerated() {
            switch await step.rename(move.from, to: move.to) {
            case .done:
                done.append(move)
                await finish()
            case .cancelled:
                isOver = true
                return await putBack(done, first, temporary, reason: nil)
            case .refused(let error):
                await fail(move, Self.message(error))
                await failForNames(rest[(index + 1)...])
                return await putBack(done, first, temporary, reason: BatchRename.stillHasNameMessage(first.to))
            case .gone(let error):
                await fail(move, error.userMessage, keepsName: false)
            case .unknown:
                await fail(move, BatchRename.unknownMessage, keepsName: false)
            case .lost(let asked):
                keep(done)
                await lost(during: asked ? move : nil)
                return await leave(misnamed(first, temporary, after: done))
            }
        }

        switch await step.rename(temporary, to: first.to) {
        case .done:
            keep(done + [first])
            await finish()
        case .cancelled:
            isOver = true
            await putBack(done, first, temporary, reason: nil)
        case .refused(let error):
            await putBack(done, first, temporary, reason: Self.message(error))
        case .gone(let error):
            keep(done)
            await fail(first, error.userMessage, keepsName: false)
        case .unknown:
            keep(done)
            await leave(misnamed(first, temporary, after: done))
        case .lost:
            keep(done)
            await lost(during: nil)
            await leave(misnamed(first, temporary, after: done))
        }
    }

    /// Gives the items `done` of a circle their old names back, the last one first, and then `first`, which has the
    /// name `temporary`. If they cannot all go back, `first` gets its new name where that is free. `reason`: why
    /// `first` failed; nil after a cancel, which is no failure.
    private func putBack(_ done: [Move], _ first: Move, _ temporary: String, reason: String?) async {
        var done = done, back: [Move] = []
        steps: while let move = done.last, !work.closing.isTimeUp {
            let step = step
            // Also when the rename is cancelled.
            switch await Task(operation: { await step.rename(move.to, to: move.from) }).value {
            case .done:
                back.append(done.removeLast())
            case .unknown:
                done.removeLast()
                result.failures.append((move.from, BatchRename.unknownMessage))
                result.failedKeepNames = false
                break steps
            case .lost(let asked):
                if asked {
                    done.removeLast()
                    result.failures.append((move.from, BatchRename.unknownMessage))
                    result.failedKeepNames = false
                }
                await lost(during: nil)
                break steps
            case .cancelled, .refused, .gone:
                break steps
            }
        }
        keep(done)
        if let reason {
            for move in back {
                // One that could not go back itself has given its name up.
                let isFree = done.last.map { ExactText($0.from) == ExactText(move.to) } ?? false
                result.failures.append((move.from, isFree ? reason : BatchRename.stillHasNameMessage(move.to)))
            }
        }
        let item = misnamed(first, temporary, after: done)
        guard !result.connectionLost else { return await leave(item) }

        let fs = work.fs
        let given = await Task { () -> Result<MisnamedItem.Given, RemoteError> in
            do throws(RemoteError) {
                return .success(try await item.giveName(on: fs))
            } catch {
                return .failure(error)
            }
        }.value
        switch given {
        case .success(.original):
            if let reason { await fail(first, reason) }
        case .success(.new):
            keep([first])
            await finish()
        case .success(.free(let name)):
            await fail(first, [reason, item.freeNameMessage(name)].compactMap(\.self).joined(separator: " "),
                       keepsName: false)
        case .success(.nothing):
            await fail(first, BatchRename.unknownMessage, keepsName: false)
        case .failure(let error):
            if error == .connectionLost { await lost(during: nil) }
            await leave(item)
        }
    }

    // MARK: Results

    private func path(_ name: String) -> String { RemotePath.join(step.folder, name) }

    /// All items are in one folder, so a name that is taken is given without its path.
    private static func message(_ error: RemoteError) -> String {
        guard case .alreadyExists(let path) = error else { return error.userMessage }
        return RemoteError.alreadyExists(path: DisplayedName.text(for: RemotePath.lastName(path))).userMessage
    }

    private func keep(_ moves: [Move]) {
        result.renamed += moves.map { ($0.from, $0.to) }
    }

    private func finish() async {
        finished += 1
        await work.progress(finished)
    }

    private func fail(_ move: Move, _ message: String, keepsName: Bool = true) async {
        result.failures.append((move.from, message))
        if !keepsName { result.failedKeepNames = false }
        await finish()
    }

    /// The items that have the new names of `moves` have not given them up.
    private func failForNames(_ moves: some Sequence<Move>) async {
        for move in moves { await fail(move, BatchRename.stillHasNameMessage(move.to)) }
    }

    /// `move`: what the server was asked for and did not answer.
    private func lost(during move: Move?) async {
        isOver = true
        result.connectionLost = true
        if let move { await fail(move, BatchRename.unknownMessage, keepsName: false) }
    }

    /// `first` of a circle, under its name `temporary`, when the items `done` have their new names.
    private func misnamed(_ first: Move, _ temporary: String, after done: [Move]) -> MisnamedItem {
        let isOldTaken = done.first.map { ExactText($0.to) == ExactText(first.from) } ?? false
        let isNewFree = done.last.map { ExactText($0.from) == ExactText(first.to) } ?? false
        return MisnamedItem(path: path(temporary), original: path(first.from), new: path(first.to),
                            prefersNew: isOldTaken && isNewFree)
    }

    private func leave(_ item: MisnamedItem) async {
        await work.leave(item)
        result.failures.append((RemotePath.lastName(item.original), item.mayBeCalledMessage))
        result.failedKeepNames = false
        await finish()
    }
}
