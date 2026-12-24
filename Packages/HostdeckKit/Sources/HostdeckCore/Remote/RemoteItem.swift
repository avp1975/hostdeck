import Foundation

public indirect enum RemoteItemKind: Hashable, Sendable {
    case file, directory
    /// `target == nil` means a broken symlink.
    case symlink(target: RemoteItemKind?)
    case other
}

public struct Permissions: Hashable, Sendable {
    public enum Who: Sendable { case owner, group, others }
    public enum Bit: Sendable { case read, write, execute }

    public var mode: UInt16

    public init(mode: UInt16) { self.mode = mode & 0o7777 }

    /// Accepts 3 or 4 octal digits (optional leading `0`); nil otherwise.
    public init?(octal: String) {
        guard octal.count == 3 || octal.count == 4,
              octal.allSatisfy({ ("0"..."7").contains($0) }),
              let v = UInt16(octal, radix: 8) else { return nil }
        self.mode = v
    }

    public var octalString: String {
        let s = String(mode, radix: 8)
        return String(repeating: "0", count: max(0, 4 - s.count)) + s
    }

    public var symbolic: String {
        var out = ""
        for who in [Who.owner, .group, .others] {
            out += self[who, .read] ? "r" : "-"
            out += self[who, .write] ? "w" : "-"
            out += self[who, .execute] ? "x" : "-"
        }
        return out
    }

    private static func mask(_ who: Who, _ bit: Bit) -> UInt16 {
        let base: UInt16
        switch bit {
        case .read: base = 0o4
        case .write: base = 0o2
        case .execute: base = 0o1
        }
        switch who {
        case .owner: return base << 6
        case .group: return base << 3
        case .others: return base
        }
    }

    public subscript(who: Who, bit: Bit) -> Bool {
        get { mode & Self.mask(who, bit) != 0 }
        set {
            if newValue { mode |= Self.mask(who, bit) } else { mode &= ~Self.mask(who, bit) }
        }
    }
}

public struct RemoteItem: Identifiable, Hashable, Sendable {
    /// The path byte for byte: a folder may hold two files whose names Swift takes for equal.
    public var id: ExactText { ExactText(path) }
    public var name: String
    public var path: String
    public var kind: RemoteItemKind
    public var size: UInt64?
    public var modified: Date?
    public var permissions: Permissions?
    public var owner: String?
    public var group: String?

    public init(path: String, name: String, kind: RemoteItemKind, size: UInt64? = nil, modified: Date? = nil,
                permissions: Permissions? = nil, owner: String? = nil, group: String? = nil) {
        self.path = path
        self.name = name
        self.kind = kind
        self.size = size
        self.modified = modified
        self.permissions = permissions
        self.owner = owner
        self.group = group
    }

    public var isHidden: Bool { name.hasPrefix(".") }

    public static func == (a: RemoteItem, b: RemoteItem) -> Bool {
        a.id == b.id && ExactText(a.name) == ExactText(b.name) && a.kind == b.kind && a.size == b.size
            && a.modified == b.modified && a.permissions == b.permissions && a.owner == b.owner && a.group == b.group
    }

    public func hash(into hasher: inout Hasher) {
        hasher.combine(id)
    }
}
