import Foundation

/// What a highlighted piece of text is. `.plain` text is never reported as a token.
public enum TokenKind: UInt8, Sendable, Hashable {
    case keyword, string, comment, number, tag, attribute, variable, plain
}

/// Tokenizes text of one `Language` with regular-expression rules.
///
/// A language is a set of *modes* (code, HTML text, inside a tag, a block comment, a template
/// string…). Each mode is one alternation of bounded rules (no nested quantifiers over overlapping
/// classes, so no catastrophic backtracking). A rule may push, pop or replace a mode; everything a
/// rule matches stays within one line, so a construct that spans lines (block comment, heredoc,
/// template string, PHP region inside HTML) is always a mode, and the mode stack at the end of a
/// paragraph is the whole state needed to continue from the next paragraph (`HighlightState`).
///
/// Pure Foundation: works on `String`/`NSString` UTF-16 ranges, which map directly onto
/// `NSTextStorage`.
public struct SyntaxHighlighter: Sendable {
    public let language: Language
    let grammar: Grammar

    public init(language: Language) {
        self.language = language
        grammar = Grammar.for(language)
    }

    /// The tokens of `text` in `range` (UTF-16), in order, not overlapping; adjacent tokens of
    /// the same kind are merged and plain text is left out. `range` is scanned from the start
    /// state of the language (the beginning of a file).
    public func tokens(in text: String, range: NSRange) -> [(NSRange, TokenKind)] {
        // One real UTF-16 copy: regular expressions on a bridged native Swift string are slow.
        let copy = NSMutableString(string: text).copy() as! NSString
        return tokens(in: copy, range: range)
    }

    /// See `tokens(in:range:)` for `String`.
    ///
    /// A range over `parallelThreshold` is scanned in paragraph-aligned chunks on all cores, each
    /// chunk speculatively from the start state; the chunks are then joined in order, and a chunk
    /// whose real start state differs is rescanned from its start until its state agrees with the
    /// speculative scan at a paragraph end (usually within a few lines: the next `?>`, `*/`…).
    /// The result is the same as a sequential scan.
    public func tokens(in text: NSString, range: NSRange) -> [(NSRange, TokenKind)] {
        // Copying an immutable string is free; a mutable one is copied once (not per regex call).
        let immutable = text.copy() as! NSString
        let range = clamped(range, to: immutable.length)
        let cores = ProcessInfo.processInfo.activeProcessorCount
        guard range.length > Self.parallelThreshold, cores > 1 else {
            var state = initialState
            var transitions: [(Int, HighlightState)] = []
            return scan(immutable, range: range, state: &state, offset: 0, transitions: &transitions)
        }
        // Chunks of at least 128 K characters, ending at paragraph ends.
        let count = min(cores, range.length / (128 * 1024))
        var bounds = [range.location]
        for index in 1..<count {
            let target = range.location + range.length * index / count
            var end = 0
            immutable.getParagraphStart(nil, end: &end, contentsEnd: nil, for: NSRange(location: target, length: 0))
            if end > bounds[bounds.count - 1], end < NSMaxRange(range) { bounds.append(end) }
        }
        bounds.append(NSMaxRange(range))
        let chunks = (0..<bounds.count - 1).map { NSRange(location: bounds[$0], length: bounds[$0 + 1] - bounds[$0]) }

        let speculative = UnsafeMutableBufferPointer<ChunkScan?>.allocate(capacity: chunks.count)
        speculative.initialize(repeating: nil)
        defer {
            _ = speculative.deinitialize()
            speculative.deallocate()
        }
        nonisolated(unsafe) let results = speculative // each iteration writes only its own slot
        nonisolated(unsafe) let shared = immutable // an immutable NSString is safe to read from any thread
        let start = initialState
        DispatchQueue.concurrentPerform(iterations: chunks.count) { index in
            var state = start
            var transitions: [(Int, HighlightState)] = []
            let tokens = scan(shared, range: chunks[index], state: &state, offset: 0, transitions: &transitions)
            results[index] = ChunkScan(tokens: tokens, transitions: transitions, endState: state)
        }

        var output: [(NSRange, TokenKind)] = []
        var state = start
        for (index, chunk) in chunks.enumerated() {
            guard let guess = speculative[index] else { continue }
            if state == start {
                append(guess.tokens, from: chunk.location, to: &output)
                state = guess.endState
                continue
            }
            // Rescan with the real state, a few paragraphs at a time, until it agrees with the guess.
            var position = chunk.location
            var settled = false
            while position < NSMaxRange(chunk) {
                var end = 0
                immutable.getParagraphStart(nil, end: &end, contentsEnd: nil,
                                            for: NSRange(location: min(position + 4096, NSMaxRange(chunk)) - 1, length: 0))
                end = min(end, NSMaxRange(chunk))
                var transitions: [(Int, HighlightState)] = []
                let tokens = scan(immutable, range: NSRange(location: position, length: end - position),
                                  state: &state, offset: 0, transitions: &transitions)
                append(tokens, from: position, to: &output)
                position = end
                if position < NSMaxRange(chunk), state == guess.state(at: position, from: start) {
                    settled = true
                    break
                }
            }
            if settled {
                append(guess.tokens, from: position, to: &output)
                state = guess.endState
            }
        }
        return output
    }

    /// The tokens of `range` scanned in one pass from the start state (what the parallel scan
    /// must reproduce).
    func sequentialTokens(in text: NSString, range: NSRange) -> [(NSRange, TokenKind)] {
        var state = initialState
        var transitions: [(Int, HighlightState)] = []
        return scan(text.copy() as! NSString, range: range, state: &state, offset: 0, transitions: &transitions)
    }

    /// Above this many characters, `tokens(in:range:)` scans in parallel.
    static let parallelThreshold = 512 * 1024

    /// Appends the parts of `tokens` from `location` on, merging with a token of the same kind
    /// that ends where the first one starts.
    private func append(_ tokens: [(NSRange, TokenKind)], from location: Int, to output: inout [(NSRange, TokenKind)]) {
        for (range, kind) in tokens {
            guard NSMaxRange(range) > location else { continue }
            let clipped = range.location >= location ? range
                : NSRange(location: location, length: NSMaxRange(range) - location)
            if let last = output.last, last.1 == kind, NSMaxRange(last.0) == clipped.location {
                output[output.count - 1].0.length += clipped.length
            } else {
                output.append((clipped, kind))
            }
        }
    }

    var initialState: HighlightState { grammar.initialState }

    /// The tokens, state changes and end state of `range` of `text` scanned from `state`.
    /// `range` must start at a paragraph start. Only `range` is copied out of `text`, so this is
    /// cheap on a large mutable text (e.g. `NSTextStorage.mutableString`).
    func scanChunk(_ text: NSString, range: NSRange, from state: HighlightState) -> ChunkScan {
        var endState = state
        var transitions: [(Int, HighlightState)] = []
        let chunk = text.substring(with: range) as NSString
        let tokens = scan(chunk, range: NSRange(location: 0, length: chunk.length), state: &endState,
                          offset: range.location, transitions: &transitions)
        return ChunkScan(tokens: tokens, transitions: transitions, endState: endState)
    }

    struct ChunkScan {
        var tokens: [(NSRange, TokenKind)]
        /// (position, state from that position on), in order.
        var transitions: [(Int, HighlightState)]
        var endState: HighlightState

        /// The state at `position`, for a scan that started in `start`.
        func state(at position: Int, from start: HighlightState) -> HighlightState {
            var low = 0
            var high = transitions.count
            while low < high {
                let mid = (low + high) / 2
                if transitions[mid].0 <= position { low = mid + 1 } else { high = mid }
            }
            return low == 0 ? start : transitions[low - 1].1
        }
    }

    // MARK: - Scanner

    /// Scans `range` of `text` (an immutable string) starting in `state`, which is updated.
    /// Returns the tokens and appends the state changes to `transitions`; reported positions
    /// are shifted by `offset`.
    private func scan(
        _ text: NSString, range: NSRange, state: inout HighlightState, offset: Int,
        transitions: inout [(Int, HighlightState)]
    ) -> [(NSRange, TokenKind)] {
        let string = text as String // bridges back to the same object for every regex call
        var sink = TokenSink(offset: offset)
        // Plain text of modes with keywords, per keyword set: searched for keywords afterwards.
        var plainText = [[NSRange]](repeating: [], count: grammar.keywordSets.count)
        var position = range.location
        let end = NSMaxRange(range)
        while position < end {
            let mode = grammar.modes[state.top]
            var cursor = position
            var resume: Int?
            var newState = state

            /// Text no rule matched: the mode's default kind.
            func gap(to location: Int) {
                guard location > cursor else { return }
                let gap = NSRange(location: cursor, length: location - cursor)
                if let set = mode.keywordSet { plainText[set].append(gap) }
                sink.add(gap, mode.defaultKind)
            }

            mode.regex.enumerateMatches(
                in: string, options: Self.matchingOptions,
                range: NSRange(location: position, length: end - position)
            ) { result, _, stop in
                guard let result, result.range.length > 0 else { return }
                let match = result.range
                let groupIndex = mode.group(matching: result)
                guard groupIndex >= 0 else { return }
                if mode.tokenKinds[groupIndex].rawValue != TokenKind.plain.rawValue {
                    // The common case: a token rule.
                    gap(to: match.location)
                    sink.add(match, mode.tokenKinds[groupIndex])
                    cursor = NSMaxRange(match)
                    return
                }
                switch mode.groups[groupIndex] {
                case .token:
                    return // handled above
                case .assignment(_, let style):
                    // The name before the `=`, then the quoted value if the match has one.
                    var nameEnd = match.location
                    if style == .markup {
                        while nameEnd > cursor, [0x20, 0x09].contains(text.character(at: nameEnd - 1)) { nameEnd -= 1 }
                    }
                    var nameStart = nameEnd
                    while nameStart > cursor, nameEnd - nameStart < 128,
                          style.isNameCharacter(text.character(at: nameStart - 1)) { nameStart -= 1 }
                    gap(to: nameStart)
                    sink.add(NSRange(location: nameStart, length: nameEnd - nameStart), .attribute)
                    cursor = nameEnd
                    var value = match.location + 1
                    while value < NSMaxRange(match), [0x20, 0x09].contains(text.character(at: value)) { value += 1 }
                    gap(to: value)
                    sink.add(NSRange(location: value, length: NSMaxRange(match) - value), .string)
                    cursor = NSMaxRange(match)
                    return
                case .jsRegex:
                    gap(to: match.location)
                    guard Self.regexLiteralAllowed(before: match.location, in: text) else {
                        // A division: continue right after the slash.
                        cursor = match.location + 1
                        resume = cursor
                        stop.pointee = true
                        return
                    }
                    sink.add(match, .string)
                    cursor = NSMaxRange(match)
                    return
                case .transitions(_, let rules):
                    gap(to: match.location)
                    cursor = NSMaxRange(match)
                    // Which of the run's rules matched: the first that matches here, as in the
                    // alternation. Rules whose literal prefix differs are skipped; if one is left
                    // and it needs no capture groups, it is the one.
                    var candidates: [TransitionRule] = []
                    for rule in rules where rule.prefix.count <= match.length {
                        var index = 0
                        while index < rule.prefix.count, text.character(at: match.location + index) == rule.prefix[index] {
                            index += 1
                        }
                        if index == rule.prefix.count { candidates.append(rule) }
                    }
                    var found: (TransitionRule, NSTextCheckingResult?)?
                    if candidates.count == 1, !candidates[0].needsCaptures {
                        found = (candidates[0], nil)
                    } else {
                        let remaining = NSRange(location: match.location, length: end - match.location)
                        for rule in candidates {
                            if let ruleMatch = rule.regex.firstMatch(in: string, options: Self.anchoredOptions, range: remaining) {
                                found = (rule, ruleMatch)
                                break
                            }
                        }
                    }
                    guard let (rule, ruleMatch) = found else { return }
                    let marker = rule.needsCaptures
                        ? ruleMatch?.range(at: 1) ?? NSRange(location: NSNotFound, length: 0)
                        : NSRange(location: NSNotFound, length: 0)
                    sink.add(match, rule.kind)
                    switch rule.action {
                    case .push(let id):
                        newState.push(id)
                    case .pop:
                        newState.pop()
                    case .replace(let id):
                        newState.replaceTop(id)
                    case .pushHeredoc(let id):
                        newState.push(id)
                        newState.tag = HighlightState.tagHash(of: marker, in: text)
                    case .endHeredoc:
                        guard HighlightState.tagHash(of: marker, in: text) == state.tag else { return }
                        newState.pop()
                        newState.tag = 0
                    }
                }
                guard newState != state else { return }
                resume = cursor
                stop.pointee = true
            }
            if let next = resume {
                if newState != state {
                    state = newState
                    transitions.append((next + offset, state))
                }
                position = next
            } else {
                gap(to: end)
                position = end
            }
        }
        sink.flush()
        return addKeywords(in: plainText, of: text, offset: offset, to: sink.tokens)
    }

    /// Adds the keywords found in `plainText` (per keyword set, in order) to `tokens`.
    private func addKeywords(
        in plainText: [[NSRange]], of text: NSString, offset: Int, to tokens: [(NSRange, TokenKind)]
    ) -> [(NSRange, TokenKind)] {
        var keywords: [NSRange] = []
        let string = text as String
        for (set, pieces) in plainText.enumerated() where !pieces.isEmpty {
            let regex = grammar.keywordSets[set]
            // One search per stretch of nearby pieces, not per piece.
            var first = 0
            while first < pieces.count {
                var last = first
                while last + 1 < pieces.count, pieces[last + 1].location - NSMaxRange(pieces[last]) < 256 { last += 1 }
                let stretch = NSRange(location: pieces[first].location,
                                      length: NSMaxRange(pieces[last]) - pieces[first].location)
                var piece = first
                regex.enumerateMatches(in: string, options: Self.matchingOptions, range: stretch) { result, _, _ in
                    guard let match = result?.range else { return }
                    while piece <= last, NSMaxRange(pieces[piece]) <= match.location { piece += 1 }
                    if piece <= last, pieces[piece].location <= match.location,
                       NSMaxRange(match) <= NSMaxRange(pieces[piece]) {
                        keywords.append(match)
                    }
                }
                first = last + 1
            }
        }
        guard !keywords.isEmpty else { return tokens }
        if plainText.count > 1 { keywords.sort { $0.location < $1.location } }
        // Merge the two ordered lists.
        var merged: [(NSRange, TokenKind)] = []
        merged.reserveCapacity(tokens.count + keywords.count)
        var keyword = 0
        for token in tokens {
            while keyword < keywords.count, keywords[keyword].location + offset < token.0.location {
                merged.append((NSRange(location: keywords[keyword].location + offset, length: keywords[keyword].length), .keyword))
                keyword += 1
            }
            merged.append(token)
        }
        while keyword < keywords.count {
            merged.append((NSRange(location: keywords[keyword].location + offset, length: keywords[keyword].length), .keyword))
            keyword += 1
        }
        return merged
    }

    private static let matchingOptions: NSRegularExpression.MatchingOptions = [.withTransparentBounds, .withoutAnchoringBounds]
    private static let anchoredOptions: NSRegularExpression.MatchingOptions = [.anchored, .withTransparentBounds, .withoutAnchoringBounds]

    /// Whether a `/…/` at `location` is a regular-expression literal rather than a division:
    /// it is when the previous significant character on the line is an operator or an opening
    /// bracket, or a keyword such as `return`.
    private static func regexLiteralAllowed(before location: Int, in text: NSString) -> Bool {
        var index = location - 1
        while index >= 0, index > location - 256 {
            let c = text.character(at: index)
            if c == 0x20 || c == 0x09 { index -= 1; continue }
            if c == 0x0A || c == 0x0D { return true }
            if let scalar = Unicode.Scalar(c), "(,=:[!&|?{};+-*%<>~^".unicodeScalars.contains(scalar) {
                return true
            }
            guard isWordCharacter(c) else { return false }
            var start = index
            while start > 0, index - start < 12, isWordCharacter(text.character(at: start - 1)) { start -= 1 }
            let word = text.substring(with: NSRange(location: start, length: index - start + 1))
            return ["return", "typeof", "case", "do", "else", "in", "of", "yield", "await", "void",
                    "delete", "instanceof", "new", "throw"].contains(word)
        }
        return true
    }

    private static func isWordCharacter(_ c: unichar) -> Bool {
        (c >= 0x30 && c <= 0x39) || (c >= 0x41 && c <= 0x5A) || (c >= 0x61 && c <= 0x7A) || c == 0x5F || c == 0x24
    }

    private func clamped(_ range: NSRange, to length: Int) -> NSRange {
        let start = min(max(range.location, 0), length)
        return NSRange(location: start, length: min(max(range.length, 0), length - start))
    }
}

/// Collects tokens, merging adjacent ones of the same kind and dropping plain text.
private struct TokenSink {
    let offset: Int
    private(set) var tokens: [(NSRange, TokenKind)] = []
    // The token being extended (`pendingKind == .plain`: none). Plain stored fields and raw-value
    // comparisons: this runs for every match.
    private var pendingStart = 0
    private var pendingEnd = 0
    private var pendingKind = TokenKind.plain

    init(offset: Int) {
        self.offset = offset
    }

    mutating func add(_ range: NSRange, _ kind: TokenKind) {
        guard kind.rawValue != TokenKind.plain.rawValue, range.length > 0 else { return }
        if pendingKind.rawValue == kind.rawValue, pendingEnd == range.location {
            pendingEnd = range.location + range.length
            return
        }
        flush()
        pendingStart = range.location
        pendingEnd = range.location + range.length
        pendingKind = kind
    }

    mutating func flush() {
        guard pendingKind.rawValue != TokenKind.plain.rawValue else { return }
        tokens.append((NSRange(location: pendingStart + offset, length: pendingEnd - pendingStart), pendingKind))
        pendingKind = .plain
    }
}

// MARK: - State

/// The scanner's state between paragraphs: a stack of modes (at most 7, the bottom one never
/// popped) and, inside a heredoc, a hash of its end marker. Fits in 64 bits for storing in an
/// `NSTextStorage` attribute.
struct HighlightState: Hashable, Sendable {
    static let maxDepth = 7
    private static let bitsPerMode: UInt64 = 6
    private static let modeMask: UInt64 = 0x3F
    private static let tagShift: UInt64 = 42

    /// Mode ids (1…63), 6 bits each, the bottom of the stack in the lowest bits; 0 = empty.
    private var modes: UInt64
    /// The heredoc end marker's hash (22 bits) while in a heredoc, else 0.
    var tag: UInt32

    init(mode: Int) {
        modes = UInt64(mode) & Self.modeMask
        tag = 0
    }

    init(raw: UInt64) {
        modes = raw & ((1 << Self.tagShift) - 1)
        tag = UInt32(raw >> Self.tagShift)
    }

    var raw: UInt64 { modes | (UInt64(tag) << Self.tagShift) }

    var depth: Int {
        var depth = 0
        while depth < Self.maxDepth, (modes >> (UInt64(depth) * Self.bitsPerMode)) & Self.modeMask != 0 { depth += 1 }
        return depth
    }

    var top: Int { Int((modes >> (UInt64(max(depth - 1, 0)) * Self.bitsPerMode)) & Self.modeMask) }

    /// Deeper than `maxDepth` is ignored (the grammars never nest that deep in practice).
    mutating func push(_ mode: Int) {
        let depth = depth
        guard depth < Self.maxDepth else { return }
        modes |= (UInt64(mode) & Self.modeMask) << (UInt64(depth) * Self.bitsPerMode)
    }

    /// The bottom mode is never popped (a stray `}` or `?>` keeps the file's base mode).
    mutating func pop() {
        let depth = depth
        guard depth > 1 else { return }
        modes &= ~(Self.modeMask << (UInt64(depth - 1) * Self.bitsPerMode))
    }

    mutating func replaceTop(_ mode: Int) {
        let depth = depth
        guard depth > 1 else { return }
        pop()
        push(mode)
    }

    /// FNV-1a of a heredoc marker, 22 bits, never 0.
    static func tagHash(of range: NSRange, in text: NSString) -> UInt32 {
        guard range.location != NSNotFound else { return 1 }
        var hash: UInt32 = 2_166_136_261
        for index in range.location..<NSMaxRange(range) {
            hash = (hash ^ UInt32(text.character(at: index))) &* 16_777_619
        }
        return (hash & 0x3F_FFFF) | 1
    }
}

// MARK: - Grammar

/// Compiled rules of a language. Immutable after creation; `NSRegularExpression` is documented
/// as safe to share between threads.
final class Grammar: @unchecked Sendable {
    /// Indexed by mode id; index 0 is unused.
    let modes: [CompiledMode]
    /// The keyword regexes, indexed by `CompiledMode.keywordSet`.
    let keywordSets: [NSRegularExpression]
    let initialState: HighlightState

    init(initial: String, modes specs: [ModeSpec]) {
        var ids: [String: Int] = [:]
        for (index, spec) in specs.enumerated() {
            precondition(ids[spec.name] == nil, "duplicate mode \(spec.name)")
            ids[spec.name] = index + 1
        }
        precondition(specs.count < 64, "too many modes")
        func id(_ name: String) -> Int {
            guard let id = ids[name] else { preconditionFailure("unknown mode \(name)") }
            return id
        }
        var compiled = [CompiledMode.placeholder]
        var keywordSets: [NSRegularExpression] = []
        var keywordSetIndex: [String: Int] = [:]
        for spec in specs {
            var keywordSet: Int?
            // Every capture group costs an allocation per match in `NSTextCheckingResult`, so the
            // mode's regex has one group per run of rules of the same kind, and one per run of
            // mode-switching rules; which of those matched is found afterwards with the rule's own
            // regex (mode switches are rare).
            var groups: [CompiledMode.Group] = []
            var patterns: [[String]] = []
            for rule in spec.rules {
                let action: CompiledRule.Action? = switch rule.action {
                case .none: nil
                case .push(let name): .push(id(name))
                case .pop: .pop
                case .replace(let name): .replace(id(name))
                case .pushHeredoc(let name): .pushHeredoc(id(name))
                case .endHeredoc: .endHeredoc
                }
                let group = groups.count + 1
                switch (rule.kind, action) {
                case (.keywords, nil):
                    if let index = keywordSetIndex[rule.pattern] {
                        keywordSet = index
                    } else {
                        keywordSet = keywordSets.count
                        keywordSetIndex[rule.pattern] = keywordSets.count
                        keywordSets.append(Self.compile(rule.pattern, mode: spec.name))
                    }
                case (.assignment(let style), nil):
                    groups.append(.assignment(group: group, style: style))
                    patterns.append([rule.pattern])
                case (.token(let kind), nil):
                    if case .token(_, kind)? = groups.last {
                        patterns[patterns.count - 1].append(rule.pattern)
                    } else {
                        groups.append(.token(group: group, kind: kind))
                        patterns.append([rule.pattern])
                    }
                case (.jsRegex, nil):
                    groups.append(.jsRegex(group: group))
                    patterns.append([rule.pattern])
                case (.token(let kind), let action?):
                    let transition = TransitionRule(regex: Self.compile(rule.pattern, mode: spec.name),
                                                    prefix: Self.literalPrefix(of: rule.pattern), kind: kind, action: action)
                    if case .transitions(let last, let rules)? = groups.last {
                        groups[groups.count - 1] = .transitions(group: last, rules: rules + [transition])
                        patterns[patterns.count - 1].append(Self.withoutCaptures(rule.pattern))
                    } else {
                        groups.append(.transitions(group: group, rules: [transition]))
                        patterns.append([Self.withoutCaptures(rule.pattern)])
                    }
                case (.jsRegex, _?), (.keywords, _?), (.assignment, _?):
                    preconditionFailure("only token rules switch modes")
                }
            }
            let regex = Self.compile(patterns.map { "(" + $0.joined(separator: "|") + ")" }.joined(separator: "|"), mode: spec.name)
            precondition(regex.numberOfCaptureGroups == groups.count, "capture groups in a token rule of \(spec.name)")
            compiled.append(CompiledMode(regex: regex, groups: groups, defaultKind: spec.defaultKind, keywordSet: keywordSet))
        }
        self.keywordSets = keywordSets
        modes = compiled
        initialState = HighlightState(mode: id(initial))
    }

    private static func compile(_ pattern: String, mode: String) -> NSRegularExpression {
        do {
            return try NSRegularExpression(pattern: pattern, options: [.anchorsMatchLines])
        } catch {
            preconditionFailure("bad pattern in mode \(mode): \(error)")
        }
    }

    /// The first (up to two) characters every match of `pattern` starts with, as far as they
    /// are plain literals (none for a pattern with a top-level `|`).
    static func literalPrefix(of pattern: String) -> [unichar] {
        var depth = 0
        var escaped = false
        var inClass = false
        for character in pattern {
            if escaped {
                escaped = false
            } else if character == "\\" {
                escaped = true
            } else if inClass {
                if character == "]" { inClass = false }
            } else if character == "[" {
                inClass = true
            } else if character == "(" {
                depth += 1
            } else if character == ")" {
                depth -= 1
            } else if character == "|", depth == 0 {
                return []
            }
        }
        var prefix: [unichar] = []
        var characters = Array(pattern.utf16)[...]
        let metacharacters = Set(".[](){}*+?|^$".utf16)
        let quantifiers = Set("?*+{".utf16)
        while prefix.count < 2, let first = characters.first {
            var literal: unichar
            var length = 1
            if first == 0x5C { // backslash: an escaped punctuation character is a literal
                guard characters.count > 1 else { break }
                let escaped = characters[characters.startIndex + 1]
                guard let scalar = Unicode.Scalar(escaped), !CharacterSet.alphanumerics.contains(scalar) else { break }
                literal = escaped
                length = 2
            } else {
                guard !metacharacters.contains(first) else { break }
                literal = first
            }
            characters = characters.dropFirst(length)
            if let next = characters.first, quantifiers.contains(next) { break } // optional or repeated
            prefix.append(literal)
        }
        return prefix
    }

    /// `pattern` with its capturing groups made non-capturing.
    static func withoutCaptures(_ pattern: String) -> String {
        let characters = Array(pattern)
        var result = ""
        var escaped = false
        var inClass = false
        for (index, character) in characters.enumerated() {
            result.append(character)
            if escaped {
                escaped = false
            } else if character == "\\" {
                escaped = true
            } else if inClass {
                if character == "]" { inClass = false }
            } else if character == "[" {
                inClass = true
            } else if character == "(", index + 1 == characters.count || characters[index + 1] != "?" {
                result += "?:"
            }
        }
        return result
    }
}

struct CompiledRule {
    enum Action { case push(Int), pop, replace(Int), pushHeredoc(Int), endHeredoc }
}

/// A mode-switching rule with its own regex (for its capture groups).
struct TransitionRule {
    let regex: NSRegularExpression
    /// Literal characters every match starts with (checked before running `regex`).
    let prefix: [unichar]
    /// Heredoc rules read the marker from a capture group.
    var needsCaptures: Bool {
        switch action {
        case .pushHeredoc, .endHeredoc: true
        case .push, .pop, .replace: false
        }
    }
    let kind: TokenKind
    let action: CompiledRule.Action
}

struct CompiledMode {
    enum Group {
        case token(group: Int, kind: TokenKind)
        case assignment(group: Int, style: NameStyle)
        case jsRegex(group: Int)
        case transitions(group: Int, rules: [TransitionRule])
    }

    let regex: NSRegularExpression
    let groups: [Group]
    /// Per group: the kind of a token group, `.plain` for the others.
    let tokenKinds: [TokenKind]
    let defaultKind: TokenKind
    /// Index into `Grammar.keywordSets` of the keywords in this mode's plain text.
    let keywordSet: Int?

    static let placeholder = CompiledMode(
        regex: try! NSRegularExpression(pattern: "(?!)"), groups: [], defaultKind: .plain, keywordSet: nil)

    init(regex: NSRegularExpression, groups: [Group], defaultKind: TokenKind, keywordSet: Int?) {
        self.regex = regex
        self.groups = groups
        self.defaultKind = defaultKind
        self.keywordSet = keywordSet
        tokenKinds = groups.map { group in
            if case .token(_, let kind) = group { kind } else { .plain }
        }
    }

    /// The index of the group that matched, or -1.
    func group(matching result: NSTextCheckingResult) -> Int {
        var index = 0
        while index < groups.count {
            if result.range(at: index + 1).location != NSNotFound { return index }
            index += 1
        }
        return -1
    }
}

// MARK: - Rule specs (used by Languages.swift)

enum RuleKind: Equatable {
    /// Colours the match with the kind (`.plain`: matched only to switch modes or skip text).
    case token(TokenKind)
    /// The mode's keywords (one rule per mode at most), matched over the mode's plain text
    /// after the scan rather than as an alternative.
    case keywords
    /// `=` (and a quoted value after it, coloured as a string): the name just before it is an
    /// attribute.
    case assignment(NameStyle)
    /// `/…/flags` in JavaScript: a regex literal where one may start, else a division slash.
    case jsRegex
}

enum NameStyle: Equatable {
    /// HTML/XML attribute names (`data-x`, `xml:lang`, `@click`); spaces allowed before `=`.
    case markup
    /// Shell variable names, right before `=`.
    case shell

    func isNameCharacter(_ c: unichar) -> Bool {
        if (c >= 0x30 && c <= 0x39) || (c >= 0x41 && c <= 0x5A) || (c >= 0x61 && c <= 0x7A) || c == 0x5F { return true }
        return self == .markup && (c == 0x2D || c == 0x3A || c == 0x2E || c == 0x40) // - : . @
    }
}

enum ActionSpec: Equatable {
    case none
    case push(String)
    case pop
    case replace(String)
    /// Push a heredoc mode whose end marker is the rule's first capture group.
    case pushHeredoc(String)
    /// Pop when the rule's first capture group is the current heredoc's end marker.
    case endHeredoc
}

struct RuleSpec {
    let pattern: String
    let kind: RuleKind
    let action: ActionSpec

    init(_ pattern: String, _ kind: RuleKind, _ action: ActionSpec = .none) {
        self.pattern = pattern
        self.kind = kind
        self.action = action
    }
}

struct ModeSpec {
    let name: String
    /// The kind of text no rule matches (`.comment` inside a block comment, etc.).
    let defaultKind: TokenKind
    let rules: [RuleSpec]
}
