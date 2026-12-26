import Foundation
import Testing
@testable import HostdeckFTP

private func utc(_ y: Int, _ mo: Int, _ d: Int, _ h: Int = 0, _ mi: Int = 0, _ s: Int = 0) -> Date {
    var c = Calendar(identifier: .gregorian)
    c.timeZone = TimeZone(identifier: "UTC")!
    return c.date(from: DateComponents(year: y, month: mo, day: d, hour: h, minute: mi, second: s))!
}

@Suite(.english)
struct FTPRepliesTests {
    @Test func multilineReply() {
        var parser = FTPReplyParser()
        let lines = ["211-Features:", " MLSD", " UTF8", "211 End"]
        var replies: [FTPReply] = []
        for l in lines {
            if let r = parser.feed(Data((l + "\r\n").utf8)) { replies.append(r) }
        }
        #expect(replies.count == 1)
        #expect(replies[0].code == 211)
        let f = FTPFeatures(feat: replies[0])
        #expect(f.mlsd && f.utf8)
        #expect(!f.mlst && !f.size && !f.mdtm && !f.epsv)
    }

    @Test func mlstOnlyFeat() {
        let f = FTPFeatures(feat: FTPReply(code: 211, lines: ["Features:", " MLST type*;size*;modify*;", "End"]))
        #expect(f.mlst && f.mlsd)
    }

    @Test func innerLinesWithOtherCodeAreText() {
        var parser = FTPReplyParser()
        #expect(parser.feed(Data("220-Hello\r\n".utf8)) == nil)
        #expect(parser.feed(Data("550 not an end\r\n".utf8)) == nil)
        let r = parser.feed(Data("220 Bye\r\n".utf8))
        #expect(r?.code == 220)
        #expect(r?.lines.count == 3)
        #expect(r?.text == "Hello 550 not an end Bye")
    }

    @Test func singleLine() {
        var parser = FTPReplyParser()
        let r = parser.feed(Data("230 Logged in\r\n".utf8))
        #expect(r == FTPReply(code: 230, lines: ["Logged in"]))
    }

    @Test func epsvAndPasv() {
        #expect(FTPPassive.parseEPSV(FTPReply(code: 229, lines: ["Entering Extended Passive Mode (|||21105|)"])) == 21105)
        let p = FTPPassive.parsePASV(FTPReply(code: 227, lines: ["Entering Passive Mode (172,17,0,3,82,49)."]))
        #expect(p?.host == "172.17.0.3")
        #expect(p?.port == 21041)
        #expect(FTPPassive.parsePASV(FTPReply(code: 227, lines: ["nonsense"])) == nil)
        #expect(FTPPassive.parseEPSV(FTPReply(code: 229, lines: ["nonsense"])) == nil)
    }

    @Test func pasvPrivateAddressUsesControlHost() {
        for h in ["192.168.1.5", "10.0.0.1", "172.20.1.1", "127.0.0.1", "0.0.0.0"] {
            #expect(FTPPassive.dataHost(pasvHost: h, controlHost: "ftp.example.com", controlPeerIP: "203.0.113.7") == "ftp.example.com")
        }
    }

    @Test func pasvForeignAddressUsesControlHost() {
        #expect(FTPPassive.dataHost(pasvHost: "198.51.100.9", controlHost: "ftp.example.com", controlPeerIP: "203.0.113.7") == "ftp.example.com")
        #expect(FTPPassive.dataHost(pasvHost: "203.0.113.7", controlHost: "ftp.example.com", controlPeerIP: "203.0.113.7") == "203.0.113.7")
    }

    @Test func mdtm() {
        #expect(FTPTime.parseMDTM("20261121093005") == utc(2026, 11, 21, 9, 30, 5))
        let frac = FTPTime.parseMDTM("20261121093005.123")
        #expect(frac != nil)
        #expect(abs(frac!.timeIntervalSince(utc(2026, 11, 21, 9, 30, 5)) - 0.123) < 0.001)
        #expect(FTPTime.parseMDTM("garbage") == nil)
        #expect(FTPTime.parseMDTM("2026112109") == nil)
    }

    @Test func mfmtIsAFeature() {
        #expect(FTPFeatures(feat: FTPReply(code: 211, lines: ["Features:", " MDTM", " MFMT", "End"])).mfmt)
        #expect(!FTPFeatures(feat: FTPReply(code: 211, lines: ["Features:", " MDTM", " MFF modify;", "End"])).mfmt)
    }

    @Test func mfmtDates() throws {
        let whole = utc(2026, 12, 26, 10, 12, 0)
        let text = try #require(FTPTime.formatMFMT(whole.addingTimeInterval(0.9)))
        #expect(text == "20261226101200")
        #expect(FTPTime.parseMDTM(text) == whole)
        #expect(FTPTime.formatMFMT(utc(2026, 1, 2, 3, 4, 5)) == "20260102030405")
        // Down, also before 1970.
        #expect(FTPTime.formatMFMT(Date(timeIntervalSince1970: -0.5)) == "19691231235959")
        #expect(FTPTime.formatMFMT(utc(9999, 12, 31, 23, 59, 59)) == "99991231235959")
        // A year has four digits.
        #expect(FTPTime.formatMFMT(utc(10000, 1, 1)) == nil)
        #expect(FTPTime.formatMFMT(.distantPast.addingTimeInterval(-400 * 86400)) == nil)
        #expect(FTPTime.formatMFMT(Date(timeIntervalSince1970: .infinity)) == nil)
        #expect(FTPTime.formatMFMT(Date(timeIntervalSince1970: .nan)) == nil)
    }
}
