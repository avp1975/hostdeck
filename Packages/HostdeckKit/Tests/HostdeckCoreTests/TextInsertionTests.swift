import Testing
@testable import HostdeckCore

@Suite(.english) struct TextInsertionTests {
    @Test func typedCharacterIsOneCharacter() {
        #expect(TextInsertion.inserted(from: "u@", to: "u@h") == "h")
        #expect(TextInsertion.inserted(from: "", to: "u") == "u")
        #expect(TextInsertion.inserted(from: "aa", to: "aaa") == "a")
        #expect(TextInsertion.inserted(from: "uh", to: "u@h") == "@") // typed in the middle
    }

    @Test func deletionInsertsNothing() {
        #expect(TextInsertion.inserted(from: "u@h", to: "u@") == "")
        #expect(TextInsertion.inserted(from: "example.com", to: "") == "")
        #expect(TextInsertion.inserted(from: "same", to: "same") == "")
    }

    @Test func pasteIntoEmptyOrAtEnd() {
        #expect(TextInsertion.inserted(from: "", to: "tester@127.0.0.1:2222") == "tester@127.0.0.1:2222")
        #expect(TextInsertion.inserted(from: "ab", to: "abab") == "ab")
    }

    @Test func pasteOverSelectionIsTheReplacement() {
        // Select all over a longer host and paste a shorter URL: the field shrinks, still a paste.
        #expect(TextInsertion.inserted(from: "old-host.example.com", to: "ftp://u:pw@h.com") == "ftp://u:pw@h")
        #expect(TextInsertion.inserted(from: "host", to: "u@h:22") == "u@h:22")
        // Replacing a selection with one typed character.
        #expect(TextInsertion.inserted(from: "example.com", to: "x") == "x")
        // Replacing the middle.
        #expect(TextInsertion.inserted(from: "a-old-b", to: "a-new!-b") == "new!")
    }
}
