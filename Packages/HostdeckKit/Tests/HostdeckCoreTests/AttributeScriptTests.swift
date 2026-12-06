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

    @Test func toolErrorsGoToATemporaryFile() {
        var c = AttributeChange(owner: "a", recursive: true, innerFileMode: Permissions(octal: "644"))
        c.group = "b"
        let dir = RemoteItem(path: "/d", name: "d", kind: .directory, permissions: Permissions(octal: "755"))
        let script = AttributeScript.script(for: c, items: [dir])
        #expect(script.contains("chown -R -- a:b '/d' 2>&3 || rc=1"))
        #expect(script.contains("-exec chmod -- 644 {} + 2>&3 || rc=1"))
        // Every tool line sends its errors to descriptor 3; nothing reads standard input.
        for line in script.split(separator: "\n") where line.hasPrefix("chown") || line.hasPrefix("find") {
            #expect(line.contains(" 2>&3 "), "\(line)")
        }
        #expect(!script.contains("<"))
        #expect(script.hasSuffix("[ \"$rc\" = 0 ]"))
    }

    /// Runs `script` with /bin/sh, with `tools` (name → shell body) first in PATH.
    private func run(_ script: String, tools: [String: String]) throws -> (status: Int32, stderr: String, temp: [String]) {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("hostdeck-script-\(UUID().uuidString)")
        let bin = dir.appendingPathComponent("bin"), tmp = dir.appendingPathComponent("tmp")
        try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        for (name, body) in tools {
            let url = bin.appendingPathComponent(name)
            try ("#!/bin/sh\n" + body).write(to: url, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
        }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = ["-c", script]
        process.environment = ["PATH": bin.path + ":/usr/bin:/bin", "TMPDIR": tmp.path + "/", "LC_ALL": "C"]
        let errors = Pipe()
        process.standardError = errors
        process.standardOutput = FileHandle.nullDevice
        process.standardInput = FileHandle.nullDevice
        try process.run()
        let data = errors.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        let left = try FileManager.default.contentsOfDirectory(atPath: tmp.path)
        return (process.terminationStatus, String(decoding: data, as: UTF8.self), left)
    }

    @Test func manyErrorsAreCutToTheFirstLinesAndTheRefusal() throws {
        // A refused `chgrp -R` on a big tree: one line per file, far more than a command may write.
        let chgrp = """
            i=0; while [ $i -lt 20000 ]; do i=$((i+1)); echo "chgrp: changing group of 'f$i': Operation not permitted" >&2; done
            exit 1
            """
        var c = AttributeChange(group: "staff", recursive: true)
        c.owner = nil
        let dir = RemoteItem(path: "/d", name: "d", kind: .directory)
        let result = try run(AttributeScript.script(for: c, items: [dir]), tools: ["chgrp": chgrp])
        #expect(result.status == 1)
        #expect(result.stderr.utf8.count <= 9 * 1024)
        #expect(result.stderr.hasPrefix("chgrp: changing group of 'f1': Operation not permitted\n"))
        #expect(result.temp.isEmpty)

        // A refusal after other errors is still reported.
        let mixed = """
            i=0; while [ $i -lt 100 ]; do i=$((i+1)); echo "chgrp: invalid thing $i" >&2; done
            echo "chgrp: changing group of 'x': Operation not permitted" >&2
            exit 1
            """
        let late = try run(AttributeScript.script(for: c, items: [dir]), tools: ["chgrp": mixed])
        #expect(late.status == 1)
        #expect(late.stderr.contains("chgrp: invalid thing 1\n"))
        #expect(!late.stderr.contains("chgrp: invalid thing 100\n"))
        #expect(late.stderr.contains("chgrp: changing group of 'x': Operation not permitted"))

        // Success: nothing written, status 0, the temporary file removed.
        let fine = try run(AttributeScript.script(for: c, items: [dir]), tools: ["chgrp": "exit 0"])
        #expect(fine.status == 0)
        #expect(fine.stderr.isEmpty)
        #expect(fine.temp.isEmpty)
    }

    @Test func wrappedIsLoginShellAgnostic() throws {
        let plain = AttributeScript.wrapped("echo hi", sudo: .none)
        #expect(plain.range(of: #"^sh -c 'eval "\$\(printf %s [A-Za-z0-9+/=]+ \| base64 -d\)"'$"#, options: .regularExpression) != nil)
        #expect(decode(plain) == "LC_ALL=C; export LC_ALL; echo hi")
        // The shell sudo starts sets the C locale itself: a strict `env_keep` may drop LC_ALL.
        #expect(decode(AttributeScript.wrapped("echo hi", sudo: .noPassword))
                == "LC_ALL=C; export LC_ALL; sudo -n -- sh -c 'LC_ALL=C; export LC_ALL; echo hi'")
        let pw = AttributeScript.wrapped("echo 'hi'", sudo: .withPassword)
        #expect(decode(pw) == #"LC_ALL=C; export LC_ALL; sudo -S -p '' -- sh -c 'LC_ALL=C; export LC_ALL; echo '\''hi'\'''"#)
    }

    @Test func markerIsPrintedBeforeSudo() throws {
        // Printed by the login side, before sudo: it shows that the command ran at all,
        // whatever sudo answers.
        #expect(decode(AttributeScript.wrapped("echo hi", sudo: .withPassword, marker: "m-ran"))
                == #"LC_ALL=C; export LC_ALL; printf '%s\n' 'm-ran'"# + "\n"
                + "sudo -S -p '' -- sh -c 'LC_ALL=C; export LC_ALL; echo hi'")
        #expect(decode(AttributeScript.wrapped("echo hi", sudo: .none, marker: "m-ran"))
                == #"LC_ALL=C; export LC_ALL; printf '%s\n' 'm-ran'"# + "\necho hi")
    }
}
