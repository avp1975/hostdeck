import Foundation
import Testing
@testable import HostdeckCore

@MainActor @Suite(.english) struct PreferencesTests {
    private func withSuite(_ body: (UserDefaults, String) throws -> Void) rethrows {
        let name = "test-" + UUID().uuidString
        let defaults = UserDefaults(suiteName: name)!
        defer { defaults.removePersistentDomain(forName: name) }
        try body(defaults, name)
    }

    @Test func defaults() {
        withSuite { suite, _ in
            let p = Preferences(defaults: suite)
            #expect(p.showHiddenFiles == false)
            #expect(p.conflictActionDownload == .ask)
            #expect(p.conflictActionUpload == .ask)
            #expect(p.maxParallelTransfers == 3)
            #expect(p.editorFontName == nil)
            #expect(p.editorFontSize == 12)
            #expect(p.openWithAppURL == nil)
            #expect(p.terminalFontName == nil)
            #expect(p.terminalFontSize == 12)
            #expect(p.sshConfigAutoImportDone == false)
            #expect(p.trackTerminalFolder)
        }
    }

    @Test func appearanceDefaultsToSystem() {
        withSuite { suite, _ in
            #expect(Preferences(defaults: suite).appearance == .system)
        }
    }

    @Test func appearanceRoundTrips() {
        withSuite { suite, _ in
            Preferences(defaults: suite).appearance = .dark
            #expect(suite.string(forKey: "settings.appearance") == "dark")
            #expect(Preferences(defaults: suite).appearance == .dark)
        }
    }

    @Test func unknownAppearanceFallsBack() {
        withSuite { suite, _ in
            suite.set("sepia", forKey: "settings.appearance")
            #expect(Preferences(defaults: suite).appearance == .system)
        }
    }

    @Test func persistsAcrossInstances() {
        withSuite { suite, _ in
            let p = Preferences(defaults: suite)
            p.showHiddenFiles = true
            p.conflictActionDownload = .replace
            p.conflictActionUpload = .keepBoth
            p.maxParallelTransfers = 6
            p.editorFontName = "Menlo-Bold"
            p.editorFontSize = 14
            p.openWithAppPath = "/Applications/Foo.app"
            p.terminalFontName = "Menlo-Regular"
            p.terminalFontSize = 15
            p.sshConfigAutoImportDone = true
            p.trackTerminalFolder = false
            #expect(suite.bool(forKey: "settings.showHiddenFiles"))
            #expect(suite.string(forKey: "settings.conflictAction.download") == "replace")
            #expect(suite.string(forKey: "settings.conflictAction.upload") == "keepBoth")
            #expect(suite.integer(forKey: "settings.maxParallelTransfers") == 6)
            #expect(suite.string(forKey: "settings.editorFontName") == "Menlo-Bold")
            #expect(suite.double(forKey: "settings.editorFontSize") == 14)
            #expect(suite.string(forKey: "settings.openWithApp") == "/Applications/Foo.app")
            #expect(suite.string(forKey: "settings.terminalFontName") == "Menlo-Regular")
            #expect(suite.double(forKey: "settings.terminalFontSize") == 15)
            #expect(suite.bool(forKey: "sshConfig.autoImportDone"))
            #expect(suite.object(forKey: "settings.trackTerminalFolder") as? Bool == false)

            let q = Preferences(defaults: suite)
            #expect(q.showHiddenFiles)
            #expect(q.conflictActionDownload == .replace)
            #expect(q.conflictActionUpload == .keepBoth)
            #expect(q.maxParallelTransfers == 6)
            #expect(q.editorFontName == "Menlo-Bold")
            #expect(q.editorFontSize == 14)
            #expect(q.openWithAppPath == "/Applications/Foo.app")
            #expect(q.terminalFontName == "Menlo-Regular")
            #expect(q.terminalFontSize == 15)
            #expect(q.sshConfigAutoImportDone)
            #expect(!q.trackTerminalFolder)

            q.openWithAppPath = nil
            q.terminalFontName = nil
            #expect(suite.object(forKey: "settings.openWithApp") == nil)
            #expect(suite.object(forKey: "settings.terminalFontName") == nil)
        }
    }

    @Test func fontSizeClamped() {
        withSuite { suite, _ in
            let p = Preferences(defaults: suite)
            p.terminalFontSize = 4
            #expect(p.terminalFontSize == 9)
            #expect(suite.double(forKey: "settings.terminalFontSize") == 9)
            p.terminalFontSize = 40
            #expect(p.terminalFontSize == 24)
            #expect(Preferences(defaults: suite).terminalFontSize == 24)
        }
    }

    @Test func unknownConflictActionReadsAsk() {
        withSuite { suite, _ in
            suite.set("whatever", forKey: "settings.conflictAction.upload")
            #expect(Preferences(defaults: suite).conflictActionUpload == .ask)
        }
    }

    @Test func conflictDefaultsPerDirection() {
        withSuite { suite, _ in
            let p = Preferences(defaults: suite)
            #expect(p.conflictActionDownload == .ask)
            #expect(p.conflictActionUpload == .ask)
        }
    }

    @Test func legacyConflictActionMigrates() {
        withSuite { suite, _ in
            suite.set("skip", forKey: "settings.conflictAction")
            let p = Preferences(defaults: suite)
            #expect(p.conflictActionDownload == .skip)
            #expect(p.conflictActionUpload == .skip)
            #expect(suite.object(forKey: "settings.conflictAction") == nil)
            #expect(suite.string(forKey: "settings.conflictAction.download") == "skip")
        }
    }

    @Test func invalidLegacyConflictActionBecomesAsk() {
        withSuite { suite, _ in
            suite.set("whatever", forKey: "settings.conflictAction")
            let p = Preferences(defaults: suite)
            #expect(p.conflictActionDownload == .ask)
            #expect(p.conflictActionUpload == .ask)
            #expect(suite.object(forKey: "settings.conflictAction") == nil)
        }
    }

    @Test func legacyDoesNotOverrideNewKeys() {
        withSuite { suite, _ in
            suite.set("skip", forKey: "settings.conflictAction")
            suite.set("replace", forKey: "settings.conflictAction.upload")
            let p = Preferences(defaults: suite)
            #expect(p.conflictActionUpload == .replace)
            #expect(p.conflictActionDownload == .ask)
        }
    }

    @Test func conflictForDirection() {
        withSuite { suite, _ in
            let p = Preferences(defaults: suite)
            p.conflictActionDownload = .replace
            #expect(p.conflictAction(for: .download) == .replace)
            #expect(p.conflictAction(for: .upload) == .ask)
        }
    }

    @Test func parallelTransfersClamped() {
        withSuite { suite, _ in
            let p = Preferences(defaults: suite)
            #expect(p.maxParallelTransfers == 3)
            p.maxParallelTransfers = 0
            #expect(p.maxParallelTransfers == 1)
            p.maxParallelTransfers = 50
            #expect(p.maxParallelTransfers == 10)
            #expect(Preferences(defaults: suite).maxParallelTransfers == 10)
            suite.set(0, forKey: "settings.maxParallelTransfers")
            #expect(Preferences(defaults: suite).maxParallelTransfers == 1)
        }
    }

    @Test func editorFontDefaultsAndClamp() {
        withSuite { suite, _ in
            let p = Preferences(defaults: suite)
            #expect(p.editorFontName == nil)
            #expect(p.editorFontSize == 12)
            p.editorFontSize = 4
            #expect(p.editorFontSize == 9)
            p.editorFontSize = 40
            #expect(Preferences(defaults: suite).editorFontSize == 24)
            p.editorFontName = "Menlo-Regular"
            p.editorFontName = nil
            #expect(suite.object(forKey: "settings.editorFontName") == nil)
        }
    }

    @Test func missingAppFallsBack() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString).appendingPathComponent("X.app")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir.deletingLastPathComponent()) }
        try withSuite { suite, _ in
            let p = Preferences(defaults: suite)
            p.openWithAppPath = "/nonexistent/Gone.app"
            #expect(p.openWithAppURL == nil)
            #expect(p.openWithAppPath == "/nonexistent/Gone.app")
            p.openWithAppPath = dir.path
            #expect(p.openWithAppURL?.path == dir.path)
        }
    }

    @Test func conflictActionDecision() {
        #expect(ConflictAction.ask.decision == nil)
        #expect(ConflictAction.replace.decision == .replace)
        #expect(ConflictAction.keepBoth.decision == .keepBoth)
        #expect(ConflictAction.skip.decision == .skip)
    }
}
