import Foundation

/// A language the editor highlights. Unknown files have no language (plain text).
public struct Language: Sendable, Hashable, Identifiable {
    public let id: String
    /// Shown to the user, e.g. «PHP».
    public let name: String

    private init(id: String, name: String) {
        self.id = id
        self.name = name
    }

    /// PHP with the HTML (and its `<script>`/`<style>`) around `<?php … ?>`.
    public static let php = Language(id: "php", name: "PHP")
    public static let html = Language(id: "html", name: "HTML")
    /// CSS and SCSS.
    public static let css = Language(id: "css", name: "CSS")
    /// JavaScript and TypeScript.
    public static let javascript = Language(id: "javascript", name: "JavaScript")
    public static let json = Language(id: "json", name: "JSON")
    public static let yaml = Language(id: "yaml", name: "YAML")
    /// XML, SVG, plist…
    public static let xml = Language(id: "xml", name: "XML")
    public static let shell = Language(id: "shell", name: "Shell")
    public static let python = Language(id: "python", name: "Python")
    public static let sql = Language(id: "sql", name: "SQL")
    /// INI and server configs (`.conf`, nginx, `.htaccess`).
    public static let ini = Language(id: "ini", name: "INI/conf")
    public static let markdown = Language(id: "markdown", name: "Markdown")

    public static let all: [Language] = [
        .php, .html, .css, .javascript, .json, .yaml, .xml, .shell, .python, .sql, .ini, .markdown,
    ]

    /// The language of a file by its name (a path works too) and, for a name without a known
    /// extension, by a `#!` first line. `firstLine` may be the whole text: only its first line
    /// (up to 512 characters) is looked at. Nil: no highlighting.
    public static func forFileName(_ name: String, firstLine: String? = nil) -> Language? {
        let fileName = (name as NSString).lastPathComponent.lowercased()
        if let language = byName[fileName] { return language }
        if fileName.hasPrefix(".env") { return .shell }
        let ext = (fileName as NSString).pathExtension
        if !ext.isEmpty, let language = byExtension[ext] { return language }
        if fileName.hasPrefix("."), let language = byExtension[String(fileName.dropFirst())] {
            return language
        }
        return firstLine.flatMap(forShebang)
    }

    private static let byName: [String: Language] = [
        ".bashrc": .shell, ".bash_profile": .shell, ".bash_login": .shell, ".bash_logout": .shell,
        ".profile": .shell, ".zshrc": .shell, ".zprofile": .shell, ".zshenv": .shell, ".zlogin": .shell,
        ".htaccess": .ini, ".htpasswd": .ini, "nginx.conf": .ini, ".editorconfig": .ini,
        ".gitconfig": .ini, ".npmrc": .ini, ".my.cnf": .ini,
    ]

    private static let byExtension: [String: Language] = {
        var map: [String: Language] = [:]
        func add(_ language: Language, _ extensions: String) {
            for ext in extensions.split(separator: " ") { map[String(ext)] = language }
        }
        add(.php, "php phtml php3 php4 php5 php7 php8 phps")
        add(.html, "html htm xhtml shtml tpl")
        add(.css, "css scss less")
        add(.javascript, "js mjs cjs jsx ts tsx mts cts")
        add(.json, "json jsonc json5 webmanifest geojson babelrc eslintrc prettierrc")
        add(.yaml, "yaml yml")
        add(.xml, "xml svg plist xsd xsl xslt rss atom xliff xlf wsdl csproj")
        add(.shell, "sh bash zsh ksh dash env command")
        add(.python, "py pyw pyi")
        add(.sql, "sql")
        add(.ini, "ini conf cfg cnf toml properties htaccess")
        add(.markdown, "md markdown mdown mkd")
        return map
    }()

    private static func forShebang(_ text: String) -> Language? {
        guard text.hasPrefix("#!") else { return nil }
        let line = text.prefix(512).prefix { $0 != "\n" && $0 != "\r" }
        // "#!/usr/bin/env -S bash -e" → the interpreter's file name.
        let words = line.dropFirst(2).split(whereSeparator: { $0 == " " || $0 == "\t" })
        guard var program = words.first.map({ ($0 as Substring).split(separator: "/").last.map(String.init) ?? "" })
        else { return nil }
        if program == "env" {
            program = words.dropFirst().first { !$0.hasPrefix("-") && !$0.contains("=") }.map(String.init) ?? ""
        }
        if ["sh", "bash", "zsh", "dash", "ksh"].contains(program) { return .shell }
        if program.hasPrefix("python") { return .python }
        if program.hasPrefix("php") { return .php }
        if program == "node" { return .javascript }
        return nil
    }
}

// MARK: - Grammars

extension Grammar {
    static func `for`(_ language: Language) -> Grammar {
        switch language.id {
        case "php": php
        case "html": html
        case "css": css
        case "javascript": javascript
        case "json": json
        case "yaml": yaml
        case "xml": xml
        case "shell": shell
        case "python": python
        case "sql": sql
        case "ini": ini
        default: markdown
        }
    }

    private static let php = Grammar(initial: "html", modes: Patterns.markup(.php))
    private static let html = Grammar(initial: "html", modes: Patterns.markup(.html))
    private static let xml = Grammar(initial: "html", modes: Patterns.markup(.xml))
    private static let javascript = Grammar(initial: "js", modes: Patterns.javascript())
    private static let css = Grammar(initial: "css", modes: Patterns.css())
    private static let json = Grammar(initial: "json", modes: Patterns.json())
    private static let yaml = Grammar(initial: "yaml", modes: Patterns.yaml())
    private static let shell = Grammar(initial: "shell", modes: Patterns.shell())
    private static let python = Grammar(initial: "python", modes: Patterns.python())
    private static let sql = Grammar(initial: "sql", modes: Patterns.sql())
    private static let ini = Grammar(initial: "ini", modes: Patterns.ini())
    private static let markdown = Grammar(initial: "markdown", modes: Patterns.markdown())
}

/// The rules of every language. Patterns never match a line break outside an escape inside a
/// string mode, and every repetition is over disjoint alternatives (often possessive), so a
/// match attempt is linear in the line length.
private enum Patterns {
    // MARK: Shared pieces

    static let doubleQuoted = #""(?:[^"\\\r\n]|\\.)*+""#
    static let singleQuoted = #"'(?:[^'\\\r\n]|\\.)*+'"#
    static let blockCommentOnOneLine = #"/\*(?:[^*\r\n]|\*(?!/))*+\*/"#
    static let number = #"\b(?:0[xX][0-9A-Fa-f_]+|0[bB][01_]+|\d[\d_]*+(?:\.\d+)?(?:[eE][+-]?\d+)?)\b"#
    static let escape = #"\\(?:\r\n|[\s\S])"#

    static func tok(_ pattern: String, _ kind: TokenKind, _ action: ActionSpec = .none) -> RuleSpec {
        RuleSpec(pattern, .token(kind), action)
    }

    /// Any of `words` as a whole identifier (ASCII letters, digits, `_` and `extra`) that is not
    /// a member name (`a.if`, `$a->class`), as a trie-shaped alternation. It is not one of the
    /// mode's alternatives (one that may start at any letter makes the regex engine try every
    /// rule at every letter): it is matched over the mode's plain text after the scan, so its
    /// place among the rules does not matter.
    static func keywords(_ words: Set<String>, caseInsensitive: Bool = false, extra: String = "") -> RuleSpec {
        final class Node {
            var children: [Character: Node] = [:]
            var isEnd = false
        }
        let root = Node()
        for word in words {
            var node = root
            for character in caseInsensitive ? word.lowercased() : word {
                if let next = node.children[character] {
                    node = next
                } else {
                    let next = Node()
                    node.children[character] = next
                    node = next
                }
            }
            node.isEnd = true
        }
        // Case-insensitive letters as `[fF]` classes: much faster in ICU than `(?i:…)`.
        func literal(_ character: Character) -> String {
            let upper = character.uppercased()
            if caseInsensitive, character.isLetter, upper != String(character) {
                return "[" + String(character) + upper + "]"
            }
            return NSRegularExpression.escapedPattern(for: String(character))
        }
        func pattern(_ node: Node) -> String {
            let branches = node.children.keys.sorted().map { character in
                literal(character) + pattern(node.children[character]!)
            }
            guard !branches.isEmpty else { return "" }
            let body = branches.count == 1 ? branches[0] : "(?:" + branches.joined(separator: "|") + ")"
            return node.isEnd ? "(?:" + body + ")?" : body
        }
        let identifier = "A-Za-z0-9_" + NSRegularExpression.escapedPattern(for: extra).replacingOccurrences(of: "-", with: "\\-")
        return RuleSpec("(?<![." + identifier + "])(?<!->)(?:" + pattern(root) + ")(?![" + identifier + "])", .keywords)
    }

    static func blockComment() -> ModeSpec {
        ModeSpec(name: "blockComment", defaultKind: .comment, rules: [tok(#"\*/"#, .comment, .pop)])
    }

    /// `/* … */` on one line, or the start of one that continues on the next lines.
    static let blockCommentRules = [
        tok(blockCommentOnOneLine, .comment),
        tok(#"/\*"#, .comment, .push("blockComment")),
    ]

    /// A string that may span lines, ending at `quote`.
    static func stringMode(_ name: String, quote: String, escapes: Bool = true, extra: [RuleSpec] = []) -> ModeSpec {
        ModeSpec(name: name, defaultKind: .string,
                 rules: (escapes ? [tok(escape, .string)] : []) + extra + [tok(quote, .string, .pop)])
    }

    /// The end line of a heredoc (`EOT;`, `  SQL`, `EOF`): pops when the word is the marker.
    static func heredocMode() -> ModeSpec {
        ModeSpec(name: "heredoc", defaultKind: .string,
                 rules: [RuleSpec(#"^[ \t]*+([A-Za-z_][A-Za-z0-9_]*+)\b"#, .token(.string), .endHeredoc)])
    }

    // MARK: JavaScript / TypeScript

    static let jsKeywords: Set<String> = [
        "break", "case", "catch", "class", "const", "continue", "debugger", "default", "delete", "do",
        "else", "export", "extends", "finally", "for", "function", "if", "import", "in", "instanceof",
        "let", "new", "return", "super", "switch", "this", "throw", "try", "typeof", "var", "void",
        "while", "with", "yield", "async", "await", "of", "static", "from", "true", "false", "null",
        "undefined", "NaN", "Infinity",
        // TypeScript
        "interface", "enum", "implements", "private", "protected", "public", "readonly", "abstract",
        "declare", "namespace", "as", "keyof", "satisfies", "type",
    ]

    /// Rules of the same kind and the mode switches are kept together (each run is one capture
    /// group); `transitions` are extra mode switches (e.g. `</script>`), `braces` counts `{ }`.
    static func jsCodeRules(transitions: [RuleSpec] = [], braces: Bool = false) -> [RuleSpec] {
        [
            tok(#"//[^\r\n]*+"#, .comment),
            tok(blockCommentOnOneLine, .comment),
            tok(doubleQuoted, .string),
            tok(singleQuoted, .string),
            tok(#"`(?:[^`\\$\r\n]|\\.|\$(?!\{))*+`"#, .string),
        ] + transitions + [
            tok(#"/\*"#, .comment, .push("blockComment")),
            tok("`", .string, .push("jsTemplate")),
        ] + (braces ? [tok(#"\{"#, .plain, .push("jsBraces")), tok(#"\}"#, .plain, .pop)] : []) + [
            RuleSpec(#"/(?:[^/\\\[\r\n]|\\.|\[(?:[^\]\\\r\n]|\\.)*+\])++/[A-Za-z]*+"#, .jsRegex),
            keywords(jsKeywords, extra: "$"),
            tok(number, .number),
        ]
    }

    /// The JavaScript modes; `code` is the name of the base code mode, with `transitions`
    /// (e.g. `</script>` inside HTML).
    static func javascriptModes(code: String, transitions: [RuleSpec] = []) -> [ModeSpec] {
        [
            ModeSpec(name: code, defaultKind: .plain, rules: jsCodeRules(transitions: transitions)),
            ModeSpec(name: "jsTemplate", defaultKind: .string, rules: [
                tok(escape, .string),
                tok("`", .string, .pop),
                tok(#"\$\{"#, .plain, .push("jsBraces")),
            ]),
            // Inside `${ … }` (and nested braces there): code until the matching `}`.
            ModeSpec(name: "jsBraces", defaultKind: .plain, rules: jsCodeRules(braces: true)),
        ]
    }

    static func javascript() -> [ModeSpec] {
        javascriptModes(code: "js") + [blockComment()]
    }

    // MARK: CSS / SCSS

    static let cssNumber = #"(?:\d++(?:\.\d+)?|\.\d+)(?:%|[A-Za-z]++)?"#

    /// `selectorExtra` rules come first at the selector level (e.g. `</style>` inside HTML).
    static func cssModes(selectors: String, selectorExtra: [RuleSpec] = []) -> [ModeSpec] {
        let common = blockCommentRules + [
            tok(doubleQuoted, .string),
            tok(singleQuoted, .string),
            tok(#"url\([^)\r\n]*+\)"#, .string),
            tok(#"//[^\r\n]*+"#, .comment), // SCSS
            tok(#"@[\w-]++"#, .keyword),
            tok(#"\$[\w-]++"#, .variable), // SCSS variables
            tok(#"--[\w-]++"#, .variable), // custom properties
        ]
        return [
            ModeSpec(name: selectors, defaultKind: .plain, rules: selectorExtra + common + [
                tok(#"[.#][A-Za-z_-][\w-]*+"#, .attribute), // .class, #id
                tok(#"::?[A-Za-z-]++"#, .keyword), // :hover, ::before
                tok(#"[A-Za-z][\w-]*+"#, .tag), // element names
                tok(#"\{"#, .plain, .push("cssBlock")),
                tok(cssNumber, .number),
            ]),
            ModeSpec(name: "cssBlock", defaultKind: .plain, rules: common + [
                tok(#"[A-Za-z-][\w-]*+(?=[ \t]*+:)"#, .attribute), // property
                tok(#"#[0-9A-Fa-f]{3,8}\b"#, .number),
                tok(#"![ \t]*+important\b"#, .keyword),
                tok(#"[A-Za-z_-][\w-]*+"#, .plain), // values and nested selectors
                tok(#"\{"#, .plain, .push("cssBlock")),
                tok(#"\}"#, .plain, .pop),
                tok(cssNumber, .number),
            ]),
        ]
    }

    static func css() -> [ModeSpec] {
        cssModes(selectors: "css") + [blockComment()]
    }

    // MARK: HTML / XML / PHP

    enum Markup { case html, php, xml }

    static let phpOpen = #"<\?(?:php\b|=|(?=[ \t\r\n]))"#

    static let phpKeywords: Set<String> = [
        "abstract", "and", "array", "as", "break", "callable", "case", "catch", "class", "clone", "const",
        "continue", "declare", "default", "do", "echo", "else", "elseif", "empty", "enddeclare", "endfor",
        "endforeach", "endif", "endswitch", "endwhile", "enum", "extends", "final", "finally", "fn", "for",
        "foreach", "function", "global", "goto", "if", "implements", "include", "include_once", "instanceof",
        "insteadof", "interface", "isset", "list", "match", "namespace", "new", "or", "print", "private",
        "protected", "public", "readonly", "require", "require_once", "return", "static", "switch", "throw",
        "trait", "try", "unset", "use", "var", "while", "xor", "yield", "true", "false", "null", "self",
        "parent", "die", "exit",
    ]

    static func phpModes() -> [ModeSpec] {
        [
            ModeSpec(name: "php", defaultKind: .plain, rules: [
                // `?>` ends PHP even inside a one-line comment.
                tok(#"(?://|#(?!\[))(?:[^\r\n?]|\?(?!>))*+"#, .comment),
                tok(blockCommentOnOneLine, .comment),
                tok(doubleQuoted, .string),
                tok(singleQuoted, .string),
                tok(#"\?>"#, .tag, .pop),
                tok(#"/\*"#, .comment, .push("blockComment")),
                RuleSpec(#"<<<[ \t]*+["']?([A-Za-z_][A-Za-z0-9_]*+)["']?"#, .token(.string), .pushHeredoc("heredoc")),
                tok("\"", .string, .push("phpDouble")),
                tok("'", .string, .push("phpSingle")),
                tok(#"\$[A-Za-z_][A-Za-z0-9_]*+"#, .variable),
                keywords(phpKeywords, caseInsensitive: true),
                tok(number, .number),
            ]),
            stringMode("phpDouble", quote: "\""),
            stringMode("phpSingle", quote: "'"),
            heredocMode(),
        ]
    }

    /// HTML (or XML) text. Tags and attributes are matched right in the text mode (attributes at
    /// their `=`), so an ordinary tag costs no mode switch; only `<script>`/`<style>` start tags, comments, CDATA and PHP regions are
    /// modes. A value holding `<?= … ?>` keeps its quotes plain and highlights the PHP in it.
    static func markup(_ kind: Markup) -> [ModeSpec] {
        let php = kind == .php
        let phpRule = php ? [tok(phpOpen, .tag, .push("php"))] : []
        let quotedValues = php
            ? [#""(?:[^"\r\n<]|<(?!\?))*+""#, #"'(?:[^'\r\n<]|<(?!\?))*+'"#]
            : [#""[^"\r\n]*+""#, #"'[^'\r\n]*+'"#]
        var text: [RuleSpec] = [
            tok(#"<!--(?:[^\r\n-]|-(?!->))*+-->"#, .comment),
            tok("<!--", .comment, .push("htmlComment")),
        ] + phpRule
        if kind == .xml {
            text.append(tok(#"<!\[CDATA\["#, .tag, .push("cdata")))
        } else {
            text += [
                tok(#"<(?i:script)\b"#, .tag, .push("scriptTag")),
                tok(#"<(?i:style)\b"#, .tag, .push("styleTag")),
            ]
        }
        text += [
            tok(#"<![A-Za-z][^>\r\n]*+>"#, .tag), // <!DOCTYPE html>
            tok(#"</?[A-Za-z][\w:.-]*+"#, .tag),
            tok(#"<\?[A-Za-z][\w-]*+"#, .tag), // <?xml
            tok(#"[/?]?>"#, .tag),
            // `name="value"`: matched at the `=` (a rule starting at any space would make the
            // engine try every rule at every space); the name is found before it.
            RuleSpec("=[ \t]*+(?:" + quotedValues.joined(separator: "|") + ")?", .assignment(.markup)),
        ]
        var modes: [ModeSpec] = [
            ModeSpec(name: "html", defaultKind: .plain, rules: text),
            ModeSpec(name: "htmlComment", defaultKind: .comment, rules: [tok("-->", .comment, .pop)]),
        ]
        if kind == .xml {
            modes.append(ModeSpec(name: "cdata", defaultKind: .plain, rules: [tok(#"\]\]>"#, .tag, .pop)]))
        } else {
            // `<script …>` and `<style …>`: after the start tag's `>`, JavaScript / CSS until the end tag.
            let startTagRules = phpRule + [tok(#"[A-Za-z_:@][\w:.@-]*+"#, .attribute)]
                + quotedValues.map { tok($0, .string) }
            modes += [
                ModeSpec(name: "scriptTag", defaultKind: .plain,
                         rules: [tok("/>", .tag, .pop), tok(">", .tag, .replace("jsHtml"))] + startTagRules),
                ModeSpec(name: "styleTag", defaultKind: .plain,
                         rules: [tok("/>", .tag, .pop), tok(">", .tag, .replace("cssHtml"))] + startTagRules),
            ]
            modes += javascriptModes(code: "jsHtml",
                                     transitions: [tok(#"</(?i:script)\b[^>\r\n]*+>?"#, .tag, .pop)] + phpRule)
            modes += cssModes(selectors: "cssHtml",
                              selectorExtra: [tok(#"</(?i:style)\b[^>\r\n]*+>?"#, .tag, .pop)] + phpRule)
            modes.append(blockComment())
        }
        if php { modes += phpModes() }
        return modes
    }

    // MARK: JSON

    static func json() -> [ModeSpec] {
        [
            ModeSpec(name: "json", defaultKind: .plain, rules: [
                tok(#""(?:[^"\\\r\n]|\\.)*+"(?=[ \t]*+:)"#, .attribute),
                tok(doubleQuoted, .string),
                tok(#"//[^\r\n]*+"#, .comment), // JSONC
            ] + blockCommentRules + [
                tok(#"-?\d++(?:\.\d+)?(?:[eE][+-]?\d+)?"#, .number),
                keywords(["true", "false", "null"]),
            ]),
            blockComment(),
        ]
    }

    // MARK: YAML

    static func yaml() -> [ModeSpec] {
        let keyEnd = #"(?=[ \t]*+:(?:[ \t]|$))"#
        return [
            ModeSpec(name: "yaml", defaultKind: .plain, rules: [
                tok(#"(?:^|(?<=[ \t]))#[^\r\n]*+"#, .comment),
                tok(#"^(?:---|\.\.\.)(?=[ \t]|$)"#, .keyword),
                tok(#""(?:[^"\\\r\n]|\\.)*+""# + keyEnd, .attribute),
                tok(#"'(?:[^'\r\n]|'')*+'"# + keyEnd, .attribute),
                tok(doubleQuoted, .string),
                tok(#"'(?:[^'\r\n]|'')*+'"#, .string),
                tok(#"[A-Za-z0-9_][\w.-]*+"# + keyEnd, .attribute),
                tok(#"[&*][\w-]++"#, .variable), // anchors, aliases
                tok(#"!!?[\w-]++"#, .keyword), // tags
                keywords(["true", "false", "yes", "no", "on", "off", "null"], caseInsensitive: true, extra: "-"),
                tok(#"(?<![\w.])[-+]?\d++(?:\.\d+)?(?![\w.])"#, .number),
            ]),
        ]
    }

    // MARK: Shell

    static func shell() -> [ModeSpec] {
        [
            ModeSpec(name: "shell", defaultKind: .plain, rules: [
                tok(#"(?:^|(?<=[ \t;|&(]))#[^\r\n]*+"#, .comment),
                RuleSpec(#"(?<!<)<<-?[ \t]*+["'\\]?([A-Za-z_][A-Za-z0-9_]*+)["']?"#, .token(.keyword),
                         .pushHeredoc("heredoc")),
                tok(doubleQuoted, .string),
                tok(#"'[^'\r\n]*+'"#, .string),
                tok("\"", .string, .push("shDouble")),
                tok("'", .string, .push("shSingle")),
                tok(#"\$(?:\{[^}\r\n]*+\}|[A-Za-z_][A-Za-z0-9_]*+|[0-9#?$!@*-])"#, .variable),
                RuleSpec(#"(?<=[A-Za-z0-9_])="#, .assignment(.shell)), // NAME=value
                keywords([
                    "if", "then", "else", "elif", "fi", "for", "while", "until", "do", "done", "case", "esac",
                    "in", "function", "select", "return", "exit", "export", "local", "readonly", "declare",
                    "unset", "shift", "break", "continue", "source", "alias", "set", "trap", "eval", "exec",
                    "time", "let",
                ], extra: "-"),
                tok(#"\b\d++\b"#, .number),
            ]),
            stringMode("shDouble", quote: "\""),
            stringMode("shSingle", quote: "'", escapes: false),
            heredocMode(),
        ]
    }

    // MARK: Python

    static func python() -> [ModeSpec] {
        let prefix = "[rRbBuUfF]{0,2}"
        let tripleDouble = String(repeating: "\"", count: 3)
        return [
            ModeSpec(name: "python", defaultKind: .plain, rules: [
                tok(#"#[^\r\n]*+"#, .comment),
                tok(prefix + tripleDouble + #"(?:[^"\\\r\n]|\\.|"(?!""))*+"# + tripleDouble, .string),
                tok(prefix + #"'''(?:[^'\\\r\n]|\\.|'(?!''))*+'''"#, .string),
                tok(prefix + tripleDouble, .string, .push("pyTripleDouble")),
                tok(prefix + "'''", .string, .push("pyTripleSingle")),
                tok(prefix + doubleQuoted, .string),
                tok(prefix + singleQuoted, .string),
                tok(#"@[A-Za-z_][\w.]*+"#, .attribute), // decorators
                keywords([
                    "False", "None", "True", "and", "as", "assert", "async", "await", "break", "class", "continue",
                    "def", "del", "elif", "else", "except", "finally", "for", "from", "global", "if", "import",
                    "in", "is", "lambda", "nonlocal", "not", "or", "pass", "raise", "return", "try", "while",
                    "with", "yield", "match", "case", "self",
                ]),
                tok(number, .number),
            ]),
            stringMode("pyTripleDouble", quote: tripleDouble),
            stringMode("pyTripleSingle", quote: "'''"),
        ]
    }

    // MARK: SQL

    static func sql() -> [ModeSpec] {
        [
            ModeSpec(name: "sql", defaultKind: .plain, rules: [
                tok(#"--[^\r\n]*+"#, .comment),
                tok(#"#[^\r\n]*+"#, .comment), // MySQL
            ] + blockCommentRules + [
                tok(#"'(?:[^'\\\r\n]|\\.|'')*+'"#, .string),
                tok("'", .string, .push("sqlSingle")),
                tok(doubleQuoted, .string),
                tok(#"`[^`\r\n]*+`"#, .attribute), // MySQL identifiers
                tok(#"@@?[A-Za-z_][\w$]*+"#, .variable),
                keywords([
                    "select", "from", "where", "and", "or", "not", "insert", "into", "values", "update", "set",
                    "delete", "create", "table", "alter", "drop", "index", "view", "primary", "key", "foreign",
                    "references", "unique", "null", "default", "if", "exists", "join", "left", "right", "inner",
                    "outer", "full", "cross", "on", "as", "order", "by", "group", "having", "limit", "offset",
                    "union", "all", "distinct", "case", "when", "then", "else", "end", "is", "in", "like",
                    "between", "asc", "desc", "begin", "commit", "rollback", "transaction", "database", "schema",
                    "grant", "revoke", "int", "integer", "varchar", "char", "text", "boolean", "date", "datetime",
                    "timestamp", "float", "double", "decimal", "bigint", "smallint", "tinyint", "unsigned",
                    "auto_increment", "engine", "charset", "collate", "true", "false", "with", "returning", "use",
                    "show", "describe", "explain", "truncate", "replace", "procedure", "function", "trigger",
                    "return", "returns", "declare", "constraint", "add", "column", "modify", "rename", "to",
                    "count", "sum", "avg", "min", "max", "coalesce",
                ], caseInsensitive: true),
                tok(number, .number),
            ]),
            stringMode("sqlSingle", quote: "'", extra: [tok("''", .string)]),
            blockComment(),
        ]
    }

    // MARK: INI / conf

    static func ini() -> [ModeSpec] {
        [
            ModeSpec(name: "ini", defaultKind: .plain, rules: [
                tok(#"^[ \t]*+[;#][^\r\n]*+"#, .comment),
                tok(#"(?<=[ \t])#[^\r\n]*+"#, .comment),
                tok(#"^[ \t]*+\[[^\]\r\n]*+\]"#, .tag), // [section]
                tok(#"^[ \t]*+</?[A-Za-z][^>\r\n]*+>"#, .tag), // <Directory …> in Apache configs
                tok(#"^[ \t]*+[\w.-]++(?=[ \t]*+[=:])"#, .attribute), // key = value
                tok(#"^[ \t]*+[A-Za-z_][\w.-]*+"#, .keyword), // nginx / Apache directive
                tok(doubleQuoted, .string),
                tok(singleQuoted, .string),
                tok(#"\$\{?[A-Za-z_][A-Za-z0-9_]*+\}?"#, .variable),
                tok(#"%\{[\w:]++\}"#, .variable),
                keywords(["on", "off", "true", "false", "yes", "no", "none"], caseInsensitive: true),
                tok(number, .number),
            ]),
        ]
    }

    // MARK: Markdown

    static func markdown() -> [ModeSpec] {
        [
            ModeSpec(name: "markdown", defaultKind: .plain, rules: [
                tok(#"^[ \t]*+(?:```|~~~)[^\r\n]*+"#, .string, .push("fence")),
                tok(#"^#{1,6}(?:[ \t][^\r\n]*+)?$"#, .keyword),
                tok(#"^[ \t]*+>[^\r\n]*+"#, .comment),
                tok(#"<!--(?:[^\r\n-]|-(?!->))*+-->"#, .comment),
                tok("<!--", .comment, .push("htmlComment")),
                tok(#"`[^`\r\n]++`"#, .string),
                tok(#"!?\[[^\]\r\n]*+\]\([^)\r\n]*+\)"#, .attribute), // links, images
                tok(#"^[ \t]*+(?:[-*+]|\d++[.)])(?=[ \t])"#, .number), // list markers
            ]),
            ModeSpec(name: "fence", defaultKind: .string, rules: [tok(#"^[ \t]*+(?:```|~~~)[ \t]*+$"#, .string, .pop)]),
            ModeSpec(name: "htmlComment", defaultKind: .comment, rules: [tok("-->", .comment, .pop)]),
        ]
    }
}
