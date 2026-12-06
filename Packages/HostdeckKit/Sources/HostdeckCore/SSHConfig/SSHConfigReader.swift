import Foundation

/// One host alias found in an OpenSSH client config, with the values that apply to it.
public struct SSHConfigEntry: Equatable, Sendable {
    /// The `Host` name as written.
    public var alias: String
    /// `HostName` (with `%h` replaced by the alias), or the alias itself.
    public var host: String
    /// `Port`, or 22.
    public var port: Int
    /// `User`, or the local user name.
    public var user: String
    /// The first `IdentityFile`, expanded to an absolute path.
    public var identityFile: String?
    /// `"ProxyCommand"` when a command other than `ssh -W … host` is set; such entries cannot be imported.
    public var unsupported: String?
    /// The raw `Port` value when it is not in 1…65535.
    public var invalidPort: String?
    /// `IdentityAgent` with `~` expanded; `none` and `SSH_AUTH_SOCK` are kept as written.
    public var identityAgent: String?
    /// The jump servers, outermost first, from `ProxyJump` or `ProxyCommand ssh -W %h:%p host`;
    /// each as written (an alias or `[ssh://][user@]host[:port]`). Empty when none.
    public var proxyJump: [String]
    /// The `LocalForward` rules in config order (Unix-socket and invalid forms left out).
    public var localForwards: [PortForward]

    public init(alias: String, host: String, port: Int, user: String, identityFile: String?,
                unsupported: String?, invalidPort: String?,
                identityAgent: String? = nil, proxyJump: [String] = [],
                localForwards: [PortForward] = []) {
        self.localForwards = localForwards
        self.identityAgent = identityAgent
        self.proxyJump = proxyJump
        self.alias = alias
        self.host = host
        self.port = port
        self.user = user
        self.identityFile = identityFile
        self.unsupported = unsupported
        self.invalidPort = invalidPort
    }
}

/// File-system access used by the reader, replaceable in tests.
public struct SSHConfigFiles: Sendable {
    /// Absolute path to contents; nil when missing or unreadable.
    public var read: @Sendable (String) -> String?
    /// Absolute pattern to matching paths.
    public var glob: @Sendable (String) -> [String]

    public init(read: @escaping @Sendable (String) -> String?,
                glob: @escaping @Sendable (String) -> [String]) {
        self.read = read
        self.glob = glob
    }

    public static let live = SSHConfigFiles(
        read: { path in
            guard let data = FileManager.default.contents(atPath: path) else { return nil }
            return String(decoding: data, as: UTF8.self)
        },
        glob: { pattern in
            var result = glob_t()
            defer { globfree(&result) }
            guard Darwin.glob(pattern, 0, nil, &result) == 0 else { return [] }
            return (0..<Int(result.gl_pathc)).compactMap { index in
                result.gl_pathv[index].map { String(cString: $0) }
            }
        })
}

public enum SSHConfigReader {
    private static let maxIncludeDepth = 16

    private struct Line {
        var keyword: String
        var args: [String]
    }

    /// Keywords of synthetic lines that restore the context around an `Include`.
    private static let restoreGlobal = "\u{0}global"
    private static let restoreHost = "\u{0}host"
    private static let restoreMatch = "match"

    /// A run of lines that apply to the aliases matched by `patterns`;
    /// nil patterns apply to every alias, an empty list to none (a `Match` block).
    private struct Block {
        var patterns: [String]?
        var lines: [Line] = []
    }

    /// The hosts in the config at `configPath`, or nil when that file is missing.
    public static func entries(configPath: String, home: String, localUser: String,
                               files: SSHConfigFiles) -> [SSHConfigEntry]? {
        guard let text = files.read(configPath) else { return nil }
        var lines: [Line] = []
        var context = Line(keyword: restoreGlobal, args: [])
        collect(text, home: home, files: files, depth: 0, context: &context, into: &lines)

        var blocks = [Block(patterns: nil)]
        var aliases: [String] = []
        for line in lines {
            switch line.keyword {
            case "host":
                blocks.append(Block(patterns: line.args))
                for pattern in line.args where !pattern.contains(where: { "*?!".contains($0) })
                    && !aliases.contains(pattern) {
                    aliases.append(pattern)
                }
            case restoreMatch:
                blocks.append(Block(patterns: []))
            case restoreGlobal:
                blocks.append(Block(patterns: nil))
            case restoreHost:
                blocks.append(Block(patterns: line.args))
            default:
                blocks[blocks.count - 1].lines.append(line)
            }
        }

        return aliases.map { alias in
            let all = Self.values(for: alias, in: blocks)
            let values = all.compactMapValues(\.first)
            let host = (values["hostname"] ?? alias).replacingOccurrences(of: "%h", with: alias)
            var port = 22
            var invalidPort: String?
            if let raw = values["port"] {
                if let number = Int(raw), (1...65535).contains(number) { port = number } else { invalidPort = raw }
            }
            var unsupported: String?
            var proxyJump: [String] = []
            if let jump = all["proxyjump"]?.first {
                if jump.lowercased() != "none" {
                    proxyJump = jump.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }
                        .filter { !$0.isEmpty }
                }
            } else if let command = all["proxycommand"], command.first?.lowercased() != "none" {
                if let bastion = jumpHost(ofProxyCommand: command.joined(separator: " ")) {
                    proxyJump = [bastion]
                } else {
                    unsupported = "ProxyCommand"
                }
            }
            return SSHConfigEntry(
                alias: alias, host: host, port: port, user: values["user"] ?? localUser,
                identityFile: values["identityfile"].flatMap { $0.lowercased() == "none" ? nil : $0 }.map {
                    expandIdentity($0, home: home, user: localUser, host: host)
                },
                unsupported: unsupported, invalidPort: invalidPort,
                identityAgent: values["identityagent"].map { expandTilde($0, home: home) },
                proxyJump: proxyJump,
                localForwards: forwards(for: alias, in: blocks))
        }
    }

    /// The host of `ssh [-q…] -W %h:%p host` (also `-W [%h]:%p`); nil for any other command.
    private static func jumpHost(ofProxyCommand command: String) -> String? {
        let words = command.split(whereSeparator: { $0 == " " || $0 == "\t" }).map(String.init)
        guard words.first == "ssh" || words.first?.hasSuffix("/ssh") == true else { return nil }
        var forwards = false
        var hosts: [String] = []
        var index = 1
        while index < words.count {
            let word = words[index]
            if word == "-W" {
                guard index + 1 < words.count, ["%h:%p", "[%h]:%p"].contains(words[index + 1]) else { return nil }
                forwards = true
                index += 1
            } else if word.hasPrefix("-") {
                // Only argument-less flags (`-q`, `-T`, `-x`…) are understood.
                guard word.dropFirst().allSatisfy({ "qTxaAnNkKvC".contains($0) }) else { return nil }
            } else {
                hosts.append(word)
            }
            index += 1
        }
        return forwards && hosts.count == 1 ? hosts[0] : nil
    }

    // MARK: - Reading

    /// Appends the lines of `text` to `lines`, splicing `Include`d files in place.
    /// `context` is the active `Host`/`Match` header (or global scope); an included file starts in it,
    /// and it is restored after the included lines, as OpenSSH does.
    private static func collect(_ text: String, home: String, files: SSHConfigFiles,
                                depth: Int, context: inout Line, into lines: inout [Line]) {
        for raw in text.split(whereSeparator: \.isNewline) {
            guard let line = parse(String(raw)) else { continue }
            if line.keyword == "host" {
                context = Line(keyword: restoreHost, args: line.args)
                lines.append(line)
            } else if line.keyword == "match" {
                context = Line(keyword: restoreMatch, args: [])
                lines.append(line)
            } else if line.keyword == "include" {
                guard depth < maxIncludeDepth else { continue }
                let saved = context
                for arg in line.args {
                    var path = expandTilde(arg, home: home)
                    if !path.hasPrefix("/") { path = home + "/.ssh/" + path }
                    for match in files.glob(path).sorted() {
                        if let included = files.read(match) {
                            collect(included, home: home, files: files, depth: depth + 1,
                                    context: &context, into: &lines)
                            context = saved
                            lines.append(saved)
                        }
                    }
                }
            } else {
                lines.append(line)
            }
        }
    }

    /// Splits `Keyword value`, `Keyword=value` and `Keyword = "value"` lines; nil for blanks and comments.
    private static func parse(_ raw: String) -> Line? {
        var raw = raw
        if raw.hasPrefix("\u{FEFF}") { raw.removeFirst() }
        let line = raw.trimmingCharacters(in: .whitespaces)
        if line.isEmpty || line.hasPrefix("#") { return nil }
        guard let end = line.firstIndex(where: { $0 == " " || $0 == "\t" || $0 == "=" }) else {
            return Line(keyword: line.lowercased(), args: [])
        }
        var rest = line[end...].drop(while: { $0 == " " || $0 == "\t" })
        if rest.first == "=" { rest = rest.dropFirst().drop(while: { $0 == " " || $0 == "\t" }) }
        return Line(keyword: line[..<end].lowercased(), args: split(rest))
    }

    /// Whitespace-separated arguments; double quotes group words and are removed.
    private static func split(_ text: Substring) -> [String] {
        var args: [String] = []
        var current = ""
        var started = false
        var quoted = false
        for char in text {
            if char == "#" && !quoted && !started {
                break
            } else if char == "\"" {
                quoted.toggle()
                started = true
            } else if !quoted && (char == " " || char == "\t") {
                if started { args.append(current) }
                current = ""
                started = false
            } else {
                current.append(char)
                started = true
            }
        }
        if started { args.append(current) }
        return args
    }

    // MARK: - Matching

    /// For each keyword, the arguments of the first line found in a block that applies to `alias`.
    private static func values(for alias: String, in blocks: [Block]) -> [String: [String]] {
        var result: [String: [String]] = [:]
        for block in blocks where applies(block.patterns, to: alias) {
            for line in block.lines {
                if result[line.keyword] == nil, !line.args.isEmpty { result[line.keyword] = line.args }
            }
        }
        return result
    }

    /// Every `LocalForward` line of the blocks that apply to `alias`, in order (the keyword accumulates).
    private static func forwards(for alias: String, in blocks: [Block]) -> [PortForward] {
        blocks.filter { applies($0.patterns, to: alias) }
            .flatMap(\.lines)
            .filter { $0.keyword == "localforward" }
            .compactMap { PortForward(localForwardArguments: $0.args) }
    }

    private static func applies(_ patterns: [String]?, to alias: String) -> Bool {
        guard let patterns else { return true }
        var positive = false
        for pattern in patterns {
            if pattern.hasPrefix("!") {
                if wildMatch(Array(pattern.dropFirst().lowercased()), Array(alias.lowercased())) { return false }
            } else if wildMatch(Array(pattern.lowercased()), Array(alias.lowercased())) {
                positive = true
            }
        }
        return positive
    }

    /// Glob match supporting `*` and `?`.
    private static func wildMatch(_ pattern: [Character], _ text: [Character]) -> Bool {
        var p = 0, t = 0, star = -1, mark = 0
        while t < text.count {
            if p < pattern.count, pattern[p] == "*" {
                star = p; mark = t; p += 1
            } else if p < pattern.count, pattern[p] == "?" || pattern[p] == text[t] {
                p += 1; t += 1
            } else if star >= 0 {
                p = star + 1; mark += 1; t = mark
            } else {
                return false
            }
        }
        while p < pattern.count, pattern[p] == "*" { p += 1 }
        return p == pattern.count
    }

    // MARK: - Paths

    private static func expandTilde(_ path: String, home: String) -> String {
        if path == "~" { return home }
        if path.hasPrefix("~/") { return home + path.dropFirst() }
        return path
    }

    private static func expandIdentity(_ path: String, home: String, user: String, host: String) -> String {
        var result = path
            .replacingOccurrences(of: "%d", with: home)
            .replacingOccurrences(of: "%u", with: user)
            .replacingOccurrences(of: "%h", with: host)
        result = expandTilde(result, home: home)
        return result.hasPrefix("/") ? result : home + "/" + result
    }
}
