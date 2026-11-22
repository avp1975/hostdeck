/// What one edit of a text field put in, to tell a paste from typing.
public enum TextInsertion {
    /// The text that replaced the changed part: `new` without the prefix and suffix it shares with
    /// `old`. Typing gives one character, deleting gives none; a paste — also over a selection,
    /// where the field may even get shorter — gives the pasted text (less any end it happens to
    /// share with the replaced text).
    public static func inserted(from old: String, to new: String) -> String {
        let old = Array(old), new = Array(new)
        var prefix = 0
        while prefix < old.count, prefix < new.count, old[prefix] == new[prefix] { prefix += 1 }
        var suffix = 0
        let suffixLimit = min(old.count, new.count) - prefix
        while suffix < suffixLimit, old[old.count - 1 - suffix] == new[new.count - 1 - suffix] { suffix += 1 }
        return String(new[prefix..<(new.count - suffix)])
    }
}
