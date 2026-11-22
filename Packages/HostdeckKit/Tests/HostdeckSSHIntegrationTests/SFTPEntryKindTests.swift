import Testing
@testable import HostdeckSSH

/// Classification of READDIR entries; needs no stand.
@Suite("SFTP entry kind", .english)
struct SFTPEntryKindTests {
    let dirMode: UInt32 = 0o040755
    let fileMode: UInt32 = 0o100644

    @Test func linkLongnameWinsOverStatStyleDirectoryMode() {
        // A server that fills READDIR with `stat` attributes reports a link to a directory as a directory.
        let kind = SFTPFileSystem.entryKind(mode: dirMode, longname: "lrwxrwxrwx    1 tester   users  10 Nov 19 17:05 link -> ../outside")
        #expect(kind == .symlink(target: nil))
    }

    @Test func modeDecidesForOrdinaryEntries() {
        #expect(SFTPFileSystem.entryKind(mode: dirMode, longname: "drwxr-xr-x    2 tester   users  4096 Nov 19 17:05 sub") == .directory)
        #expect(SFTPFileSystem.entryKind(mode: 0o120777, longname: "") == .symlink(target: nil))
        // A longname that is not an `ls -l` line (some servers send just the name) is ignored.
        #expect(SFTPFileSystem.entryKind(mode: fileMode, longname: "lrwxname.txt") == .file)
        #expect(SFTPFileSystem.entryKind(mode: fileMode, longname: "log.txt") == .file)
    }

    @Test func longnameDecidesWithoutMode() {
        #expect(SFTPFileSystem.entryKind(mode: nil, longname: "drwxr-xr-x 2 a b 4096 Nov 19 17:05 d") == .directory)
        #expect(SFTPFileSystem.entryKind(mode: nil, longname: "-rw-r--r-- 1 a b 2 Nov 19 17:05 f") == .file)
        #expect(SFTPFileSystem.entryKind(mode: nil, longname: "lrwxrwxrwx 1 a b 3 Nov 19 17:05 l -> x") == .symlink(target: nil))
        #expect(SFTPFileSystem.entryKind(mode: nil, longname: "") == .other)
    }

    @Test func ownerAndGroupFromLongname() {
        let (owner, group) = SFTPFileSystem.ownerAndGroup("-rw-r--r--    1 root     root            2 Nov 19 17:05 my file.txt")
        #expect(owner == "root")
        #expect(group == "root")
        let (none, _) = SFTPFileSystem.ownerAndGroup("my file.txt")
        #expect(none == nil)
    }
}
