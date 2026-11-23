import AppKit
import Testing
@testable import HostdeckEditor

/// `CodeTextView` hosted in a real window (scroll view, ruler, responder chain).
@MainActor
struct CodeTextViewTests {
    private func makeEditor(lines: Int) -> (NSWindow, NSScrollView, CodeTextView) {
        _ = NSApplication.shared
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 600, height: 400),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let scroll = CodeTextView.scrollableCodeView()
        window.contentView = scroll
        let textView = scroll.documentView as! CodeTextView
        textView.language = .php
        textView.setText((0..<lines).map { "line \($0)" }.joined(separator: "\n"))
        window.makeFirstResponder(textView)
        window.displayIfNeeded()
        return (window, scroll, textView)
    }

    /// Lets deferred main-actor work (the ruler update after an edit, the run-loop undo group) run.
    private func drainMainQueue() async {
        // A suspension (not a nested run loop): the main actor runs the queued work meanwhile.
        try? await Task.sleep(for: .milliseconds(50))
    }

    private func rulerFits(_ scroll: NSScrollView, _ textView: CodeTextView) -> Bool {
        guard let ruler = scroll.verticalRulerView as? LineNumberRulerView else { return false }
        return ruler.ruleThickness >= ruler.thickness(forLines: textView.lineStarts.count)
    }

    /// The gutter widening (4 → 5 digits) used to retile the scroll view from inside the text
    /// storage's edit, which made the layout manager throw "glyph generation while textStorage
    /// is editing".
    @Test func rulerWidensAfterLargeSetTextAndPaste() async {
        let (window, scroll, textView) = makeEditor(lines: 2_000)
        defer { window.close() }
        textView.scrollRangeToVisible(NSRange(location: (textView.string as NSString).length / 2, length: 0))
        window.displayIfNeeded()

        textView.setText((0..<11_000).map { "row \($0)" }.joined(separator: "\n"))
        window.displayIfNeeded()
        await drainMainQueue()
        #expect(textView.lineStarts.count == 11_000)
        #expect(rulerFits(scroll, textView))
        #expect(String(textView.lineStarts.count).count == 5)

        // Typing/pasting a large block at the end (the user's edit path).
        let (window2, scroll2, textView2) = makeEditor(lines: 2_000)
        defer { window2.close() }
        let end = (textView2.string as NSString).length
        textView2.setSelectedRange(NSRange(location: end, length: 0))
        textView2.insertText("\n" + (0..<9_000).map { "pasted \($0)" }.joined(separator: "\n"),
                             replacementRange: NSRange(location: end, length: 0))
        window2.displayIfNeeded()
        await drainMainQueue()
        #expect(textView2.lineStarts.count == 11_000)
        #expect(rulerFits(scroll2, textView2))

        // An edit made on the storage directly (not through the view) is caught up too.
        let storage = textView2.textStorage!
        storage.replaceCharacters(in: NSRange(location: 0, length: 0),
                                  with: (0..<90_000).map { "x\($0)" }.joined(separator: "\n") + "\n")
        await drainMainQueue()
        window2.displayIfNeeded()
        #expect(textView2.lineStarts.count == 101_000)
        #expect(rulerFits(scroll2, textView2))
    }

    /// ⌘Z / Edit ▸ Undo send `undo:` up the responder chain; the window would answer it with its
    /// own undo manager, not the editor's.
    @Test func undoAndRedoThroughResponderChain() async {
        let (window, _, textView) = makeEditor(lines: 3)
        defer { window.close() }
        let original = textView.string
        textView.setSelectedRange(NSRange(location: 0, length: 0))
        textView.insertText("typed ", replacementRange: NSRange(location: 0, length: 0))
        textView.breakUndoCoalescing()
        await drainMainQueue() // closes the run-loop undo group
        #expect(textView.string == "typed " + original)

        let undoItem = NSMenuItem(title: "Undo", action: #selector(CodeTextView.undo(_:)), keyEquivalent: "z")
        #expect(textView.validateUserInterfaceItem(undoItem))

        let responder = window.firstResponder
        #expect(responder === textView)
        #expect(responder?.tryToPerform(#selector(CodeTextView.undo(_:)), with: nil) == true)
        #expect(textView.string == original)

        let redoItem = NSMenuItem(title: "Redo", action: #selector(CodeTextView.redo(_:)), keyEquivalent: "Z")
        #expect(textView.validateUserInterfaceItem(redoItem))
        #expect(responder?.tryToPerform(#selector(CodeTextView.redo(_:)), with: nil) == true)
        #expect(textView.string == "typed " + original)

        // Replacing the text from outside forgets the history.
        textView.setText("new")
        #expect(!textView.validateUserInterfaceItem(undoItem))
        _ = window.firstResponder?.tryToPerform(#selector(CodeTextView.undo(_:)), with: nil)
        #expect(textView.string == "new")
    }

    // MARK: Font

    private func tabInterval(_ textView: CodeTextView) -> CGFloat {
        (textView.defaultParagraphStyle?.defaultTabInterval) ?? 0
    }

    @Test func setFontChangesTextAndTyping() {
        let textView = CodeTextView(frame: NSRect(x: 0, y: 0, width: 300, height: 200))
        textView.setText("a\tb")
        let menlo = NSFont(name: "Menlo-Regular", size: 16)!
        textView.setFont(menlo)
        let applied = textView.textStorage?.attribute(.font, at: 0, effectiveRange: nil) as? NSFont
        #expect(applied?.pointSize == 16)
        #expect((textView.typingAttributes[.font] as? NSFont)?.pointSize == 16)
        textView.setText("x")
        #expect((textView.textStorage?.attribute(.font, at: 0, effectiveRange: nil) as? NSFont)?.pointSize == 16)
    }

    @Test func setFontKeepsText() {
        let textView = CodeTextView(frame: NSRect(x: 0, y: 0, width: 300, height: 200))
        textView.setText("hello\nworld")
        textView.setSelectedRange(NSRange(location: 3, length: 4))
        textView.setFont(NSFont(name: "Menlo-Regular", size: 18)!)
        #expect(textView.string == "hello\nworld")
        #expect(textView.selectedRange() == NSRange(location: 3, length: 4))
    }

    @Test func tabIntervalFollowsFont() {
        let textView = CodeTextView(frame: NSRect(x: 0, y: 0, width: 300, height: 200))
        textView.setText("a\tb")
        let before = tabInterval(textView)
        textView.setFont(NSFont.monospacedSystemFont(ofSize: 24, weight: .regular))
        #expect(tabInterval(textView) > before)
        let style = textView.textStorage?.attribute(.paragraphStyle, at: 0, effectiveRange: nil) as? NSParagraphStyle
        #expect(style?.defaultTabInterval == tabInterval(textView))
    }
}
