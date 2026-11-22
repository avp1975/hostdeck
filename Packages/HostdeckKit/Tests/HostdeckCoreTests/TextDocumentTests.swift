import Foundation
import Testing
@testable import HostdeckCore

@Suite(.english)
struct TextDocumentTests {
    // Byte-exact mirrors of /config/fixtures/text/* written by scripts/it-up.sh.
    static let utf8php = Data("<?php\necho \"\u{41F}\u{440}\u{438}\u{432}\u{435}\u{442}, \u{43C}\u{438}\u{440}\";\n".utf8)
    static let utf8bom = Data([0xEF, 0xBB, 0xBF]) + Data("\u{422}\u{435}\u{43A}\u{441}\u{442} \u{441} BOM.\n".utf8)
    static let cp1251: Data = Data([0xCF, 0xF0, 0xE8, 0xE2, 0xE5, 0xF2, 0x2C, 0x20, 0xEC, 0xE8, 0xF0, 0x21, 0x20,
                                    0xDD, 0xF2, 0xEE, 0x20, 0xF2, 0xE5, 0xEA, 0xF1, 0xF2, 0x20, 0xE2, 0x20,
                                    0xEA, 0xEE, 0xE4, 0xE8, 0xF0, 0xEE, 0xE2, 0xEA, 0xE5, 0x20])
        + Data("Windows-1251.\n".utf8)
    static let crlf = Data("line 1\r\nline 2\r\n".utf8)
    static let mixed = Data("unix\nwindows\r\nold mac\rend\n".utf8)
    static let noFinal = Data("first\nlast".utf8)
    static let latin1 = Data([0x43, 0x61, 0x66, 0xE9, 0x20, 0x63, 0x72, 0xE8, 0x6D, 0x65, 0x2C, 0x20,
                              0x6E, 0x61, 0xEF, 0x76, 0x65, 0x20, 0x66, 0x61, 0xE7, 0x61, 0x64, 0x65, 0x2E, 0x0A])
    static let empty = Data()

    static var all: [Data] { [utf8php, utf8bom, cp1251, crlf, mixed, noFinal, latin1, empty] }

    @Test func roundTripIsByteExact() throws {
        for data in Self.all {
            let doc = try TextDocument(data: data)
            #expect(try doc.encoded() == data)
        }
        // odd bytes: invalid UTF-8 tail mixed with ASCII is decoded as some 8-bit encoding and still round-trips
        let odd = Data("abc".utf8) + Data([0xC3, 0x28, 0xFF])
        #expect(try TextDocument(data: odd).encoded() == odd)
        let utf16 = Data([0xFF, 0xFE, 0x41, 0x00, 0x42, 0x00])
        #expect(try TextDocument(data: utf16).encoded() == utf16)
    }

    @Test func detectsCp1251() throws {
        let hello = Data([0xCF, 0xF0, 0xE8, 0xE2, 0xE5, 0xF2, 0x2C, 0x20, 0xEC, 0xE8, 0xF0])
        let doc = try TextDocument(data: hello)
        #expect(doc.encoding == .windows1251)
        #expect(doc.text == "\u{41F}\u{440}\u{438}\u{432}\u{435}\u{442}, \u{43C}\u{438}\u{440}")
        #expect(try TextDocument(data: Self.cp1251).encoding == .windows1251)
        #expect(try TextDocument(data: Self.latin1).encoding == .isoLatin1)
        #expect(try TextDocument(data: Self.latin1).text == "Café crème, naïve façade.\n")
        #expect(try TextDocument(data: Self.utf8php).encoding == .utf8)
        #expect(try TextDocument(data: Data("plain ascii".utf8)).encoding == .utf8)
        #expect(try TextDocument(data: Self.empty).encoding == .utf8)
    }

    @Test func detectsBOM() throws {
        let doc = try TextDocument(data: Self.utf8bom)
        #expect(doc.encoding == .utf8)
        #expect(doc.hasBOM)
        #expect(doc.text == "\u{422}\u{435}\u{43A}\u{441}\u{442} \u{441} BOM.\n")
        let le = try TextDocument(data: Data([0xFF, 0xFE, 0x41, 0x00, 0x3E, 0x04]))
        #expect(le.encoding == .utf16LE)
        #expect(le.hasBOM)
        #expect(le.text == "A\u{43E}")
        let be = try TextDocument(data: Data([0xFE, 0xFF, 0x00, 0x41, 0x04, 0x3E]))
        #expect(be.encoding == .utf16BE)
        #expect(be.text == "A\u{43E}")
        #expect(try !TextDocument(data: Self.utf8php).hasBOM)
    }

    @Test func crlfPreserved() throws {
        let doc = try TextDocument(data: Self.crlf)
        #expect(doc.lineEnding == .crlf)
        #expect(doc.text == "line 1\r\nline 2\r\n")
        #expect(doc.endsWithNewline)
        #expect(try TextDocument(data: Self.utf8php).lineEnding == .lf)
        #expect(try TextDocument(data: Data("a\rb\r".utf8)).lineEnding == .cr)
    }

    @Test func mixedEolPreserved() throws {
        let doc = try TextDocument(data: Self.mixed)
        #expect(doc.lineEnding == .mixed)
        #expect(doc.text == "unix\nwindows\r\nold mac\rend\n")
        var edited = doc
        edited.text += "x"
        #expect(try edited.encoded() == Self.mixed + Data("x".utf8))
    }

    /// The editor inserts `\n` for Enter: a CRLF file must still be all CRLF when saved.
    @Test func crlfDocumentKeepsCrlfAfterEdit() throws {
        var doc = try TextDocument(data: Self.crlf)
        doc.text += "\nnew"
        let bytes = [UInt8](try doc.encoded())
        #expect(bytes == Array("line 1\r\nline 2\r\n\r\nnew".utf8))
        for (i, byte) in bytes.enumerated() where byte == 0x0A {
            #expect(i > 0 && bytes[i - 1] == 0x0D)
        }
        // A lone \r becomes \r\n too; existing \r\n is not doubled.
        doc.text = "a\rb\r\nc\n"
        #expect(try doc.encoded() == Data("a\r\nb\r\nc\r\n".utf8))

        // A CR file stays CR.
        var cr = try TextDocument(data: Data("a\rb\r".utf8))
        cr.text = "a\rb\r\nc\nd"
        #expect(try cr.encoded() == Data("a\rb\rc\rd".utf8))

        // An LF file keeps whatever was typed.
        var lf = try TextDocument(data: Self.utf8php)
        lf.text = "x\r\ny\n"
        #expect(try lf.encoded() == Data("x\r\ny\n".utf8))
    }

    @Test func crlfRoundTripAfterEditThenSaveIsStable() throws {
        var doc = try TextDocument(data: Self.crlf)
        doc.text += "line 3\n"
        let saved = try doc.encoded()
        #expect(saved == Data("line 1\r\nline 2\r\nline 3\r\n".utf8))
        doc.markSaved(saved)
        #expect(doc.text == "line 1\r\nline 2\r\nline 3\n")  // the editor's text is not rewritten
        #expect(try doc.encoded() == saved)
        #expect(try doc.encoded() == saved)
    }

    @Test func mixedDocumentIsNotNormalized() throws {
        var doc = try TextDocument(data: Self.mixed)
        doc.text += "more\r\nand\n"
        #expect(try doc.encoded() == Self.mixed + Data("more\r\nand\n".utf8))
    }

    @Test func noFinalNewlinePreserved() throws {
        let doc = try TextDocument(data: Self.noFinal)
        #expect(!doc.endsWithNewline)
        #expect(try doc.encoded() == Self.noFinal)
        #expect(try TextDocument(data: Self.empty).endsWithNewline == false)
    }

    @Test func editedTextKeepsEncodingAndEol() throws {
        var crlf = try TextDocument(data: Self.crlf)
        crlf.text = "line 1\r\nline 2\r\nline 3\r\n"
        #expect(try crlf.encoded() == Data("line 1\r\nline 2\r\nline 3\r\n".utf8))

        var bom = try TextDocument(data: Self.utf8bom)
        bom.text = "\u{41D}\u{43E}\u{432}\u{44B}\u{439}\n"
        #expect(try bom.encoded() == Data([0xEF, 0xBB, 0xBF]) + Data("\u{41D}\u{43E}\u{432}\u{44B}\u{439}\n".utf8))

        var cp = try TextDocument(data: Self.cp1251)
        cp.text = "\u{414}\u{430}"
        #expect(try cp.encoded() == Data([0xC4, 0xE0]))

        var le = try TextDocument(data: Data([0xFF, 0xFE, 0x41, 0x00]))
        le.text = "AB"
        #expect(try le.encoded() == Data([0xFF, 0xFE, 0x41, 0x00, 0x42, 0x00]))
        var be = try TextDocument(data: Data([0xFE, 0xFF, 0x00, 0x41]))
        be.text = "AB"
        #expect(try be.encoded() == Data([0xFE, 0xFF, 0x00, 0x41, 0x00, 0x42]))
    }

    @Test func unrepresentableReported() throws {
        var cp = try TextDocument(data: Self.cp1251)
        cp.text = "\u{41F}\u{440}\u{438}\u{432}\u{435}\u{442} 😀 \u{438} 😀 ☃"
        do {
            _ = try cp.encoded()
            Issue.record("expected throw")
        } catch {
            #expect(error == .unrepresentable(characters: "😀☃"))
            #expect(error.userMessage(encoding: .windows1251) == "The characters “😀☃” cannot be saved in Windows-1251.")
        }
        #expect(TextDocumentError.notText.userMessage == "The file does not look like text.")
        var lat = try TextDocument(data: Self.latin1)
        lat.text = "\u{41F}\u{440}\u{438}\u{432}\u{435}\u{442}"
        #expect(throws: TextDocumentError.self) { try lat.encoded() }
        #expect(TextEncoding.isoLatin1.displayName == "ISO Latin-1")
    }

    @Test func rejectsBinary() {
        #expect(throws: TextDocumentError.notText) { try TextDocument(data: Data([1, 2, 0, 3])) }
    }
}
