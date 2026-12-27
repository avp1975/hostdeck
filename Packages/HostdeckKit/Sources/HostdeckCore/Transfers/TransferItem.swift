import Foundation
import Observation
import Synchronization

public enum TransferDirection: Sendable {
    case upload, download
    /// From one folder of the server to another (`TransferManager.paste`).
    case copy, move

    public var isPaste: Bool { self == .copy || self == .move }
}

public enum ConflictDecision: Sendable {
    case replace, skip, keepBoth
}

/// Something with the same name already exists at the destination. An upload or download asks only
/// about files (a folder with the same name is merged); a paste also about folders, which it never
/// merges or replaces (`canReplace`).
public struct ConflictQuestion: Sendable {
    /// The job that asks (`TransferJob.id`) and its title, for the prompt.
    public let jobID: UUID
    public let jobTitle: String
    public let direction: TransferDirection
    public let name: String
    public let existingSize: UInt64?
    public let existingModified: Date?
    public let incomingSize: UInt64?
    public let incomingModified: Date?
    /// How many more files of this job come after this one (for «Apply to All»).
    public let remaining: Int
    /// `.replace` is a possible answer: false when either of the two is a folder.
    public let canReplace: Bool

    public init(jobID: UUID, jobTitle: String, direction: TransferDirection, name: String,
                existingSize: UInt64?, existingModified: Date?,
                incomingSize: UInt64?, incomingModified: Date?, remaining: Int,
                canReplace: Bool = true) {
        self.jobID = jobID
        self.jobTitle = jobTitle
        self.direction = direction
        self.name = name
        self.existingSize = existingSize
        self.existingModified = existingModified
        self.incomingSize = incomingSize
        self.incomingModified = incomingModified
        self.remaining = remaining
        self.canReplace = canReplace
    }
}

/// The answer to a `ConflictQuestion`; `applyToAll` holds for the rest of that job only.
/// nil (instead of an answer) cancels the whole job.
public typealias ConflictAnswer = (decision: ConflictDecision, applyToAll: Bool)

/// What `TransferManager.download(_:toExactURL:ifExists:)` does with an item already at the URL.
public enum ExistingItemPolicy: Sendable {
    /// A file is replaced, a folder merged into.
    case replace
    /// Never touched: the download takes the next free name in that folder («name 2.ext»).
    case keepBoth
}

/// Finder-style free names: `a.txt` → `a 2.txt` → `a 3.txt`; `New Folder` → `New Folder 2`.
public enum UniqueName {
    public static func next(for name: String, existing: Set<String>) -> String {
        next(for: name) { existing.contains($0) }
    }

    /// `name` if it is free, else the first free numbered variant (from 2). The number goes
    /// before the last extension; a leading dot (`.htaccess`) is not an extension.
    public static func next(for name: String, isTaken: (String) -> Bool) -> String {
        guard isTaken(name) else { return name }
        let (base, ext) = split(name)
        return numbered(base, ext, isTaken)
    }

    /// The first free name for a copy next to the original: `a copy.txt`, `a copy 2.txt`, …
    static func copy(of name: String, isTaken: (String) -> Bool) -> String {
        let (base, ext) = split(name)
        let first = "\(base) copy\(ext)"
        return isTaken(first) ? numbered("\(base) copy", ext, isTaken) : first
    }

    private static func numbered(_ base: String, _ ext: String, _ isTaken: (String) -> Bool) -> String {
        var number = 2
        while isTaken("\(base) \(number)\(ext)") { number += 1 }
        return "\(base) \(number)\(ext)"
    }

    /// The name before its last extension, and that with its dot; a leading dot is part of the name.
    static func split(_ name: String) -> (base: String, ext: String) {
        guard let dot = name.lastIndex(of: "."), dot != name.startIndex, name.index(after: dot) != name.endIndex
        else { return (name, "") }
        return (String(name[..<dot]), String(name[dot...]))
    }
}

/// One upload, download or paste (a batch of items) and its progress, published on the main actor at
/// most ~10 times a second.
@MainActor @Observable
public final class TransferJob: Identifiable {
    public enum State: Equatable, Sendable {
        /// Folders are being expanded (sizes not known yet).
        case preparing
        case running
        /// The connection is lost: goes on by itself when the tab is connected again.
        case waiting
        case finished
        /// The whole job stopped (e.g. «Connection lost»).
        case failed(String)
        case cancelled
    }

    public let id = UUID()
    public let direction: TransferDirection
    /// «Uploading 3 objects to /var/www», «Downloading “site”».
    public let title: String
    public private(set) var state: State = .preparing
    public private(set) var totalBytes: UInt64 = 0
    public private(set) var doneBytes: UInt64 = 0
    /// Over the last 3 seconds; 0 during the first second.
    public private(set) var bytesPerSecond: Double = 0
    /// The file being transferred (the last one started, when several are).
    public private(set) var currentName: String?
    /// The size of what runs now is not known (a folder that the server copies itself, a rename):
    /// show a running bar instead of `doneBytes` of `totalBytes`.
    public private(set) var isIndeterminate = false
    /// A paste whose data travels through this Mac, as the server cannot copy by itself. Stays true
    /// once an item of the job went that way.
    public private(set) var goesThroughMac = false
    /// Files in the job (folders not counted); for a paste, the pasted items.
    public private(set) var fileCount = 0
    /// Files that are over: transferred, skipped or failed.
    public private(set) var doneFiles = 0
    /// Files that were really transferred (not skipped, not failed).
    public private(set) var transferredFiles = 0
    /// The job makes one of these folders like the other (`TransferManager.synchronize`).
    let folders: SyncFolders?
    public var isSync: Bool { folders != nil }
    /// Files that such a job has deleted at the destination.
    public private(set) var deletedFiles = 0
    /// When the job was created, and when it reached a final state (done, failed, cancelled).
    public let startedAt: Date
    public private(set) var finishedAt: Date?
    /// Files and folders that were not transferred, with the reason; `name` is the path inside
    /// the job (`site/css/a.css`).
    public var failures: [(name: String, message: String)] {
        remains.isEmpty ? reported : reported + remains.map { ($0.name, $0.message) }
    }
    private var reported: [(name: String, message: String)] = []
    /// What the job has left on the server and is still to be removed there.
    private var remains: [(id: UUID, name: String, message: String)] = []

    /// Downloaded files that could not have their names because the file on this Mac had changed since "Replace" was
    /// chosen; the message says what they are called.
    public private(set) var savedAside: [(name: String, message: String)] = []

    /// Why a file had to be sent from its start again ("Started over: …"); the latest one.
    public private(set) var notice: String?

    public var isActive: Bool { state == .preparing || state == .running || state == .waiting }

    /// Entries of `failures` left out by rule (a link to a folder, a special file or broken
    /// link): informational, the job is still complete without them.
    public var skipped: [(name: String, message: String)] {
        failures.filter { TransferPlanner.isRuleSkip($0.message) }
    }

    /// Entries of `failures` that really did not go through (errors).
    public var errors: [(name: String, message: String)] {
        failures.filter { !TransferPlanner.isRuleSkip($0.message) }
    }

    @ObservationIgnored let progress = TransferProgress()
    @ObservationIgnored var task: Task<Void, Never>?
    @ObservationIgnored private var ticker: Task<Void, Never>?
    /// The state to go back to once the wait for a connection is over.
    @ObservationIgnored private var stateBeforeWaiting: State = .preparing
    @ObservationIgnored private var runningSince: ContinuousClock.Instant?
    @ObservationIgnored private var samples: [(at: ContinuousClock.Instant, bytes: UInt64)] = []

    static let publishInterval: Duration = .milliseconds(100)
    static let speedWindow: Duration = .seconds(3)
    static let speedWarmUp: Duration = .seconds(1)

    @ObservationIgnored private let now: @Sendable () -> Date

    init(direction: TransferDirection, title: String, folders: SyncFolders? = nil, now: @escaping @Sendable () -> Date = { Date() }) {
        self.direction = direction
        self.title = title
        self.folders = folders
        self.now = now
        self.startedAt = now()
    }

    /// How the finished job reads: see `TransferVerdict`.
    public var verdict: TransferVerdict {
        TransferVerdict(errorCount: errors.count, transferredFiles: transferredFiles + deletedFiles)
    }

    /// Stops the job: transfers stop between blocks, streams are closed, partial files cleaned
    /// up; the state becomes `.cancelled`. Does nothing once the job is over.
    public func cancel() {
        stop(.cancelled)
    }

    /// Returns once the job is over (finished, failed or cancelled). Cancelling the caller does
    /// not cancel the job.
    public func waitUntilDone() async {
        await task?.value
    }

    func stop(_ reason: TransferProgress.Stop) {
        guard isActive else { return }
        progress.requestStop(reason)
        task?.cancel()
    }

    func startTicker() {
        ticker = Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                self.publish()
                do { try await Task.sleep(for: Self.publishInterval) } catch { return }
            }
        }
    }

    /// The plan is known: transfers begin.
    func markRunning() {
        if state == .waiting { stateBeforeWaiting = .running }
        guard state == .preparing else { return }
        run()
    }

    private func run() {
        state = .running
        runningSince = ContinuousClock.now
        samples = []
        publish()
    }

    /// The tab lost its connection. Nothing is measured while the job waits, its progress stays.
    func connectionLost() {
        guard state == .preparing || state == .running else { return }
        stateBeforeWaiting = state
        state = .waiting
        bytesPerSecond = 0
    }

    func connectionRestored() {
        guard state == .waiting else { return }
        if stateBeforeWaiting == .running { run() } else { state = .preparing }
    }

    func finish(_ state: State) {
        ticker?.cancel()
        ticker = nil
        publish()
        currentName = nil
        isIndeterminate = false
        bytesPerSecond = 0
        self.state = state
        finishedAt = now()
        task = nil
    }

    /// Adds to `failures` what turned out about the job's item `name`, also after its end.
    func report(_ name: String, _ message: String) {
        progress.fail(name, message)
        publish()
    }

    /// Says in `failures` that something of the job's item `name` is on the server, until `noteRemoved(id)`.
    func noteRemains(_ id: UUID, _ name: String, _ message: String) {
        remains.append((id, name, message))
    }

    func noteRemoved(_ id: UUID) {
        if remains.contains(where: { $0.id == id }) { remains.removeAll { $0.id == id } }
    }

    /// Copies the counters into the observed properties (only what changed).
    func publish() {
        let snapshot = progress.snapshot(failuresFrom: reported.count, savedAsideFrom: savedAside.count)
        let total = UInt64(max(snapshot.totalBytes, 0))
        let done = UInt64(max(snapshot.doneBytes, 0))
        if totalBytes != total { totalBytes = total }
        if doneBytes != done { doneBytes = done }
        if fileCount != snapshot.fileCount { fileCount = snapshot.fileCount }
        if doneFiles != snapshot.doneFiles { doneFiles = snapshot.doneFiles }
        if transferredFiles != snapshot.transferredFiles { transferredFiles = snapshot.transferredFiles }
        if deletedFiles != snapshot.deletedFiles { deletedFiles = snapshot.deletedFiles }
        if currentName != snapshot.currentName { currentName = snapshot.currentName }
        if isIndeterminate != snapshot.isIndeterminate { isIndeterminate = snapshot.isIndeterminate }
        if goesThroughMac != snapshot.goesThroughMac { goesThroughMac = snapshot.goesThroughMac }
        if notice != snapshot.notice { notice = snapshot.notice }
        if !snapshot.newFailures.isEmpty { reported.append(contentsOf: snapshot.newFailures) }
        if !snapshot.newSavedAside.isEmpty { savedAside.append(contentsOf: snapshot.newSavedAside) }
        updateSpeed(done)
    }

    private func updateSpeed(_ done: UInt64) {
        guard state == .running, let runningSince else { return }
        let now = ContinuousClock.now
        samples.append((now, done))
        // Keep the newest sample at least `speedWindow` old (the window's start), drop older ones.
        while samples.count > 1, now - samples[1].at >= Self.speedWindow { samples.removeFirst() }
        var speed = 0.0
        if now - runningSince >= Self.speedWarmUp, let first = samples.first, now > first.at, done >= first.bytes {
            speed = Double(done - first.bytes) / Self.seconds(now - first.at)
        }
        if bytesPerSecond != speed { bytesPerSecond = speed }
    }

    private static func seconds(_ d: Duration) -> Double {
        Double(d.components.seconds) + Double(d.components.attoseconds) / 1e18
    }
}

/// The counters of one job, updated from any thread by the transfer tasks and read by the
/// job's publisher.
final class TransferProgress: Sendable {
    enum Stop: Sendable, Equatable { case cancelled, connectionLost }

    struct Snapshot {
        var totalBytes: Int64
        var doneBytes: Int64
        var fileCount: Int
        var doneFiles: Int
        var transferredFiles: Int
        var deletedFiles: Int
        var currentName: String?
        var isIndeterminate: Bool
        var goesThroughMac: Bool
        var notice: String?
        var newFailures: [(name: String, message: String)]
        var newSavedAside: [(name: String, message: String)]
    }

    private struct State {
        var totalBytes: Int64 = 0
        var doneBytes: Int64 = 0
        var fileCount = 0
        var doneFiles = 0
        var transferredFiles = 0
        var deletedFiles = 0
        var nextFileID = 0
        var active: [(id: Int, name: String)] = []
        var failures: [(name: String, message: String)] = []
        var savedAside: [(name: String, message: String)] = []
        var stop: Stop?
        var isIndeterminate = false
        var goesThroughMac = false
        var notice: String?
        var peakUndrained = 0
    }

    private let state = Mutex(State())

    func snapshot(failuresFrom index: Int, savedAsideFrom asideIndex: Int = 0) -> Snapshot {
        state.withLock { s in
            Snapshot(totalBytes: s.totalBytes, doneBytes: s.doneBytes, fileCount: s.fileCount,
                     doneFiles: s.doneFiles, transferredFiles: s.transferredFiles, deletedFiles: s.deletedFiles,
                     currentName: s.active.last?.name,
                     isIndeterminate: s.isIndeterminate, goesThroughMac: s.goesThroughMac,
                     notice: s.notice, newFailures: Array(s.failures.dropFirst(index)),
                     newSavedAside: Array(s.savedAside.dropFirst(asideIndex)))
        }
    }

    func setPlan(totalBytes: UInt64, fileCount: Int, skipped: [(name: String, message: String)]) {
        state.withLock { s in
            s.totalBytes = Int64(clamping: totalBytes)
            s.fileCount = fileCount
            s.failures.append(contentsOf: skipped)
        }
    }

    var stop: Stop? { state.withLock { $0.stop } }

    /// The most child results the job loop has held at once without reading them (tests assert
    /// that finished results are drained while files are still being handed out).
    var peakUndrained: Int { state.withLock { $0.peakUndrained } }

    func noteUndrained(_ count: Int) {
        state.withLock { $0.peakUndrained = max($0.peakUndrained, count) }
    }

    /// The first reason wins (a drop during a cancel stays a cancel and vice versa).
    func requestStop(_ reason: Stop) {
        state.withLock { s in
            if s.stop == nil { s.stop = reason }
        }
    }

    func fail(_ name: String, _ message: String) {
        state.withLock { $0.failures.append((name, message)) }
    }

    func noteSavedAside(_ name: String, _ message: String) {
        state.withLock { $0.savedAside.append((name, message)) }
    }

    /// Fewer when a file goes on from an earlier position.
    func add(_ bytes: Int) {
        state.withLock { $0.doneBytes = $0.doneBytes.addingSaturated(Int64(bytes)) }
    }

    func setIndeterminate(_ value: Bool) {
        state.withLock { $0.isIndeterminate = value }
    }

    func noteGoesThroughMac() {
        state.withLock { $0.goesThroughMac = true }
    }

    func setNotice(_ text: String) {
        state.withLock { $0.notice = text }
    }

    /// The file turned out to have a different size than planned.
    func adjustTotal(_ delta: Int64) {
        state.withLock { $0.totalBytes = $0.totalBytes.addingSaturated(delta) }
    }

    func fileStarted(_ name: String) -> Int {
        state.withLock { s in
            s.nextFileID += 1
            s.active.append((s.nextFileID, name))
            return s.nextFileID
        }
    }

    /// The file is over (whatever the outcome): the total keeps only what was transferred,
    /// so `doneBytes == totalBytes` once every file is over (unless the sizes did not fit in a number).
    func fileEnded(_ id: Int, planned: Int64, transferred: Int64) {
        state.withLock { s in
            s.active.removeAll { $0.id == id }
            s.doneFiles += 1
            s.totalBytes = s.totalBytes.addingSaturated(transferred - planned)
        }
    }

    /// The file went through completely.
    func fileTransferred() {
        state.withLock { $0.transferredFiles += 1 }
    }

    func fileDeleted() {
        state.withLock { $0.deletedFiles += 1 }
    }

    /// A file that is not transferred at all (skipped, or its folder failed).
    func skipFile(planned: Int64) {
        state.withLock { s in
            s.doneFiles += 1
            s.totalBytes = s.totalBytes.addingSaturated(-planned)
        }
    }
}

/// The honest outcome of a job that was not cancelled or failed as a whole: errors with
/// nothing transferred is a failure, not «Done».
public enum TransferVerdict: Sendable, Equatable {
    case done, partial, failed

    public init(errorCount: Int, transferredFiles: Int) {
        if errorCount == 0 { self = .done }
        else if transferredFiles > 0 { self = .partial }
        else { self = .failed }
    }
}
