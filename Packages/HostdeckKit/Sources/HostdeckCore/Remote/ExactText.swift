import Foundation

/// A name or path of a server, equal to another only when the UTF-8 bytes are. `String` takes the
/// composed and decomposed spellings of a name for one, while a server may hold a file under
/// each. Use it wherever server names or paths are compared, or are keys or set members.
public struct ExactText: Hashable, Sendable {
    public let text: String

    public init(_ text: String) {
        self.text = text
    }

    public static func == (a: ExactText, b: ExactText) -> Bool {
        TextDocument.sameBytes(a.text, b.text)
    }

    public func hash(into hasher: inout Hasher) {
        var text = text
        text.withUTF8 { hasher.combine(bytes: UnsafeRawBufferPointer($0)) }
    }
}
