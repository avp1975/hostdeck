import Foundation
import HostdeckCore
import Testing
@testable import HostdeckFTP

private let cal: Calendar = {
    var c = Calendar(identifier: .gregorian)
    c.timeZone = TimeZone(identifier: "UTC")!
    return c
}()
private func utc(_ y: Int, _ mo: Int, _ d: Int, _ h: Int = 0, _ mi: Int = 0, _ s: Int = 0) -> Date {
    cal.date(from: DateComponents(year: y, month: mo, day: d, hour: h, minute: mi, second: s))!
}
private let now = utc(2026, 11, 21, 12)
private let utf8 = FTPNameCodec.resolve(setting: .utf8, sample: [])
private func lines(_ s: [String]) -> [Data] { s.map { Data($0.utf8) } }

@Suite(.english)
struct FTPListingTests {
    @Test func unixListingVariants() {
        let items = FTPListing.parseLIST(lines([
            "total 48",
            "-rw-r--r--   1 tester users     1234 Nov 20 10:15 my file.txt",
            "drwxr-xr-x 2 tester users 4096 Mar  3  2024 sub",
            "lrwxrwxrwx 1 tester users 3 Nov 20 10:15 link-dir -> sub",
            "-rw-r--r-- 1 1000 1000 5 Dec 30 23:59 future.txt",
            "drwxr-xr-x 2 tester users 4096 Nov 20 10:15 .",
            "drwxr-xr-x 2 tester users 4096 Nov 20 10:15 ..",
        ]), folder: "/", codec: utf8, now: now).items
        #expect(items.count == 4)
        let f = items[0]
        #expect(f.name == "my file.txt")
        #expect(f.path == "/my file.txt")
        #expect(f.kind == .file)
        #expect(f.size == 1234)
        #expect(f.permissions == Permissions(mode: 0o644))
        #expect(f.owner == "tester")
        #expect(f.group == "users")
        #expect(f.modified == utc(2026, 11, 20, 10, 15))
        #expect(items[1].kind == .directory)
        #expect(items[1].modified == utc(2024, 3, 3))
        #expect(items[2].name == "link-dir")
        #expect(items[2].kind == .symlink(target: nil))
        #expect(items[3].modified == utc(2025, 12, 30, 23, 59))
    }

    @Test func pathJoinedWithFolder() {
        let items = FTPListing.parseLIST(lines(["-rw-r--r-- 1 u g 1 Nov 20 10:15 a.txt"]), folder: "/srv/data", codec: utf8, now: now).items
        #expect(items.first?.path == "/srv/data/a.txt")
    }

    @Test func namesKeepInnerAndLeadingSpaces() {
        let items = FTPListing.parseLIST(lines(["-rw-r--r-- 1 u g 1 Nov 20 10:15  two  spaces"]), folder: "/", codec: utf8, now: now).items
        #expect(items.first?.name == " two  spaces")
    }

    @Test func windowsListing() {
        let items = FTPListing.parseLIST(lines([
            "11-20-26  10:15AM       <DIR>          sub",
            "11-20-26  03:04PM                 1234 a b.txt",
        ]), folder: "/", codec: utf8, now: now).items
        #expect(items.count == 2)
        #expect(items[0].kind == .directory)
        #expect(items[0].name == "sub")
        #expect(items[1].kind == .file)
        #expect(items[1].size == 1234)
        #expect(items[1].name == "a b.txt")
        #expect(items[1].modified == utc(2026, 11, 20, 15, 4))
    }

    @Test func mlsdFacts() {
        let items = FTPListing.parseMLSD(lines([
            "type=cdir;modify=20261121093005; .",
            "type=pdir;modify=20261121093005; ..",
            "type=file;size=12;modify=20261121093005;UNIX.mode=0644;UNIX.owner=tester; my file.txt",
            "type=dir;modify=20261121093005; sub",
            "type=OS.unix=symlink;modify=20261121093005; link",
        ]), folder: "/d", codec: utf8).items
        #expect(items.count == 3)
        #expect(items[0].name == "my file.txt")
        #expect(items[0].path == "/d/my file.txt")
        #expect(items[0].size == 12)
        #expect(items[0].permissions == Permissions(mode: 0o644))
        #expect(items[0].owner == "tester")
        #expect(items[0].modified == utc(2026, 11, 21, 9, 30, 5))
        #expect(items[1].kind == .directory)
        #expect(items[2].kind == .symlink(target: nil))
    }

    @Test func mlstFacts() {
        let item = FTPListing.parseMLSTFacts(Data("Type=file;Size=7;Modify=20261121093005; a.txt".utf8), path: "/x/a.txt", codec: utf8)
        #expect(item?.path == "/x/a.txt")
        #expect(item?.name == "a.txt")
        #expect(item?.size == 7)
    }

    /// From a reply line (already text): the name is the path's, whatever the line says.
    @Test func mlstFactsFromReplyText() {
        let link = FTPListing.parseMLSTFacts(text: " type=OS.unix=slink:;size=3;UNIX.mode=0777; /x/\u{41E}\u{442}\u{447}\u{451}\u{442}",
                                             path: "/x/\u{41E}\u{442}\u{447}\u{451}\u{442}")
        #expect(link?.kind == .symlink(target: nil))
        #expect(link?.name == "\u{41E}\u{442}\u{447}\u{451}\u{442}")
        #expect(link?.permissions == Permissions(mode: 0o777))
        #expect(FTPListing.parseMLSTFacts(text: "no facts here", path: "/x") == nil)
        #expect(FTPListing.parseMLSTFacts(text: "type=dir; /", path: "/")?.name == "/")
    }

    @Test func unparseableLinesAreSkipped() {
        let items = FTPListing.parseLIST(lines(["garbage", "-rw-r--r-- 1 u g 1 Nov 20 10:15 ok.txt"]), folder: "/", codec: utf8, now: now).items
        #expect(items.map(\.name) == ["ok.txt"])
    }

    private static let odd = "-rw-r--r-- 1 ann domain users 5 Dec 20 10:12 lost.txt"

    /// A line that is not understood may be a file; one that names no entry, or a header, is not.
    @Test(arguments: [
        ([odd], true), (["garbage"], true), ([odd + " ."], true), (["lrwxrwxrwx 1 ann domain users 1 Dec 20 10:12 here -> ."], true),
        (["-rw-r--r-- 1 u g 5 Nov 31 10:15 bad.txt"], true),
        ([], false), (["", "total 48", "drwxr-xr-x 2 u g 4096 Nov 20 10:15 .", "drwxr-xr-x 2 u g 4096 Nov 20 10:15 .."], false),
    ])
    func leftOutOfAList(_ more: [String], _ isIncomplete: Bool) {
        let listing = FTPListing.parseLIST(lines(["-rw-r--r-- 1 u g 1 Nov 20 10:15 ok.txt"] + more), folder: "/", codec: utf8, now: now)
        #expect(listing.items.map(\.name) == ["ok.txt"])
        #expect(listing.isIncomplete == isIncomplete)
    }

    @Test(arguments: [
        (["type=file;size=1"], true), (["type=file;size=1; .."], true), (["type=dir; .."], false), (["type=OS.unix=slink:My Files;size=2; .."], true),
        (["size=1; lost.txt"], true), (["type=file;size=1 .."], true),
        (["type=cdir; .", "type=pdir; ..", "type=cdir; /d", ""], false),
        // Without the last ";".
        (["type=cdir .", "size=4096;type=cdir .", "type=dir ..", "modify=20261121093005;type=pdir .."], false),
    ])
    func leftOutOfAnMLSD(_ more: [String], _ isIncomplete: Bool) {
        let listing = FTPListing.parseMLSD(lines(["type=file;size=1; ok.txt"] + more), folder: "/", codec: utf8)
        #expect(listing.items.map(\.name) == ["ok.txt"])
        #expect(listing.isIncomplete == isIncomplete)
    }

    /// What follows the facts may be more of them. It is shown all the same: it can be a name.
    @Test(arguments: [
        ("type=file;size=20; a=1; b.txt", "a=1; b.txt"), ("type=file;size=20 a=1; b.txt", "a=1; b.txt"),
        ("type=OS.unix=slink:a; b;size=20;modify=20261121093005; lost.txt", "b;size=20;modify=20261121093005; lost.txt"),
        ("type=OS.unix=slink:My Files;size=20 x.txt", "Files;size=20 x.txt"),
        ("type=OS.unix=slink:My Files;size=20 a; b.txt", "a; b.txt"),
        ("type=file;UNIX.group=domain users;size=20 x.txt", "users;size=20 x.txt"),
    ])
    func aNameThatLooksLikeFacts(_ line: String, _ name: String) {
        let listing = FTPListing.parseMLSD(lines(["type=file;size=1; ok.txt", line]), folder: "/", codec: utf8)
        #expect(listing.items.map(\.name) == ["ok.txt", name])
        #expect(listing.isIncomplete)
    }

    /// The facts may have spaces in them, and so may the name; the name may have anything else as well.
    @Test(arguments: [
        ("type=OS.unix=slink:My Files;size=20;modify=20261121093005; x.txt", "x.txt"),
        ("type=OS.unix=slink:/a b/c d;size=20; x; y z.txt", "x; y z.txt"),
        ("type=file;UNIX.group=domain users;size=20; x.txt", "x.txt"),
        ("type=file;size=20; a = b; c.txt", "a = b; c.txt"), ("type=file;size=20; a;b.txt", "a;b.txt"),
        ("type=file;size=20;  x", " x"), ("type=file;size=20 a b.txt", "a b.txt"),
        ("type=file;size=20 a; b.txt", "a; b.txt"), ("size=20;type=file a; b.txt", "a; b.txt"), ("type=file;size=20 a=b.txt", "a=b.txt"),
        ("type=file;size=20;modify=20261121093005 a; b.txt", "a; b.txt"),
    ])
    func whereTheFactsEnd(_ line: String, _ name: String) {
        let listing = FTPListing.parseMLSD(lines([line]), folder: "/d", codec: utf8)
        #expect(listing.items.map(\.name) == [name])
        #expect(listing.items.first?.size == 20)
        #expect(!listing.isIncomplete)
        let reply = " " + line.replacingOccurrences(of: name, with: "/d/" + name)
        #expect(FTPListing.parseMLSTFacts(text: reply, path: "/d/" + name) == listing.items.first)
        #expect(FTPListing.parseMLSTFacts(Data(reply.utf8), path: "/d/" + name, codec: utf8) == listing.items.first)
    }

    @Test func cp1251NamesDecoded() {
        let codec = FTPNameCodec.resolve(setting: .windows1251, sample: [])
        let line = Data("-rw-r--r-- 1 u g 1 Nov 20 10:15 ".utf8) + Data([0xCE, 0xF2, 0xF7, 0xB8, 0xF2])
        let items = FTPListing.parseLIST([line], folder: "/", codec: codec, now: now).items
        #expect(items.first?.name == "\u{41E}\u{442}\u{447}\u{451}\u{442}")
    }

    @Test func groupLessUnixLine() {
        let items = FTPListing.parseLIST(lines(["-rw-r--r-- 1 owner 1234 Nov 20 10:15 name"]), folder: "/", codec: utf8, now: now).items
        #expect(items.count == 1)
        #expect(items[0].size == 1234)
        #expect(items[0].owner == "owner")
        #expect(items[0].group == nil)
        #expect(items[0].name == "name")
    }

    @Test func modeMarkersAccepted() {
        for m in ["+", "@", "."] {
            let items = FTPListing.parseLIST(lines(["-rw-r--r--\(m) 1 u g 5 Nov 20 10:15 x.txt"]), folder: "/", codec: utf8, now: now).items
            #expect(items.first?.name == "x.txt")
            #expect(items.first?.permissions == Permissions(mode: 0o644))
        }
    }

    @Test func unixTimeWithSeconds() {
        let items = FTPListing.parseLIST(lines(["-rw-r--r-- 1 u g 5 Nov 20 10:15:42 x.txt"]), folder: "/", codec: utf8, now: now).items
        #expect(items.first?.modified == utc(2026, 11, 20, 10, 15, 42))
    }

    @Test func impossibleDatesAreRejected() {
        let items = FTPListing.parseLIST(lines([
            "-rw-r--r-- 1 u g 5 Nov 31 10:15 bad.txt",
            "-rw-r--r-- 1 u g 5 Feb 29  2025 bad2.txt",
            "-rw-r--r-- 1 u g 5 Feb 29  2024 ok.txt",
        ]), folder: "/", codec: utf8, now: now).items
        #expect(items.map(\.name) == ["ok.txt"])
    }

    @Test func windows24HourTime() {
        let items = FTPListing.parseLIST(lines(["11-20-26  15:04  1234 a.txt"]), folder: "/", codec: utf8, now: now).items
        #expect(items.first?.modified == utc(2026, 11, 20, 15, 4))
        #expect(items.first?.size == 1234)
    }
}
