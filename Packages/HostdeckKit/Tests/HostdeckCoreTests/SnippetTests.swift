import Foundation
import Testing
@testable import HostdeckCore

@Suite(.english) struct SnippetTests {
    @Test func expandsFolderAndSelection() throws {
        let out = try SnippetTemplate.expand(
            "cd {folder} && tar czf x.tgz {selection}", folder: "/srv/my dir",
            selection: ["a b", "it's"], answers: [:], shell: .bash)
        #expect(out == "cd '/srv/my dir' && tar czf x.tgz 'a b' 'it'\\''s'")
        let unknown = try SnippetTemplate.expand("ls {folder}", folder: "/a b", selection: [], answers: [:], shell: nil)
        #expect(unknown == "ls '/a b'")
    }

    /// A Return left at the end of the command field does not make a one-line command a
    /// multi-line paste (refused by shells without bracketed paste); lines inside are kept.
    @Test func trailingLineEndsAndBlankLinesAreDropped() throws {
        let cases: [(String, String)] = [
            ("uptime\n", "uptime"),
            ("uptime\r\n", "uptime"),
            ("df -h\n\n  \n\t\n", "df -h"),
            ("ls \n", "ls "),
            ("echo a\necho b\n", "echo a\necho b"),
            ("  \necho a", "  \necho a"),
            ("tail {?File}\u{2028}", "tail x"),
            ("\n\n", ""),
        ]
        for (command, expected) in cases {
            let out = try SnippetTemplate.expand(command, folder: nil, selection: [], answers: ["File": "x"], shell: nil)
            #expect(out == expected, "\(command.debugDescription)")
        }
    }

    @Test func fishQuotingForSelection() throws {
        let out = try SnippetTemplate.expand(
            "rm {selection}", folder: nil, selection: ["dir\\", "it's"], answers: [:], shell: .fish)
        #expect(out == "rm 'dir\\\\' 'it\\'s'")
    }

    @Test func missingSelectionAndFolder() {
        #expect(throws: SnippetError.noSelection) {
            try SnippetTemplate.expand("rm {selection}", folder: "/a", selection: [], answers: [:], shell: nil)
        }
        #expect(throws: SnippetError.noFolder) {
            try SnippetTemplate.expand("ls {folder}", folder: nil, selection: [], answers: [:], shell: nil)
        }
        #expect(throws: Never.self) {
            try SnippetTemplate.expand("ls", folder: nil, selection: [], answers: [:], shell: nil)
        }
    }

    @Test func selectionNewlineRefused() {
        #expect(throws: SnippetError.pathHasControlCharacter("a\nb")) {
            try SnippetTemplate.expand("rm {selection}", folder: nil, selection: ["ok", "a\nb"], answers: [:], shell: nil)
        }
        #expect(throws: SnippetError.pathHasControlCharacter("/x\ny")) {
            try SnippetTemplate.expand("ls {folder}", folder: "/x\ny", selection: [], answers: [:], shell: nil)
        }
    }

    @Test func askedValuesInOrderOfAppearance() {
        #expect(SnippetTemplate.questions(in: "{?Service} {?Unit} {?Service}") == ["Service", "Unit"])
        #expect(SnippetTemplate.questions(in: "{?} {? } {{?Escaped}} {folder}").isEmpty)
        #expect(SnippetTemplate.questions(in: "{? Spaced name }") == ["Spaced name"])
    }

    @Test func answersAreInsertedAsIs() throws {
        let out = try SnippetTemplate.expand(
            "systemctl restart {?Service}; echo {?Service}", folder: nil, selection: [],
            answers: ["Service": "nginx $x"], shell: nil)
        #expect(out == "systemctl restart nginx $x; echo nginx $x")
        #expect(throws: SnippetError.missingAnswer("Service")) {
            try SnippetTemplate.expand("{?Service}", folder: nil, selection: [], answers: [:], shell: nil)
        }
    }

    @Test(arguments: ["\u{03}", "\u{1b}", "\t", "\u{7f}", "\u{9b}", "\u{2028}", "\u{04}", "\u{85}"])
    func controlCharactersRefused(_ c: String) {
        let bad = "x\(c)y"
        #expect(throws: SnippetError.pathHasControlCharacter(bad)) {
            try SnippetTemplate.expand("rm {selection}", folder: nil, selection: [bad], answers: [:], shell: .fish)
        }
        #expect(throws: SnippetError.pathHasControlCharacter(bad)) {
            try SnippetTemplate.expand("ls {folder}", folder: bad, selection: [], answers: [:], shell: nil)
        }
        #expect(throws: SnippetError.answerHasControlCharacter("Q")) {
            try SnippetTemplate.expand("{?Q}", folder: nil, selection: [], answers: ["Q": bad], shell: nil)
        }
    }

    @Test func printableNonAsciiAllowed() throws {
        let out = try SnippetTemplate.expand("{selection}", folder: nil, selection: ["caf\u{e9} \u{65e5}\u{672c}"], answers: [:], shell: nil)
        #expect(out == "'caf\u{e9} \u{65e5}\u{672c}'")
    }

    @Test func answerNewlineRefused() {
        #expect(throws: SnippetError.answerHasControlCharacter("Service")) {
            try SnippetTemplate.expand("{?Service}", folder: nil, selection: [], answers: ["Service": "a\nb"], shell: nil)
        }
    }

    @Test func bracesEscape() throws {
        #expect(try SnippetTemplate.expand("{{folder}} }}", folder: "/a", selection: [], answers: [:], shell: nil) == "{folder} }")
    }

    @Test func unknownPlaceholderLiteral() throws {
        let cmd = "echo {name} ${HOME} {} {?} awk '{print $1}' }"
        #expect(try SnippetTemplate.expand(cmd, folder: nil, selection: [], answers: [:], shell: nil) == cmd)
    }

    @Test func usesSelectionDetectsPlaceholder() {
        #expect(SnippetTemplate.usesSelection("rm {selection}"))
        #expect(!SnippetTemplate.usesSelection("rm {{selection}}"))
        #expect(!SnippetTemplate.usesSelection("ls {folder}"))
    }

    @Test func errorDescriptionsAreLocalized() {
        #expect(SnippetError.noSelection.localizedDescription.contains("selected"))
        #expect(SnippetError.pathHasControlCharacter("a\nb").localizedDescription.contains("control character"))
    }

    // MARK: Store

    private func tempDir() -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("hostdeck-\(UUID().uuidString)")
    }

    @MainActor @Test func storeRoundTrip() throws {
        let dir = tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = SnippetStore(directory: dir)
        #expect(store.snippets.isEmpty && !store.loadFailed)
        let s = Snippet(id: UUID(), name: "Up", command: "uptime", serverIDs: [UUID()], runImmediately: true)
        store.snippets = [s]
        let again = SnippetStore(directory: dir)
        #expect(again.snippets == [s])
        let text = try String(contentsOf: dir.appendingPathComponent("snippets.json"), encoding: .utf8)
        #expect(text.contains("\"version\""))
    }

    @MainActor @Test func serverFiltering() {
        let dir = tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let a = UUID(), b = UUID()
        let all = Snippet(id: UUID(), name: "all", command: "x", serverIDs: [], runImmediately: false)
        let onA = Snippet(id: UUID(), name: "a", command: "x", serverIDs: [a], runImmediately: false)
        let onB = Snippet(id: UUID(), name: "b", command: "x", serverIDs: [b], runImmediately: false)
        let onAB = Snippet(id: UUID(), name: "ab", command: "x", serverIDs: [a, b], runImmediately: false)
        let store = SnippetStore(directory: dir)
        store.snippets = [all, onB, onA, onAB]
        #expect(store.snippets(for: a) == [onA, onAB, all])
        #expect(store.snippets(for: nil) == [all])
        #expect(store.snippets(for: UUID()) == [all])
    }

    @MainActor @Test func forgetServersMakesUnbound() {
        let dir = tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let a = UUID(), b = UUID()
        let store = SnippetStore(directory: dir)
        store.snippets = [
            Snippet(id: UUID(), name: "only a", command: "x", serverIDs: [a], runImmediately: false),
            Snippet(id: UUID(), name: "a and b", command: "x", serverIDs: [a, b], runImmediately: false),
        ]
        store.forgetServers([a])
        #expect(store.snippets[0].serverIDs.isEmpty)
        #expect(store.snippets[1].serverIDs == [b])
        #expect(SnippetStore(directory: dir).snippets == store.snippets)
    }

    @MainActor @Test func unreadableFileIsLeftAlone() throws {
        let dir = tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let file = dir.appendingPathComponent("snippets.json")
        for broken in ["not json", #"{"version":2,"snippets":[]}"#] {
            try broken.write(to: file, atomically: true, encoding: .utf8)
            let store = SnippetStore(directory: dir)
            #expect(store.snippets.isEmpty && store.loadFailed)
            store.snippets = [Snippet(id: UUID(), name: "n", command: "c", serverIDs: [], runImmediately: false)]
            store.forgetServers([UUID()])
            #expect(try String(contentsOf: file, encoding: .utf8) == broken)
        }
    }
}
