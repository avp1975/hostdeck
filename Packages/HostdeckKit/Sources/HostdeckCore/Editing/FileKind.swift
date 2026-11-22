import Foundation

public enum FileKind: Sendable, Equatable {
    case text, image, other

    /// Classifies a file by the first bytes (up to 8 KiB are inspected). `name` is currently unused: detection
    /// is by content only.
    public static func detect(name: String, head: Data) -> FileKind {
        let b = Array(head.prefix(8192))
        if b.isEmpty { return .text }
        if isImage(b) { return .image }
        if isSVG(b) { return .text }
        if b.starts(with: [0xFF, 0xFE]) || b.starts(with: [0xFE, 0xFF]) { return .text }  // UTF-16 BOM
        return b.contains(0) ? .other : .text
    }

    private static func isImage(_ b: [UInt8]) -> Bool {
        if b.starts(with: [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]) { return true }
        if b.starts(with: [0xFF, 0xD8, 0xFF]) { return true }
        if b.starts(with: Array("GIF87a".utf8)) || b.starts(with: Array("GIF89a".utf8)) { return true }
        if b.count >= 12, b.starts(with: Array("RIFF".utf8)), Array(b[8..<12]) == Array("WEBP".utf8) { return true }
        if b.starts(with: [0x00, 0x00, 0x01, 0x00]) { return true }
        if b.starts(with: Array("BM".utf8)) && b.contains(where: { $0 < 0x20 && $0 != 0x0A && $0 != 0x0D && $0 != 0x09 }) {
            return true
        }
        if b.starts(with: [0x49, 0x49, 0x2A, 0x00]) || b.starts(with: [0x4D, 0x4D, 0x00, 0x2A]) { return true }
        return false
    }

    private static func isSVG(_ b: [UInt8]) -> Bool {
        var i = 0
        if b.starts(with: [0xEF, 0xBB, 0xBF]) { i = 3 }
        while i < b.count, [0x20, 0x09, 0x0A, 0x0D].contains(b[i]) { i += 1 }
        let rest = b[i...]
        return rest.starts(with: Array("<?xml".utf8)) || rest.starts(with: Array("<svg".utf8))
    }
}

public enum EditLimit {
    public static let editableBytes = 5 * 1024 * 1024
    public static let readOnlyBytes = 20 * 1024 * 1024
}

public enum EditAccess: Equatable, Sendable {
    case editable, readOnlyTooLarge, notOpenable

    public init(size: UInt64) {
        if size <= UInt64(EditLimit.editableBytes) {
            self = .editable
        } else if size <= UInt64(EditLimit.readOnlyBytes) {
            self = .readOnlyTooLarge
        } else {
            self = .notOpenable
        }
    }
}
