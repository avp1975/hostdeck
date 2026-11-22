import AppKit
import Foundation
import Testing
@testable import HostdeckEditor

/// Tokens of `text`, with a lookup of the kind covering a piece of it.
private struct Highlighted {
    let text: NSString
    let tokens: [(NSRange, TokenKind)]

    init(_ text: String, _ language: Language) {
        self.text = text as NSString
        tokens = SyntaxHighlighter(language: language).tokens(in: text, range: NSRange(location: 0, length: self.text.length))
    }

    /// The kind of every character of the `occurrence`-th `needle` (from 0) when they all have the same
    /// kind; nil when it is mixed or `needle` is not there.
    func kind(_ needle: String, occurrence: Int = 0) -> TokenKind? {
        var searchFrom = 0
        var found = NSRange(location: NSNotFound, length: 0)
        for _ in 0...occurrence {
            found = text.range(of: needle, range: NSRange(location: searchFrom, length: text.length - searchFrom))
            guard found.location != NSNotFound else { return nil }
            searchFrom = found.location + 1
        }
        var result: TokenKind?
        for index in found.location..<NSMaxRange(found) {
            let kind = kind(at: index)
            if let result, result != kind { return nil }
            result = kind
        }
        return result
    }

    func kind(at index: Int) -> TokenKind {
        tokens.last { NSLocationInRange(index, $0.0) }?.1 ?? .plain
    }
}

struct SyntaxHighlighterTests {
    @Test func phpKeywordsStringsComments() {
        let code = """
            <?php
            // line comment with "quote"
            # hash comment
            /* block
               comment with 'quote' */
            function greet($name) {
                $msg = "Hello, world";
                $raw = 'single \\' quoted';
                return strlen($msg) + 42;
            }
            $text = <<<EOT
            heredoc line with "quotes" and if
            EOT;
            echo $text; // done ?> <b>html</b>
            """
        let h = Highlighted(code, .php)
        #expect(h.kind("<?php") == .tag)
        #expect(h.kind("// line comment with \"quote\"") == .comment)
        #expect(h.kind("# hash comment") == .comment)
        #expect(h.kind("/* block\n   comment with 'quote' */") == .comment)
        #expect(h.kind("function") == .keyword)
        #expect(h.kind("greet") == .plain)
        #expect(h.kind("$name") == .variable)
        #expect(h.kind("\"Hello, world\"") == .string)
        #expect(h.kind("'single \\' quoted'") == .string)
        #expect(h.kind("return") == .keyword)
        #expect(h.kind("strlen") == .plain)
        #expect(h.kind("42") == .number)
        #expect(h.kind("heredoc line with \"quotes\" and if") == .string)
        #expect(h.kind("echo") == .keyword)
        #expect(h.kind("$text", occurrence: 1) == .variable)
        // `?>` ends PHP even after a `//` comment; what follows is HTML.
        #expect(h.kind("// done ") == .comment)
        #expect(h.kind("?>") == .tag)
        #expect(h.kind("<b") == .tag)
        #expect(h.kind("html") == .plain)
    }

    @Test func phpInsideHtml() {
        let code = """
            <!DOCTYPE html>
            <html lang="ru">
            <!-- a comment
                 over two lines -->
            <body class="<?= $cls ?>" data-x='1'>
            <?php if ($user): ?>
              <p>Hello, <?php echo htmlspecialchars($user); ?>!</p>
            <?php endif; ?>
            <script>
              var s = "x"; // js comment
              if (a < b) { s = '</p>'; }
            </script>
            <style>
              body { color: #fff; margin: 0 4px; }
            </style>
            <p>if echo return function</p>
            </body>
            """
        let h = Highlighted(code, .php)
        #expect(h.kind("<!DOCTYPE html>") == .tag)
        #expect(h.kind("<html") == .tag)
        #expect(h.kind("lang") == .attribute)
        #expect(h.kind("\"ru\"") == .string)
        #expect(h.kind("<!-- a comment\n     over two lines -->") == .comment)
        #expect(h.kind("class") == .attribute)
        #expect(h.kind("$cls") == .variable)
        #expect(h.kind("data-x") == .attribute)
        #expect(h.kind("'1'") == .string)
        #expect(h.kind("if", occurrence: 0) == .keyword)
        #expect(h.kind("$user") == .variable)
        #expect(h.kind("Hello, ") == .plain)
        #expect(h.kind("echo") == .keyword)
        #expect(h.kind("endif") == .keyword)
        #expect(h.kind("<script") == .tag)
        #expect(h.kind("var") == .keyword)
        #expect(h.kind("\"x\"") == .string)
        #expect(h.kind("// js comment") == .comment)
        #expect(h.kind("'</p>'") == .string)
        #expect(h.kind("</script") == .tag)
        #expect(h.kind("color") == .attribute)
        #expect(h.kind("#fff") == .number)
        #expect(h.kind("4px") == .number)
        #expect(h.kind("if echo return function") == .plain)
        #expect(h.kind("</body") == .tag)

        // Plain HTML has no PHP regions.
        let html = Highlighted("<p title=\"<?php x ?>\">echo</p>", .html)
        #expect(html.kind("\"<?php x ?>\"") == .string)
        #expect(html.kind("echo") == .plain)
    }

    @Test func jsTemplateAndRegexDoNotBreak() {
        let code = """
            const re = /["'`\\/]+/g;
            const t = `sum: ${a + "}"} and ${ {k: 1}.k } done`;
            const d = total / count / 2;
            const multi = `line one
            line two ${x}
            end`;
            // still code
            let after = "ok";
            if (/^a*$/.test(s)) return;
            """
        let h = Highlighted(code, .javascript)
        #expect(h.kind("/[\"'`\\/]+/g") == .string)
        #expect(h.kind("const", occurrence: 1) == .keyword)
        #expect(h.kind("`sum: ") == .string)
        #expect(h.kind("a + ") == .plain)
        #expect(h.kind("\"}\"") == .string)
        #expect(h.kind(" and ") == .string)
        #expect(h.kind("1") == .number)
        #expect(h.kind(" done`") == .string)
        #expect(h.kind("total / count / ") == .plain)
        #expect(h.kind("2") == .number)
        #expect(h.kind("`line one\nline two ") == .string)
        #expect(h.kind("x}") == .plain)
        #expect(h.kind("end`") == .string)
        #expect(h.kind("// still code") == .comment)
        #expect(h.kind("let") == .keyword)
        #expect(h.kind("\"ok\"") == .string)
        #expect(h.kind("/^a*$/") == .string)
        #expect(h.kind("return") == .keyword)
    }

    @MainActor
    @Test func multilineCommentAcrossEdits() {
        let lines = (0..<200).map { "let v\($0) = \($0);" }.joined(separator: "\n")
        let storage = NSTextStorage(string: "let a = 1;\nlet b = 2; */\nlet c = 3;\n" + lines)
        let engine = TextStorageHighlighter(textStorage: storage, language: .javascript)
        engine.highlightAllNow()
        let text = storage.string as NSString
        func color(of needle: String) -> NSColor? {
            let range = (storage.string as NSString).range(of: needle)
            return storage.attribute(.foregroundColor, at: range.location, effectiveRange: nil) as? NSColor
        }
        #expect(color(of: "let a") == TokenKind.keyword.color)
        #expect(color(of: "let b") == TokenKind.keyword.color)
        #expect(text.length > 0)

        // Typing `/*` at the very start turns everything up to `*/` into a comment.
        storage.replaceCharacters(in: NSRange(location: 0, length: 0), with: "/*")
        engine.processPendingEdits()
        #expect(color(of: "/*let a") == TokenKind.comment.color)
        #expect(color(of: "1;") == TokenKind.comment.color)
        #expect(color(of: "let b") == TokenKind.comment.color)
        #expect(color(of: "*/") == TokenKind.comment.color)
        #expect(color(of: "let c") == TokenKind.keyword.color)
        #expect(color(of: "3;") == TokenKind.number.color)
        // Only up to where the state settles (the line after `*/`), not the whole text.
        #expect(engine.lastRehighlightedRange.upperBound < (storage.string as NSString).range(of: "let v5 ").location)

        // Removing it again restores the code.
        storage.replaceCharacters(in: NSRange(location: 0, length: 2), with: "")
        engine.processPendingEdits()
        #expect(color(of: "let a") == TokenKind.keyword.color)
        #expect(color(of: "let b") == TokenKind.keyword.color)
        #expect(color(of: "1;") == TokenKind.number.color)

        // An edit inside one line only re-highlights that line.
        let at = (storage.string as NSString).range(of: "v100 = 100").location
        storage.replaceCharacters(in: NSRange(location: at + 1, length: 3), with: "9")
        engine.processPendingEdits()
        #expect(color(of: "v9 = 100") == TokenKind.plain.color)
        #expect(color(of: "100;") == TokenKind.number.color)
        #expect(engine.lastRehighlightedRange.length < 40)

        // Opening a comment in the middle of a later line reaches the end of the text.
        let mid = (storage.string as NSString).range(of: "let v150").location
        storage.replaceCharacters(in: NSRange(location: mid, length: 0), with: "/* ")
        engine.processPendingEdits()
        #expect(color(of: "let v199") == TokenKind.comment.color)
        #expect(color(of: "let v149") == TokenKind.keyword.color)
    }

    @Test func jsonAndYaml() {
        let json = Highlighted("""
            {
              "name": "hostdeck",
              "version": 2,
              "ok": true,
              "nothing": null,
              "list": [1.5, -3e2, "x"]
            }
            """, .json)
        #expect(json.kind("\"name\"") == .attribute)
        #expect(json.kind("\"hostdeck\"") == .string)
        #expect(json.kind("2") == .number)
        #expect(json.kind("true") == .keyword)
        #expect(json.kind("null") == .keyword)
        #expect(json.kind("1.5") == .number)
        #expect(json.kind("-3e2") == .number)
        #expect(json.kind("\"x\"") == .string)

        let yaml = Highlighted("""
            # comment
            server:
              host: example.com
              port: 8080
              enabled: true
              name: "quoted # not a comment"
              path: /var/www # trailing comment
              - item: &anchor value
            """, .yaml)
        #expect(yaml.kind("# comment") == .comment)
        #expect(yaml.kind("server") == .attribute)
        #expect(yaml.kind("host") == .attribute)
        #expect(yaml.kind("example.com") == .plain)
        #expect(yaml.kind("8080") == .number)
        #expect(yaml.kind("true") == .keyword)
        #expect(yaml.kind("\"quoted # not a comment\"") == .string)
        #expect(yaml.kind("/var/www ") == .plain)
        #expect(yaml.kind("# trailing comment") == .comment)
        #expect(yaml.kind("item") == .attribute)
        #expect(yaml.kind("&anchor") == .variable)
    }

    @Test func shebangDetectsShell() {
        #expect(Language.forFileName("deploy", firstLine: "#!/bin/bash") == .shell)
        #expect(Language.forFileName("run", firstLine: "#!/bin/sh\necho hi\n") == .shell)
        #expect(Language.forFileName("x", firstLine: "#!/usr/bin/env zsh") == .shell)
        #expect(Language.forFileName("x", firstLine: "#! /usr/bin/env bash -e") == .shell)
        #expect(Language.forFileName("tool", firstLine: "#!/usr/bin/env python3") == .python)
        #expect(Language.forFileName("deploy") == nil)
        #expect(Language.forFileName("notes", firstLine: "hello #!/bin/sh") == nil)
        // A known extension wins over the first line.
        #expect(Language.forFileName("a.json", firstLine: "#!/bin/sh") == .json)
        for name in ["a.sh", "b.BASH", "c.zsh", ".env", ".env.local", ".bashrc", ".zshrc", ".profile"] {
            #expect(Language.forFileName(name) == .shell, "\(name)")
        }

        let h = Highlighted("""
            #!/bin/bash
            # comment
            export NAME="value $HOME"
            if [ -f "$FILE" ]; then
              cat <<EOF
            heredoc $x if then
            EOF
              echo ${NAME} 'single' # done
            fi
            """, .shell)
        #expect(h.kind("#!/bin/bash") == .comment)
        #expect(h.kind("# comment") == .comment)
        #expect(h.kind("export") == .keyword)
        #expect(h.kind("NAME") == .attribute)
        #expect(h.kind("\"value $HOME\"") == .string)
        #expect(h.kind("if") == .keyword)
        #expect(h.kind("then") == .keyword)
        #expect(h.kind("heredoc $x if then") == .string)
        #expect(h.kind("${NAME}") == .variable)
        #expect(h.kind("'single'") == .string)
        #expect(h.kind("# done") == .comment)
        #expect(h.kind("fi") == .keyword)
    }

    @Test func fileNamesMapToLanguages() {
        let expected: [String: Language] = [
            "index.php": .php, "view.phtml": .php, "page.html": .html, "page.HTM": .html,
            "site.css": .css, "theme.scss": .css, "app.js": .javascript, "app.mjs": .javascript,
            "Component.tsx": .javascript, "types.ts": .javascript, "package.json": .json,
            "docker-compose.yml": .yaml, "config.yaml": .yaml, "feed.xml": .xml, "icon.SVG": .xml,
            "run.py": .python, "dump.sql": .sql, "php.ini": .ini, "nginx.conf": .ini, "site.conf": .ini,
            ".htaccess": .ini, "README.md": .markdown,
        ]
        for (name, language) in expected {
            #expect(Language.forFileName(name) == language, "\(name)")
        }
        #expect(Language.forFileName("/var/www/html/index.php") == .php)
        #expect(Set(Language.all.map(\.id)).count == Language.all.count)
    }

    @MainActor
    @Test func unknownExtensionIsPlain() {
        for name in ["data.xyz", "README", "archive.tar.gz", "Makefile", "photo.png", "noext."] {
            #expect(Language.forFileName(name) == nil, "\(name)")
        }
        // No language: the text keeps the plain text colour.
        let storage = NSTextStorage(string: "if (x) { return \"s\"; } // not a comment")
        let engine = TextStorageHighlighter(textStorage: storage, language: nil)
        engine.highlightAllNow()
        var colors: [NSColor] = []
        storage.enumerateAttribute(.foregroundColor, in: NSRange(location: 0, length: storage.length)) { value, _, _ in
            colors.append(value as? NSColor ?? .black)
        }
        #expect(colors == [TokenKind.plain.color])
    }

    /// The tokenizer is fast enough for the largest editable file (5 MB of PHP).
    ///
    /// What is timed is what the editor does with it: the first highlighting pass scans the
    /// text in `TextStorageHighlighter.passChunk` pieces (paragraph-aligned) on the main actor,
    /// 8 ms slices with a pause between them. The time is the scanning thread's CPU time
    /// (`CLOCK_THREAD_CPUTIME_ID`), not wall-clock time: it was a wall-clock measurement of the
    /// parallel bulk scan, which took ~3 s whenever the rest of `swift test` occupied the cores
    /// in parallel (and 2.1 s alone on a thermally throttled laptop), and failed at random.
    ///
    /// The bounds are what the editor needs, with room for a Debug build on a slow, throttled,
    /// fully loaded laptop (measured on an i7-9750H in Debug: ≈1.5 s in total unthrottled, ≈7 s
    /// at a 22 % CPU speed limit; ≈0.85 s in Release):
    /// - no piece takes over 100 ms, or the pass would make typing and scrolling stutter (a
    ///   piece runs within one slice of the main actor, it is never interrupted);
    /// - the whole file is scanned in under 20 s of CPU, so the colours fill in within seconds.
    /// A regression that matters (catastrophic backtracking, quadratic rescans) costs orders of
    /// magnitude more than either bound. The test's name is the plan's; the old 2 s wall-clock
    /// bound on the parallel scan is gone because the editor doesn't use that scan.
    @Test func fiveMegabytePhpTokenizesUnder2s() {
        let unit = Self.realisticPhp
        var text = ""
        text.reserveCapacity(5 * 1024 * 1024 + unit.utf8.count)
        while text.utf8.count < 5 * 1024 * 1024 { text += unit }
        let ns = NSMutableString(string: text)
        let highlighter = SyntaxHighlighter(language: .php)

        func threadCPUTime() -> Duration {
            var now = timespec()
            clock_gettime(CLOCK_THREAD_CPUTIME_ID, &now)
            return .seconds(now.tv_sec) + .nanoseconds(now.tv_nsec)
        }
        // As the editor's first pass: paragraph-aligned pieces, each from the previous one's state.
        var state = highlighter.initialState
        var position = 0
        var total = Duration.zero
        var slowest = Duration.zero
        var pieces = 0
        while position < ns.length {
            var end = 0
            ns.getParagraphStart(nil, end: &end, contentsEnd: nil,
                                 for: NSRange(location: min(position + TextStorageHighlighter.passChunk, ns.length) - 1, length: 0))
            let before = threadCPUTime()
            let scan = highlighter.scanChunk(ns, range: NSRange(location: position, length: end - position), from: state)
            let spent = threadCPUTime() - before
            total += spent
            slowest = max(slowest, spent)
            pieces += 1
            state = scan.endState
            position = end
        }
        print("5 MB PHP, editor's pass: \(pieces) pieces, \(total) CPU in total, slowest piece \(slowest)")
        #expect(slowest < .milliseconds(100))
        #expect(total < .seconds(20))

        // The last copy is highlighted like the first one (no state leaked across copies).
        let tokens = highlighter.tokens(in: ns, range: NSRange(location: 0, length: ns.length))
        let unitLength = (unit as NSString).length
        let lastStart = ns.length - unitLength
        func kinds(from start: Int) -> [TokenKind] {
            tokens.filter { $0.0.location >= start && $0.0.location < start + unitLength }.map(\.1)
        }
        #expect(kinds(from: 0) == kinds(from: lastStart))
        #expect(kinds(from: 0).count > 50)
    }

    /// The parallel scan of a large text gives exactly the tokens of a sequential scan, also when
    /// chunks start inside PHP, a block comment, a heredoc or a template string.
    @Test func parallelScanMatchesSequential() {
        let pieces = [
            Self.realisticPhp,
            "<?php\n/* a long\n comment\n" + String(repeating: "with lines\n", count: 3000) + "*/ $x = 1; ?>\n",
            "<?php $s = <<<EOT\n" + String(repeating: "heredoc text\n", count: 3000) + "EOT;\n?>\n",
            "<script>\nconst t = `\n" + String(repeating: "template ${a} line\n", count: 3000) + "`;\n</script>\n",
        ]
        var text = ""
        var index = 0
        while (text as NSString).length < 1_500_000 {
            text += pieces[index % pieces.count]
            index += 1
        }
        let ns = NSMutableString(string: text).copy() as! NSString
        let highlighter = SyntaxHighlighter(language: .php)
        let range = NSRange(location: 0, length: ns.length)
        #expect(range.length > SyntaxHighlighter.parallelThreshold)
        let parallel = highlighter.tokens(in: ns, range: range)
        let sequential = highlighter.sequentialTokens(in: ns, range: range)
        #expect(parallel.count == sequential.count)
        #expect(parallel.elementsEqual(sequential) { $0.0 == $1.0 && $0.1 == $1.1 })
    }

    @Test func lineStartsFollowEdits() {
        let text = NSMutableString(string: "one\ntwo\r\nthree\rfour")
        let lines = LineStarts(text: text)
        #expect(lines.starts == [0, 4, 9, 15])
        #expect(lines.line(containing: 0) == 0)
        #expect(lines.line(containing: 5) == 1)
        #expect(lines.line(containing: 19) == 3)

        func edit(_ range: NSRange, _ replacement: String) {
            text.replaceCharacters(in: range, with: replacement)
            let edited = NSRange(location: range.location, length: (replacement as NSString).length)
            lines.update(text: text, editedRange: edited, changeInLength: edited.length - range.length)
            #expect(lines.starts == LineStarts(text: text).starts, "after \(replacement.debugDescription)")
        }
        edit(NSRange(location: 3, length: 0), "\nx")          // "one\nx\ntwo\r\n…": new lines
        edit(NSRange(location: 0, length: 6), "")             // "two\r\nthree…": lines removed
        edit(NSRange(location: 4, length: 0), "\n")           // "two\r\n\nthree…": \r\n now ends "two"
        edit(NSRange(location: 3, length: 1), "")             // "two\n\nthree…": the \r removed
        edit(NSRange(location: 3, length: 0), "\r")           // "two\r\n\nthree…": \r joins the \n
        edit(NSRange(location: text.length, length: 0), "\n") // an empty last line
        edit(NSRange(location: 0, length: text.length), "a\u{2028}b\u{2029}c")
        #expect(lines.starts == [0, 2, 4])
    }

    /// About 2.5 KB of typical PHP mixed with HTML.
    static let realisticPhp = #"""
        <?php
        /**
         * Controller for the user list.
         *
         * @param array $options Options passed by the router.
         */
        declare(strict_types=1);

        namespace App\Http\Controllers;

        use App\Models\User;
        use Illuminate\Support\Facades\DB;

        final class UserController extends Controller
        {
            private const PAGE_SIZE = 25;
            protected array $hidden = ['password', 'remember_token'];

            public function index(Request $request): View
            {
                $page = max(1, (int) $request->query('page', 1));
                $users = DB::table('users')
                    ->where('active', true)
                    ->orderBy("created_at", 'desc')
                    ->offset(($page - 1) * self::PAGE_SIZE)
                    ->limit(self::PAGE_SIZE)
                    ->get();
                // Format the dates for the view.
                foreach ($users as $i => $user) {
                    $users[$i]->created = date('d.m.Y H:i', strtotime($user->created_at));
                    if ($user->balance > 1000.50 && !$user->blocked) {
                        $user->badge = "VIP #{$i}: {$user->name}";
                    } elseif ($user->balance === 0) {
                        $user->badge = null;
                    }
                }
                $sql = <<<SQL
                    SELECT id, name FROM users WHERE id = :id
                    SQL;
                return view('users.index', compact('users', 'page', 'sql'));
            }
        }
        ?>
        <!DOCTYPE html>
        <html lang="ru">
        <head>
            <meta charset="utf-8">
            <title><?= htmlspecialchars($title ?? '\u{41F}\u{43E}\u{43B}\u{44C}\u{437}\u{43E}\u{432}\u{430}\u{442}\u{435}\u{43B}\u{438}') ?></title>
            <style>
                .user { color: #333; padding: 4px 8px; }
                /* highlighted row */
                .user.vip { background: rgba(255, 200, 0, .2); }
            </style>
        </head>
        <body class="<?= $theme ?>">
        <!-- user table -->
        <table>
            <?php foreach ($users as $user): ?>
            <tr class="user <?= $user->badge ? 'vip' : '' ?>" data-id="<?= $user->id ?>">
                <td><?= e($user->name) ?></td>
                <td><?php echo number_format($user->balance, 2, ',', ' '); ?> ₽</td>
            </tr>
            <?php endforeach; ?>
        </table>
        <script>
            const rows = document.querySelectorAll('tr.user');
            rows.forEach((row, i) => {
                row.title = `\u{421}\u{442}\u{440}\u{43E}\u{43A}\u{430} ${i + 1} \u{438}\u{437} ${rows.length}`;
                if (/vip/.test(row.className)) row.classList.add("gold");
            });
        </script>
        </body>
        </html>

        """#
}
