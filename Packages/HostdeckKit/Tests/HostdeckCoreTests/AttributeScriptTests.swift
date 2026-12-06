import Foundation
import Testing
@testable import HostdeckCore

@Suite(.english)
struct AttributeScriptTests {
    private func file(_ path: String, _ mode: String? = "600") -> RemoteItem {
        RemoteItem(path: path, name: "x", kind: .file, permissions: mode.flatMap { Permissions(octal: $0) })
    }

    private func decode(_ wrapped: String) -> String? {
        guard let r = wrapped.range(of: "printf %s "), let e = wrapped.range(of: " | base64") else { return nil }
        guard let d = Data(base64Encoded: String(wrapped[r.upperBound..<e.lowerBound])) else { return nil }
        return String(decoding: d, as: UTF8.self)
    }

    @Test func scriptQuotesPathsAndUsesDoubleDash() {
        var edit = PermissionsEdit(originals: [Permissions(octal: "600")])
        edit.setOctalText("644")
        let change = AttributeChange(permissions: edit)
        let script = AttributeScript.script(for: change, items: [file("/srv/it's -x/a b")])
        #expect(script.contains("chmod -- 644 '/srv/it'\\''s -x/a b'"))
    }

    @Test func unchangedItemsAndLinksAreSkipped() {
        var edit = PermissionsEdit(originals: [Permissions(octal: "644")])
        edit.setOctalText("644")
        var change = AttributeChange(permissions: edit)
        change.owner = "deploy"
        let link = RemoteItem(path: "/l", name: "l", kind: .symlink(target: .file), permissions: Permissions(octal: "777"))
        let script = AttributeScript.script(for: change, items: [file("/a", "644"), link])
        #expect(!script.contains("chmod"))
        #expect(!script.contains("'/l'"))
        #expect(script.contains("chown -- deploy '/a'"))
    }

    @Test func chownComesBeforeChmodSoSpecialBitsSurvive() {
        var edit = PermissionsEdit(originals: [Permissions(octal: "755")])
        edit.setOctalText("4755")
        var c = AttributeChange(permissions: edit)
        c.owner = "nobody"
        let script = AttributeScript.script(for: c, items: [file("/s", "755")])
        let chown = script.range(of: "chown -- nobody '/s'")
        let chmod = script.range(of: "chmod -- 4755 '/s'")
        #expect(chown != nil && chmod != nil)
        if let a = chown, let b = chmod { #expect(a.lowerBound < b.lowerBound) }
    }

    @Test func directoriesGetFiveDigitModeSoSpecialBitsClear() {
        var edit = PermissionsEdit(originals: [Permissions(octal: "2775")])
        edit.setOctalText("0755")
        let dir = RemoteItem(path: "/d", name: "d", kind: .directory, permissions: Permissions(octal: "2775"))
        let script = AttributeScript.script(for: AttributeChange(permissions: edit), items: [dir])
        #expect(script.contains("chmod -- 00755 '/d'"))
        var edit2 = PermissionsEdit(originals: [Permissions(octal: "644")])
        edit2.setOctalText("0600")
        #expect(AttributeScript.script(for: AttributeChange(permissions: edit2), items: [file("/f", "644")]).contains("chmod -- 600 '/f'"))
    }

    @Test func ownerAndGroupForms() {
        var c = AttributeChange()
        c.owner = "a"; c.group = "b"
        #expect(AttributeScript.script(for: c, items: [file("/x")]).contains("chown -- a:b '/x'"))
        c.owner = nil
        #expect(AttributeScript.script(for: c, items: [file("/x")]).contains("chgrp -- b '/x'"))
    }

    @Test func recursiveScriptSkipsLinksAndAppliesOnlyFilled() {
        var c = AttributeChange()
        c.owner = "www-data"
        c.recursive = true
        c.innerFolderMode = Permissions(octal: "755")
        let dir = RemoteItem(path: "/srv/app", name: "app", kind: .directory, permissions: Permissions(octal: "755"))
        let script = AttributeScript.script(for: c, items: [dir])
        #expect(script.contains("chown -R -- www-data '/srv/app'"))
        #expect(script.contains("find -P -- '/srv/app' -mindepth 1 ! -type l -type d -exec chmod -- 00755 {} +"))
        #expect(!script.contains("-type f"))
        #expect(!script.contains("-L"))
    }

    @Test func wrappedIsLoginShellAgnostic() throws {
        let plain = AttributeScript.wrapped("echo hi", sudo: .none)
        #expect(plain.range(of: #"^sh -c 'eval "\$\(printf %s [A-Za-z0-9+/=]+ \| base64 -d\)"'$"#, options: .regularExpression) != nil)
        #expect(decode(plain) == "LC_ALL=C; export LC_ALL; echo hi")
        #expect(decode(AttributeScript.wrapped("echo hi", sudo: .noPassword)) == "LC_ALL=C; export LC_ALL; sudo -n -- sh -c 'echo hi'")
        let pw = AttributeScript.wrapped("echo hi", sudo: .withPassword)
        #expect(decode(pw) == "LC_ALL=C; export LC_ALL; sudo -S -p '' -- sh -c 'echo hi'")
    }
}
