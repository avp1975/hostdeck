import AppKit
import SwiftUI

/// A plain-text code view: SF Mono 12, line numbers, the find bar (⌘F), no automatic
/// substitutions of any kind, tabs kept as tabs (stops every 4 spaces), no line wrapping, and
/// syntax highlighting in system colours.
///
/// Use `CodeTextView.scrollableCodeView()` for a ready scroll view with the line-number ruler,
/// or `CodeEditor` in SwiftUI. Highlighting is incremental (see `TextStorageHighlighter`); texts
/// over 5 MB (UTF-16 units) are shown without highlighting.
public final class CodeTextView: NSTextView {
    /// The font a new view starts with; `setFont(_:)` changes it per view.
    public static let font = NSFont.monospacedSystemFont(ofSize: 12, weight: .regular)

    private var editorFont = CodeTextView.font

    let highlighting: TextStorageHighlighter
    let lineStarts: LineStarts
    weak var lineNumbers: LineNumberRulerView?
    private let editorUndoManager = UndoManager()
    /// The lines changed and the ruler has not caught up yet.
    private var lineNumbersOutdated = false

    /// Nil: plain text.
    public var language: Language? {
        get { highlighting.language }
        set { if newValue != highlighting.language { highlighting.setLanguage(newValue) } }
    }

    public override init(frame: NSRect) {
        let storage = NSTextStorage()
        let layoutManager = NSLayoutManager()
        layoutManager.allowsNonContiguousLayout = true
        storage.addLayoutManager(layoutManager)
        let container = NSTextContainer(size: NSSize(width: CGFloat.greatestFiniteMagnitude,
                                                     height: CGFloat.greatestFiniteMagnitude))
        container.widthTracksTextView = false
        container.heightTracksTextView = false
        layoutManager.addTextContainer(container)
        lineStarts = LineStarts(text: storage.mutableString)
        highlighting = TextStorageHighlighter(textStorage: storage, language: nil)
        super.init(frame: frame, textContainer: container)
        highlighting.onCharactersEdited = { [weak self] range, delta in
            // Inside the text storage's edit: only data here. Touching view geometry now (the
            // ruler's width retiles the scroll view, which asks the layout manager for glyphs)
            // raises "glyph generation while textStorage is editing".
            guard let self, let text = self.textStorage?.mutableString else { return }
            self.lineStarts.update(text: text, editedRange: range, changeInLength: delta)
            self.scheduleLineNumbersUpdate()
        }
        configure()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("not used") }

    /// The text view in a scroll view (both scrollers, line-number ruler), sized to fill it.
    public static func scrollableCodeView() -> NSScrollView {
        let scrollView = NSScrollView()
        scrollView.hasVerticalScroller = true
        scrollView.hasHorizontalScroller = true
        scrollView.autohidesScrollers = true
        scrollView.borderType = .noBorder
        scrollView.drawsBackground = true
        scrollView.backgroundColor = .textBackgroundColor
        let textView = CodeTextView(frame: NSRect(origin: .zero, size: scrollView.contentSize))
        textView.autoresizingMask = [.width, .height]
        scrollView.documentView = textView
        let ruler = LineNumberRulerView(codeView: textView, scrollView: scrollView)
        scrollView.verticalRulerView = ruler
        scrollView.hasVerticalRuler = true
        scrollView.hasHorizontalRuler = false
        scrollView.rulersVisible = true
        textView.lineNumbers = ruler
        return scrollView
    }

    private var baseParagraphStyle: NSParagraphStyle {
        let style = NSMutableParagraphStyle()
        style.tabStops = []
        style.defaultTabInterval = 4 * (" " as NSString).size(withAttributes: [.font: editorFont]).width
        return style
    }

    private var baseAttributes: [NSAttributedString.Key: Any] {
        [.font: editorFont, .foregroundColor: NSColor.textColor, .paragraphStyle: baseParagraphStyle]
    }

    /// Changes the font of the whole text and of what is typed next; tab stops (four spaces)
    /// follow it, the selection and the highlighting colours stay, and the ruler re-measures.
    public func setFont(_ newFont: NSFont) {
        editorFont = newFont
        font = newFont
        let style = baseParagraphStyle
        defaultParagraphStyle = style
        if let storage = textStorage, storage.length > 0 {
            let selection = selectedRange()
            storage.beginEditing()
            storage.addAttributes([.font: newFont, .paragraphStyle: style],
                                  range: NSRange(location: 0, length: storage.length))
            storage.endEditing()
            setSelectedRange(selection)
        }
        typingAttributes = baseAttributes
        lineNumbers?.fontDidChange()
        needsDisplay = true
    }

    private func configure() {
        isRichText = false
        importsGraphics = false
        usesFontPanel = false
        usesRuler = false
        allowsUndo = true
        usesFindBar = true
        isIncrementalSearchingEnabled = true
        isAutomaticQuoteSubstitutionEnabled = false
        isAutomaticDashSubstitutionEnabled = false
        isAutomaticTextReplacementEnabled = false
        isAutomaticSpellingCorrectionEnabled = false
        isContinuousSpellCheckingEnabled = false
        isGrammarCheckingEnabled = false
        isAutomaticLinkDetectionEnabled = false
        isAutomaticDataDetectionEnabled = false
        isAutomaticTextCompletionEnabled = false
        smartInsertDeleteEnabled = false
        enabledTextCheckingTypes = 0
        inlinePredictionType = .no
        mathExpressionCompletionType = .no
        writingToolsBehavior = .none

        font = editorFont
        textColor = .textColor
        backgroundColor = .textBackgroundColor
        drawsBackground = true
        defaultParagraphStyle = baseParagraphStyle
        typingAttributes = baseAttributes
        textContainerInset = NSSize(width: 4, height: 4)

        // No wrapping: the view grows sideways and scrolls horizontally.
        isHorizontallyResizable = true
        isVerticallyResizable = true
        minSize = .zero
        maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
    }

    /// Replaces the whole text (a loaded or reverted document): forgets undo, keeps the caret
    /// where it was if it still fits, and highlights from the start.
    public func setText(_ text: String) {
        let caret = selectedRange().location
        guard let storage = textStorage else { return }
        storage.replaceCharacters(in: NSRange(location: 0, length: storage.length),
                                  with: NSAttributedString(string: text, attributes: baseAttributes))
        editorUndoManager.removeAllActions()
        updateLineNumbersIfNeeded()
        highlighting.rehighlightAll()
        setSelectedRange(NSRange(location: min(caret, storage.length), length: 0))
        typingAttributes = baseAttributes
    }

    // MARK: Line numbers

    /// After the storage's edit: at once from `didChangeText`/`setText`, otherwise (an edit made
    /// on the storage directly) on the next main-actor turn.
    private func scheduleLineNumbersUpdate() {
        guard !lineNumbersOutdated else { return }
        lineNumbersOutdated = true
        Task { [weak self] in self?.updateLineNumbersIfNeeded() }
    }

    private func updateLineNumbersIfNeeded() {
        guard lineNumbersOutdated else { return }
        if let storage = textStorage, !storage.editedMask.isEmpty {
            // Still inside an edit (a caller holding `beginEditing` across turns): try later.
            Task { [weak self] in self?.updateLineNumbersIfNeeded() }
            return
        }
        lineNumbersOutdated = false
        lineNumbers?.linesDidChange()
    }

    // MARK: Undo

    /// Each editor has its own undo history (a reload clears it without touching the window's
    /// or another editor's).
    public override var undoManager: UndoManager? { editorUndoManager }

    /// ⌘Z / Edit ▸ Undo: `undo:` goes up the responder chain, and the window would answer it
    /// with its own undo manager; this view answers first, with its own.
    @objc func undo(_ sender: Any?) {
        guard isEditable, allowsUndo, editorUndoManager.canUndo else { return }
        editorUndoManager.undo()
    }

    @objc func redo(_ sender: Any?) {
        guard isEditable, allowsUndo, editorUndoManager.canRedo else { return }
        editorUndoManager.redo()
    }

    public override func validateUserInterfaceItem(_ item: any NSValidatedUserInterfaceItem) -> Bool {
        switch item.action {
        case #selector(undo(_:)):
            (item as? NSMenuItem)?.title = editorUndoManager.undoMenuItemTitle
            return isEditable && allowsUndo && editorUndoManager.canUndo
        case #selector(redo(_:)):
            (item as? NSMenuItem)?.title = editorUndoManager.redoMenuItemTitle
            return isEditable && allowsUndo && editorUndoManager.canRedo
        default:
            return super.validateUserInterfaceItem(item)
        }
    }

    public override func didChangeText() {
        // Re-highlight the typed line before the change is announced (and drawn).
        highlighting.processPendingEdits()
        super.didChangeText()
        updateLineNumbersIfNeeded()
    }

    public override func setSelectedRanges(
        _ ranges: [NSValue], affinity: NSSelectionAffinity, stillSelecting: Bool
    ) {
        super.setSelectedRanges(ranges, affinity: affinity, stillSelecting: stillSelecting)
        lineNumbers?.needsDisplay = true // the current line's number is emphasized
    }
}

// MARK: - SwiftUI

/// `CodeTextView` in SwiftUI. Edits write the binding once per change; a new value from outside
/// (a different text, not the one just written) replaces the whole text. Selection, scrolling and
/// highlighting are not touched by updates that only echo the edit.
public struct CodeEditor: NSViewRepresentable {
    @Binding public var text: String
    public var language: Language?
    public var isEditable: Bool
    /// Called once with the text view when it is created (e.g. to make it first responder).
    public var onTextView: (@MainActor (CodeTextView) -> Void)?

    public init(text: Binding<String>, language: Language?, isEditable: Bool = true,
                onTextView: (@MainActor (CodeTextView) -> Void)? = nil) {
        _text = text
        self.language = language
        self.isEditable = isEditable
        self.onTextView = onTextView
    }

    public func makeCoordinator() -> Coordinator {
        Coordinator(text: $text)
    }

    public func makeNSView(context: Context) -> NSScrollView {
        let scrollView = CodeTextView.scrollableCodeView()
        guard let textView = scrollView.documentView as? CodeTextView else { return scrollView }
        textView.isEditable = isEditable
        textView.isSelectable = true
        textView.language = language
        textView.setText(text)
        context.coordinator.lastText = text
        textView.delegate = context.coordinator
        onTextView?(textView)
        return scrollView
    }

    public func updateNSView(_ scrollView: NSScrollView, context: Context) {
        guard let textView = scrollView.documentView as? CodeTextView else { return }
        let coordinator = context.coordinator
        coordinator.text = $text
        if textView.isEditable != isEditable { textView.isEditable = isEditable }
        if textView.language != language { textView.language = language }
        // Usually the string this view just wrote: the same storage, so the comparison is instant.
        if text != coordinator.lastText {
            coordinator.lastText = text
            textView.setText(text)
        }
    }

    @MainActor
    public final class Coordinator: NSObject, NSTextViewDelegate {
        var text: Binding<String>
        /// The text last written to or taken from the binding.
        var lastText = ""

        init(text: Binding<String>) {
            self.text = text
        }

        public func textDidChange(_ notification: Notification) {
            guard let textView = notification.object as? NSTextView else { return }
            let current = textView.string
            lastText = current
            text.wrappedValue = current
        }
    }
}
