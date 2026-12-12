import Testing
@testable import HostdeckCore

@Suite(.english) struct ServerAddressTests {
    @Test func parsesPlainForms() {
        let a = ServerAddress.parse("tester@127.0.0.1:2222")
        #expect(a?.user == "tester" && a?.host == "127.0.0.1" && a?.port == 2222 && a?.proto == nil)
        let b = ServerAddress.parse("127.0.0.1:2222")
        #expect(b?.user == nil && b?.host == "127.0.0.1" && b?.port == 2222)
        let c = ServerAddress.parse("example.com")
        #expect(c?.host == "example.com" && c?.hasMoreThanHost == false)
        let d = ServerAddress.parse("  tester@example.com \n")
        #expect(d?.user == "tester" && d?.host == "example.com" && d?.port == nil)
        #expect(ServerAddress.parse("root@1.2.3.4")?.hasMoreThanHost == true)
    }

    @Test func parsesIPv6() {
        #expect(ServerAddress.parse("[::1]")?.host == "::1")
        let a = ServerAddress.parse("u@[fe80::1]:2200")
        #expect(a?.user == "u" && a?.host == "fe80::1" && a?.port == 2200)
        #expect(ServerAddress.parse("::1") == nil)
    }

    @Test func parsesSchemes() {
        let a = ServerAddress.parse("sftp://u@h:2222/var/www")
        #expect(a?.proto == .sftp && a?.user == "u" && a?.host == "h" && a?.port == 2222 && a?.path == "/var/www")
        #expect(ServerAddress.parse("ssh://u@h")?.proto == .sftp)
        let b = ServerAddress.parse("ftp://u:p%40ss@h/")
        #expect(b?.proto == .ftp && b?.password == "p@ss" && b?.path == "/")
        #expect(ServerAddress.parse("ftps://u@h:2121")?.proto == .ftps)
        #expect(ServerAddress.parse("FTP://u@h")?.proto == .ftp)
        #expect(ServerAddress.parse("http://h") == nil)
        let c = ServerAddress.parse("ftp://h")
        #expect(c?.host == "h" && c?.user == nil)
    }

    @Test func rejectsGarbage() {
        for s in ["", "@h", "u@", "u@h:0", "u@h:65536", "u@h:x", "u @h", "u@h:22:33"] {
            #expect(ServerAddress.parse(s) == nil, "\(s)")
        }
    }

    @Test func removesPassword() {
        #expect(ServerAddress.removingPassword(from: "ftp://u:secret@h/x") == "ftp://u@h/x")
        #expect(ServerAddress.removingPassword(from: "u:secret@h") == "u@h")
        #expect(ServerAddress.removingPassword(from: "u@h") == nil)
    }

    @Test func schemePrefixBeingTypedKeepsUser() {
        // `ftp:` typed in front of `tester@h` before `//`: the user is not a password.
        #expect(ServerAddress.removingPassword(from: "ftp:tester@h") == nil)
        #expect(ServerAddress.removingPassword(from: "ftp:/tester@h") == nil)
        #expect(ServerAddress.removingPassword(from: "SFTP:tester@h") == nil)
        #expect(ServerAddress.removingPassword(from: "ssh:tester@h") == nil)
        #expect(ServerAddress.removingPassword(from: "ftps:tester@h") == nil)
        // Once `://` is there, the password is removed as usual.
        #expect(ServerAddress.removingPassword(from: "ftp://tester:pw@h") == "ftp://tester@h")
    }

    @Test func whitespaceUserIsNotAPassword() {
        // A search such as `prod: web@x` (a space right after `:`) or `my prod:x@y` is not an address.
        #expect(ServerAddress.removingPassword(from: "prod: web@x") == nil)
        #expect(ServerAddress.removingPassword(from: "my prod:x@y") == nil)
        #expect(ServerAddress.removingPassword(from: "ftp://my u:pw@h") == nil)
    }

    /// A password the parser cannot take (`/`, a space inside) still never stays in the field: everything between
    /// the user's `:` and the last `@` goes.
    @Test func unparseablePasswordIsRemoved() {
        #expect(ServerAddress.removingPassword(from: "ftp://u:pa/ss@h") == "ftp://u@h")
        #expect(ServerAddress.removingPassword(from: "ftp://u:pa/ss@h:2121/www") == "ftp://u@h:2121/www")
        #expect(ServerAddress.removingPassword(from: "u:my pw@h") == "u@h")
        #expect(ServerAddress.removingPassword(from: "ftp://u:my pw@h") == "ftp://u@h")
        #expect(ServerAddress.removingPassword(from: "u:p@ss@h") == "u@h")
        // An address that parses keeps an `@` in its path.
        #expect(ServerAddress.removingPassword(from: "ftp://u:pw@h/a@b") == "ftp://u@h/a@b")
        // Parsed as host `admin`, port 2024: the password `2024/pw` goes all the same.
        #expect(ServerAddress.removingPassword(from: "ftp://admin:2024/pw@h") == "ftp://admin@h")
        // `@` and `:` further on, after the host, are not a password.
        #expect(ServerAddress.removingPassword(from: "ftp://u@h:21/a@b") == nil)
        #expect(ServerAddress.removingPassword(from: "ftp://h/a:b@c") == nil)
        #expect(ServerAddress.removingPassword(from: "u@[::1]:22") == nil)
    }

    @Test func plainHost() {
        for host in ["example.com", "192.168.1.10", "::1", "fe80::1", "\u{441}\u{435}\u{440}\u{432}\u{435}\u{440}.\u{440}\u{444}", "h-1_x"] {
            #expect(ServerAddress.isPlainHost(host), "\(host)")
        }
        for host in ["", "u@h", "ftp://h", "h/www", "pa ss@h", "h x", "ftp://u:pa/ss@h", "h\t"] {
            #expect(!ServerAddress.isPlainHost(host), "\(host)")
        }
    }

    @Test func pastedNameIsRecognisedOnlyAsAnAddress() {
        let url = "ftps://tester:secret@127.0.0.1:2121/config/fixtures"
        guard case .address(let a)? = ServerAddress.pastedName(url) else {
            Issue.record("expected an address"); return
        }
        #expect(a.proto == .ftps && a.host == "127.0.0.1" && a.port == 2121 && a.user == "tester"
            && a.password == "secret" && a.path == "/config/fixtures")
        #expect(ServerAddress.pastedName("prod-web") == nil)
        #expect(ServerAddress.pastedName("My server") == nil)
        #expect(ServerAddress.pastedName("example.com") == nil)
    }

    @Test func pastedNameWithAnUnparsablePasswordLosesIt() {
        #expect(ServerAddress.pastedName("my prod:x@y") == nil)
        #expect(ServerAddress.pastedName("ftp://u:pa ss@h") == .withoutPassword("ftp://u@h"))
    }

    @Test func nameWithPasswordIsFlagged() {
        #expect(ServerAddress.nameHoldsPassword("ftps://tester:secret@127.0.0.1:2121/x"))
        #expect(ServerAddress.nameHoldsPassword("u:pw@h"))
        #expect(!ServerAddress.nameHoldsPassword("prod-web"))
        #expect(!ServerAddress.nameHoldsPassword("tester@127.0.0.1"))
        #expect(!ServerAddress.nameHoldsPassword("prod: web@x"))
    }

    @Test func quickConnectTargetBracketsIPv6AndDefaultsPort() {
        #expect(ServerAddress.parse("deploy:s3cret@203.0.113.10")?.quickConnectTarget == "deploy@203.0.113.10:22")
        #expect(ServerAddress.parse("root@[2001:db8::1]")?.quickConnectTarget == "root@[2001:db8::1]:22")
        #expect(ServerAddress.parse("ftp://anon@files.example.com")?.quickConnectTarget == "anon@files.example.com:21")
        #expect(ServerAddress.parse("ftps://anon@files.example.com")?.quickConnectTarget == "anon@files.example.com:21")
        #expect(ServerAddress.parse("admin@nas:2222")?.quickConnectTarget == "admin@nas:2222")
        #expect(ServerAddress.parse("ftp://example.com")?.quickConnectTarget == nil)
    }
}
