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
    private static let defaultTerminalFontSize = 12.0

    @ObservationIgnored private let defaults: UserDefaults

    public var showHiddenFiles: Bool {
        didSet { defaults.set(showHiddenFiles, forKey: Key.showHiddenFiles) }
    }
    public var conflictAction: ConflictAction {
        didSet { defaults.set(conflictAction.rawValue, forKey: Key.conflictAction) }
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

    /// The chosen app, nil when none is set or it no longer exists on disk.
    public var openWithAppURL: URL? {
        guard let path = openWithAppPath, FileManager.default.fileExists(atPath: path) else { return nil }
        return URL(fileURLWithPath: path)
    }

    public init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        showHiddenFiles = defaults.bool(forKey: Key.showHiddenFiles)
        conflictAction = defaults.string(forKey: Key.conflictAction).flatMap(ConflictAction.init(rawValue:)) ?? .ask
        openWithAppPath = defaults.string(forKey: Key.openWithApp)
        terminalFontName = defaults.string(forKey: Key.terminalFontName)
        terminalFontSize = defaults.object(forKey: Key.terminalFontSize) == nil
            ? Self.defaultTerminalFontSize : Self.clamp(defaults.double(forKey: Key.terminalFontSize))
        sshConfigAutoImportDone = defaults.bool(forKey: Key.sshConfigAutoImportDone)
    }

    private static func clamp(_ size: Double) -> Double {
        min(max(size, terminalFontSizeRange.lowerBound), terminalFontSizeRange.upperBound)
    }

    private static func store(_ value: String?, forKey key: String, in defaults: UserDefaults) {
        if let value { defaults.set(value, forKey: key) } else { defaults.removeObject(forKey: key) }
    }

    private enum Key {
        static let showHiddenFiles = "settings.showHiddenFiles"
        static let conflictAction = "settings.conflictAction"
        static let openWithApp = "settings.openWithApp"
        static let terminalFontName = "settings.terminalFontName"
        static let terminalFontSize = "settings.terminalFontSize"
        static let sshConfigAutoImportDone = "sshConfig.autoImportDone"
    }
}
