import Foundation
import Synchronization

/// Which of the two folders is the source.
public enum SyncDirection: String, Sendable { case toServer, toMac }

public enum SyncSide: Sendable { case mac, server }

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
    /// The items as they were compared; nil where there is none. When `listed` is a link, or the listing does not tell
    /// the size, `behind` is what the server says of the file itself.
    let onMac: LocalItemAttributes?
    let listed: RemoteItem?, behind: RemoteItem?
}

/// What has to be done so that the files of one folder are in the other one, too.
public struct FolderComparison: Sendable {
    public typealias Unreadable = (side: SyncSide, name: String, message: String, kind: UnreadableKind)
    public enum UnreadableKind: Sendable {
        case unread
        /// A folder that was read, but may have more names that begin with a dot.
        case hiddenNames
    }

    public let direction: SyncDirection
    /// Files that are newer at the destination first, then what is blocked, then the rest in Finder order, and
    /// deletions last.
    public let entries: [SyncEntry]
    /// Files that are the same on both sides.
    public let unchanged: Int
    /// What could not be read, or not in full. Nothing in it is ever deleted.
    public let unreadable: [Unreadable]
    /// What the source has, but is never sent: links to folders, and what is not a file. Something of the same name at
    /// the destination stays as it is.
    public let leftOut: [(name: String, message: String)]
    /// The server gives no exact dates.
    public let comparesSizesOnly: Bool
    /// No file was found in the source: deleting would take everything.
    public let sourceIsEmpty: Bool

    /// What was compared, and over which connection of which tab: nothing else may be changed because of it.
    struct Origin: Sendable {
        var tab: UUID
        var connection: Int
        var mac: URL
        var server: String
    }
    var origin: Origin?

    /// The compared folder of the server and the home folder of the account, without links in their paths; nil when the
    /// server did not say. Only there when files on the server may be deleted.
    var resolvedServer: String?, resolvedHome: String?

    /// Reads both folders and compares them. `listsSeveral`: the server lists many folders at once at no cost.
    /// `localPaths`: knows the files on the Mac that downloads of the app have not finished. They are left out, and so is
    /// what has the name of one on the server.
    /// `progress` gets the number of folders read so far on both sides, in rising order. It is called under a lock that
    /// both sides need, so it must return at once.
    ///
    /// Throws when one of the two folders cannot be read at all, and when the connection is lost: a source that only
    /// seems to be empty would mean that everything at the destination is to be deleted.
    @concurrent
    static func compare(mac: URL, server: String, direction: SyncDirection, skip: SkipRules, local: LocalFileSystem,
                        fs: RemoteFolders, listsSeveral: Bool, localPaths: LocalPathRegistry? = nil,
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
                    return (true, .success(try FolderScan.mac(mac, skip: skip, local: local, localPaths: localPaths, onFolder: onFolder)))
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
            var mac: FolderScan?, server: FolderScan?
            for await (isMac, scan) in group {
                switch scan {
                case let .success(scan): if isMac { mac = scan } else { server = scan }
                case let .failure(error):
                    group.cancelAll()
                    return Result<(mac: FolderScan?, server: FolderScan?), RemoteError>.failure(error)
                }
            }
            return .success((mac, server))
        }
        guard case let (macScan?, serverScan?) = try scans.get(), !Task.isCancelled else { throw .cancelled }
        // Only the listings have shown whether their dates are exact.
        let hasNoDates = serverScan.files.contains { _ in true } && !serverScan.files.contains { $0.modified != nil }
        let sizesOnly = !fs.listsExactDates || hasNoDates
        let (source, destination) = direction == .toServer ? (macScan, serverScan) : (serverScan, macScan)
        var comparer = FolderComparer(source: source, destination: destination, direction: direction, sizesOnly: sizesOnly,
                                      distinguishesCase: local.distinguishesCase(mac))
        comparer.compare(source: 0, destination: 0, relative: [], at: [], deletes: .yes)
        let kept = comparer.keptDotNames.map {
            (name: source.title(source.folders[$0].relative),
             message: loc("The server may hide files whose names begin with a dot, so they are not deleted here."))
        }
        let sourceSide = direction == .toServer ? SyncSide.mac : .server
        return FolderComparison(
            direction: direction, entries: comparer.entries, unchanged: comparer.unchanged,
            unreadable: (macScan.unreadable.map { (.mac, $0.name, $0.message, .unread) }
                + serverScan.unreadable.map { (.server, $0.name, $0.message, .unread) }
                + kept.map { (sourceSide, $0.name, $0.message, .hiddenNames) })
                .sorted { TransferPlanner.finderOrder($0.name, $1.name) },
            leftOut: source.leftOut.sorted { TransferPlanner.finderOrder($0.name, $1.name) },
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
    /// The folders of the source for which a file was kept because its name, or that of a folder it is in, begins with
    /// a dot.
    private(set) var keptDotNames: Set<Int> = []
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
    /// as the source and the destination spell it. What `deletes` says holds for everything in it, however deep.
    mutating func compare(source here: Int?, destination there: Int?, relative: [String], at: [String], deletes: Deletes) {
        let mine = here.map { source.folders[$0] }, theirs = there.map { destination.folders[$0] }
        // Without everything that is on one side, nothing can be said about the other one.
        guard let sent = mine.map(\.items) ?? [], let present = theirs.map(\.items) ?? [] else { return }
        // What seems to be on one side only may be what is missing in the listing of the other one.
        let isIncomplete = mine?.isIncomplete == true || theirs?.isIncomplete == true
        let place = Place(relative: relative, at: at, deletes: isIncomplete ? .no : deletes,
                          mayHideDotNames: mine?.mayHideDotNames == true ? here : nil)
        // Everything that some disk or server could take for one name, whichever side it is on.
        for (mine, theirs) in Self.groups(sent, present, by: LocalPathRegistry.fold) {
            if distinguishesCase {
                compareExactly(mine, theirs, place)
            } else if mine.count > 1 || theirs.count > 1 {
                block(mine, theirs, place)
            } else {
                compare(mine.first, theirs.first, place)
            }
        }
    }

    private struct Place {
        var relative: [String], at: [String]
        var deletes: Deletes
        /// The folder of the source, if it may have more names that begin with a dot.
        var mayHideDotNames: Int?

        /// For something of this name that only the destination has.
        func deletes(_ name: String) -> Deletes {
            guard case .yes = deletes, let mayHideDotNames, name.utf8.first == UInt8(ascii: ".") else { return deletes }
            return .hidden(mayHideDotNames)
        }
    }

    /// Whether files that only the destination has are deleted.
    enum Deletes {
        case yes, no
        /// No: this folder of the source may have them after all.
        case hidden(Int)
    }

    /// The items of both sides that have the same `key`, in Finder order.
    private static func groups(_ mine: [Item], _ theirs: [Item],
                               by key: (String) -> String) -> [(mine: [Item], theirs: [Item])] {
        var names: [String: (mine: [Item], theirs: [Item])] = [:]
        for item in mine { names[key(item.name), default: ([], [])].mine.append(item) }
        for item in theirs { names[key(item.name), default: ([], [])].theirs.append(item) }
        guard names.count > 1 else { return Array(names.values) }
        return names.values.map { (name: ($0.mine.first ?? $0.theirs[0]).name, items: $0) }.sorted { a, b in
            switch a.name.localizedStandardCompare(b.name) {
            case .orderedAscending: true
            case .orderedDescending: false
            case .orderedSame: a.name.utf8.lexicographicallyPrecedes(b.name.utf8)
            }
        }.map(\.items)
    }

    /// Items whose names differ in letter case at most, on a disk of the Mac that keeps case apart. The server may not:
    /// there `readme`, just sent, and `README`, which the source does not have, can be one file. So a name at the
    /// destination that has no exact counterpart is not deleted when the source has it in another case.
    private mutating func compareExactly(_ mine: [Item], _ theirs: [Item], _ place: Place) {
        var added: [Item] = [], gone: [Item] = []
        // `String` takes the spellings of a letter for one, as every disk of a Mac does.
        for (here, there) in Self.groups(mine, theirs, by: { $0 }) {
            if here.count > 1 || there.count > 1 {
                block(here, there, place)
            } else if there.isEmpty {
                added += here
            } else if here.isEmpty {
                gone += there
            } else {
                compare(here.first, there.first, place)
            }
        }
        guard let known = mine.first, let other = gone.first else {
            for item in added { compare(item, nil, place) }
            for item in gone { compare(nil, item, place) }
            return
        }
        for index in 0..<max(added.count, gone.count) {
            let here = index < added.count ? added[index] : nil, there = index < gone.count ? gone[index] : nil
            block(here, there, place, Self.renamed(here == nil ? known : other))
        }
    }

    /// The reason to block an item that has the name of `other` except for letter case.
    private static func renamed(_ other: Item) -> String { loc("In the other folder the name is “\(other.name)”") }

    /// Several items of a folder that would be one on the Mac. Those that are spelled alike are shown together.
    private mutating func block(_ mine: [Item], _ theirs: [Item], _ place: Place) {
        let reason = loc("The Mac takes this name and another one here for the same")
        var rest = theirs
        for item in mine {
            let alike = rest.firstIndex { ExactText($0.name) == ExactText(item.name) }.map { rest.remove(at: $0) }
            block(item, alike, place, reason)
        }
        for item in rest { block(nil, item, place, reason) }
    }

    /// Only files and folders become entries: the others are never sent or deleted, and `leftOut` and `unreadable` name
    /// them.
    private mutating func block(_ mine: Item?, _ theirs: Item?, _ place: Place, _ reason: String) {
        let mine = mine?.isFileOrFolder == true ? mine : nil, theirs = theirs?.isFileOrFolder == true ? theirs : nil
        guard let name = mine?.name ?? theirs?.name else { return }
        blocked.append(Difference(relative: place.relative + [name], destination: place.at + [theirs?.name ?? name],
                                  source: mine, there: theirs, action: .blocked(reason)))
    }

    private mutating func compare(_ mine: Item?, _ theirs: Item?, _ place: Place) {
        guard let name = mine?.name ?? theirs?.name else { return }
        let relative = place.relative + [name], at = place.at + [theirs?.name ?? name]
        var difference = Difference(relative: relative, destination: at, source: mine, there: theirs, action: .replace)
        switch (mine?.kind, theirs?.kind) {
        case (.unreadable, _), (_, .unreadable), (.leftOut, _), (nil, .leftOut), (nil, nil): break
        // Only the source has it.
        case (.file, nil):
            difference.action = .add
            changes.append(difference)
        case let (.folder(index), nil):
            if source.folders[index].isEmpty {
                difference.isFolder = true
                difference.action = .add
                changes.append(difference)
            }
            compare(source: index, destination: nil, relative: relative, at: at, deletes: place.deletes)
        // Only the destination has it.
        case (nil, .file):
            guard theirs?.isLink == false else { return }
            switch place.deletes(name) {
            case .yes:
                difference.action = .delete
                deletions.append(difference)
            case .no: break
            case let .hidden(folder): keptDotNames.insert(folder)
            }
        case let (nil, .folder(index)):
            compare(source: nil, destination: index, relative: relative, at: at, deletes: place.deletes(name))
        // Both have it, perhaps in another letter case.
        case _ where mine?.name != theirs?.name:
            if let theirs { block(mine, theirs, place, Self.renamed(theirs)) }
        case let (_, .leftOut(reason)):
            difference.action = .blocked(reason)
            blocked.append(difference)
        case (.file, .folder), (.folder, .file):
            block(mine, theirs, place, loc("A file on one side, a folder on the other"))
        case let (.folder(here), .folder(there)):
            compare(source: here, destination: there, relative: relative, at: at, deletes: place.deletes)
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
