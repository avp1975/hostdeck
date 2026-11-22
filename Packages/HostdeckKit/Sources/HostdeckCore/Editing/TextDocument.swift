import Foundation

public enum TextEncoding: Sendable, Equatable {
    case utf8, utf16LE, utf16BE, windows1251, isoLatin1

    public var displayName: String {
        switch self {
        case .utf8: "UTF-8"
        case .utf16LE, .utf16BE: "UTF-16"
        case .windows1251: "Windows-1251"
        case .isoLatin1: "ISO Latin-1"
        }
    }

    fileprivate var stringEncoding: String.Encoding {
        switch self {
        case .utf8: .utf8
        case .utf16LE: .utf16LittleEndian
        case .utf16BE: .utf16BigEndian
        case .windows1251: .windowsCP1251
        case .isoLatin1: .isoLatin1
        }
    }
}

public enum LineEnding: Sendable, Equatable { case lf, crlf, cr, mixed }

public enum TextDocumentError: Error, Sendable, Equatable {
    case notText
    case unrepresentable(characters: String)

    public var userMessage: String {
        switch self {
        case .notText: loc("The file does not look like text.")
        case let .unrepresentable(characters): loc("The characters “\(characters)” cannot be saved in the original encoding.")
        }
    }
}

extension TextDocumentError {
    /// Message for an error raised while saving in `encoding`.
    public func userMessage(encoding: TextEncoding) -> String {
        switch self {
        case .notText: userMessage
        case let .unrepresentable(characters): loc("The characters “\(characters)” cannot be saved in \(encoding.displayName).")
        }
    }
}

public struct TextDocument: Sendable, Equatable {
    public var text: String
    public private(set) var encoding: TextEncoding
    public private(set) var hasBOM: Bool
    public let lineEnding: LineEnding
    public let endsWithNewline: Bool

    private var originalData: Data
    private var originalText: String
    /// The encoding changed since `originalData`: unchanged text is encoded again too.
    private var reencode = false

    public init(data: Data) throws(TextDocumentError) {
        let (encoding, hasBOM, decoded) = try Self.decode(data)
        self.text = decoded
        self.originalText = decoded
        self.originalData = data
        self.encoding = encoding
        self.hasBOM = hasBOM
        (self.lineEnding, self.endsWithNewline) = Self.analyze(decoded)
    }

    /// Encoding gives the bytes last read or saved: same text byte for byte, same encoding.
    var isUnchanged: Bool { !reencode && Self.sameBytes(text, originalText) }

    /// The exact original bytes if `text` is unchanged (byte for byte: a change between composed and decomposed
    /// forms counts); otherwise `text` in the original encoding (with BOM if the file had one). An edited CRLF
    /// (or CR) file is written with every line break as CRLF (or CR), since the editor inserts `\n`; LF and
    /// mixed files are written as typed. `text` itself is not changed.
    public func encoded() throws(TextDocumentError) -> Data {
        if isUnchanged { return originalData }
        guard let body = Self.withLineBreaks(text, lineEnding).data(using: encoding.stringEncoding) else {
            throw .unrepresentable(characters: unrepresentableCharacters())
        }
        return Self.bom(for: encoding, present: hasBOM) + body
    }

    /// The file is to be saved in UTF-8 (without BOM) from now on, e.g. after `.unrepresentable`.
    public mutating func convertToUTF8() {
        guard encoding != .utf8 else { return }
        encoding = .utf8
        hasBOM = false
        reencode = true
    }

    /// `data` (what `encoded()` returned for the current `text`) is now the file's content: the
    /// next `encoded()` of unchanged text returns it as is.
    public mutating func markSaved(_ data: Data) {
        originalData = data
        originalText = text
        reencode = false
    }

    /// The same UTF-8 bytes (one `memcmp`; `==` on `String` compares by canonical equivalence).
    static func sameBytes(_ a: String, _ b: String) -> Bool {
        var a = a, b = b
        return a.withUTF8 { x in
            b.withUTF8 { y in
                x.count == y.count && (x.isEmpty || memcmp(x.baseAddress!, y.baseAddress!, x.count) == 0)
            }
        }
    }

    // MARK: - Private

    /// `text` with every line break (`\r\n`, lone `\n`, lone `\r`) as `ending`'s; `.lf` and `.mixed` leave it.
    private static func withLineBreaks(_ text: String, _ ending: LineEnding) -> String {
        let separator: String
        switch ending {
        case .crlf: separator = "\r\n"
        case .cr: separator = "\r"
        case .lf, .mixed: return text
        }
        return text
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
            .replacingOccurrences(of: "\n", with: separator)
    }

    private func unrepresentableCharacters() -> String {
        var seen = Set<Character>()
        var out = ""
        for ch in text where seen.insert(ch).inserted {
            if String(ch).data(using: encoding.stringEncoding) == nil {
                out.append(ch)
                if out.count == 5 { break }
            }
        }
        return out
    }

    private static func bom(for encoding: TextEncoding, present: Bool) -> Data {
        guard present else { return Data() }
        switch encoding {
        case .utf8: return Data([0xEF, 0xBB, 0xBF])
        case .utf16LE: return Data([0xFF, 0xFE])
        case .utf16BE: return Data([0xFE, 0xFF])
        default: return Data()
        }
    }

    private static func decode(_ data: Data) throws(TextDocumentError) -> (TextEncoding, Bool, String) {
        let b = [UInt8](data)
        if b.starts(with: [0xEF, 0xBB, 0xBF]) {
            guard let s = String(data: data.dropFirst(3), encoding: .utf8) else { throw .notText }
            return (.utf8, true, s)
        }
        if b.starts(with: [0xFF, 0xFE]) || b.starts(with: [0xFE, 0xFF]) {
            let le = b[0] == 0xFF
            guard let s = String(data: data.dropFirst(2), encoding: le ? .utf16LittleEndian : .utf16BigEndian) else {
                throw .notText
            }
            return (le ? .utf16LE : .utf16BE, true, s)
        }
        if b.prefix(8192).contains(0) { throw .notText }
        if let s = String(data: data, encoding: .utf8) { return (.utf8, false, s) }
        if TextHeuristics.looksLikeCp1251(b), let s = String(data: data, encoding: .windowsCP1251) {
            return (.windows1251, false, s)
        }
        guard let s = String(data: data, encoding: .isoLatin1) else { throw .notText }
        return (.isoLatin1, false, s)
    }

    private static func analyze(_ s: String) -> (LineEnding, Bool) {
        var lf = 0, crlf = 0, cr = 0
        var prevCR = false
        var last: Unicode.Scalar?
        for u in s.unicodeScalars {
            if u == "\n" {
                if prevCR { crlf += 1; cr -= 1 } else { lf += 1 }
                prevCR = false
            } else if u == "\r" {
                cr += 1
                prevCR = true
            } else {
                prevCR = false
            }
            last = u
        }
        let kinds = [lf, crlf, cr].filter { $0 > 0 }.count
        let ending: LineEnding = kinds > 1 ? .mixed : crlf > 0 ? .crlf : cr > 0 ? .cr : .lf
        return (ending, last == "\n" || last == "\r")
    }
}
