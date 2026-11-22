import AppKit
import HostdeckCore

extension TokenKind {
    /// System colours, so light and dark appearances follow by themselves.
    var color: NSColor {
        switch self {
        case .keyword: .systemPink
        case .string: .systemRed
        case .comment: .secondaryLabelColor
        case .number: .systemBlue
        case .tag, .variable: .systemPurple
        case .attribute: .systemOrange
        case .plain: .textColor
        }
    }
}

/// Keeps an `NSTextStorage` highlighted (foreground colours) as it is edited.
///
/// The scanner state at the end of every paragraph is stored in the `stateKey` attribute over
/// the paragraph (read at its line break). An edit re-highlights from the start of the edited paragraph and
/// continues only until a paragraph ends in the same state as before the edit (the rest is
/// unchanged), so typing re-highlights one line, while typing `/*` re-highlights up to `*/`.
///
/// The first pass over a text (and whatever an edit leaves beyond `editBudget`) runs on the main
/// actor in slices of `sliceBudget` with a pause between them, so the interface keeps responding
/// on a 5 MB file. `validUpTo` is where that pass has got to: everything before it is highlighted
/// and has its states stored.
///
/// Texts longer than `sizeLimit` (UTF-16 units; 5 MB, the editable limit) are not highlighted:
/// the 20 MB read-only view stays plain.
@MainActor
final class TextStorageHighlighter: NSObject, NSTextStorageDelegate {
    static let stateKey = NSAttributedString.Key("HostdeckHighlightState")
    /// Characters re-highlighted synchronously after one edit before the rest is left to the pass.
    static let editBudget = 64 * 1024
    /// Main-actor time per slice of the background pass.
    static let sliceBudget = Duration.milliseconds(8)
    /// Characters scanned per step of the background pass (rounded up to a paragraph end).
    nonisolated static let passChunk = 8 * 1024

    let textStorage: NSTextStorage
    private(set) var language: Language?
    private var highlighter: SyntaxHighlighter?
    var sizeLimit = EditLimit.editableBytes
    private(set) var isEnabled = false
    /// Everything before this offset is highlighted with its paragraph states stored.
    private(set) var validUpTo = 0
    /// Edited characters not re-highlighted yet (current coordinates).
    private var dirty: NSRange?
    private var fallbackScheduled = false
    private var pass: Task<Void, Never>?
    /// What the last `processPendingEdits` re-highlighted (for tests and diagnostics).
    private(set) var lastRehighlightedRange = NSRange(location: 0, length: 0)
    /// Called for every character edit of the storage (edited range in new coordinates, change in length).
    var onCharactersEdited: ((NSRange, Int) -> Void)?

    init(textStorage: NSTextStorage, language: Language?) {
        self.textStorage = textStorage
        super.init()
        textStorage.delegate = self
        setLanguage(language)
    }

    func setLanguage(_ language: Language?) {
        self.language = language
        highlighter = language.map(SyntaxHighlighter.init)
        rehighlightAll()
    }

    /// Starts over: the first slice now (no flash of plain text), the rest in the background.
    func rehighlightAll() {
        pass?.cancel()
        pass = nil
        dirty = nil
        validUpTo = 0
        let length = textStorage.length
        isEnabled = highlighter != nil && length <= sizeLimit
        guard isEnabled else {
            textStorage.beginEditing()
            textStorage.removeAttribute(Self.stateKey, range: NSRange(location: 0, length: length))
            textStorage.addAttribute(.foregroundColor, value: TokenKind.plain.color, range: NSRange(location: 0, length: length))
            textStorage.endEditing()
            validUpTo = length
            return
        }
        if advance(for: Self.sliceBudget) { schedulePass() }
    }

    /// Highlights everything synchronously (tests).
    func highlightAllNow() {
        rehighlightAll()
        while advance(for: .seconds(60)) {}
        pass?.cancel()
        pass = nil
    }

    // MARK: Edits

    nonisolated func textStorage(
        _ textStorage: NSTextStorage, didProcessEditing editedMask: NSTextStorageEditActions,
        range editedRange: NSRange, changeInLength delta: Int
    ) {
        guard editedMask.contains(.editedCharacters) else { return }
        MainActor.assumeIsolated { noteEdit(editedRange, delta) }
    }

    private func noteEdit(_ edited: NSRange, _ delta: Int) {
        onCharactersEdited?(edited, delta)
        guard isEnabled else { return }
        let oldEnd = NSMaxRange(edited) - delta
        if validUpTo >= oldEnd {
            validUpTo += delta
        } else if validUpTo > edited.location {
            validUpTo = edited.location
        }
        if var pending = dirty {
            // Move the earlier edit into the new coordinates, then take the union.
            if pending.location >= oldEnd {
                pending.location += delta
            } else if NSMaxRange(pending) > edited.location {
                let upper = NSMaxRange(pending) >= oldEnd ? NSMaxRange(pending) + delta : NSMaxRange(edited)
                let lower = min(pending.location, edited.location)
                pending = NSRange(location: lower, length: max(upper - lower, 0))
            }
            dirty = NSUnionRange(pending, edited)
        } else {
            dirty = edited
        }
        // `CodeTextView.didChangeText` handles typing at once; this covers other edits.
        if !fallbackScheduled {
            fallbackScheduled = true
            Task { [weak self] in
                self?.fallbackScheduled = false
                self?.processPendingEdits()
            }
        }
    }

    /// Re-highlights what was edited since the last call, from the start of the first edited
    /// paragraph until the state settles (or `editBudget` is used up; the pass does the rest).
    func processPendingEdits() {
        guard let pending = dirty else { return }
        dirty = nil
        guard isEnabled, let highlighter else { return }
        let text = textStorage.mutableString
        let length = text.length
        let start = paragraphStart(min(pending.location, length), in: text)
        lastRehighlightedRange = NSRange(location: start, length: 0)
        guard start < validUpTo else {
            schedulePass()
            return
        }
        let mustEnd = min(NSMaxRange(pending), length)
        var position = start
        var state = state(before: start)
        var chunk = max(mustEnd - start, 2048)
        while position < length {
            let chunkEnd = paragraphEnd(containing: min(position + chunk, length) - 1, in: text)
            let scan = highlighter.scanChunk(text, range: NSRange(location: position, length: chunkEnd - position), from: state)
            // Paragraph ends in this chunk with their new states; stop at the first one past the
            // edit that ends as it did before.
            var ends: [(Int, HighlightState)] = []
            var settledAt: Int?
            var transition = 0
            var current = state
            var paragraph = position
            while paragraph < chunkEnd {
                var end = 0
                var contentsEnd = 0
                text.getParagraphStart(nil, end: &end, contentsEnd: &contentsEnd, for: NSRange(location: paragraph, length: 0))
                while transition < scan.transitions.count, scan.transitions[transition].0 <= end {
                    current = scan.transitions[transition].1
                    transition += 1
                }
                if end > contentsEnd {
                    ends.append((end - 1, current))
                    if end > mustEnd, end <= validUpTo, storedState(at: end - 1) == current {
                        settledAt = end
                        break
                    }
                }
                paragraph = end
            }
            let applied = NSRange(location: position, length: (settledAt ?? chunkEnd) - position)
            apply(scan.tokens, states: ends, to: applied, skipIfUnchanged: true)
            lastRehighlightedRange = NSRange(location: start, length: NSMaxRange(applied) - start)
            if settledAt != nil { return }
            position = NSMaxRange(applied)
            state = scan.endState
            if position - start >= Self.editBudget { break }
            chunk = min(chunk * 2, 64 * 1024)
        }
        // Not settled: everything up to `position` is right, the rest is redone by the pass.
        validUpTo = position
        schedulePass()
    }

    // MARK: Background pass

    private func schedulePass() {
        guard pass == nil, isEnabled, validUpTo < textStorage.length else { return }
        pass = Task { [weak self] in
            while !Task.isCancelled {
                guard let self, self.advance(for: Self.sliceBudget) else { break }
                // A real pause, so the run loop handles events between slices.
                try? await Task.sleep(for: .milliseconds(1))
            }
            if !Task.isCancelled { self?.pass = nil }
        }
    }

    /// Highlights from `validUpTo` on for about `budget`; true while there is more to do.
    @discardableResult
    func advance(for budget: Duration) -> Bool {
        if dirty != nil { processPendingEdits() }
        guard isEnabled, let highlighter else { return false }
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: budget)
        let text = textStorage.mutableString
        repeat {
            let length = text.length
            guard validUpTo < length else { return false }
            let start = validUpTo
            let end = paragraphEnd(containing: min(start + Self.passChunk, length) - 1, in: text)
            let scan = highlighter.scanChunk(text, range: NSRange(location: start, length: end - start), from: state(before: start))
            var ends: [(Int, HighlightState)] = []
            var transition = 0
            var current = state(before: start)
            var paragraph = start
            while paragraph < end {
                var paragraphEnd = 0
                var contentsEnd = 0
                text.getParagraphStart(nil, end: &paragraphEnd, contentsEnd: &contentsEnd,
                                       for: NSRange(location: paragraph, length: 0))
                while transition < scan.transitions.count, scan.transitions[transition].0 <= paragraphEnd {
                    current = scan.transitions[transition].1
                    transition += 1
                }
                if paragraphEnd > contentsEnd { ends.append((paragraphEnd - 1, current)) }
                paragraph = paragraphEnd
            }
            apply(scan.tokens, states: ends, to: NSRange(location: start, length: end - start), skipIfUnchanged: false)
            validUpTo = end
        } while clock.now < deadline
        return validUpTo < text.length
    }

    // MARK: Storage

    private func apply(_ tokens: [(NSRange, TokenKind)], states: [(Int, HighlightState)], to range: NSRange,
                       skipIfUnchanged: Bool) {
        guard range.length > 0 else { return }
        let end = NSMaxRange(range)
        // The wanted colour runs (plain between tokens) and state runs. Each paragraph carries
        // its end state over its whole length (read at its line break): neighbours with the same
        // state then share one attribute run, and every run costs time on each edit of a large text.
        var colors: [(NSRange, TokenKind)] = []
        func addColor(_ location: Int, _ length: Int, _ kind: TokenKind) {
            guard length > 0 else { return }
            if let last = colors.last, last.1 == kind, NSMaxRange(last.0) == location {
                colors[colors.count - 1].0.length += length
            } else {
                colors.append((NSRange(location: location, length: length), kind))
            }
        }
        var position = range.location
        for (tokenRange, kind) in tokens {
            if tokenRange.location >= end { break }
            let clipped = NSIntersectionRange(tokenRange, range)
            guard clipped.length > 0 else { continue }
            addColor(position, clipped.location - position, .plain)
            addColor(clipped.location, clipped.length, kind)
            position = NSMaxRange(clipped)
        }
        addColor(position, end - position, .plain)
        var stateRuns: [(NSRange, UInt64?)] = []
        var paragraphStart = range.location
        for (index, state) in states where index < end {
            let run = NSRange(location: paragraphStart, length: index + 1 - paragraphStart)
            if let last = stateRuns.last, last.1 == state.raw {
                stateRuns[stateRuns.count - 1].0.length += run.length
            } else {
                stateRuns.append((run, state.raw))
            }
            paragraphStart = index + 1
        }
        if paragraphStart < end { stateRuns.append((NSRange(location: paragraphStart, length: end - paragraphStart), nil)) }

        // Typing usually leaves a line's colours as they were (the new character took its
        // neighbour's): then nothing is written, as every storage edit costs time on a large text.
        // (Not worth checking in the background pass.)
        if skipIfUnchanged, matchesStorage(colors, stateRuns, in: range) { return }
        textStorage.beginEditing()
        for (run, kind) in colors {
            textStorage.addAttribute(.foregroundColor, value: kind.color, range: run)
        }
        for (run, raw) in stateRuns {
            if let raw {
                textStorage.addAttribute(Self.stateKey, value: NSNumber(value: raw), range: run)
            } else {
                textStorage.removeAttribute(Self.stateKey, range: run)
            }
        }
        textStorage.endEditing()
    }

    /// Whether the storage already has these colour and state runs in `range`.
    private func matchesStorage(_ colors: [(NSRange, TokenKind)], _ states: [(NSRange, UInt64?)], in range: NSRange) -> Bool {
        var same = true
        var index = 0
        textStorage.enumerateAttribute(.foregroundColor, in: range) { value, run, stop in
            guard index < colors.count, colors[index].0 == run,
                  (value as? NSColor)?.isEqual(colors[index].1.color) == true else {
                same = false
                stop.pointee = true
                return
            }
            index += 1
        }
        guard same, index == colors.count else { return false }
        index = 0
        textStorage.enumerateAttribute(Self.stateKey, in: range) { value, run, stop in
            guard index < states.count, states[index].0 == run,
                  (value as? NSNumber)?.uint64Value == states[index].1 else {
                same = false
                stop.pointee = true
                return
            }
            index += 1
        }
        return same && index == states.count
    }

    private func storedState(at index: Int) -> HighlightState? {
        (textStorage.attribute(Self.stateKey, at: index, effectiveRange: nil) as? NSNumber)
            .map { HighlightState(raw: $0.uint64Value) }
    }

    /// The state at the start of the paragraph starting at `location`.
    private func state(before location: Int) -> HighlightState {
        guard let highlighter else { return HighlightState(mode: 1) }
        guard location > 0 else { return highlighter.initialState }
        return storedState(at: location - 1) ?? highlighter.initialState
    }

    private func paragraphStart(_ location: Int, in text: NSString) -> Int {
        var start = 0
        text.getParagraphStart(&start, end: nil, contentsEnd: nil, for: NSRange(location: location, length: 0))
        return start
    }

    private func paragraphEnd(containing location: Int, in text: NSString) -> Int {
        var end = 0
        text.getParagraphStart(nil, end: &end, contentsEnd: nil, for: NSRange(location: max(location, 0), length: 0))
        return end
    }
}
