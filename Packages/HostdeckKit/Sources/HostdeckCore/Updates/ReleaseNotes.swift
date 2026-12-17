import Foundation

/// The Markdown text of a release, split into blocks the app can lay out: `AttributedString`
/// parses headings and lists but gives them no look, and drops the line ends between blocks.
public enum ReleaseNotes {
    public struct Block: Equatable, Sendable {
        public enum Kind: Equatable, Sendable {
            case heading(level: Int)
            /// A paragraph, on its own or in a list or a quote.
            case text
            case code
        }

        public var kind: Kind
        /// How many lists and quotes the block is in.
        public var depth: Int
        /// The bullet or the number in front of the first block of a list item.
        public var marker: String?
        /// With the inline styles and web links of the Markdown text; line breaks are U+2028,
        /// except in code.
        public var text: AttributedString
    }

    /// The blocks of `markdown` in order. Rules, HTML tags and comments, and links other than
    /// http(s) are left out; images give their alternative text (nothing is ever loaded).
    public static func blocks(in markdown: String) -> [Block] {
        guard let parsed = try? AttributedString(markdown: markdown, options: .init(interpretedSyntax: .full)) else {
            return [Block(kind: .text, depth: 0, marker: nil, text: AttributedString(markdown))]
        }
        var blocks: [Block] = []
        var markedItems = Set<Int>()
        for (intent, range) in parsed.runs[\.presentationIntent] {
            let components = intent?.components ?? []  // innermost first
            var block = Block(kind: .text, depth: 0, marker: nil, text: AttributedString())
            var isRule = false
            for component in components {
                switch component.kind {
                case .header(let level): block.kind = .heading(level: level)
                case .codeBlock: block.kind = .code
                case .thematicBreak: isRule = true
                case .orderedList, .unorderedList, .blockQuote: block.depth += 1
                default: break
                }
            }
            if isRule { continue }
            block.text = inlineText(parsed[range])
            while block.text.characters.last?.isNewline == true { block.text.characters.removeLast() }
            guard !block.text.characters.isEmpty else { continue }
            block.marker = marker(components, markedItems: &markedItems)
            blocks.append(block)
        }
        return blocks
    }

    /// The marker of the innermost list item, the first time a block of that item is met.
    private static func marker(_ components: [PresentationIntent.IntentType], markedItems: inout Set<Int>) -> String? {
        guard let index = components.firstIndex(where: { if case .listItem = $0.kind { true } else { false } }),
              case .listItem(let ordinal) = components[index].kind,
              markedItems.insert(components[index].identity).inserted else { return nil }
        let isOrdered = components[index...].dropFirst().first?.kind == .orderedList
        return isOrdered ? "\(ordinal)." : "\u{2022}"
    }

    private static func inlineText(_ source: AttributedSubstring) -> AttributedString {
        var result = AttributedString()
        for run in source.runs {
            let intent = run.inlinePresentationIntent ?? []
            // U+FFFC stands for an image without alternative text.
            var characters = String(source[run.range].characters).replacingOccurrences(of: "\u{FFFC}", with: "")
            var isBreak = intent.contains(.softBreak) || intent.contains(.lineBreak)
            if intent.contains(.inlineHTML) {
                guard characters.lowercased().hasPrefix("<br") else { continue }
                isBreak = true
            } else if intent.contains(.blockHTML) {
                characters = characters
                    .replacingOccurrences(of: "(?s)<!--.*?-->|<[^>]*>", with: "", options: .regularExpression)
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                    .replacingOccurrences(of: "\n", with: "\u{2028}")
            }
            var piece = AttributedString(isBreak ? "\u{2028}" : characters)
            let style = intent.intersection([.stronglyEmphasized, .emphasized, .code, .strikethrough])
            if !style.isEmpty { piece.inlinePresentationIntent = style }
            if let link = run.link, ["http", "https"].contains(link.scheme?.lowercased()) { piece.link = link }
            result += piece
        }
        return result
    }
}
