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
            #expect(p.conflictAction == .ask)
            #expect(p.openWithAppURL == nil)
            #expect(p.terminalFontName == nil)
            #expect(p.terminalFontSize == 12)
            #expect(p.sshConfigAutoImportDone == false)
        }
    }

    @Test func persistsAcrossInstances() {
        withSuite { suite, _ in
            let p = Preferences(defaults: suite)
            p.showHiddenFiles = true
            p.conflictAction = .keepBoth
            p.openWithAppPath = "/Applications/Foo.app"
            p.terminalFontName = "Menlo-Regular"
            p.terminalFontSize = 15
            p.sshConfigAutoImportDone = true
            #expect(suite.bool(forKey: "settings.showHiddenFiles"))
            #expect(suite.string(forKey: "settings.conflictAction") == "keepBoth")
            #expect(suite.string(forKey: "settings.openWithApp") == "/Applications/Foo.app")
            #expect(suite.string(forKey: "settings.terminalFontName") == "Menlo-Regular")
            #expect(suite.double(forKey: "settings.terminalFontSize") == 15)
            #expect(suite.bool(forKey: "sshConfig.autoImportDone"))

            let q = Preferences(defaults: suite)
            #expect(q.showHiddenFiles)
            #expect(q.conflictAction == .keepBoth)
            #expect(q.openWithAppPath == "/Applications/Foo.app")
            #expect(q.terminalFontName == "Menlo-Regular")
            #expect(q.terminalFontSize == 15)
            #expect(q.sshConfigAutoImportDone)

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
            suite.set("whatever", forKey: "settings.conflictAction")
            #expect(Preferences(defaults: suite).conflictAction == .ask)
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
