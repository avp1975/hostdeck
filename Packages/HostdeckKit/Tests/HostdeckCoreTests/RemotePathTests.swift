import Testing
@testable import HostdeckCore

@Suite(.english)
struct RemotePathTests {
    @Test func joinHandlesRootAndTrailingSlash() {
        #expect(RemotePath.join("/", "a") == "/a")
        #expect(RemotePath.join("/var/", "www") == "/var/www")
        #expect(RemotePath.join("/var", "www") == "/var/www")
    }

    @Test func parentOfRootIsRoot() {
        #expect(RemotePath.parent("/") == "/")
        #expect(RemotePath.parent("/var") == "/")
        #expect(RemotePath.parent("/var/www") == "/var")
        #expect(RemotePath.parent("/var/www/") == "/var")
    }

    @Test func componentsForBreadcrumbs() {
        let c = RemotePath.components("/var/www")
        #expect(c.map(\.name) == ["/", "var", "www"])
        #expect(c.map(\.path) == ["/", "/var", "/var/www"])
        #expect(RemotePath.components("/").map(\.path) == ["/"])
    }

    @Test func shellQuoteEscapes() {
        #expect(RemotePath.shellQuote("it's") == "'it'\\''s'")
        #expect(RemotePath.shellQuote("-rf") == "'-rf'")
        #expect(RemotePath.shellQuote("\u{41E}\u{442}\u{447}\u{451}\u{442} 1") == "'\u{41E}\u{442}\u{447}\u{451}\u{442} 1'")
        #expect(RemotePath.shellQuote("a\nb") == "'a\nb'")
    }

    /// A quote followed by a combining mark is one character to Swift, but still a quote to the
    /// shell.
    @Test func quotesWithCombiningMarksAreEscaped() {
        #expect(Array(RemotePath.shellQuote("a'\u{301}; x").utf8) == Array("'a'\\''\u{301}; x'".utf8))
        #expect(Array(RemotePath.fishQuote("a'\u{301}\\\u{301}").utf8) == Array("'a\\'\u{301}\\\\\u{301}'".utf8))
    }

    /// In fish, `\\` and `\'` are escapes inside single quotes.
    @Test func fishQuoteEscapes() {
        #expect(RemotePath.fishQuote("it's") == #"'it\'s'"#)
        #expect(RemotePath.fishQuote(#"a\b"#) == #"'a\\b'"#)
        #expect(RemotePath.fishQuote(#"ends\"#) == #"'ends\\'"#)
        #expect(RemotePath.fishQuote(#"a\'b"#) == #"'a\\\'b'"#)
        #expect(RemotePath.fishQuote("plain") == "'plain'")
    }

    @Test func cdCommandForFish() {
        #expect(RemoteShellCommand.cd(#"/srv/it's\"#, shell: .fish) == #" cd -- '/srv/it\'s\\' && clear"# + "\n")
        #expect(RemoteShellCommand.copyableCd(#"/srv/a\b"#, shell: .fish) == #"cd -- '/srv/a\\b'"#)
        // bash and zsh keep their quoting; a backslash is literal there.
        #expect(RemoteShellCommand.copyableCd(#"/srv/a\b'"#, shell: .bash) == #"cd -- '/srv/a\b'\'''"#)
        #expect(RemoteShellCommand.copyableCd(#"/srv/a\b'"#, shell: .zsh) == RemoteShellCommand.copyableCd(#"/srv/a\b'"#))
        #expect(RemoteShellCommand.openingLine(cd: #"/srv/x\"#, setup: "SETUP", shell: .fish)
                == " SETUP\n" + RemoteShellCommand.cd(#"/srv/x\"#, shell: .fish)!)
        #expect(RemoteShellCommand.openingLine(cd: #"/srv/x\"#, setup: nil, shell: .fish)
                == RemoteShellCommand.cd(#"/srv/x\"#, shell: .fish))
    }

    @Test func cdCommandFormat() {
        #expect(RemoteShellCommand.cd("/var/www/it's") == " cd -- '/var/www/it'\\''s' && clear\n")
        #expect(RemoteShellCommand.copyableCd("/var/www/it's") == "cd -- '/var/www/it'\\''s'")
    }

    @Test(arguments: ["\u{0}", "\u{3}", "\u{15}", "\u{1b}", "\n", "\r", "\t", "\u{1f}", "\u{7f}"])
    func controlCharactersAreNotSafeForTerminal(_ control: String) {
        let path = "/a/x\(control)touch /tmp/p;'"
        #expect(!RemoteShellCommand.isSafeForTerminal(path))
        #expect(RemoteShellCommand.cd(path) == nil)
        #expect(RemoteShellCommand.copyableCd(path) == nil)
    }

    @Test func trickyPrintableNamesAreSafeForTerminal() {
        for path in ["/it's", "/$(rm -rf ~)", "/`x`", "/a;b|c&d", "/\u{41E}\u{442}\u{447}\u{451}\u{442} 1", "/a\\b", "/\u{a0}nbsp", "/emoji 🚀"] {
            #expect(RemoteShellCommand.isSafeForTerminal(path))
            #expect(RemoteShellCommand.cd(path) == " cd -- \(RemotePath.shellQuote(path)) && clear\n")
        }
    }

    @Test func resolveAbsoluteAndRelative() {
        #expect(RemotePath.resolve("/etc", relativeTo: "/home/u") == "/etc")
        #expect(RemotePath.resolve("docs", relativeTo: "/home/u") == "/home/u/docs")
        #expect(RemotePath.resolve("/var/www/", relativeTo: "/") == "/var/www")
        #expect(RemotePath.resolve("../x/./y", relativeTo: "/home/u") == "/home/x/y")
        #expect(RemotePath.resolve("/../..", relativeTo: "/a") == "/")
        #expect(RemotePath.resolve("//a//b", relativeTo: "/") == "/a/b")
        #expect(RemotePath.resolve("it's dir", relativeTo: "/") == "/it's dir")
        #expect(RemotePath.resolve("", relativeTo: "/a") == nil)
        #expect(RemotePath.resolve("   ", relativeTo: "/a") == nil)
        #expect(RemotePath.resolve("\n", relativeTo: "/a") == nil)
    }

    @Test func resolveKeepsSpacesAndDropsTrailingLineBreak() {
        #expect(RemotePath.resolve(" lead", relativeTo: "/a") == "/a/ lead")
        #expect(RemotePath.resolve("trail ", relativeTo: "/a") == "/a/trail ")
        #expect(RemotePath.resolve("/var/www \n", relativeTo: "/") == "/var/www ")
        #expect(RemotePath.resolve("/var/www\r\n", relativeTo: "/") == "/var/www")
    }

    @Test func resolveTilde() {
        #expect(RemotePath.resolve("~", relativeTo: "/a", home: "/home/u") == "/home/u")
        #expect(RemotePath.resolve("~/", relativeTo: "/a", home: "/home/u") == "/home/u")
        #expect(RemotePath.resolve("~/www/../x", relativeTo: "/a", home: "/home/u") == "/home/u/x")
        #expect(RemotePath.resolve("~", relativeTo: "/a") == nil) // home unknown
        // `~user` and a `~` inside the path are ordinary names.
        #expect(RemotePath.resolve("~bob", relativeTo: "/a", home: "/home/u") == "/a/~bob")
        #expect(RemotePath.resolve("x/~", relativeTo: "/a", home: "/home/u") == "/a/x/~")
    }

    @Test(arguments: ["", ".", "..", "/", "a/b", "../a", "/a", "a/", "a\0b", "\0", "/\u{301}"])
    func pathsAreNoEntryNames(name: String) { #expect(!RemotePath.isEntryName(name)) }

    @Test(arguments: ["a", "..a", "...", ".a", "a\\b", "a:b", "a\nb", " ", "a -> b", ".\u{301}", "%2F", "~"])
    func oddNamesAreEntryNames(name: String) { #expect(RemotePath.isEntryName(name)) }
}
