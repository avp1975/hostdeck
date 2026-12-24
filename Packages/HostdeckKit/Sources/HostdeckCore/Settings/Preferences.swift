import Foundation
import Observation

/// What to do when a transfer meets an existing file. `.ask` shows the conflict prompt.
public enum ConflictAction: String, CaseIterable, Sendable {
    case ask, replace, keepBoth, skip

    /// The decision applied without asking; nil for `.ask`.
    public var decision: ConflictDecision? {
        switch self {
        case .ask: nil
        case .replace: .replace
        case .keepBoth: .keepBoth
        case .skip: .skip
        }
    }
}

/// User settings, written to `UserDefaults` as soon as they change.
@MainActor @Observable
public final class Preferences {
    public static let terminalFontSizeRange: ClosedRange<Double> = 9...24
    public static let maxParallelTransfersRange: ClosedRange<Int> = 1...10
    private static let defaultTerminalFontSize = 12.0
    private static let defaultMaxParallelTransfers = 3

    @ObservationIgnored private let defaults: UserDefaults

    /// The look of every window; `.system` follows macOS.
    public var appearance: AppAppearance {
        didSet { defaults.set(appearance.rawValue, forKey: Key.appearance) }
    }
    public var showHiddenFiles: Bool {
        didSet { defaults.set(showHiddenFiles, forKey: Key.showHiddenFiles) }
    }
    /// What happens when a download meets an existing local file.
    public var conflictActionDownload: ConflictAction {
        didSet { defaults.set(conflictActionDownload.rawValue, forKey: Key.conflictActionDownload) }
    }
    /// What happens when an upload meets an existing remote file.
    public var conflictActionUpload: ConflictAction {
        didSet { defaults.set(conflictActionUpload.rawValue, forKey: Key.conflictActionUpload) }
    }
    /// How many files of one connection transfer at once; clamped to `maxParallelTransfersRange`.
    public var maxParallelTransfers: Int {
        didSet {
            let clamped = min(max(maxParallelTransfers, Self.maxParallelTransfersRange.lowerBound),
                              Self.maxParallelTransfersRange.upperBound)
            if clamped != maxParallelTransfers {
                maxParallelTransfers = clamped
            } else {
                defaults.set(clamped, forKey: Key.maxParallelTransfers)
            }
        }
    }
    /// PostScript name of the editor font; nil = system monospaced.
    public var editorFontName: String? {
        didSet { Self.store(editorFontName, forKey: Key.editorFontName, in: defaults) }
    }
    /// Clamped to `terminalFontSizeRange`.
    public var editorFontSize: Double {
        didSet {
            let clamped = Self.clamp(editorFontSize)
            if clamped != editorFontSize {
                editorFontSize = clamped
            } else {
                defaults.set(clamped, forKey: Key.editorFontSize)
            }
        }
    }

    public func conflictAction(for direction: TransferDirection) -> ConflictAction {
        switch direction {
        case .upload: conflictActionUpload
        case .download: conflictActionDownload
        // The settings are about the Mac and the server; a paste always asks.
        case .copy, .move: .ask
        }
    }
    /// Path of the app chosen for «Open With», stored as given.
    public var openWithAppPath: String? {
        didSet { Self.store(openWithAppPath, forKey: Key.openWithApp, in: defaults) }
    }
    /// PostScript name of the terminal font; nil = system monospaced.
    public var terminalFontName: String? {
        didSet { Self.store(terminalFontName, forKey: Key.terminalFontName, in: defaults) }
    }
    /// Clamped to `terminalFontSizeRange`.
    public var terminalFontSize: Double {
        didSet {
            let clamped = Self.clamp(terminalFontSize)
            if clamped != terminalFontSize {
                terminalFontSize = clamped
            } else {
                defaults.set(clamped, forKey: Key.terminalFontSize)
            }
        }
    }
    public var sshConfigAutoImportDone: Bool {
        didSet { defaults.set(sshConfigAutoImportDone, forKey: Key.sshConfigAutoImportDone) }
    }

    /// Whether new terminals get the prompt hook that reports the shell's folder (bash, zsh and
    /// fish). Off: nothing is typed; folders the server reports by itself are still taken.
    public var trackTerminalFolder: Bool {
        didSet { defaults.set(trackTerminalFolder, forKey: Key.trackTerminalFolder) }
    }

    /// The agent that signs in for servers using the SSH agent.
    public var sshAgent: SSHAgentChoice {
        didSet { defaults.set(try? JSONEncoder().encode(sshAgent), forKey: Key.sshAgent) }
    }

    /// The chosen app, nil when none is set or it no longer exists on disk.
    public var openWithAppURL: URL? {
        guard let path = openWithAppPath, FileManager.default.fileExists(atPath: path) else { return nil }
        return URL(fileURLWithPath: path)
    }

    public init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        appearance = defaults.string(forKey: Key.appearance).flatMap(AppAppearance.init(rawValue:)) ?? .system
        showHiddenFiles = defaults.bool(forKey: Key.showHiddenFiles)
        Self.migrateLegacyConflictAction(in: defaults)
        conflictActionDownload = Self.conflict(Key.conflictActionDownload, in: defaults)
        conflictActionUpload = Self.conflict(Key.conflictActionUpload, in: defaults)
        maxParallelTransfers = defaults.object(forKey: Key.maxParallelTransfers) == nil
            ? Self.defaultMaxParallelTransfers
            : min(max(defaults.integer(forKey: Key.maxParallelTransfers), Self.maxParallelTransfersRange.lowerBound),
                  Self.maxParallelTransfersRange.upperBound)
        editorFontName = defaults.string(forKey: Key.editorFontName)
        editorFontSize = defaults.object(forKey: Key.editorFontSize) == nil
            ? Self.defaultTerminalFontSize : Self.clamp(defaults.double(forKey: Key.editorFontSize))
        openWithAppPath = defaults.string(forKey: Key.openWithApp)
        terminalFontName = defaults.string(forKey: Key.terminalFontName)
        terminalFontSize = defaults.object(forKey: Key.terminalFontSize) == nil
            ? Self.defaultTerminalFontSize : Self.clamp(defaults.double(forKey: Key.terminalFontSize))
        sshConfigAutoImportDone = defaults.bool(forKey: Key.sshConfigAutoImportDone)
        trackTerminalFolder = defaults.object(forKey: Key.trackTerminalFolder) as? Bool ?? true
        sshAgent = defaults.data(forKey: Key.sshAgent)
            .flatMap { try? JSONDecoder().decode(SSHAgentChoice.self, from: $0) } ?? .system
    }

    private static func conflict(_ key: String, in defaults: UserDefaults) -> ConflictAction {
        defaults.string(forKey: key).flatMap(ConflictAction.init(rawValue:)) ?? .ask
    }

    /// The single setting of earlier versions becomes the default of both directions.
    private static func migrateLegacyConflictAction(in defaults: UserDefaults) {
        guard defaults.object(forKey: Key.conflictActionDownload) == nil,
              defaults.object(forKey: Key.conflictActionUpload) == nil,
              let legacy = defaults.object(forKey: Key.legacyConflictAction) else { return }
        let action = (legacy as? String).flatMap(ConflictAction.init(rawValue:)) ?? .ask
        defaults.set(action.rawValue, forKey: Key.conflictActionDownload)
        defaults.set(action.rawValue, forKey: Key.conflictActionUpload)
        defaults.removeObject(forKey: Key.legacyConflictAction)
    }

    private static func clamp(_ size: Double) -> Double {
        min(max(size, terminalFontSizeRange.lowerBound), terminalFontSizeRange.upperBound)
    }

    private static func store(_ value: String?, forKey key: String, in defaults: UserDefaults) {
        if let value { defaults.set(value, forKey: key) } else { defaults.removeObject(forKey: key) }
    }

    private enum Key {
        static let appearance = "settings.appearance"
        static let showHiddenFiles = "settings.showHiddenFiles"
        static let legacyConflictAction = "settings.conflictAction"
        static let conflictActionDownload = "settings.conflictAction.download"
        static let conflictActionUpload = "settings.conflictAction.upload"
        static let maxParallelTransfers = "settings.maxParallelTransfers"
        static let editorFontName = "settings.editorFontName"
        static let editorFontSize = "settings.editorFontSize"
        static let openWithApp = "settings.openWithApp"
        static let terminalFontName = "settings.terminalFontName"
        static let terminalFontSize = "settings.terminalFontSize"
        static let sshAgent = "settings.sshAgent"
        static let trackTerminalFolder = "settings.trackTerminalFolder"
        static let sshConfigAutoImportDone = "sshConfig.autoImportDone"
    }
}
