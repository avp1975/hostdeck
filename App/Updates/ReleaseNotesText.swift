import AppKit
import HostdeckCore

/// The look of release notes: bold headings, bulleted and numbered lists with a hanging indent,
/// monospaced code.
enum ReleaseNotesText {
    private static let size = NSFont.smallSystemFontSize
    /// The width of a list marker's column, and of each level of nesting.
    private static let indent: CGFloat = 16

    static func attributedString(for markdown: String) -> NSAttributedString {
        let result = NSMutableAttributedString()
        var previous: ReleaseNotes.Block?
        for block in ReleaseNotes.blocks(in: markdown) {
            if previous != nil { result.append(NSAttributedString(string: "\n")) }
            let start = result.length
            if let marker = block.marker {
                result.append(NSAttributedString(string: "\(marker)\t", attributes: [.font: NSFont.systemFont(ofSize: size)]))
            }
            result.append(text(of: block))
            result.addAttributes(
                [.paragraphStyle: paragraphStyle(for: block, after: previous), .foregroundColor: NSColor.labelColor],
                range: NSRange(location: start, length: result.length - start))
            previous = block
        }
        return result
    }

    private static func text(of block: ReleaseNotes.Block) -> NSAttributedString {
        let result = NSMutableAttributedString()
        for run in block.text.runs {
            var attributes: [NSAttributedString.Key: Any] = [
                .font: font(for: block.kind, style: run.inlinePresentationIntent ?? []),
            ]
            if let link = run.link { attributes[.link] = link }
            if run.inlinePresentationIntent?.contains(.strikethrough) == true {
                attributes[.strikethroughStyle] = NSUnderlineStyle.single.rawValue
            }
            // One paragraph, so the lines of code are not spaced like paragraphs.
            let string = String(block.text[run.range].characters).replacingOccurrences(of: "\n", with: "\u{2028}")
            result.append(NSAttributedString(string: string, attributes: attributes))
        }
        return result
    }

    private static func font(for kind: ReleaseNotes.Block.Kind, style: InlinePresentationIntent) -> NSFont {
        var size = size
        var isBold = style.contains(.stronglyEmphasized)
        if case .heading(let level) = kind {
            isBold = true
            if level <= 2 { size = NSFont.systemFontSize }
        }
        let weight: NSFont.Weight = isBold ? .bold : .regular
        let font = kind == .code || style.contains(.code)
            ? NSFont.monospacedSystemFont(ofSize: size, weight: weight) : NSFont.systemFont(ofSize: size, weight: weight)
        return style.contains(.emphasized) ? NSFontManager.shared.convert(font, toHaveTrait: .italicFontMask) : font
    }

    private static func paragraphStyle(for block: ReleaseNotes.Block, after previous: ReleaseNotes.Block?) -> NSParagraphStyle {
        let style = NSMutableParagraphStyle()
        let textIndent = CGFloat(block.depth) * indent
        style.headIndent = textIndent
        style.firstLineHeadIndent = block.marker == nil ? textIndent : textIndent - indent
        style.tabStops = [NSTextTab(textAlignment: .natural, location: textIndent)]
        style.defaultTabInterval = indent
        guard let previous else { return style }
        if case .heading = block.kind {
            style.paragraphSpacingBefore = 12
        } else if block.depth > 0, previous.depth > 0 {
            style.paragraphSpacingBefore = 3
        } else {
            style.paragraphSpacingBefore = 6
        }
        return style
    }
}
