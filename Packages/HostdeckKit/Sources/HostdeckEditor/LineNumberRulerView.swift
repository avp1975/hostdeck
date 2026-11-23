import Accelerate
import AppKit

/// The UTF-16 offsets where lines start, kept up to date edit by edit.
///
/// A line ends after `\n`, `\r`, `\r\n`, U+0085, U+2028 or U+2029 (as `NSString.lineRange`), so
/// a text ending with a line break has an empty last line. An edit rescans only the edited
/// characters (plus the one before and after) and shifts the starts after it; offsets are
/// `Int32` (texts are at most 20 MB) so the shift is one vectorized add.
final class LineStarts {
    private var storage: [Int32] = [0]

    init(text: NSString) {
        storage = [0] + Self.starts(in: text, from: 1, through: text.length)
    }

    var starts: [Int] { storage.map(Int.init) }
    var count: Int { storage.count }

    func start(ofLine line: Int) -> Int { Int(storage[line]) }

    /// The index of the line containing `location` (the last line for the end of the text).
    func line(containing location: Int) -> Int {
        // The last start ≤ location.
        var low = 0
        var high = storage.count - 1
        while low < high {
            let mid = (low + high + 1) / 2
            if Int(storage[mid]) <= location { low = mid } else { high = mid - 1 }
        }
        return low
    }

    /// `editedRange` is in the new text; it replaced `editedRange.length - changeInLength` characters.
    func update(text: NSString, editedRange: NSRange, changeInLength delta: Int) {
        let location = editedRange.location
        let newEnd = NSMaxRange(editedRange)
        let oldEnd = newEnd - delta
        // Whether a line starts at p depends on the characters p - 1 and p, so the starts in
        // [location, oldEnd] (old text) are replaced by those found in [location, newEnd].
        let low = firstIndex { $0 >= max(location, 1) }
        let high = firstIndex { $0 > oldEnd }
        if delta != 0, high < storage.count {
            var shift = Int32(delta)
            let count = vDSP_Length(storage.count - high)
            storage.withUnsafeMutableBufferPointer { buffer in
                guard let base = buffer.baseAddress else { return }
                vDSP_vsaddi(base + high, 1, &shift, base + high, 1, count)
            }
        }
        let found = Self.starts(in: text, from: max(location, 1), through: min(newEnd, text.length))
        storage.replaceSubrange(low..<high, with: found)
    }

    /// The first index whose start satisfies `predicate` (monotonic), or `count`.
    private func firstIndex(where predicate: (Int) -> Bool) -> Int {
        var low = 0
        var high = storage.count
        while low < high {
            let mid = (low + high) / 2
            if predicate(Int(storage[mid])) { high = mid } else { low = mid + 1 }
        }
        return low
    }

    private static let lineBreak = try! NSRegularExpression(pattern: #"\r\n?|[\n\u0085\u2028\u2029]"#)

    /// The line starts p with `from ≤ p ≤ through` (`from ≥ 1`): the ends of line breaks there.
    static func starts(in text: NSString, from: Int, through: Int) -> [Int32] {
        guard from <= through else { return [] }
        // A break ending in [from, through] starts at from - 1 at the earliest; the character at
        // `through` is read too, so a `\r\n` around it is seen whole.
        let start = from - 1
        let end = min(through + 1, text.length)
        var result: [Int32] = []
        // Only this stretch is copied: bridging the whole (mutable) storage would copy all of it.
        let stretch = text.substring(with: NSRange(location: start, length: end - start))
        lineBreak.enumerateMatches(in: stretch, range: NSRange(location: 0, length: end - start)) { match, _, _ in
            guard let match else { return }
            let lineStart = start + NSMaxRange(match.range)
            if lineStart >= from, lineStart <= through { result.append(Int32(lineStart)) }
        }
        return result
    }
}

/// Line numbers beside a `CodeTextView`. Draws only the visible lines; the line of each comes
/// from `LineStarts` by binary search, so it stays fast with 100 000 lines.
final class LineNumberRulerView: NSRulerView {
    private weak var codeView: CodeTextView?
    private let numberFont = NSFont.monospacedDigitSystemFont(ofSize: 10, weight: .regular)
    private let padding: CGFloat = 8

    init(codeView: CodeTextView, scrollView: NSScrollView) {
        self.codeView = codeView
        super.init(scrollView: scrollView, orientation: .verticalRuler)
        clientView = codeView
        reservedThicknessForMarkers = 0
        reservedThicknessForAccessoryView = 0
        ruleThickness = thickness(forLines: codeView.lineStarts.count)
        scrollView.contentView.postsBoundsChangedNotifications = true
        NotificationCenter.default.addObserver(
            self, selector: #selector(clipViewBoundsDidChange(_:)),
            name: NSView.boundsDidChangeNotification, object: scrollView.contentView)
    }

    @available(*, unavailable)
    required init(coder: NSCoder) { fatalError("not used") }

    @objc private func clipViewBoundsDidChange(_ notification: Notification) {
        needsDisplay = true
    }

    /// The text's lines changed. Not from inside the text storage's edit: a new width retiles
    /// the scroll view, which lays out text.
    func linesDidChange() {
        guard let codeView else { return }
        let thickness = thickness(forLines: codeView.lineStarts.count)
        if thickness != ruleThickness { ruleThickness = thickness }
        needsDisplay = true
    }

    /// The text view's font changed: its line height moves the numbers' baseline.
    func fontDidChange() {
        linesDidChange()
    }

    func thickness(forLines count: Int) -> CGFloat {
        let digits = max(String(count).count, 3)
        let digitWidth = ("8" as NSString).size(withAttributes: [.font: numberFont]).width
        return (CGFloat(digits) * digitWidth + 2 * padding).rounded(.up)
    }

    override func drawHashMarksAndLabels(in rect: NSRect) {
        guard let codeView, let layoutManager = codeView.layoutManager, let container = codeView.textContainer
        else { return }
        NSColor.textBackgroundColor.setFill()
        bounds.fill()
        NSColor.separatorColor.setFill()
        NSRect(x: bounds.maxX - 1, y: rect.minY, width: 1, height: rect.height).fill()

        let lines = codeView.lineStarts
        let origin = codeView.textContainerOrigin
        let visible = codeView.visibleRect
        let containerRect = visible.offsetBy(dx: -origin.x, dy: -origin.y)
        let glyphs = layoutManager.glyphRange(forBoundingRect: containerRect, in: container)
        let selection = codeView.selectedRange()
        let currentLine = lines.line(containing: selection.location)
        let textFont = codeView.font ?? NSFont.monospacedSystemFont(ofSize: 12, weight: .regular)
        let baselineShift = textFont.ascender - numberFont.ascender
        let width = bounds.width - padding

        func drawNumber(_ line: Int, fragmentTop: CGFloat) {
            let y = convert(NSPoint(x: 0, y: fragmentTop + origin.y), from: codeView).y + baselineShift
            let attributes: [NSAttributedString.Key: Any] = [
                .font: numberFont,
                .foregroundColor: line == currentLine ? NSColor.labelColor : NSColor.tertiaryLabelColor,
            ]
            let label = String(line + 1) as NSString
            let size = label.size(withAttributes: attributes)
            label.draw(at: NSPoint(x: width - size.width, y: y), withAttributes: attributes)
        }

        if glyphs.length > 0 {
            layoutManager.enumerateLineFragments(forGlyphRange: glyphs) { fragment, _, _, fragmentGlyphs, _ in
                let character = layoutManager.characterIndexForGlyph(at: fragmentGlyphs.location)
                let line = lines.line(containing: character)
                // Without wrapping every fragment starts a line; anything else is not numbered.
                guard lines.start(ofLine: line) == character else { return }
                drawNumber(line, fragmentTop: fragment.minY)
            }
        }
        // The empty last line (empty text, or a text ending with a line break).
        let extra = layoutManager.extraLineFragmentRect
        if !extra.isEmpty, extra.intersects(containerRect) {
            drawNumber(lines.count - 1, fragmentTop: extra.minY)
        }
    }
}
