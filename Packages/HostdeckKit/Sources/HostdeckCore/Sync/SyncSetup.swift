import Foundation
import Observation

/// The window for synchronizing two folders, without its looks: the folders, the comparison of them, what is chosen in
/// it, the question before something is deleted, and the start.
///
/// It compares by itself, and again whenever a folder, the direction or the skip text changes. Only what was compared
/// last, with exactly what the window says, can be started, and only once. Every comparison begins with deleting off.
@MainActor @Observable
public final class SyncSetup {
    /// The tab and its server at one moment.
    public struct Place: Equatable, Sendable {
        let isOpen: Bool, isConnected: Bool
        let serverNumber: Int
        let serverHome: String?
        let isBusy: Bool

        /// `serverNumber`: `TransferManager.serverNumber`. `serverHome`: the home folder of the account, if it is known.
        /// `isBusy`: another synchronization that is not over has to do with these folders.
        public init(isOpen: Bool, isConnected: Bool, serverNumber: Int, serverHome: String?, isBusy: Bool) {
            self.isOpen = isOpen
            self.isConnected = isConnected
            self.serverNumber = serverNumber
            self.serverHome = serverHome
            self.isBusy = isBusy
        }
    }

    public struct Actions {
        public typealias Compare = @MainActor (SyncFolders, SkipRules, @escaping @MainActor (Int) -> Void)
            async throws(RemoteError) -> FolderComparison

        /// nil: the folder on the Mac is not chosen yet.
        let place: @MainActor (SyncFolders?) -> Place
        let compare: Compare
        let canSynchronize: @MainActor (FolderComparison) -> Bool
        let storedSpelling: @MainActor (String) async -> String?
        let remembered: @MainActor (String) -> (mac: String, skip: String)?
        let start: @MainActor (SyncDraft, String) -> Void
        let pause: @MainActor () async -> Void

        /// `storedSpelling`: a folder of the server that is not there under its name, as the server spells it.
        /// `remembered`: what was last used with a folder of the server (`SyncPairs`). `start` also gets the skip text.
        /// `pause`: before what is being typed is compared.
        public init(place: @escaping @MainActor (SyncFolders?) -> Place, compare: @escaping Compare,
                    canSynchronize: @escaping @MainActor (FolderComparison) -> Bool,
                    storedSpelling: @escaping @MainActor (String) async -> String?,
                    remembered: @escaping @MainActor (String) -> (mac: String, skip: String)?,
                    start: @escaping @MainActor (SyncDraft, String) -> Void,
                    pause: @escaping @MainActor () async -> Void = { try? await Task.sleep(for: .milliseconds(600)) }) {
            self.place = place
            self.compare = compare
            self.canSynchronize = canSynchronize
            self.storedSpelling = storedSpelling
            self.remembered = remembered
            self.start = start
            self.pause = pause
        }
    }

    public enum Phase: Equatable, Sendable {
        /// The folder on the Mac is not chosen yet.
        case noFolder
        /// Another synchronization has to do with these folders. When it is over, they are compared.
        case busy
        case comparing
        /// There is no comparison, for this reason.
        case failed(String)
        /// `draft` is there.
        case compared
    }

    /// The place of an entry in the comparison.
    public struct Line: Identifiable, Sendable {
        public let id: Int
    }

    /// Asked before something is deleted.
    public struct Question: Equatable, Sendable {
        public let title: String, message: String
        /// Of the button that says yes.
        public let action: String
    }

    public let serverName: String
    public private(set) var direction = SyncDirection.toServer { didSet { updateFolders() } }
    public private(set) var mac: URL? { didSet { updateFolders() } }
    public private(set) var server: String { didSet { updateFolders() } }
    /// Kept, as it looks up where links lead, and the window asks for `place` again and again.
    private var folders: SyncFolders?
    public private(set) var skip = SkipRules.standard

    public private(set) var phase = Phase.noFolder
    /// So far, by the comparison that runs.
    public private(set) var foldersRead = 0
    public private(set) var draft: SyncDraft?
    /// What is in the list. It does not change with what is chosen.
    public private(set) var lines: [Line] = []
    /// Another one for every `draft` that comes of a comparison.
    public private(set) var comparisonNumber = 0
    /// Something else is typed than what was compared.
    public private(set) var isOutdated = false
    public private(set) var question: Question?
    /// It was started, or there is nothing left to do it with: the window closes.
    public private(set) var isOver = false

    @ObservationIgnored private let actions: Actions
    @ObservationIgnored private let serverNumber: Int
    /// What comes of a comparison with an earlier number is not wanted any more.
    @ObservationIgnored private var generation = 0
    @ObservationIgnored private var hasBegun = false
    /// The person chose the folder on the Mac: it is not what was used before.
    @ObservationIgnored private var isMacChosen = false
    @ObservationIgnored private var isSkipTyped = false
    /// The folder of the server whose remembered names are in `skip`, but for those that were taken out since.
    @ObservationIgnored private var skipIsFrom: [ExactText]?
    @ObservationIgnored private var comparing: Task<Void, Never>?
    @ObservationIgnored private var waiting: Task<Void, Never>?

    /// `server`: the folder of the server, a whole path.
    public init(server: String, serverName: String, actions: Actions) {
        self.server = server
        self.serverName = serverName
        self.actions = actions
        serverNumber = actions.place(nil).serverNumber
        recall()
    }

    /// The window is there. The first comparison starts if both folders are known.
    public func begin() {
        guard !hasBegun else { return }
        hasBegun = true
        compare()
    }

    /// The window is gone.
    public func close() {
        isOver = true
        question = nil
        abandon()
    }

    // MARK: The tab

    /// Changes whenever `update` has something to look at.
    public var place: Place { actions.place(folders) }

    private func updateFolders() { folders = mac.map { SyncFolders(direction: direction, mac: $0, server: server) } }

    /// The tab has changed.
    public func update() {
        guard !isOver else { return }
        let place = place
        guard isSameServer(place) else { return close() }
        if draft != nil, draft?.serverHome != place.serverHome { draft?.serverHome = place.serverHome }
        if place.isBusy {
            guard phase != .busy else { return }
            abandon()
            phase = .busy
        } else if phase == .busy {
            compare()
        } else if phase == .comparing, !place.isConnected {
            fail(RemoteError.connectionLost.userMessage)
        }
    }

    private func isSameServer(_ place: Place) -> Bool {
        place.isOpen && place.serverNumber == serverNumber && draft.map { actions.canSynchronize($0.comparison) } != false
    }

    // MARK: What is to be compared

    private var canChange: Bool { !isOver && question == nil }

    public func choose(direction: SyncDirection) {
        guard canChange, direction != self.direction else { return }
        self.direction = direction
        compare()
    }

    public func choose(mac: URL) {
        guard canChange else { return }
        self.mac = mac
        isMacChosen = true
        recallSkip()
        compare()
    }

    /// `server`: a whole path (`serverFolder(typed:)`).
    public func choose(server: String) {
        guard canChange else { return }
        self.server = server
        recall()
        compare()
    }

    /// What a person has typed for the folder of the server: a whole path, `~/…` or one relative to the folder there is.
    public func serverFolder(typed: String) -> String? {
        RemotePath.resolve(typed, relativeTo: server, home: place.serverHome)
    }

    /// What was used with this folder of the server before. A folder on the Mac that the person chose stays, and so does
    /// what they typed.
    private func recall() {
        guard !isMacChosen else { return recallSkip() }
        mac = actions.remembered(server).map { URL(filePath: $0.mac, directoryHint: .isDirectory) }
        if mac == nil, !isSkipTyped { skip = SkipRules.standard }
        recallSkip()
    }

    /// What was skipped when these two folders were used together. These names keep files from being deleted, so
    /// text that was typed gets those it does not have. That is done once: they may be taken out again.
    private func recallSkip() {
        let folder = RemotePath.names(in: server).map(ExactText.init)
        if skipIsFrom != folder { skipIsFrom = nil }
        guard skipIsFrom == nil, let mac, let pair = actions.remembered(server),
              RemotePath.names(in: pair.mac) == RemotePath.names(in: mac.path(percentEncoded: false)) else { return }
        skip = isSkipTyped ? SkipRules.text(skip, adding: pair.skip) : pair.skip
        skipIsFrom = folder
    }

    /// Compares after a pause, so that not every letter does.
    public func type(skip: String) {
        guard canChange, skip != self.skip else { return }
        self.skip = skip
        isSkipTyped = true
        guard phase != .noFolder, phase != .busy else { return }
        isOutdated = true
        comparing?.cancel()
        comparing = nil
        generation += 1
        waiting?.cancel()
        waiting = Task { [pause = actions.pause] in
            await pause()
            if !Task.isCancelled { compare() }
        }
    }

    /// Return in the skip field: no pause.
    public func compareNow() {
        if canChange, isOutdated { compare() }
    }

    // MARK: Comparing

    /// Ends the comparison and forgets the last one.
    private func abandon() {
        generation += 1
        comparing?.cancel()
        comparing = nil
        waiting?.cancel()
        waiting = nil
        draft = nil
        lines = []
        question = nil
        isOutdated = false
        foldersRead = 0
    }

    private func fail(_ message: String) {
        abandon()
        phase = .failed(message)
    }

    private func compare() {
        guard !isOver else { return }
        abandon()
        guard let folders else { return phase = .noFolder }
        let place = place
        guard isSameServer(place) else { return close() }
        if place.isBusy { return phase = .busy }
        guard place.isConnected else { return fail(RemoteError.connectionLost.userMessage) }
        phase = .comparing
        let number = generation, rules = SkipRules(skip), compare = actions.compare
        comparing = Task {
            let result: Result<FolderComparison, RemoteError>
            do throws(RemoteError) {
                result = .success(try await compare(folders, rules) { count in
                    if number == self.generation { self.foldersRead = count }
                })
            } catch {
                result = .failure(error)
            }
            var spelling: String?
            if number == generation, case .failure(.notFound) = result {
                spelling = await actions.storedSpelling(folders.server)
            }
            guard number == generation else { return }
            comparing = nil
            finish(result, folders, spelling)
        }
    }

    private func finish(_ result: Result<FolderComparison, RemoteError>, _ folders: SyncFolders, _ spelling: String?) {
        switch result {
        case .success(let comparison):
            draft = SyncDraft(comparison: comparison, mac: folders.mac, server: folders.server, serverName: serverName,
                              serverHome: place.serverHome)
            comparisonNumber += 1
            phase = .compared
            listLines()
        case .failure(.notFound):
            if let spelling, ExactText(spelling) != ExactText(folders.server) {
                server = spelling
                // Under this name it may be known from before.
                if actions.remembered(spelling) != nil { recall() }
                return compare()
            }
            fail(RemoteError.notFound(path: folders.server).userMessage)
        case .failure(.cancelled):
            fail(Self.stopped)
        case .failure(let error):
            fail(error.userMessage)
        }
        // The tab may have changed meanwhile.
        update()
    }

    private static var stopped: String { loc("The comparison was stopped.") }

    /// The person does not want to wait.
    public func stop() {
        if phase == .comparing { fail(Self.stopped) }
    }

    public var canCompareAgain: Bool {
        guard canChange, case .failed = phase else { return false }
        return place.isConnected
    }

    public func compareAgain() {
        if canCompareAgain { compare() }
    }

    // MARK: What is chosen

    /// nil: the list has changed since.
    public func entry(_ id: Line.ID) -> SyncEntry? {
        guard let entries = draft?.comparison.entries, entries.indices.contains(id) else { return nil }
        return entries[id]
    }

    private func listLines() { lines = draft?.shown.map { Line(id: $0.id) } ?? [] }

    /// What is chosen can be changed.
    public var canChoose: Bool { canChange && draft != nil && !isOutdated }

    public func setDeletes(_ on: Bool) {
        guard canChoose, draft?.deletes != on else { return }
        draft?.deletes = on
        listLines()
    }

    public func setChosen(_ id: Line.ID, _ on: Bool) {
        if canChoose { draft?.setChosen(id, on) }
    }

    /// The other way round.
    public func toggle(_ id: Line.ID) {
        if let draft { setChosen(id, !draft.chosen.contains(id)) }
    }

    // MARK: The start

    public var canRun: Bool {
        guard canChoose, let draft, draft.canRun else { return false }
        let place = place
        return isSameServer(place) && place.isConnected && !place.isBusy
    }

    /// Why nothing can be started now although the folders are compared.
    public var obstacle: String? {
        phase == .compared && !place.isConnected ? loc("There is no connection to the server.") : nil
    }

    /// Asks first when something is to be deleted.
    public func run() {
        guard canChange else { return }
        // The window may not have been told yet.
        update()
        guard canRun, let draft else { return }
        if draft.needsConfirmation {
            let (title, message) = draft.confirmation
            question = Question(title: title, message: message, action: draft.confirmationAction)
        } else {
            start(draft)
        }
    }

    public func answer(_ yes: Bool) {
        guard question != nil else { return }
        question = nil
        update()
        guard yes, canRun, let draft else { return }
        start(draft)
    }

    private func start(_ draft: SyncDraft) {
        isOver = true
        actions.start(draft, skip)
    }
}
