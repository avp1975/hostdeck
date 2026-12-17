import Foundation
import Testing
@testable import HostdeckCore

@Suite(.english)
struct ReleaseNotesTests {
    private func blocks(_ markdown: String) -> [ReleaseNotes.Block] { ReleaseNotes.blocks(in: markdown) }

    /// The text of each block, with its marker in front.
    private func lines(_ markdown: String) -> [String] {
        blocks(markdown).map { ($0.marker.map { "\($0) " } ?? "") + String($0.text.characters) }
    }

    @Test func headingsParagraphsAndLists() {
        let notes = blocks("## Terminal\n\n- **Snippets:** run them\n- Second\n\n## Install\n\nOpen `Hostdeck.dmg`.")
        #expect(notes.map(\.kind) == [.heading(level: 2), .text, .text, .heading(level: 2), .text])
        #expect(notes.map(\.marker) == [nil, "\u{2022}", "\u{2022}", nil, nil])
        #expect(notes.map(\.depth) == [0, 1, 1, 0, 0])
        #expect(notes.map { String($0.text.characters) }
            == ["Terminal", "Snippets: run them", "Second", "Install", "Open Hostdeck.dmg."])
    }

    @Test func inlineStylesAreKept() throws {
        let text = try #require(blocks("**bold** *slanted* `code`").first).text
        let styles = text.runs.compactMap { run in
            run.inlinePresentationIntent.map { (String(text[run.range].characters), $0) }
        }
        #expect(styles.map(\.0) == ["bold", "slanted", "code"])
        #expect(styles.map(\.1) == [.stronglyEmphasized, .emphasized, .code])
    }

    /// GitHub sends the text as it was typed in the browser: with CRLF.
    @Test func windowsLineEnds() {
        #expect(lines("## A\r\n\r\n- one\r\n- two\r\n\r\ntext\r\n") == ["A", "\u{2022} one", "\u{2022} two", "text"])
    }

    @Test func nestedAndNumberedLists() {
        let notes = blocks("- a\n  - b\n\n3. three\n4. four")
        #expect(notes.map(\.marker) == ["\u{2022}", "\u{2022}", "3.", "4."])
        #expect(notes.map(\.depth) == [1, 2, 1, 1])
    }

    @Test func secondParagraphOfAListItemHasNoMarker() {
        let notes = blocks("- a\n\n  more\n\n- b")
        #expect(notes.map(\.marker) == ["\u{2022}", nil, "\u{2022}"])
        #expect(notes.map(\.depth) == [1, 1, 1])
    }

    @Test func codeBlocksKeepTheirLinesWithoutTheLastLineEnd() {
        let notes = blocks("```sh\nls -la\n\npwd\n```")
        #expect(notes.map(\.kind) == [.code])
        #expect(notes.map { String($0.text.characters) } == ["ls -la\n\npwd"])
    }

    @Test func lineBreaksInsideAParagraphStay() {
        #expect(lines("one\ntwo  \nthree") == ["one\u{2028}two\u{2028}three"])
    }

    @Test func quotesAreIndentedAndRulesLeftOut() {
        let notes = blocks("> quote\n\n---\n\ntext")
        #expect(notes.map { String($0.text.characters) } == ["quote", "text"])
        #expect(notes.map(\.depth) == [1, 0])
    }

    @Test func onlyWebLinksCanBeFollowed() throws {
        let text = try #require(blocks("[a](https://a.example) [b](javascript:x) [c](file:///etc) [d](docs/x)").first).text
        #expect(String(text.characters) == "a b c d")
        #expect(text.runs.compactMap(\.link) == [URL(string: "https://a.example")!])
    }

    @Test func htmlTagsAndCommentsAreLeftOut() {
        #expect(lines("<!-- generated\nby GitHub -->\n\n<b>hi</b> there<br>again") == ["hi there\u{2028}again"])
        #expect(lines("<img src=\"https://i.example/a.png\">\n\ntext") == ["text"])
        #expect(lines("<details><summary>More</summary>\n\ntext\n\n</details>") == ["More", "text"])
    }

    @Test func imagesGiveTheirAlternativeText() {
        #expect(lines("![window](https://i.example/a.png) ![](https://i.example/b.png)\n\n![](https://i.example/c.png)")
            .map { $0.trimmingCharacters(in: .whitespaces) } == ["window"])
    }

    @Test func plainTextAndNothing() {
        #expect(lines("Just text") == ["Just text"])
        #expect(blocks("").isEmpty)
        #expect(blocks(" \r\n\r\n").isEmpty)
    }
}
