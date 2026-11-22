import Foundation
import Testing
@testable import HostdeckCore

@Suite(.english)
struct FileKindTests {
    @Test func fileKindDetection() {
        let png = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 0, 0, 0, 0x0D])
        let jpeg = Data([0xFF, 0xD8, 0xFF, 0xE0, 0, 0x10])
        let zip = Data([0x50, 0x4B, 0x03, 0x04, 0x14, 0x00, 0x00, 0x00])
        #expect(FileKind.detect(name: "a.png", head: png) == .image)
        #expect(FileKind.detect(name: "a", head: jpeg) == .image)
        #expect(FileKind.detect(name: "a", head: Data("GIF89a....".utf8)) == .image)
        #expect(FileKind.detect(name: "a", head: Data("GIF87a....".utf8)) == .image)
        #expect(FileKind.detect(name: "a", head: Data("RIFF\u{1}\u{2}\u{3}\u{4}WEBPVP8 ".utf8)) == .image)
        #expect(FileKind.detect(name: "a", head: Data([0, 0, 1, 0, 1, 0])) == .image)
        #expect(FileKind.detect(name: "a", head: Data("BM\u{1}\u{2}".utf8)) == .image)
        #expect(FileKind.detect(name: "a", head: Data([0x49, 0x49, 0x2A, 0x00, 8])) == .image)
        #expect(FileKind.detect(name: "a", head: Data([0x4D, 0x4D, 0x00, 0x2A, 8])) == .image)
        #expect(FileKind.detect(name: "i.svg", head: Data("<?xml version=\"1.0\"?><svg/>".utf8)) == .text)
        #expect(FileKind.detect(name: "i.svg", head: Data("\n  <svg xmlns=\"x\"/>".utf8)) == .text)
        #expect(FileKind.detect(name: "a.zip", head: zip) == .other)
        #expect(FileKind.detect(name: "a.txt", head: Data("hello\n".utf8)) == .text)
        #expect(FileKind.detect(name: "empty", head: Data()) == .text)
        #expect(FileKind.detect(name: "a.bin", head: Data([1, 2, 0, 3])) == .other)
        // Windows-1251 / Latin-1 text still counts as text
        #expect(FileKind.detect(name: "a", head: Data([0xCF, 0xF0, 0xE8, 0xE2])) == .text)
    }

    @Test func editAccessThresholds() {
        let mb = 1024 * 1024
        #expect(EditAccess(size: 0) == .editable)
        #expect(EditAccess(size: UInt64(5 * mb)) == .editable)
        #expect(EditAccess(size: UInt64(5 * mb + 1)) == .readOnlyTooLarge)
        #expect(EditAccess(size: UInt64(20 * mb)) == .readOnlyTooLarge)
        #expect(EditAccess(size: UInt64(20 * mb + 1)) == .notOpenable)
        #expect(EditLimit.editableBytes == 5 * mb)
        #expect(EditLimit.readOnlyBytes == 20 * mb)
    }

    @Test func snapshotMatches() {
        let t = Date(timeIntervalSince1970: 1_700_000_000.0)
        func item(_ size: UInt64?, _ date: Date?) -> RemoteItem {
            RemoteItem(path: "/a", name: "a", kind: .file, size: size, modified: date)
        }
        let snap = RemoteFileSnapshot(item(10, t))
        #expect(snap.matches(item(10, t)))
        #expect(snap.matches(item(10, t.addingTimeInterval(0.4))))
        #expect(!snap.matches(item(10, t.addingTimeInterval(1))))
        #expect(!snap.matches(item(11, t)))
        #expect(snap.matches(item(10, nil)))
        #expect(!snap.matches(item(11, nil)))
        #expect(RemoteFileSnapshot(item(nil, nil)).matches(item(nil, nil)))
        #expect(!RemoteFileSnapshot(item(nil, t)).matches(item(5, t)))
    }
}
