import Foundation
import Testing
@testable import HostdeckFTP

@Suite(.english)
struct FTPNameCodecTests {
    /// vsftpd (and many hosting servers) list UTF8 in FEAT but serve raw cp1251 bytes: the names decide.
    @Test func autoCp1251NamesBeatTheServersUTF8Claim() {
        let c = FTPNameCodec.resolve(setting: .auto, sample: [Data([0xCE, 0xF2])])
        #expect(c.encoding == .windowsCP1251)
    }

    @Test func autoPerNameUTF8AndCp1251Mixed() {
        // One folder, one name in UTF-8 and one in Windows-1251.
        let mixed = [Data("\u{41F}\u{440}\u{438}\u{432}\u{435}\u{442}.txt".utf8), Data([0xCF, 0xEE, 0xEA, 0xE0]) + Data(".txt".utf8)]
        let m = FTPNameCodec.resolve(setting: .auto, sample: mixed)
        #expect(mixed.map { m.decode($0) } == ["\u{41F}\u{440}\u{438}\u{432}\u{435}\u{442}.txt", "\u{41F}\u{43E}\u{43A}\u{430}.txt"])
        #expect(mixed.map { m.encode(m.decode($0)) } == mixed.map { Optional($0) })
    }

    /// Both spellings of a name in one folder: each goes back to the server as it came.
    @Test func bothSpellingsKeepTheirBytes() {
        let names = [Data("\u{E9}.txt".utf8), Data("e\u{301}.txt".utf8)]
        for sample in [names, names.reversed()] {
            let c = FTPNameCodec.resolve(setting: .auto, sample: sample)
            let decoded = sample.map { c.decode($0) }
            #expect(decoded.map { c.encode($0) } == sample.map { Optional($0) })
            #expect(decoded.map { c.encode("/dir/" + $0) } == sample.map { Data("/dir/".utf8) + $0 })
        }
    }

    /// `/` separates names whatever follows it, so a remembered name is found after it.
    @Test func slashBeforeACombiningMarkSeparates() {
        let c = FTPNameCodec.resolve(setting: .auto, sample: [Data([0xCE, 0xF2, 0xF7, 0xB8, 0xF2])])
        let bytes = Data("\u{301}b".utf8)
        let name = c.decode(bytes)
        #expect(c.encoding == .windowsCP1251)
        #expect(c.encode("/a/" + name) == Data("/a/".utf8) + bytes)
    }

    /// Reply lines (`550 /Report: …`) are text, not names: they must not land in the remembered names.
    @Test func replyTextIsNotRemembered() {
        let c = FTPNameCodec.resolve(setting: .auto, sample: [])
        let line = Data("550 ".utf8) + Data([0xCE, 0xF2, 0xF7, 0xB8, 0xF2])
        #expect(c.text(line) == "550 \u{41E}\u{442}\u{447}\u{451}\u{442}")
        #expect(c.encode("550 \u{41E}\u{442}\u{447}\u{451}\u{442}") == Data("550 \u{41E}\u{442}\u{447}\u{451}\u{442}".utf8))
    }

    @Test func autoSettlesOnFirstNonASCIISample() {
        let c = FTPNameCodec.resolve(setting: .auto, sample: [Data("readme.txt".utf8)])
        #expect(c.encoding == .utf8)
        // An ASCII-only folder gives no evidence; the first non-ASCII names decide, later ones do not.
        c.settle(sample: [Data("a.txt".utf8)])
        c.settle(sample: [Data([0xCE, 0xF2, 0xF7, 0xB8, 0xF2])])
        #expect(c.encoding == .windowsCP1251)
        c.settle(sample: [Data("\u{41E}\u{442}\u{447}\u{451}\u{442}".utf8)])
        #expect(c.encoding == .windowsCP1251)
        #expect(c.encode("\u{41D}\u{43E}\u{432}\u{430}\u{44F} \u{43F}\u{430}\u{43F}\u{43A}\u{430}") == "\u{41D}\u{43E}\u{432}\u{430}\u{44F} \u{43F}\u{430}\u{43F}\u{43A}\u{430}".data(using: .windowsCP1251))
        // Explicit settings never move.
        let fixed = FTPNameCodec.resolve(setting: .utf8, sample: [])
        fixed.settle(sample: [Data([0xCE, 0xF2, 0xF7, 0xB8, 0xF2])])
        #expect(fixed.encoding == .utf8)
    }

    @Test func autoUTF8WhenSampleIsValid() {
        let c = FTPNameCodec.resolve(setting: .auto, sample: [Data("\u{41E}\u{442}\u{447}\u{451}\u{442}.txt".utf8)])
        #expect(c.encoding == .utf8)
    }

    @Test func autoCp1251() {
        let bytes = Data([0xCE, 0xF2, 0xF7, 0xB8, 0xF2]) + Data(".txt".utf8)
        let c = FTPNameCodec.resolve(setting: .auto, sample: [bytes])
        #expect(c.encoding == .windowsCP1251)
        #expect(c.decode(bytes) == "\u{41E}\u{442}\u{447}\u{451}\u{442}.txt")
        #expect(c.encode("\u{41E}\u{442}\u{447}\u{451}\u{442}.txt") == bytes)
    }

    @Test func autoLatin1Fallback() {
        let bytes = Data([0xE9]) + Data(".txt".utf8)
        let c = FTPNameCodec.resolve(setting: .auto, sample: [bytes])
        #expect(c.encoding == .isoLatin1)
        #expect(c.decode(bytes) == "é.txt")
        #expect(c.encode(c.decode(bytes)) == bytes)
    }

    @Test func explicitSettingWins() {
        let c = FTPNameCodec.resolve(setting: .windows1251, sample: [Data("abc".utf8)])
        #expect(c.encoding == .windowsCP1251)
        let u = FTPNameCodec.resolve(setting: .utf8, sample: [])
        #expect(u.encoding == .utf8)
    }

    @Test func emptySampleWithoutHintIsUTF8() {
        #expect(FTPNameCodec.resolve(setting: .auto, sample: []).encoding == .utf8)
    }

    @Test func fallbackNameRoundTripsBytes() {
        let c = FTPNameCodec.resolve(setting: .utf8, sample: [])
        let raws = [Data("a.txt".utf8), Data([0xE9]) + Data(".txt".utf8), Data("\u{41E}\u{442}\u{447}\u{451}\u{442}".utf8)]
        let names = raws.map { c.decode($0) }
        #expect(names.map { c.encode($0) } == raws.map { Optional($0) })
        // whole path, per component
        let path = "/dir/" + names[1]
        #expect(c.encode(path) == Data("/dir/".utf8) + raws[1])
    }

    @Test func cp1251UndefinedByteRoundTrips() {
        let c = FTPNameCodec.resolve(setting: .windows1251, sample: [])
        let raw = Data([0x98, 0x2E, 0x74])
        #expect(c.encode(c.decode(raw)) == raw)
    }
}
