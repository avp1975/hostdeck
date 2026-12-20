import Testing
@testable import HostdeckCore

@Suite struct ServerQuestionTests {
    @Test func controlCharactersAreDropped() {
        #expect(ServerQuestion.clean("a\u{1B}[31mb\u{0}c", limit: 100) == "a[31mbc")
        #expect(ServerQuestion.clean("a\u{7}b\u{7F}c\u{9B}d", limit: 100) == "abcd")
    }

    @Test func bidirectionalAndZeroWidthCharactersAreDropped() {
        #expect(ServerQuestion.clean("pass\u{202E}drow", limit: 100) == "passdrow")
        #expect(ServerQuestion.clean("a\u{2066}b\u{2069}c", limit: 100) == "abc")
        #expect(ServerQuestion.clean("pa\u{200B}ss\u{FEFF}\u{200D}", limit: 100) == "pass")
    }

    @Test func lineFeedsAreKept() {
        #expect(ServerQuestion.clean("one\ntwo\r\nthree", limit: 100) == "one\ntwo\nthree")
        #expect(ServerQuestion.clean("a\rb", limit: 100) == "ab")
    }

    @Test func tabBecomesSpace() {
        #expect(ServerQuestion.clean("a\tb", limit: 100) == "a b")
    }

    @Test func blankEndsAreTrimmed() {
        #expect(ServerQuestion.clean("\n \n  Code: \n\n", limit: 100) == "Code:")
        #expect(ServerQuestion.clean(" \u{200B}\n", limit: 100) == "")
    }

    @Test func lettersOfEveryScriptStay() {
        let text = "\u{41F}\u{440}\u{438}\u{432}\u{456}\u{442} \u{65E5}\u{672C}\u{8A9E} caf\u{E9}"
        #expect(ServerQuestion.clean(text, limit: 100) == text)
    }

    @Test func longTextIsCutWithAnEllipsis() {
        let text = String(repeating: "a", count: 501)
        let cut = ServerQuestion.clean(text, limit: ServerQuestion.maxPromptLength)
        #expect(cut.count == 500)
        #expect(cut.hasSuffix("\u{2026}"))
        #expect(cut.hasPrefix(String(repeating: "a", count: 499)))
        let exact = String(repeating: "a", count: 500)
        #expect(ServerQuestion.clean(exact, limit: 500) == exact)
    }

    @Test func graphemeClustersAreNeverSplit() {
        let flag = "\u{1F1FA}\u{1F1E6}"
        let accented = "e\u{301}"
        let cut = ServerQuestion.clean(String(repeating: flag, count: 10) + accented, limit: 4)
        #expect(cut == flag + flag + flag + "\u{2026}")
        let cutAccent = ServerQuestion.clean(String(repeating: accented, count: 10), limit: 3)
        #expect(cutAccent == accented + accented + "\u{2026}")
    }

    @Test func limits() {
        #expect(ServerQuestion.maxPrompts == 16)
        #expect(ServerQuestion.maxPromptLength == 500)
        #expect(ServerQuestion.maxMessageLength == 2000)
    }
}
