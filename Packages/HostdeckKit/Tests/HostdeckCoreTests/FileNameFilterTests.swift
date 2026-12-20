import Foundation
import Testing
@testable import HostdeckCore

@Suite(.english) struct FileNameFilterTests {
    private func matches(_ filter: String, _ name: String) -> Bool { FileNameFilter(filter).matches(name) }

    @Test func emptyAndSpaceOnlyTextIsNoFilter() {
        for text in ["", " ", "   ", "\t "] {
            let filter = FileNameFilter(text)
            #expect(filter.isEmpty)
            #expect(filter.matches("anything"))
            #expect(filter.matches(""))
        }
        #expect(!FileNameFilter("a").isEmpty)
        #expect(FileNameFilter(" a ") == FileNameFilter("a"))
    }

    @Test func plainTextIsAPartOfTheNameIgnoringCaseAndAccents() {
        #expect(matches("report", "Report.txt"))
        #expect(matches("report", "r\u{E9}sum\u{E9}-report"))
        #expect(matches("REPORT", "my report"))
        #expect(!matches("report", "repo"))
        #expect(matches(" report ", "Report.txt"))
        #expect(matches("rEsUmE", "R\u{E9}sum\u{E9}"))
        #expect(matches("r\u{E9}sum\u{E9}", "resume.pdf"))
    }

    @Test func bothNormalFormsMatch() {
        let composed = "R\u{E9}sum\u{E9}"
        let decomposed = "Re\u{301}sume\u{301}"
        #expect(matches("resume", composed))
        #expect(matches("resume", decomposed))
        #expect(matches(composed, decomposed))
        #expect(matches(decomposed, composed))
        #expect(matches("*sum\u{E9}", decomposed))
    }

    @Test func koreanAndJapaneseMatchInBothNormalForms() {
        let pairs = [
            ("\u{D55C}", "\u{1112}\u{1161}\u{11AB}"), // Hangul syllable and its jamo
            ("\u{AE00}", "\u{1100}\u{1173}\u{11AF}"),
            ("\u{304C}", "\u{304B}\u{3099}"), // hiragana with a voiced mark
            ("\u{30D1}", "\u{30CF}\u{309A}"), // katakana with a semi-voiced mark
        ]
        for (composed, decomposed) in pairs {
            for (typed, name) in [(composed, decomposed), (decomposed, composed), (composed, composed), (decomposed, decomposed)] {
                #expect(matches(typed, "a-\(name)-b.txt"))
                #expect(matches("*\(typed)*", "a-\(name)-b.txt"))
                #expect(matches("a-\(typed)-?.txt", "a-\(name)-b.txt"))
                #expect(matches("?", name))
            }
        }
    }

    @Test func questionMarkNeverStartsInsideACharacter() {
        #expect(!matches("s?", "\u{DF}"))
        #expect(!matches("s*?", "\u{DF}"))
        #expect(!matches("f?", "\u{FB01}"))
        #expect(!matches("\u{1F468}?", "\u{1F468}\u{200D}\u{1F469}"))
        #expect(matches("s*", "\u{DF}")) // a literal may still match part of the expansion
        #expect(matches("?", "\u{DF}"))
    }

    @Test func foldedListingGivesTheSameAnswersAsMatches() {
        let names = ["Report.txt", "r\u{E9}sum\u{E9}", "Re\u{301}sume\u{301}", "\u{DF}", "ss", "\u{FB01}le", "a*b", "a?b", "",
                     "\u{41F}\u{440}\u{438}\u{432}\u{456}\u{442}.txt", "\u{43F}\u{440}\u{438}\u{432}\u{456}\u{442}",
                     "\u{D55C}\u{AE00}", "\u{1112}\u{1161}\u{11AB}", "\u{304C}", "\u{304B}\u{3099}", "\u{1F468}\u{200D}\u{1F469}", "a\r\nb"]
        let items = names.map { RemoteItem(path: "/\($0)", name: $0, kind: .file) }
        let listing = FilterListing(items)
        let sorted = listing.sorted.map(\.name)
        let folded = listing.names
        for text in ["report", "*.txt", "?", "s?", "s*", "r?sum?", "resume", "\u{43F}\u{440}\u{438}\u{432}", "?\u{438}*", "\u{D55C}", "\u{304B}\u{3099}",
                     "a?b", "a*b", "??", "*", "", " ", "\u{DF}", "ss", "?*le", "a?\r\n?"] {
            let filter = FileNameFilter(text)
            for (index, name) in sorted.enumerated() {
                #expect(filter.matches(folded[index]) == filter.matches(name), "\(text) / \(name)")
            }
        }
    }

    @Test func maskCoversTheWholeName() {
        #expect(matches("*.log", "a.log"))
        #expect(!matches("*.log", "a.log.gz"))
        #expect(matches("a*", "abc"))
        #expect(!matches("a*", "bac"))
        #expect(matches("*b*", "abc"))
        #expect(matches("a*c", "ac"))
        #expect(matches("a**c", "abbc"))
        #expect(matches("A*C", "abc"))
        #expect(!matches("log", "x") && !matches("l?g", "log.txt"))
    }

    @Test func questionMarkIsOneCharacter() {
        #expect(matches("?.txt", "\u{E9}.txt"))
        #expect(matches("?.txt", "e\u{301}.txt"))
        #expect(!matches("?.txt", "ab.txt"))
        #expect(!matches("?.txt", ".txt"))
        #expect(matches("?", "\u{1F468}\u{200D}\u{1F469}\u{200D}\u{1F467}"))
        #expect(matches("?.txt", "\u{DF}.txt"))
        #expect(matches("a?c", "abc"))
        #expect(matches("??", "ab"))
        #expect(!matches("??", "abc"))
    }

    @Test func starAloneMatchesEverything() {
        #expect(matches("*", "a"))
        #expect(matches("*", ""))
        #expect(matches(" * ", ".hidden"))
        #expect(matches("**", "x"))
    }

    @Test func squareBracketsAndBackslashesAreOrdinary() {
        #expect(matches("[x]", "a[x]b"))
        #expect(!matches("[x]", "x"))
        #expect(matches("*[x]*", "a[x]b"))
        #expect(!matches("[a-z]*", "abc"))
        #expect(matches("a\\b", "a\\b"))
        #expect(matches("\\*", "\\anything"))
    }

    @Test func wildcardsFindNamesThatContainThem() {
        #expect(matches("a*b", "a*b"))
        #expect(matches("a?b", "a?b"))
        #expect(matches("*?*", "what?"))
        #expect(matches("?", "*"))
        #expect(matches("*", "?"))
    }

    @Test func foldingNeverMakesAWildcardOfOtherCharacters() {
        // The full-width forms of * and ? are ordinary characters in the mask and in names.
        #expect(!matches("a\u{FF0A}", "abc"))
        #expect(!matches("a\u{FF1F}c", "abc"))
        #expect(!matches("a\u{FF1F}", "ab"))
    }

    @Test func comparisonDoesNotDependOnTheMacsLanguage() {
        // Turkish dotted/dotless i: with a Turkish locale "I" would fold to a dotless i.
        #expect(matches("title", "TITLE"))
        #expect(matches("TITLE", "title"))
        #expect(matches("*I*", "title"))
    }

    @Test func namesBridgedFromNSStringMatchToo() {
        let bridged = ("/x/R\u{E9}port.txt" as NSString).lastPathComponent
        #expect(matches("report", bridged))
        #expect(matches("*.TXT", bridged))
        #expect(matches("r?port*", bridged))
    }

    @Test func manyStarsDoNotBlowUp() {
        let name = String(repeating: "a", count: 5_000)
        let filter = FileNameFilter("a*a*a*a*b")
        var result = true
        let elapsed = best { result = filter.matches(name) }
        #expect(!result)
        #expect(elapsed < .milliseconds(100))
        #expect(FileNameFilter("a*a*a*a*").matches(name))
        #expect(FileNameFilter("*a?a?a*").matches("xxabababxx"))
    }

    @Test func manyQuestionMarksAndStarsStayFast() {
        let name = String(repeating: "ab", count: 2_500)
        var result = true
        let elapsed = best { result = FileNameFilter("*a?a?a?a?a?*c").matches(name) }
        #expect(!result)
        #expect(elapsed < .milliseconds(100))
    }

    /// The best of three: a single run can be a slow one on a busy machine.
    private func best(_ work: () -> Void) -> Duration {
        let clock = ContinuousClock()
        return (0..<3).map { _ in clock.measure(work) }.min()!
    }
}
