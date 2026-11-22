import Testing
@testable import HostdeckCore

@Suite(.english) struct SSHConfigReaderTests {
    private static let configPath = "/home/u/.ssh/config"

    /// An in-memory file system; `glob` supports a trailing `*` in the last path component.
    private static func files(_ contents: [String: String]) -> SSHConfigFiles {
        SSHConfigFiles(
            read: { contents[$0] },
            glob: { pattern in
                guard pattern.hasSuffix("*") else { return contents[pattern] == nil ? [] : [pattern] }
                let prefix = String(pattern.dropLast())
                return contents.keys.filter { $0.hasPrefix(prefix) }.sorted()
            })
    }

    private static func read(_ text: String, extra: [String: String] = [:]) -> [SSHConfigEntry]? {
        var all = extra
        all[configPath] = text
        return SSHConfigReader.entries(configPath: configPath, home: "/home/u", localUser: "me", files: files(all))
    }

    @Test func basicHost() {
        let text = "Host web\n  HostName 203.0.113.5\n  User deploy\n  Port 2200\n  IdentityFile ~/.ssh/web_ed25519"
        #expect(Self.read(text) == [SSHConfigEntry(
            alias: "web", host: "203.0.113.5", port: 2200, user: "deploy",
            identityFile: "/home/u/.ssh/web_ed25519", unsupported: nil, invalidPort: nil)])
    }

    @Test func defaultsAfterSpecific() {
        let a = Self.read("Host a\n User alice\nHost *\n User bob\n Port 2222")?.first
        #expect(a?.user == "alice" && a?.port == 2222)
    }

    @Test func wildcardsAndNegationAreNotAliases() {
        let list = Self.read("Host *.example.com !bad.example.com db")
        #expect(list?.map(\.alias) == ["db"])
    }

    @Test func negatedPatternBlocksMatch() {
        let list = Self.read("Host db\nHost * !db\n User x")
        #expect(list?.first?.user == "me")
    }

    @Test func missingValuesDefault() {
        let e = Self.read("Host lone")?.first
        #expect(e?.host == "lone" && e?.port == 22 && e?.user == "me" && e?.identityFile == nil)
    }

    @Test func equalsAndQuotes() {
        let e = Self.read("Host q\n HostName=\"h.example\"\n User = \"u\"")?.first
        #expect(e?.host == "h.example" && e?.user == "u")
    }

    @Test func matchBlockIgnored() {
        let e = Self.read("Match host x\n User nobody\nHost m")?.first
        #expect(e?.alias == "m" && e?.user == "me")
    }

    @Test func includeRelativeAndGlob() {
        let list = Self.read("Include conf.d/*", extra: [
            "/home/u/.ssh/conf.d/a": "Host inc1",
            "/home/u/.ssh/conf.d/b": "Host inc2",
        ])
        #expect(list?.map(\.alias) == ["inc1", "inc2"])
    }

    @Test func includeLoopStops() {
        let list = Self.read("Include config\nHost x")
        #expect(list?.map(\.alias) == ["x"])
    }

    @Test func proxyMarkedUnsupported() {
        #expect(Self.read("Host j\n ProxyJump bastion")?.first?.unsupported == "ProxyJump")
        #expect(Self.read("Host c\n ProxyCommand nc %h %p")?.first?.unsupported == "ProxyCommand")
    }

    @Test func invalidPortReported() {
        let e = Self.read("Host p\n Port abc")?.first
        #expect(e?.invalidPort == "abc" && e?.port == 22)
    }

    @Test func hostNamePercentH() {
        #expect(Self.read("Host h1\n HostName %h.internal")?.first?.host == "h1.internal")
    }

    @Test func missingFile() {
        let files = Self.files([:])
        #expect(SSHConfigReader.entries(configPath: Self.configPath, home: "/home/u", localUser: "me", files: files) == nil)
    }

    @Test func includeRestoresGlobalContext() {
        let main = "Include ~/.orbstack/ssh/config\nIdentityFile ~/.ssh/id_ed25519\nUser admin\nHost vps\n HostName 203.0.113.9"
        let orb = "Host orb\n HostName 127.0.0.1\n ProxyCommand '/x/orb' ssh-proxy"
        let list = Self.read(main, extra: ["/home/u/.orbstack/ssh/config": orb])
        let vps = list?.first { $0.alias == "vps" }
        #expect(vps?.user == "admin")
        #expect(vps?.identityFile == "/home/u/.ssh/id_ed25519")
        #expect(list?.first { $0.alias == "orb" }?.unsupported == "ProxyCommand")
    }

    @Test func linesAfterIncludeStayInHostBlock() {
        let main = "Host a\n Include extra\n User alice\nHost b"
        let list = Self.read(main, extra: ["/home/u/.ssh/extra": "Host c\n Port 2201"])
        #expect(list?.first { $0.alias == "a" }?.user == "alice")
        #expect(list?.first { $0.alias == "b" }?.user == "me")
        #expect(list?.first { $0.alias == "c" }?.user == "me")
    }

    @Test func trailingCommentEndsArguments() {
        #expect(Self.read("Host web # production box")?.map(\.alias) == ["web"])
    }

    @Test func identityFileNoneMeansNoKey() {
        #expect(Self.read("Host a\n IdentityFile None")?.first?.identityFile == nil)
    }

    @Test func byteOrderMarkIsIgnored() {
        #expect(Self.read("\u{FEFF}Host first\nHost second")?.map(\.alias) == ["first", "second"])
    }
}
