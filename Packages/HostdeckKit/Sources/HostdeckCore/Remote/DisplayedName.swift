import Foundation

/// How a file name is shown and edited on one line: a line break in it stands as `⏎`.
public enum DisplayedName {
    public static func text(for name: String) -> String {
        guard name.contains(where: \.isNewline) else { return name }
        return String(name.map { $0.isNewline ? "\u{23CE}" : $0 })
    }

    /// The new name when the shown `original` was edited to `typed`; nil when nothing was changed
    /// or nothing is left. The same name in another spelling is a new one. In a name that had line breaks, `⏎` stands for one.
    public static func renamed(_ original: String, to typed: String) -> String? {
        guard !typed.isEmpty, ExactText(typed) != ExactText(text(for: original)) else { return nil }
        guard original.contains(where: \.isNewline) else { return typed }
        let name = typed.replacingOccurrences(of: "\u{23CE}", with: "\n", options: .literal)
        return ExactText(name) == ExactText(original) ? nil : name
    }

    /// `name` holds a `/`, so it would name something in another folder.
    public static func hasSlash(_ name: String) -> Bool {
        name.utf8.contains(UInt8(ascii: "/"))
    }
}
