import Foundation

public enum BitState: Sendable, Equatable { case on, off, mixed }

/// Editing the permissions of several items at once: a bit shows `.mixed` while the items
/// disagree, and only bits the user touched are changed on apply.
public struct PermissionsEdit: Sendable, Equatable {
    public let originals: [Permissions?]
    private var touched: [Key: Bool] = [:]
    /// Octal text typed by the user and accepted by `Permissions(octal:)`; nil when none.
    public private(set) var octalText: String?

    private struct Key: Hashable, Sendable {
        let who: Int
        let bit: Int
    }

    private static func key(_ who: Permissions.Who, _ bit: Permissions.Bit) -> Key {
        let w: Int
        switch who { case .owner: w = 0; case .group: w = 1; case .others: w = 2 }
        let b: Int
        switch bit { case .read: b = 0; case .write: b = 1; case .execute: b = 2 }
        return Key(who: w, bit: b)
    }

    private static let allWho: [Permissions.Who] = [.owner, .group, .others]
    private static let allBits: [Permissions.Bit] = [.read, .write, .execute]

    public init(originals: [Permissions?]) { self.originals = originals }

    /// What a checkbox shows: the typed octal value's bit while one is set (never mixed: it sets
    /// the whole mode of every item), else the touched value, else the items' common bit.
    public func state(_ who: Permissions.Who, _ bit: Permissions.Bit) -> BitState {
        if let typed = octal { return typed[who, bit] ? .on : .off }
        if let v = touched[Self.key(who, bit)] { return v ? .on : .off }
        let values = Set(originals.map { $0?[who, bit] ?? false })
        if values.count > 1 { return .mixed }
        return values.first == true ? .on : .off
    }

    public mutating func set(_ who: Permissions.Who, _ bit: Permissions.Bit, on: Bool) {
        touched[Self.key(who, bit)] = on
        octalText = nil
    }

    /// Sets (or clears, when the text is not valid octal) the whole-mode override. Three
    /// digits keep each item's special bits; four digits replace everything.
    public mutating func setOctalText(_ text: String) {
        if Permissions(octal: text) != nil {
            octalText = text
            touched = [:]
        } else {
            octalText = nil
        }
    }

    public var octal: Permissions? {
        get { octalText.flatMap { Permissions(octal: $0) } }
        set {
            if let v = newValue { setOctalText(v.octalString) } else { octalText = nil }
        }
    }

    /// The common mode of all items as four octal digits, nil when they differ or are unknown.
    public var commonOctalString: String? {
        let modes = Set(originals.map { $0?.octalString })
        guard modes.count == 1, let only = modes.first else { return nil }
        return only
    }

    public func applied(to original: Permissions) -> Permissions {
        if let o = octal {
            guard let text = octalText, text.count == 3 else { return o }
            return Permissions(mode: (original.mode & 0o7000) | o.mode)
        }
        var result = original
        for (k, on) in touched {
            result[Self.allWho[k.who], Self.allBits[k.bit]] = on
        }
        return result
    }

    public var isChanged: Bool { octal != nil || !touched.isEmpty }
}

/// What to change on the selected items. Nil or empty fields change nothing.
public struct AttributeChange: Sendable, Equatable {
    public var permissions: PermissionsEdit?
    public var owner: String?
    public var group: String?
    public var recursive: Bool
    public var innerFileMode: Permissions?
    public var innerFolderMode: Permissions?

    public init(permissions: PermissionsEdit? = nil, owner: String? = nil, group: String? = nil,
                recursive: Bool = false, innerFileMode: Permissions? = nil, innerFolderMode: Permissions? = nil) {
        self.permissions = permissions
        self.owner = owner
        self.group = group
        self.recursive = recursive
        self.innerFileMode = innerFileMode
        self.innerFolderMode = innerFolderMode
    }
}

public enum OwnerName {
    /// A user or group name or a numeric id, safe to put on a command line: `^[A-Za-z0-9_][A-Za-z0-9_.-]{0,31}\$?$`.
    public static func isValid(_ name: String) -> Bool {
        let scalars = Array(name.unicodeScalars)
        guard !scalars.isEmpty, scalars.count <= 33 else { return false }
        func ok(_ s: Unicode.Scalar, first: Bool) -> Bool {
            guard s.isASCII else { return false }
            let c = Character(s)
            if c.isLetter || c.isNumber || c == "_" { return true }
            return !first && (c == "." || c == "-")
        }
        var body = scalars
        if body.count > 1, body.last == "$" { body.removeLast() }
        guard body.count <= 32 else { return false }
        for (i, s) in body.enumerated() where !ok(s, first: i == 0) { return false }
        return true
    }
}
