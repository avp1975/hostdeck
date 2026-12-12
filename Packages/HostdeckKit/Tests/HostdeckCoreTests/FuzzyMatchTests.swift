import Foundation
import Testing
@testable import HostdeckCore

@Suite(.english) struct FuzzyMatchTests {
    @Test func wordStartAfterSeparator() {
        let m = FuzzyMatch.match("prod", in: "api-prod")
        #expect(m?.kind == .wordStart)
        #expect(m?.ranges == [4..<8])
    }

    @Test func textStartIsWordStart() {
        let m = FuzzyMatch.match("api", in: "api-prod")
        #expect(m?.kind == .wordStart)
        #expect(m?.ranges == [0..<3])
    }

    @Test func substringInsideWord() {
        let m = FuzzyMatch.match("rod", in: "api-prod")
        #expect(m?.kind == .substring)
        #expect(m?.ranges == [5..<8])
    }

    @Test func subsequence() {
        let m = FuzzyMatch.match("apd", in: "api-prod")
        #expect(m?.kind == .subsequence)
        #expect(m?.ranges == [0..<2, 7..<8])
    }

    @Test func noMatch() {
        #expect(FuzzyMatch.match("xyz", in: "api-prod") == nil)
        #expect(FuzzyMatch.match("  ", in: "x") == nil)
    }

    @Test func caseInsensitiveAndCyrillic() {
        #expect(FuzzyMatch.match("API", in: "api-prod")?.kind == .wordStart)
        let m = FuzzyMatch.match("\u{0441}\u{0435}\u{0440}", in: "\u{041C}\u{0456}\u{0439} \u{0421}\u{0435}\u{0440}\u{0432}\u{0435}\u{0440}")
        #expect(m?.kind == .wordStart)
        #expect(m?.ranges == [4..<7])
    }

    @Test func combinedCharactersAreOneOffset() {
        let m = FuzzyMatch.match("bar", in: "cafe\u{301} bar")
        #expect(m?.ranges == [5..<8])
    }

    @Test func spacesInQuery() {
        let m = FuzzyMatch.match("api prod", in: "api prod box")
        #expect(m?.kind == .wordStart)
        #expect(m?.ranges == [0..<8])
    }
}
