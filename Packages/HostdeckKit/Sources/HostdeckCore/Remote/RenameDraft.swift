import Foundation

/// What a person has typed to rename several items. The texts of all three ways are kept, so that looking at another
/// way loses nothing.
public struct RenameInput: Sendable {
    public enum Mode: Hashable, Sendable, CaseIterable { case replace, add, number }
    /// A field that does not hold a number it can take.
    public enum Mistake: Equatable, Sendable { case start, digits }

    private static let starts = 0...999_999_999
    private static let digitCounts = 1...20

    public var mode = Mode.replace
    public var find = ""
    public var replacement = ""
    public var addedText = ""
    public var position = RenameRule.Position.before
    public var numberedName = ""
    public var start = "1"
    public var digits = "3"

    public init() {}

    public var mistake: Mistake? {
        guard mode == .number else { return nil }
        if Self.number(start, in: Self.starts) == nil { return .start }
        return Self.number(digits, in: Self.digitCounts) == nil ? .digits : nil
    }

    /// Changes nothing while there is a `mistake`.
    var rule: RenameRule {
        switch mode {
        case .replace: return .replace(find: find, with: replacement)
        case .add: return .add(addedText, position: position)
        case .number:
            guard let start = Self.number(start, in: Self.starts),
                  let digits = Self.number(digits, in: Self.digitCounts) else { return .replace(find: "", with: "") }
            return .number(name: numberedName, start: start, digits: digits)
        }
    }

    private static func number(_ text: String, in range: ClosedRange<Int>) -> Int? {
        Int(text.trimmingCharacters(in: .whitespaces)).flatMap { range.contains($0) ? $0 : nil }
    }
}

/// A rename of several items while it is being prepared: what is typed, the new names it gives in the folder as it is
/// now, and whether they can be given.
public struct RenameDraft: Sendable {
    /// Why the items cannot be renamed now.
    public enum Obstacle: Equatable, Sendable {
        case tabClosed, notConnected, otherFolder
        /// So many of the items are not in the folder any more.
        case gone(Int)
        case mistake(RenameInput.Mistake)
        /// So many names cannot be given.
        case problems(Int)
        case nothingChanges
    }

    /// The tab at one moment. Two are equal when nothing has happened between them; the items are not compared.
    public struct Place: Equatable, Sendable {
        let isOpen: Bool
        let isConnected: Bool
        let path: String
        let items: [RemoteItem]
        let listing: Int

        /// `items`: everything in the folder, hidden items too; `listing` is another number for every new list.
        public init(isOpen: Bool, isConnected: Bool, path: String, items: [RemoteItem], listing: Int) {
            self.isOpen = isOpen
            self.isConnected = isConnected
            self.path = path
            self.items = items
            self.listing = listing
        }

        public static func == (a: Place, b: Place) -> Bool {
            a.isOpen == b.isOpen && a.isConnected == b.isConnected && a.listing == b.listing
                && ExactText(a.path) == ExactText(b.path)
        }
    }

    public var input = RenameInput() {
        didSet { plan = RenamePlan(items: items, folder: place.items, rule: input.rule) }
    }
    public private(set) var plan: RenamePlan

    /// The path of the folder that the items are in.
    private let folder: ExactText
    /// As the folder has them now; one that is gone, as it was.
    private var items: [RemoteItem]
    private var gone: Set<RemoteItem.ID> = []
    private var place: Place

    /// `items`, in the order of the list, are in the folder that `place` shows.
    public init(items: [RemoteItem], place: Place) {
        self.items = items
        self.place = place
        folder = ExactText(place.path)
        plan = RenamePlan(items: items, folder: place.items, rule: input.rule)
        update(place)
    }

    /// While the tab shows another folder, the plan stays as it is.
    public mutating func update(_ place: Place) {
        let isHere = ExactText(place.path) == folder
        self.place = isHere ? place : Place(isOpen: place.isOpen, isConnected: place.isConnected, path: place.path,
                                            items: self.place.items, listing: place.listing)
        guard isHere else { return }
        let selected = Set(items.map(\.id))
        let present = Dictionary(place.items.lazy.filter { selected.contains($0.id) }.map { ($0.id, $0) }) { first, _ in first }
        items = items.map { present[$0.id] ?? $0 }
        gone = selected.subtracting(present.keys)
        plan = RenamePlan(items: items, folder: place.items, rule: input.rule)
    }

    public var obstacle: Obstacle? {
        if !place.isOpen { return .tabClosed }
        if !place.isConnected { return .notConnected }
        if ExactText(place.path) != folder { return .otherFolder }
        if !gone.isEmpty { return .gone(gone.count) }
        if let mistake = input.mistake { return .mistake(mistake) }
        if plan.problemCount > 0 { return .problems(plan.problemCount) }
        return plan.changedCount == 0 ? .nothingChanges : nil
    }

    public var canRename: Bool { obstacle == nil }
    /// Something is wrong, and not only nothing typed yet.
    public var isBlocked: Bool { obstacle != nil && obstacle != .nothingChanges }

    /// How many names change, or why the items cannot be renamed.
    public var status: String {
        switch obstacle {
        case nil, .nothingChanges: loc("\(plan.changedCount) of \(plan.rows.count) names change")
        case .tabClosed: loc("The tab is closed.")
        case .notConnected: loc("There is no connection to the server.")
        case .otherFolder: loc("The tab shows another folder now.")
        case .gone(let count): loc("\(count) items are no longer in the folder")
        case .mistake(.start): loc("The first number must be from 0 to 999999999")
        case .mistake(.digits): loc("The number of digits must be from 1 to 20")
        case .problems(let count): loc("\(count) names cannot be used")
        }
    }

    /// What is wrong with the item of `row`.
    public func note(for row: RenamePlan.Row) -> String? {
        gone.contains(row.id) ? loc("No longer in the folder") : row.problem?.message
    }
}

extension RenamePlan.Problem {
    public var message: String {
        switch self {
        case .taken: loc("Already in the folder")
        case .repeated: loc("Two items would get this name")
        case .empty: loc("A name cannot be empty")
        case .slash: loc("A name cannot contain /")
        case .reserved: loc("The names “.” and “..” are reserved by the system.")
        case .tooLong: loc("The name is too long")
        }
    }
}

/// What to say after a rename of several items that did not rename all of them.
public struct RenameSummary: Equatable, Sendable {
    public struct Failure: Equatable, Sendable {
        /// The name before the rename.
        public let name: String
        public let message: String
    }

    /// "Renamed 46 of 48 items"
    public let title: String
    /// Why the rename ended early, and what became of the items it did not get to. Empty if it did not.
    public let ending: String
    /// Stands above `failures`; empty without any.
    public let failuresTitle: String
    /// In the order of the list.
    public let failures: [Failure]

    /// nil when every name that was to change has changed.
    public init?(plan: RenamePlan, result: RenameResult) {
        let total = plan.changedCount, renamed = result.renamed.count, failed = result.failures.count
        guard renamed < total else { return nil }
        title = loc("Renamed \(renamed) of \(total) items")

        let places = Dictionary(plan.rows.enumerated().map { (ExactText($1.item.name), $0) }) { first, _ in first }
        failures = result.failures
            .map { (place: places[ExactText($0.name)] ?? .max, failure: Failure(name: $0.name, message: $0.message)) }
            .sorted { $0.place < $1.place }
            .map(\.failure)
        if failures.isEmpty {
            failuresTitle = ""
        } else if !result.failedKeepNames {
            failuresTitle = loc("Items with problems:")
        } else {
            failuresTitle = failed == 1 ? loc("This item keeps its old name:") : loc("These items keep their old names:")
        }

        let left = max(0, total - renamed - failed)
        var sentences: [String] = []
        if result.connectionLost {
            sentences.append(loc("The connection was lost."))
        } else if left > 0 {
            sentences.append(loc("The renaming was stopped."))
        }
        if left > 0 {
            sentences.append(failed == 0 ? loc("\(left) items keep their old names.") : loc("\(left) more items keep their old names."))
        }
        ending = sentences.joined(separator: " ")
    }
}
