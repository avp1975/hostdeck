import Foundation
import Synchronization

/// Which of the two folders is the source.
public enum SyncDirection: String, Sendable { case toServer, toMac }

public struct SyncFile: Equatable, Sendable {
    public var size: UInt64
    public var modified: Date?
}

/// What is to be done at the destination.
public enum SyncAction: Equatable, Sendable {
    case add, replace
    /// Differs from the source, but was changed later.
    case newerAtDestination
    case delete
    /// Shown with this reason, never done.
    case blocked(String)
}

/// One difference between the two folders.
public struct SyncEntry: Identifiable, Sendable {
    public let id: Int
    /// The path inside the two folders, as the source spells it.
    public let relative: [String]
    /// Only an empty folder that is missing at the destination.
    public let isFolder: Bool
    public let mac: SyncFile?, server: SyncFile?
    public let action: SyncAction

    /// `relative` as the destination spells what it has of it.
    let destination: [String]
    /// The items as they were compared; nil where there is none. Of a link on the server `listed` is the link itself
    /// and `behind` the file it leads to.
    let onMac: LocalItemAttributes?
    let listed: RemoteItem?, behind: RemoteItem?
}

/// What has to be done so that the files of one folder are in the other one, too.
public struct FolderComparison: Sendable {
    public let direction: SyncDirection
    /// Files that are newer at the destination first, then what is blocked, then the rest in Finder order, and
    /// deletions last.
    public let entries: [SyncEntry]
    /// Files that are the same on both sides.
    public let unchanged: Int
    /// What could not be read on either side. Nothing in it is an entry, so nothing in it is ever deleted.
    public let unreadable: [(name: String, message: String)]
    /// The server gives no exact dates.
    public let comparesSizesOnly: Bool
    /// No file was found in the source: deleting would take everything.
    public let sourceIsEmpty: Bool

    /// Reads both folders and compares them. `listsSeveral`: the server lists many folders at once at no cost.
    /// `progress` gets the number of folders read so far on both sides, in rising order.
    ///
    /// Throws when one of the two folders cannot be read at all, and when the connection is lost: a source that only
    /// seems to be empty would mean that everything at the destination is to be deleted.
    @concurrent
    static func compare(mac: URL, server: String, direction: SyncDirection, skip: SkipRules, local: LocalFileSystem,
                        fs: RemoteFolders, listsSeveral: Bool,
                        progress: @escaping @Sendable (Int) -> Void = { _ in }) async throws(RemoteError) -> FolderComparison {
        let count = Mutex(0)
        let onFolder: @Sendable () -> Void = {
            count.withLock {
                $0 += 1
                progress($0)
            }
        }
        // The first side to fail stops the other one.
        let scans = await withTaskGroup(of: (isMac: Bool, scan: Result<FolderScan, RemoteError>).self) { group in
            group.addTask {
                do throws(RemoteError) {
                    return (true, .success(try FolderScan.mac(mac, skip: skip, local: local, onFolder: onFolder)))
                } catch {
                    return (true, .failure(error))
                }
            }
            group.addTask {
                do throws(RemoteError) {
                    return (false, .success(try await FolderScan.server(
                        server, skip: skip, fs: fs, atOnce: listsSeveral ? FolderScan.atOnce : 1, onFolder: onFolder)))
                } catch {
                    return (false, .failure(error))
                }
            }
            var mac = FolderScan(), server = FolderScan()
            for await (isMac, scan) in group {
                switch scan {
                case let .success(scan): if isMac { mac = scan } else { server = scan }
                case let .failure(error):
                    group.cancelAll()
                    return Result<(mac: FolderScan, server: FolderScan), RemoteError>.failure(error)
                }
            }
            return .success((mac, server))
        }
        let (macScan, serverScan) = try scans.get()
        if Task.isCancelled { throw .cancelled }
        // Only the listings have shown whether their dates are exact.
        let hasNoDates = serverScan.files.contains { _ in true } && !serverScan.files.contains { $0.modified != nil }
        let sizesOnly = !fs.listsExactDates || hasNoDates
        let (source, destination) = direction == .toServer ? (macScan, serverScan) : (serverScan, macScan)
        var comparer = FolderComparer(source: source, destination: destination, direction: direction, sizesOnly: sizesOnly,
                                      distinguishesCase: local.distinguishesCase(mac))
        comparer.compare(source: 0, destination: 0, relative: [], at: [])
        return FolderComparison(
            direction: direction, entries: comparer.entries, unchanged: comparer.unchanged,
            unreadable: (source.unreadable + destination.unreadable).sorted { TransferPlanner.finderOrder($0.name, $1.name) },
            comparesSizesOnly: sizesOnly, sourceIsEmpty: !source.files.contains { _ in true })
    }
}

/// Goes through two scans side by side.
private struct FolderComparer {
    private typealias Item = FolderScan.Item

    private struct Difference {
        var relative: [String]
        var destination: [String]
        var isFolder = false
        var source: Item?
        var there: Item?
        var action: SyncAction
    }

    /// Dates that are no further apart count as equal: some disks keep only every other second.
    private static let tolerance: TimeInterval = 2

    let source: FolderScan, destination: FolderScan
    let direction: SyncDirection
    let sizesOnly: Bool
    let distinguishesCase: Bool

    private(set) var unchanged = 0
    private var newer: [Difference] = []
    private var blocked: [Difference] = []
    private var changes: [Difference] = []
    private var deletions: [Difference] = []

    init(source: FolderScan, destination: FolderScan, direction: SyncDirection, sizesOnly: Bool, distinguishesCase: Bool) {
        self.source = source
        self.destination = destination
        self.direction = direction
        self.sizesOnly = sizesOnly
        self.distinguishesCase = distinguishesCase
    }

    var entries: [SyncEntry] {
        (newer + blocked + changes + deletions).enumerated().map { id, difference in
            let (mac, server) = direction == .toServer
                ? (difference.source, difference.there) : (difference.there, difference.source)
            return SyncEntry(id: id, relative: difference.relative, isFolder: difference.isFolder, mac: mac?.file,
                             server: server?.file, action: difference.action, destination: difference.destination,
                             onMac: mac?.onMac, listed: server?.listed, behind: server?.behind)
        }
    }

    /// The folders at these places of the two scans; nil: there is none on that side. `relative` and `at` are its path
    /// as the source and the destination spell it.
    mutating func compare(source here: Int?, destination there: Int?, relative: [String], at: [String]) {
        // Without everything that is on one side, nothing can be said about the other one.
        guard let mine = here.map({ source.folders[$0].items }) ?? [],
              let theirs = there.map({ destination.folders[$0].items }) ?? [] else { return }
        // All that the Mac would take for one name, whichever side it is on.
        var names: [String: (mine: [Item], theirs: [Item])] = [:]
        for item in mine { names[key(item.name), default: ([], [])].mine.append(item) }
        for item in theirs { names[key(item.name), default: ([], [])].theirs.append(item) }
        let sorted = names.values.map { (name: ($0.mine.first ?? $0.theirs[0]).name, items: $0) }.sorted { a, b in
            switch a.name.localizedStandardCompare(b.name) {
            case .orderedAscending: true
            case .orderedDescending: false
            case .orderedSame: a.name.utf8.lexicographicallyPrecedes(b.name.utf8)
            }
        }
        for (_, items) in sorted {
            if items.mine.count > 1 || items.theirs.count > 1 {
                block(items.mine, items.theirs, relative, at)
            } else if let mine = items.mine.first, let theirs = items.theirs.first {
                compare(mine, theirs, relative + [mine.name], at + [theirs.name])
            } else if let mine = items.mine.first {
                add(mine, relative + [mine.name], at + [mine.name])
            } else if let theirs = items.theirs.first {
                delete(theirs, relative + [theirs.name], at + [theirs.name])
            }
        }
    }

    /// `String` takes the spellings of a letter for one, as every disk of a Mac does.
    private func key(_ name: String) -> String { distinguishesCase ? name : LocalPathRegistry.fold(name) }

    /// Several items of a folder that would be one on the Mac. Those that are spelled alike are shown together.
    private mutating func block(_ mine: [Item], _ theirs: [Item], _ relative: [String], _ at: [String]) {
        let reason = SyncAction.blocked(loc("The Mac takes this name and another one here for the same"))
        var rest = theirs
        for item in mine {
            let alike = rest.firstIndex { ExactText($0.name) == ExactText(item.name) }.map { rest.remove(at: $0) }
            blocked.append(Difference(relative: relative + [item.name], destination: at + [item.name], source: item, there: alike,
                                      action: reason))
        }
        for item in rest {
            blocked.append(Difference(relative: relative + [item.name], destination: at + [item.name], there: item, action: reason))
        }
    }

    /// Only the source has it.
    private mutating func add(_ item: Item, _ relative: [String], _ at: [String]) {
        var difference = Difference(relative: relative, destination: at, source: item, action: .add)
        switch item.kind {
        case .file: changes.append(difference)
        case let .folder(index):
            if source.folders[index].isEmpty {
                difference.isFolder = true
                changes.append(difference)
            }
            compare(source: index, destination: nil, relative: relative, at: at)
        case let .leftOut(reason):
            difference.action = .blocked(reason)
            blocked.append(difference)
        case .unreadable: break
        }
    }

    /// Only the destination has it.
    private mutating func delete(_ item: Item, _ relative: [String], _ at: [String]) {
        switch item.kind {
        case .file where !item.isLink:
            deletions.append(Difference(relative: relative, destination: at, there: item, action: .delete))
        case let .folder(index): compare(source: nil, destination: index, relative: relative, at: at)
        case .file, .leftOut, .unreadable: break
        }
    }

    private mutating func compare(_ mine: Item, _ theirs: Item, _ relative: [String], _ at: [String]) {
        var difference = Difference(relative: relative, destination: at, source: mine, there: theirs, action: .replace)
        func isBlocked(_ reason: String) -> Difference {
            var difference = difference
            difference.action = .blocked(reason)
            return difference
        }
        switch (mine.kind, theirs.kind) {
        case (.unreadable, _), (_, .unreadable), (.leftOut, .leftOut): return
        // Of the same name, except for letter case.
        case _ where mine.name != theirs.name: blocked.append(isBlocked(loc("In the other folder the name is “\(theirs.name)”")))
        case let (.leftOut(reason), _), let (_, .leftOut(reason)): blocked.append(isBlocked(reason))
        case (.file, .folder), (.folder, .file): blocked.append(isBlocked(loc("A file on one side, a folder on the other")))
        case let (.folder(here), .folder(there)): compare(source: here, destination: there, relative: relative, at: at)
        case let (.file(here), .file(there)):
            switch action(here, there) {
            case nil: unchanged += 1
            case .newerAtDestination?:
                difference.action = .newerAtDestination
                newer.append(difference)
            case let action?:
                difference.action = action
                changes.append(difference)
            }
        }
    }

    /// nil: the files count as the same.
    private func action(_ here: SyncFile, _ there: SyncFile) -> SyncAction? {
        /// How much later the source was changed; 0 when nobody can tell.
        var lead: TimeInterval = 0
        if !sizesOnly, let mine = here.modified, let theirs = there.modified { lead = mine.timeIntervalSince(theirs) }
        // Newer at the destination with the same size: it was sent without its date.
        guard here.size != there.size else { return lead > Self.tolerance ? .replace : nil }
        return lead < -Self.tolerance ? .newerAtDestination : .replace
    }
}
