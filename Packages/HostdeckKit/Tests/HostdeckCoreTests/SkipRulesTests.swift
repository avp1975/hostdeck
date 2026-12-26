import Testing
@testable import HostdeckCore

@Suite struct SkipRulesTests {
    @Test(arguments: [
        (".git", ".git", true), (".git", ".gitignore", false), (".git", "a.git", false),
        ("*.log", "a.log", true), ("*.log", "A.LOG", true), ("*.log", ".log", true), ("*.log", "a.log.txt", false),
        ("Build", "bUILD", true),
        ("a?c", "abc", true), ("a?c", "ac", false), ("a?c", "abbc", false), ("???", "e\u{301}bc", true),
        ("*a*b", "xaab", true), ("*a*b", "xaba", false), ("*ab*ab", "abab", true), ("*ab*ab", "aab", false),
        ("*", "anything", true), ("a[b]", "a[b]", true), ("a[b]", "ab", false), ("a.c", "abc", false),
    ])
    func wholeName(_ text: String, _ name: String, _ skipped: Bool) {
        #expect(SkipRules(text).skips(name) == skipped)
    }

    @Test(arguments: ["", "  ", ",", " , ,, "]) func nothingIsSkippedWithoutNames(_ text: String) {
        let rules = SkipRules(text)
        #expect(!rules.skips("a"))
        #expect(!rules.skips(""))
        #expect(!rules.skips(" "))
        #expect(rules == SkipRules(""))
    }

    @Test func spacesAndEmptyPartsAreIgnored() {
        let rules = SkipRules(" .git ,, node_modules,\t*.log , My Files ")
        for name in [".git", "node_modules", "a.log", "My Files"] { #expect(rules.skips(name)) }
        #expect(!rules.skips("MyFiles"))
        #expect(rules == SkipRules(".git,node_modules,*.log,My Files"))
    }

    @Test func standardNames() {
        let rules = SkipRules(SkipRules.standard)
        #expect(rules.skips(".git") && rules.skips("node_modules"))
        #expect(!rules.skips(".github") && !rules.skips("modules"))
    }

    /// Two spellings of a letter are one, two letters are not.
    @Test func spellings() {
        #expect(SkipRules("\u{439}").skips("\u{438}\u{306}"))
        #expect(SkipRules("\u{438}\u{306}*").skips("\u{419}.txt"))
        #expect(!SkipRules("\u{439}").skips("\u{438}"))
        #expect(!SkipRules("\u{438}").skips("\u{439}"))
        #expect(!SkipRules("\u{438}*").skips("\u{438}\u{306}"))
    }
}
